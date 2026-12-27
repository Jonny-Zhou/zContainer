//
//  HomeScreenView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// zContainer's main screen: a Home Screen like the iPhone's, on the halo
/// wallpaper it comes with or a photo chosen for it, under the real status
/// bar. It shows the apps inside zContainer on
/// pages of icons with a dock, opens them with a tap, and opens Settings, an
/// app's settings and search over itself. It is the main window's root, so it
/// also runs HomeRouter's launch checks and links.
struct HomeScreenView: View {
    @Environment(HomeScreenModel.self) private var model
    @Environment(HomeRouter.self) private var router
    @Environment(AppLaunchCoordinator.self) private var coordinator
    @Environment(OnboardingModel.self) private var onboarding
    @Environment(SystemAppearance.self) private var systemAppearance
    @Namespace private var zoomNamespace
    /// Desktop parallax under an opening guest window
    /// (2.0.0.112): the window layer posts this as an
    /// app grows out of / shrinks back into its icon.
    /// Guest windows only (2.0.0.114, Jonny's
    /// recording): the built-in Settings overlay
    /// no longer scales the desktop at all —
    /// 0.97 under it was plainly visible, its 0.45
    /// spring ran out of step with the overlay's
    /// 0.27 morph, and scaling the whole springboard
    /// tree (every icon, label and material layer)
    /// under a live full-screen morph is what made
    /// it stutter. The desktop now sits still
    /// under it; the morph alone moves.
    @State private var guestParallax = false
    /// Desktop scale anchor = morph target icon center
    /// (2.0.0.127, Jonny: 快捷栏锚点准、桌面落点偏上):
    /// like the quick bar's live-geometry anchor, the
    /// desktop scales about the icon the window lands
    /// on, so that icon stays put while all four sides
    /// move around it; scaling about screen center
    /// moved the target icon away from the morph's
    /// static anchor during the settle.
    @State private var parallaxAnchor: UnitPoint = .center
    /// Settings closing settles the desktop
    /// (2.0.0.119, Jonny: 设置关闭动画桌面也
    /// 不缩放): opening still never scales it
    /// (.118), but the close morph now starts
    /// from a pushed-in desktop and settles to
    /// rest on the close spring, as a guest's
    /// close does. Set instantly while Settings
    /// still covers the screen, so the push-in
    /// itself is never seen — only the settle
    /// as the screen shrinks away.
    @State private var settingsCloseParallax = false
    // Desktop scale anchor (2.0.0.122, Jonny:
    // 桌面缩放还是左右、落点还是靠上): .121
    // scaled about the anchor icon, so the top
    // and bottom rows were pushed off-screen
    // with no visible reference and only the
    // side columns read as moving. Native
    // scales about the screen center — every
    // row and column moves outward together,
    // four sides at once — and the morph and
    // the settle share one spring, so square
    // and icon converge on the resting place
    // together at the end.

    private var desktopParallax: Bool {
        guestParallax || settingsCloseParallax
    }

