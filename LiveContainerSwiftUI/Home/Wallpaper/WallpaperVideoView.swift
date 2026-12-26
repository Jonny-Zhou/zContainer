//
//  WallpaperVideoView.swift
//  LiveContainerSwiftUI
//
//  Rebuilt 2.0.0.90 (Jonny 23:15 CST: remove and
//  rebuild the video wallpaper). The player is now
//  the simple one SourceBox ships and that works on
//  device: one AVPlayerLayer as the view's own
//  layer, an AVPlayerItem built straight from the
//  file URL, an AVQueuePlayer + AVPlayerLooper for
//  a plain video (actionAtItemEnd .advance, as the
//  looper expects), play() called at once with no
//  readiness gate, and the layer fading in over the
//  poster when isReadyForDisplay flips. Everything
//  the old player accumulated is gone: no asset
//  preload semaphore, no synchronous probe, no
//  dual pre-roll slots, no deferred install, no
//  presented-frame delay, no first-frame watchdog,
//  no window/coverage observers of its own —
//  `isPlaying` already carries visibility, scene
//  phase and guest coverage from SwiftUI. A Live
//  Photo's paired video plays once on a plain
//  AVPlayer and holds its last frame, replaying
//  when the desktop returns or it is long-pressed.
//

import AVFoundation
import SwiftUI

struct WallpaperVideoView: UIViewRepresentable {
    let url: URL
    let isPlaying: Bool
    /// Bumped by the store when the video file is
    /// replaced, so the player reloads it. Each
    /// commit also lands at a fresh file name
    /// (2.0.0.90), so the URL alone would do; the
    /// revision stays as the explicit signal.
    let revision: Int
    /// Whether the video loops. A Live Photo's
    /// paired video plays once and holds its last
    /// frame.
    var loops = true
    /// Bumped to replay a non-looping video from
    /// its start (the wallpaper was long-pressed).
    var replayToken = 0
    /// Called on the main thread when the first
    /// frame is ready to show.
    var onFirstFrame: () -> Void = {}

    func makeUIView(context: Context) -> WallpaperPlayerView {
        let view = WallpaperPlayerView()
        context.coordinator.attach(to: view)
        context.coordinator.update(url: url, isPlaying: isPlaying, revision: revision, loops: loops, replayToken: replayToken, onFirstFrame: onFirstFrame)
        return view
    }

    func updateUIView(_ view: WallpaperPlayerView, context: Context) {
        context.coordinator.update(url: url, isPlaying: isPlaying, revision: revision, loops: loops, replayToken: replayToken, onFirstFrame: onFirstFrame)
    }

