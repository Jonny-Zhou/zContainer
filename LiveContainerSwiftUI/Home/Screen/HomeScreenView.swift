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
    // Desktop scale removed (2.0.0.134, Jonny): opening/closing
    // no longer scales the desktop; icon morph unchanged.

    var body: some View {
        let presence = model.searchPresence

        ZStack {
          ZStack {
            HomeWallpaperImage(playsVideo: model.presentedScreen == nil
                && !model.hasFrontHostScreen
                && !model.isCoveredByScreen
                && model.searchPresence <= 0.9
                && !model.isFolderShown
                && !onboarding.coversHomeScreen)
            .padding(-2)
            .ignoresSafeArea()

            if !onboarding.coversHomeScreen {
                HomeAnimationOverlay()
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
            // Search's keyboard leaves the Home Screen where it is.
            .ignoresSafeArea(.keyboard)
            // Search covers the Home Screen for touches and for VoiceOver alike.
            .allowsHitTesting(!model.isSearching)
            .accessibilityHidden(model.isSearching)

          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)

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
        .onChange(of: coordinator.appSettingsCloseRequests) {
            model.closeAppSettings()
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
