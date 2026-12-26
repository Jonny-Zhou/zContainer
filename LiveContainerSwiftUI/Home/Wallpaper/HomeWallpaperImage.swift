//
//  HomeWallpaperImage.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// What the Home Screen shows behind everything: its wallpaper filling the
/// screen, on black until it has loaded — or on the system background
/// when no wallpaper could load at all. A video wallpaper plays muted
/// over its poster frame — a plain video on a loop, a Live Photo once,
/// holding its last frame — and only while it can actually be seen: this
/// view on screen, the scene active, `playsVideo` saying the caller isn't
/// covered, and guest windows not covering most of the desktop
/// (WallpaperCoverageMonitor). The tendies layers animate by the same
/// signal, so a covered desktop stills both. While Dark Mode is on a
/// chosen wallpaper is dimmed, unless that's turned off. As search comes
/// in on iPhone, the blurred copy fades in over it.
struct HomeWallpaperImage: View {
    /// Whether a video wallpaper may play here. The Home Screen passes
    /// false while a screen, search, a folder, or onboarding covers it;
    /// the settings preview passes its play toggle. Visibility, the
    /// scene, and guest-window coverage gate playback either way.
    var playsVideo = true

    /// Whether the player is built (and kept) while playback is off.
    /// The desktop keeps its player across pauses, so resuming is
    /// instant and flash-free; a screen covering the desktop and the
    /// settings preview only ever show the poster until playback is
    /// asked for, so they build no player — and hold no decoder — for
    /// a video nobody is watching.
    var buildsPlayerWhenPaused = true

    /// Whether guest-window coverage pauses playback here. The
    /// settings preview is watched inside Settings, not on the
    /// desktop the guests cover, so it opts out.
    var gatedByCoverage = true

    @Environment(WallpaperStore.self) private var wallpaper
    @Environment(SystemAppearance.self) private var system
    @Environment(HomeScreenModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase

    /// Whether this view is on screen.
    @State private var isVisible = false

    /// Whether the video's first frame is on screen, so
    /// the poster under it can leave the hierarchy
    /// instead of being composited under an opaque video
    /// for as long as it plays. Reset only when the
    /// video itself changes (its URL or revision), never
    /// on a plain picture commit: the player survives
    /// those, and resetting would flash the poster over
    /// a video that never stopped.
    @State private var isPosterHidden = false

    /// Bumped when the wallpaper is long-pressed, to
    /// replay a Live Photo from its start.
    @State private var replayToken = 0

    var body: some View {
        let isDimmed = wallpaper.isCustom && wallpaper.dimsInDarkMode && system.isDark
        let isCovered = gatedByCoverage && WallpaperCoverageMonitor.shared.isCovered
        let isPlaying = playsVideo && isVisible && scenePhase == .active && !isCovered
        // The player exists while playback is on, and on
        // the desktop also while it's paused; elsewhere
        // the poster alone shows until playback starts.
        let buildsPlayer = buildsPlayerWhenPaused || isPlaying

        // Black under a loaded wallpaper, so a video's poster
        // gaps stay black; with no wallpaper at all — the
        // default failed to load — the system background,
        // following light and dark, instead of a black
        // desktop (2.0.0.73).
        (wallpaper.image == nil ? Color(uiColor: .systemBackground) : Color.black)
            .overlay {
                if let image = wallpaper.image {
                    ZStack {
                        if wallpaper.videoURL == nil || !isPosterHidden || !buildsPlayer {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                        }

                        if let videoURL = wallpaper.videoURL, buildsPlayer {
                            WallpaperVideoView(
                                url: videoURL,
                                isPlaying: isPlaying,
                                revision: wallpaper.videoRevision,
                                loops: !wallpaper.sourceIsLivePhoto,
                                replayToken: replayToken
                            ) {
                                isPosterHidden = true
                            }
                        }

                        // Tendies prototype touch point: the package's
                        // layers over its poster, active exactly when
                        // a video would play — guest coverage and
                        // search included, through `isPlaying`. The
                        // desktop keeps the layer tree while paused
                        // (instant resume); the settings preview
                        // builds it only while playing, showing the
                        // poster otherwise — a paused preview
                        // running full layer trees was the lag.
                        // `.id` forces a rebuild on package change.
                        if let tendiesPackage = wallpaper.tendiesPackage, buildsPlayer {
                            TendiesWallpaperView(package: tendiesPackage, isActive: isPlaying)
                                .id(tendiesPackage.id)
                        }

                        // The search backdrop, full-bleed
                        // (2.0.0.31, hardened 2.0.0.33): the
                        // pre-blurred copy when it exists,
                        // the picture blurred live when it
                        // doesn't. The layer is laid out at
                        // 135% of the screen and centered,
                        // so no edge of it — a blur's
                        // falloff, a fill's rounding — can
                        // land on screen: the scaled pages
                        // shrink inside it and the strip
                        // past their edge is backdrop, not
                        // sharp wallpaper. (The .31
                        // scaleEffect overscale still left a
                        // sharp strip on the right edge.)
                        GeometryReader { geo in
                            Group {
                                if let blurred = wallpaper.blurredImage {
                                    Image(uiImage: blurred)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFill()
                                        .blur(radius: HomeDesign.searchBlur * 1.3)
                                }
                            }
                            .frame(width: geo.size.width * 1.35, height: geo.size.height * 1.35)
                            .position(x: geo.size.width / 2, y: geo.size.height / 2)
                        }
                        .opacity(model.searchBackdropPresence)

                        Color.black
                            .opacity(isDimmed ? HomeDesign.wallpaperDimming : 0)
                    }
                    // No fade-in (2.0.0.83): on a cold
                    // start where the picture lands a
                    // frame after the desktop, the
                    // opacity transition faded the
                    // wallpaper in over the black base
                    // — the occasional black-then-
                    // wallpaper flash. The wallpaper
                    // cuts in whole, as iOS's does.
                }
            }
            .clipped()
            .animation(HomeDesign.modeChange, value: model.isSearching)
            .animation(HomeDesign.modeChange, value: isDimmed)
            .ignoresSafeArea()
            .accessibilityHidden(true)
            .background { WallpaperWindowProbe() }
            .onAppear {
                isVisible = true
                WallpaperCoverageMonitor.shared.retain(window: nil)
            }
            .onDisappear {
                isVisible = false
                WallpaperCoverageMonitor.shared.release()
            }
            .onChange(of: wallpaper.videoURL) { _, _ in
                isPosterHidden = false
            }
            .onChange(of: wallpaper.videoRevision) { _, _ in
                isPosterHidden = false
            }
            .onChange(of: model.livePhotoReplayRequests) { _, _ in
                replayToken += 1
            }
            // Wake replay (2.0.0.124): like the system
            // wallpaper, a Live Photo plays when the
            // screen lights / the app returns, not only
            // on long press. The coordinator replays
            // only a non-looping video, so a plain video
            // wallpaper is untouched.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, wallpaper.sourceIsLivePhoto {
                    replayToken += 1
                }
            }
    }
}

/// Reports the window the wallpaper lives in to the
/// coverage monitor, which measures guest windows
/// against it. Invisible and touch-transparent; the
/// report lands when the view moves into its window.
private struct WallpaperWindowProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView {
        ProbeView()
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.report()
    }

    final class ProbeView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        func report() {
            if let window {
                WallpaperCoverageMonitor.shared.register(window: window)
            }
        }
    }
}