    static func dismantleUIView(_ view: WallpaperPlayerView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        private weak var view: WallpaperPlayerView?
        private var player: AVPlayer?
        private var looper: AVPlayerLooper?
        private var readyObservation: NSKeyValueObservation?
        private var endObservation: NSObjectProtocol?
        private var url: URL?
        private var revision = -1
        private var loops = true
        private var replayToken = 0
        private var wantsPlayback = false
        private var didFinish = false
        private var didReportFirstFrame = false
        private var onFirstFrame: (() -> Void)?

        func attach(to view: WallpaperPlayerView) {
            self.view = view
        }

        func update(url: URL, isPlaying: Bool, revision: Int, loops: Bool, replayToken: Int, onFirstFrame: @escaping () -> Void) {
            self.onFirstFrame = onFirstFrame
            let wasWantsPlayback = wantsPlayback
            wantsPlayback = isPlaying
            if url != self.url || revision != self.revision || loops != self.loops {
                self.url = url
                self.revision = revision
                self.loops = loops
                load(url, loops: loops)
            }
            if replayToken != self.replayToken {
                self.replayToken = replayToken
                replay(force: true)
            } else if isPlaying, !wasWantsPlayback {
                replay(force: false)
            }
            applyPlayback()
        }

        func detach() {
            tearDownPlayer()
            url = nil
            onFirstFrame = nil
        }

        /// Builds the player straight from the file,
        /// exactly as SourceBox's working wallpaper
        /// does: no preload, no probe, no gate.
        /// play() before the item is ready simply
        /// starts when frames arrive; the layer
        /// stays transparent over the poster until
        /// its first frame can show.
        private func load(_ url: URL, loops: Bool) {
            tearDownPlayer()
            guard let view else {
                return
            }
            didFinish = false
            didReportFirstFrame = false
            ZCSideStoreSupport.log("wallpaper player load revision=\(revision) loops=\(loops) file=\(url.lastPathComponent)")
            let item = AVPlayerItem(url: url)
            item.preferredMaximumResolution = WallpaperVideo.playbackCapSize
            let player: AVPlayer
            if loops {
                let queue = AVQueuePlayer()
                queue.actionAtItemEnd = .advance
                looper = AVPlayerLooper(player: queue, templateItem: item)
                player = queue
            } else {
                let single = AVPlayer(playerItem: item)
                single.actionAtItemEnd = .pause
                looper = nil
                player = single
                endObservation = NotificationCenter.default.addObserver(
                    forName: AVPlayerItem.didPlayToEndTimeNotification,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    self?.didFinish = true
                    self?.player?.pause()
                }
            }
            player.isMuted = true
            player.automaticallyWaitsToMinimizeStalling = false
            self.player = player
            view.playerLayer.player = player
            view.playerLayer.opacity = 0
            readyObservation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else {
                    return
                }
                DispatchQueue.main.async {
                    guard let self, let view = self.view else {
                        return
                    }
                    CATransaction.begin()
                    CATransaction.setAnimationDuration(0.3)
                    view.playerLayer.opacity = 1
                    CATransaction.commit()
                    if !self.didReportFirstFrame {
                        self.didReportFirstFrame = true
                        ZCSideStoreSupport.log("wallpaper player first frame revision=\(self.revision)")
                        self.onFirstFrame?()
                    }
                    self.applyPlayback()
                }
            }
            applyPlayback()
        }

        private func tearDownPlayer() {
            readyObservation?.invalidate()
            readyObservation = nil
            if let endObservation {
                NotificationCenter.default.removeObserver(endObservation)
            }
            endObservation = nil
            player?.pause()
            view?.playerLayer.player = nil
            looper = nil
            player = nil
        }

        /// Starts a non-looping video over: from its
        /// still frame when it had finished, or from
        /// wherever it is when forced (a long
        /// press). A looping video has nothing to
        /// replay.
        private func replay(force: Bool) {
            guard !loops, let player, force || didFinish else {
                return
            }
            ZCSideStoreSupport.log("wallpaper livephoto replay force=\(force) wantsPlayback=\(wantsPlayback)")
            didFinish = false
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                self?.applyPlayback()
            }
        }

        private func applyPlayback() {
            guard let player else {
                return
            }
            if wantsPlayback, !didFinish {
                player.play()
            } else {
                player.pause()
            }
        }
    }
}

/// The player layer is the view's own layer, as in
/// SourceBox: no sublayer tree to keep framed, and
/// the layer starts transparent over the poster.
final class WallpaperPlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.backgroundColor = UIColor.clear.cgColor
        playerLayer.opacity = 0
        isOpaque = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

extension Notification.Name {
    /// WallpaperCoverageMonitor's covered verdict
    /// flipped; posted on the main queue.
    static let wallpaperCoverageDidChange = Notification.Name("ZCWallpaperCoverageDidChange")
    /// A virtual guest window was added, removed, or
    /// raised (LCVirtualWindowsChangedNotification,
    /// posted by VirtualWindowsHostView).
    static let virtualWindowsDidChange = Notification.Name("LCVirtualWindowsChangedNotification")
}

/// How much of the Home Screen's window guest
/// windows cover, and whether that is most of it:
/// the signal the video and tendies wallpapers
/// pause by, and edit mode's jiggle rests by.
/// Coverage is the union of every visible guest
/// window — virtual windows in the window host
/// (a split screen's two halves together cover
/// what neither covers alone) and native-window
/// guests in their own scenes on the same screen —
/// against the desktop window. It pauses at 80%
/// covered and resumes at 50%, so dragging a
/// window across the boundary doesn't flap
/// playback. Refresh is event-driven (window,
/// scene, and virtual-window changes) with a slow
/// two-second poll behind it for window drags
/// settling, which post nothing.
@MainActor
@Observable
final class WallpaperCoverageMonitor {
    static let shared = WallpaperCoverageMonitor()