    var body: some View {
        let presence = model.searchPresence

        ZStack {
          // The whole desktop — wallpaper, particles,
          // icons — scales as one container about
          // its center (2.0.0.117, Jonny: 关闭桌面
          // 缩放仍然是左右): the springboard layer
          // alone is only safe-area tall, so scaling
          // it cropped left/right while top/bottom
          // showed unscaled wallpaper. Full-screen
          // container, four edges together.
          // ZStack, never Group (2.0.0.118): Group
          // distributes every modifier below to each
          // child — the wallpaper background landed
          // on the springboard child and covered the
          // animation, ignoresSafeArea zeroed the
          // bottom inset so the dock went flush
          // full-width, and the scale ran per child
          // instead of on the whole desktop, which
          // read as left/right only.
          ZStack {
            // Wallpaper inside the scaled container
            // (2.0.0.122): as a .background it sat
            // outside the scale's visible effect —
            // icons moved, wallpaper ring stood
            // still, and the push-in read as side
            // columns only. First child, scaled
            // with everything else.
            HomeWallpaperImage(playsVideo: model.presentedScreen == nil
                && !model.hasFrontHostScreen
                && !model.isCoveredByScreen
                && model.searchPresence <= 0.9
                && !model.isFolderShown
                && !onboarding.coversHomeScreen)
            .padding(-2)
            .ignoresSafeArea()

            if !onboarding.coversHomeScreen {
                HomeAnimationOverlay(guestOnStage: desktopParallax)
            }

            // The Home Screen is laid out from the screen's top left corner,
            // as on iOS. A reader that covers the whole screen reads its safe
            // area as empty, so the outer reader stays in the safe area and
            // the insets are where the whole screen sits around it.
            GeometryReader { safeArea in
                GeometryReader { screen in
                    HomeSpringboard(
                        metrics: HomeMetrics(
                            size: screen.size,
                            safeArea: Self.insets(of: safeArea.size, within: screen.frame(in: .named(Self.safeAreaSpace))),
                            isPhone: SharedModel.isPhone
                        ),
                        zoomNamespace: zoomNamespace
                    )
                }
                .ignoresSafeArea()
            }
            .coordinateSpace(.named(Self.safeAreaSpace))
            // iOS parallax, guest windows only
            // (2.0.0.114): the desktop layer shrinks
            // to 0.985 — barely a breath, where 0.97
            // read as the whole desktop jumping —
            // on the window's own springs, 0.27/1.0
            // opening and 0.30/1.0 closing, so the
            // desktop and the window move as one
            // instead of the desktop trailing behind
            // on its old 0.45 spring. Built-in
            // overlays never engage it (above).
            // Native desktop (2.0.0.115 frame
            // study): the desktop pushes IN —
            // scale 1.07 + blur 24 — not the old
            // 0.985 shrink, which read backwards.
            // Opening rides the window spring
            // 0.42/0.86; closing settles on its
            // own slower 0.55/0.95 tail after the
            // icon lands, as native does.
            // No realtime blur (2.0.0.115, Jonny:
            // fluency first, no dropped frames):
            // blurring the whole springboard tree
            // every frame is an offscreen pass the
            // morph cannot afford at 120Hz. A dim
            // overlay gives the push-in depth for
            // one cheap composite instead.
            // Search's keyboard leaves the Home Screen where it is.
            .ignoresSafeArea(.keyboard)
            // Search covers the Home Screen for touches and for VoiceOver alike.
            .allowsHitTesting(!model.isSearching)
            .accessibilityHidden(model.isSearching)

          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          // Never ignoresSafeArea on the container
          // itself (2.0.0.119, Jonny: Dock 没恢复，
          // 返回桌面 Dock 抖动): it zeroed the
          // bottom inset the springboard metrics
          // read, so the dock judged itself flush
          // (home-button style, full-width square)
          // and flipped shapes as the inset came
          // and went under morphs. Wallpaper,
          // particles and dim each ignore the safe
          // area on their own; the springboard
          // keeps the real insets, dock inset
          // rounded as it always was.
          // 1.04, not 1.07 (2.0.0.120, Jonny: 缩放
          // 还是左右、落点没对准): at 1.07 the icon
          // sat ~7% of its center-distance away from
          // the morph's unscaled anchor, and the
          // settle read as side strips moving while
          // the window covered top/bottom. 1.04
          // halves the landing offset and still
          // moves all four edges.
          // Scale about the screen center, native
          // style (2.0.0.132, Jonny: 关闭桌面依旧
          // 左右): scaling about the target icon
          // (.127/.128) moves that icon's row purely
          // left/right and its column purely up/down
          // under the morph window, so only the side
          // columns read as moving. About the center
          // every row and column moves outward
          // together, four sides at once; the morph
          // anchor is the recorded resting frame and
          // the settle shares the morph spring, so
          // icon and square converge at rest.
          .scaleEffect(desktopParallax ? 1.04 : 1, anchor: .center)
          .overlay {
            Color.black.opacity(desktopParallax ? 0.18 : 0)
                .ignoresSafeArea().allowsHitTesting(false)
          }
          // Closing settles ahead of the morph
          // (2.0.0.119, Jonny: 落点依旧偏上): the
          // anchor frame is the unscaled icon, but
          // the pushed-in desktop renders that icon
          // 7% farther from center; settling on the
          // morph's own 0.48 spring (.118) left the
          // icon still travelling when the square
          // faded onto where it would end up, so
          // the landing read above the icon. The
          // desktop now settles first (0.34/0.95)
          // and the icon is at rest under the
          // square for the last stretch.
          // Settle on the morph's own spring
          // (2.0.0.120): desktop and window land
          // together, icon and square converging
          // at the same moment instead of the
          // desktop arriving early (.119 0.34)
          // while the square still travelled.
          .animation(.spring(response: desktopParallax ? 0.42 : 0.48,
                             dampingFraction: desktopParallax ? 0.86 : 0.88),
                     value: desktopParallax)

            // Search's dimming covers the whole screen and only fades, so
            // it has no edge as search slides in. iPad has none.
            Color.black
                .opacity(HomeDesign.searchDimming * model.searchBackdropPresence)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            if model.isSearching || model.searchPull > 0 {
                // Search slides down and fades in with the pull, and only
                // takes touches and the keyboard once it is open.
                HomeSearchView()
                    .opacity(presence)
                    .offset(y: -HomeDesign.searchPullOffset * (1 - presence))
                    .allowsHitTesting(model.isSearching)
                    .transition(.opacity)
            }

            // Settings as a multitask window
            // (2.0.0.105): mounted here in the root view
            // tree as overlays — same hosting controller
            // as the desktop, no second controller and no
            // cross-controller containment (the .102/.103
            // crash). The front one shows directly, no
            // animation; minimized ones stay mounted
            // under it, invisible and untouchable, until
            // the dock brings them forward or closes them.
            // The desktop forces a dark color scheme; the
            // screens keep zContainer's own appearance.
            ForEach(model.hostWindowScreens) { screen in
                let isFront = model.frontHostScreenID == screen.id
                // A switcher-driven show/minimize/close
                // lands instantly (2.0.0.113): the card
                // already animated, a morph on top of it
                // read as a second, ghosting animation.
                HomePresentedScreenView(screen: screen, isFront: isFront,
                                        animated: !model.instantHostScreenIDs.contains(screen.id))
                    .environment(\.colorScheme, systemAppearance.isDark ? .dark : .light)
                    .allowsHitTesting(isFront)
                    .accessibilityHidden(!isFront)
                    .zIndex(isFront ? 20 : 19)
            }

            // On iPhone, while the split screen waits for its second app, the
            // apps to open there, in its second half, over black.
            if model.isPickingSplitApp {
                GeometryReader { safeArea in
                    GeometryReader { screen in
                        HomeSplitScreenPicker(
                            size: screen.size,
                            safeArea: Self.insets(of: safeArea.size, within: screen.frame(in: .named(Self.pickerSafeAreaSpace))),
                            metrics: model.metrics ?? .reference
                        )
                    }
                    .ignoresSafeArea()
                }
                .coordinateSpace(.named(Self.pickerSafeAreaSpace))
                .ignoresSafeArea(.keyboard)
                .transition(.opacity)
            }
        }
        .animation(HomeDesign.modeChange, value: model.isPickingSplitApp)
        .background {
            HomeWindowAppearance(isDark: !(model.isCoveredByScreen || model.isCustomizing || onboarding.coversHomeScreen))
        }
        .homePresentations(zoomNamespace: zoomNamespace)
        .homeRouting(router, onRoute: model.handle)
        .onReceive(model.appsPublisher, perform: model.syncApps)
        .onReceive(NotificationCenter.default.publisher(for: .LCPhoneSplitDidChange)) { _ in
            model.phoneSplitDidChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .multitaskDockAddApp)) { _ in
            model.beginAddingMultitaskApp()
        }
        .onReceive(NotificationCenter.default.publisher(for: .multitaskDockSplitApp)) { _ in
            model.beginSplitScreenFromDock()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("ZCDesktopParallax"))) { note in
            guestParallax = (note.userInfo?["active"] as? Bool) ?? false
            if let ax = note.userInfo?["anchorX"] as? Double,
               let ay = note.userInfo?["anchorY"] as? Double {
                // The scaled container is safe-area tall,
                // not full-screen (2.0.0.128, Jonny:
                // .127 落点仍偏上): a UnitPoint computed
                // against the screen height lands tens
                // of points above the icon inside the
                // shorter container, so the settle
                // dragged the target icon away from the
                // morph's static anchor. Convert the
                // window-coordinate anchor into the
                // container's own geometry, like the
                // quick bar's live convert.
                let screen = UIScreen.main.bounds.size
                let insets = UIApplication.shared.connectedScenes
                    .compactMap { ($0 as? UIWindowScene)?.keyWindow }
                    .first?.safeAreaInsets ?? .zero
                let containerWidth = screen.width - insets.left - insets.right
                let containerHeight = screen.height - insets.top - insets.bottom
                if containerWidth > 1, containerHeight > 1 {
                    parallaxAnchor = UnitPoint(
                        x: min(max((ax - insets.left) / containerWidth, 0), 1),
                        y: min(max((ay - insets.top) / containerHeight, 0), 1))
                    LCUtils.zcLog("[ZC] desktop parallax anchor window=(\(ax),\(ay)) unit=(\(parallaxAnchor.x),\(parallaxAnchor.y)) container=\(containerWidth)x\(containerHeight) insetsTop=\(insets.top) insetsBottom=\(insets.bottom)")
                }
            }
        }
        .onChange(of: coordinator.appSettingsCloseRequests) {
            model.closeAppSettings()
        }
        .onChange(of: model.hasFrontHostScreen) { wasFront, isFront in
            // Settings leaving the front (2.0.0.119):
            // push the desktop in instantly — still
            // covered full-screen — then let it
            // settle on the close spring below as
            // the morph shrinks. Switcher-driven
            // instant changes skip it: their card
            // already animated.
            guard wasFront, !isFront,
                  model.instantHostScreenIDs.isEmpty else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { settingsCloseParallax = true }
            DispatchQueue.main.async { settingsCloseParallax = false }
        }
    }

    /// The coordinate space of the safe area, which the whole screen is
    /// measured in to find the insets.
    private static let safeAreaSpace = "HomeSafeArea"
    /// The same, for the split screen's apps on offer.
    private static let pickerSafeAreaSpace = "HomeSplitPickerSafeArea"

    /// The safe area's insets, from its size and the whole screen's frame in
    /// its coordinates, which starts above and before it by the top and
    /// leading insets.
    private static func insets(of safeArea: CGSize, within screen: CGRect) -> EdgeInsets {
        EdgeInsets(
            top: max(-screen.minY, 0),
            leading: max(-screen.minX, 0),
            bottom: max(screen.maxY - safeArea.height, 0),
            trailing: max(screen.maxX - safeArea.width, 0)
        )
    }
}