    /// Whether guest windows cover most of the
    /// desktop (80% to cover, 50% to uncover).
    private(set) var isCovered = false

    /// The covered share the last refresh measured,
    /// for readers that gate on the desktop being
    /// visible at all (the snapshot capture).
    private(set) var lastShare = 0.0

    /// A cover verdict waiting out its sustain time
    /// (2.0.0.33): guest windows churning through
    /// rotations flipped coverage 46%↔100% every few
    /// seconds, pausing and resuming the wallpaper
    /// video each time. A verdict must hold for
    /// `sustain` before it flips playback.
    @ObservationIgnored private var pendingCovered: Bool?
    @ObservationIgnored private var pendingSince: Date?
    @ObservationIgnored private var sustainWork: DispatchWorkItem?
    private static let sustain: TimeInterval = 1.2

    /// Coverage recomputes run this process, and
    /// probe reports the same-window dedup turned
    /// away (2.0.0.73 heat sampler counters).
    private(set) var refreshCount = 0
    private(set) var skippedRegisterCount = 0

    /// The desktop window coverage is measured
    /// against, registered by the wallpaper views
    /// that live in it.
    @ObservationIgnored private weak var referenceWindow: UIWindow?
    /// How many wallpaper consumers are on screen;
    /// the slow poll runs only while one is.
    @ObservationIgnored private var consumerCount = 0
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {}

    /// A wallpaper consumer appeared in `window`
    /// (nil until its view lands in one; register
    /// reports the window then).
    func retain(window: UIWindow?) {
        consumerCount += 1
        if let window {
            referenceWindow = window
        }
        guard consumerCount == 1 else {
            refresh()
            return
        }
        registerObservers()
        // 10s, not 5s (2.0.0.65 heat pass; 5s since
        // the 2.0.0.21 power audit): the poll only
        // catches what events miss (a dragged window
        // settling), and events cover the rest, so a
        // slower cadence costs nothing visible and
        // wakes the run loop less.
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            // While the app isn't active the scene gate
            // pauses playback anyway. The timer runs on
            // the main run loop, so the main actor holds.
            MainActor.assumeIsolated {
                guard let self, UIApplication.shared.applicationState == .active else {
                    return
                }
                self.refresh()
            }
        }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        refresh()
    }

    /// A wallpaper consumer went away.
    func release() {
        consumerCount = max(0, consumerCount - 1)
        guard consumerCount == 0 else {
            return
        }
        pollTimer?.invalidate()
        pollTimer = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
    }

    /// The window a wallpaper consumer lives in,
    /// reported when its view lands in one. The
    /// probe reports on every SwiftUI update of
    /// the wallpaper view, not only when it moves
    /// windows (2.0.0.73): a search pull re-renders
    /// the wallpaper per frame, and each report
    /// used to recompute coverage — scene and
    /// window enumeration, rect unions — per
    /// frame. The same window changes nothing the
    /// window/scene observers and the slow poll
    /// don't already recompute, so it skips.
    func register(window: UIWindow) {
        if window === referenceWindow {
            skippedRegisterCount += 1
            return
        }
        referenceWindow = window
        refresh()
    }

    /// Recomputes coverage and flips `isCovered`
    /// across its thresholds, logging and posting
    /// the flip. Cheap enough to call on any
    /// window change; the verdict only moves at
    /// the thresholds.
    func refresh() {
        refreshCount += 1
        guard let reference = referenceWindow, reference.windowScene != nil else {
            return
        }
        let ownBounds = reference.bounds
        guard ownBounds.width > 0, ownBounds.height > 0 else {
            return
        }
        var rects: [CGRect] = []
        // Virtual windows: the window host's guest
        // subviews, all of them — their union is
        // what covers the desktop. Nearly invisible
        // windows (a stashed window's sliver, a fade
        // at its end) don't count.
        if MultitaskDockManager.hasWindows {
            let host = MultitaskDockManager.shared.windowHostingView
            for guestView in host.subviews where !guestView.isHidden && guestView.alpha > 0.05 {
                guard guestViewController(of: guestView) != nil else {
                    continue
                }
                rects.append(guestView.convert(guestView.bounds, to: reference))
            }
        }
        // Native-window guests live in their own
        // scenes, foreground-active beside the
        // desktop's scene, each with its own key
        // window; their windows cover the desktop
        // by their frames on the shared screen.
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene,
                  windowScene !== reference.windowScene,
                  windowScene.activationState == .foregroundActive,
                  windowScene.screen == reference.screen else {
                continue
            }
            for window in windowScene.windows where !window.isHidden && window.alpha > 0.05 {
                rects.append(reference.convert(window.frame, from: windowScene.coordinateSpace))
            }
        }
        let share = Self.coveredShare(of: ownBounds, by: rects)
        lastShare = share
        let desired: Bool
        if share >= 0.8 {
            desired = true
        } else if share <= 0.5 {
            desired = false
        } else {
            desired = isCovered
        }
        guard desired != isCovered else {
            pendingCovered = nil
            pendingSince = nil
            sustainWork?.cancel()
            sustainWork = nil
            return
        }
        // The verdict must hold before it flips playback
        // (2.0.0.33): window churn during guest
        // rotations crossed both thresholds every few
        // seconds, and each flip restarted the wallpaper
        // video. A one-shot re-check lands the flip
        // promptly once the share settles.
        let now = Date.now
        if pendingCovered != desired {
            pendingCovered = desired
            pendingSince = now
            sustainWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            }
            sustainWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.sustain, execute: work)
            return
        }
        guard let since = pendingSince, now.timeIntervalSince(since) >= Self.sustain else {
            return
        }
        pendingCovered = nil
        pendingSince = nil
        sustainWork?.cancel()
        sustainWork = nil
        isCovered = desired
        ZCSideStoreSupport.log("wallpaper coverage \(Int((share * 100).rounded()))% -> \(isCovered ? "pause" : "resume")")
        NotificationCenter.default.post(name: .wallpaperCoverageDidChange, object: self)
    }

    /// The share of `bounds` the rects cover
    /// between them, by coordinate compression:
    /// every cell the rect edges cut is wholly in
    /// or out of each rect, so testing its center
    /// settles it.
    private static func coveredShare(of bounds: CGRect, by rects: [CGRect]) -> Double {
        let clipped = rects
            .map { $0.intersection(bounds) }
            .filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
        guard !clipped.isEmpty else {
            return 0
        }
        var xs = Set<CGFloat>()
        var ys = Set<CGFloat>()
        for rect in clipped {
            xs.insert(rect.minX)
            xs.insert(rect.maxX)
            ys.insert(rect.minY)
            ys.insert(rect.maxY)
        }
        let sortedX = xs.sorted()
        let sortedY = ys.sorted()
        var covered: CGFloat = 0
        for xIndex in 0..<(sortedX.count - 1) {
            for yIndex in 0..<(sortedY.count - 1) {
                let cell = CGRect(
                    x: sortedX[xIndex],
                    y: sortedY[yIndex],
                    width: sortedX[xIndex + 1] - sortedX[xIndex],
                    height: sortedY[yIndex + 1] - sortedY[yIndex]
                )
                let center = CGPoint(x: cell.midX, y: cell.midY)
                if clipped.contains(where: { $0.contains(center) }) {
                    covered += cell.width * cell.height
                }
            }
        }
        return Double(covered / (bounds.width * bounds.height))
    }

    /// The guest view controller a window-host
    /// subview belongs to, when it is one: a guest
    /// window is one whose view controller is a
    /// DecoratedAppSceneViewController, found by
    /// walking the responder chain. The split
    /// divider and other host furniture answer nil.
    private func guestViewController(of view: UIView) -> DecoratedAppSceneViewController? {
        var responder: UIResponder? = view
        while let current = responder {
            if let guest = current as? DecoratedAppSceneViewController {
                return guest
            }
            responder = current.next
        }
        return nil
    }

    private func registerObservers() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIWindow.didBecomeKeyNotification,
            UIWindow.didResignKeyNotification,
            UIWindow.didBecomeVisibleNotification,
            UIWindow.didBecomeHiddenNotification,
            UIScene.didActivateNotification,
            UIScene.willDeactivateNotification,
            UIScene.didEnterBackgroundNotification,
            UIScene.willEnterForegroundNotification,
            UIScene.didDisconnectNotification,
            UIScene.willConnectNotification,
            .virtualWindowsDidChange,
        ]
        for name in names {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            }
            observers.append(observer)
        }
    }
}
