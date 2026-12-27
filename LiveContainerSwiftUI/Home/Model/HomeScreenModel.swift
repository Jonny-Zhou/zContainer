//
//  HomeScreenModel.swift
//  LiveContainerSwiftUI
//

import Combine
import SwiftUI

/// The Home Screen's state: the layout of the icons, the page showing, edit
/// mode and the icon being dragged, search, and the screens and questions
/// that open over it. It keeps the layout in line with the installed apps and
/// saves it whenever it changes. Opening, editing, searching and moving
/// between pages live in this type's extensions; the AppLaunchCoordinator does
/// the installing, launching and removing.
@MainActor
@Observable
final class HomeScreenModel {
    /// Launches, installs and removes apps.
    @ObservationIgnored let coordinator: AppLaunchCoordinator
    /// The installed apps and the hidden-app state.
    @ObservationIgnored let sharedModel: SharedModel
    /// Where everything sits on the current screen, which the main window's
    /// Home Screen hands over whenever the screen's size changes. Dragging and
    /// the launch zoom read it. Views don't follow its changes; on iPad they
    /// read `padMetrics` instead.
    @ObservationIgnored var metrics: HomeMetrics?
    /// The same as `metrics` on iPad, where views follow it: search, so its
    /// panels and icons fit a window as it is resized or rotated, and the
    /// wallpaper preview until Settings has measured itself. It stays nil on
    /// iPhone, where those views keep reading `metrics` and so keep the size
    /// they opened with, as they always have.
    var padMetrics: HomeMetrics?

    /// The apps the Home Screen shows, by their Home Screen key. Hidden apps
    /// aren't among them.
    private(set) var apps: [String: LCAppModel] = [:]
    /// Where the icons are, as saved.
    var layout: HomeLayout

    /// The page showing, as the paging scroll view reports it.
    var page: Int? = 0
    /// The pages whose icons are built: the page showing and its neighbors,
    /// and while the pages move, every page they pass on the way. Pages
    /// further away have no views, so their icons don't load or jiggle.
    var builtPages = -1...1
    /// Whether the page dots show in place of "Search", which they do while
    /// the pages move.
    var showsPageDots = false
    @ObservationIgnored var pageDotsTask: Task<Void, Never>?
    /// Whether a finger is scrubbing along the page dots, which keeps them up.
    @ObservationIgnored var isScrubbingPages = false

    /// Whether the icons jiggle and can be moved and removed.
    var isEditing = false
    /// The icon being dragged in edit mode, or nil.
    var drag: HomeDrag?
    /// Where the dragged icon's center is, on screen. Only the dragged icon's
    /// copy reads it, so moving the finger doesn't redraw the other icons.
    var liftedIconCenter: CGPoint = .zero
    /// Whether the dragged icon has been let go and is flying to its place,
    /// settling back to the size and look of the icon it is about to become.
    var isDropping = false
    /// Whether the dragged icon has been let go over another icon and is
    /// shrinking into the folder it makes or joins there.
    var isDroppingIntoFolder = false
    @ObservationIgnored var pendingMerge: HomeItem?
    @ObservationIgnored var mergeTask: Task<Void, Never>?
    @ObservationIgnored var folderLeaveTask: Task<Void, Never>?
    /// A folder that has just let the dragged icon out, which the icon goes
    /// into again only once it has moved off the folder's icon, so the folder
    /// doesn't open again at once under a finger still over it.
    @ObservationIgnored var blockedMerge: HomeItem?

    /// The folder open over the Home Screen, by its id, or nil.
    var openFolderID: String?
    /// Whether the open folder shows, out of its icon. It goes back into its
    /// icon before `openFolderID` clears, and while an icon dragged out of it
    /// is still being moved, when the folder's view stays, hidden, holding
    /// the drag.
    var isFolderShown = false
    /// Whether the open folder has finished zooming out of its icon, when its
    /// panel's own icons, which can be tapped and dragged, take over from
    /// the ones that zoom.
    var isFolderSettled = false
    /// Whether the open folder has gone back into its icon for an icon dragged
    /// out of it. Its view stays to hold that drag, but draws nothing, rather
    /// than a copy of the folder's icon where it was as the Home Screen moves.
    var isFolderLetOut = false
    /// The page of the open folder that shows, as its paging scroll view
    /// reports it.
    var folderPage: Int? = 0
    /// Whether the open folder's name is being typed.
    var isEditingFolderName = false
    @ObservationIgnored var pendingTarget: HomeSlot?
    /// The icon whose menu last opened, which UIKit offers for dragging out of
    /// the menu.
    @ObservationIgnored var menuDragItem: HomeItem?
    /// Whether an icon dragged out of its menu is moving across the Home
    /// Screen. Icon menus keep their actions until it is dropped.
    var isMenuDragging = false
    @ObservationIgnored var reflowTask: Task<Void, Never>?
    @ObservationIgnored var pageTurnDirection = 0
    @ObservationIgnored var pageTurnTask: Task<Void, Never>?

    /// Counts long presses on the wallpaper, each of
    /// which replays a Live Photo wallpaper from its
    /// start, as iOS's does.
    var livePhotoReplayRequests = 0

    /// Whether search is open over the Home Screen.
    var isSearching = false
    /// How far a pull down on the pages has brought search in, from 0 to 1,
    /// while the finger is still down. Search follows it until the pull ends.
    var searchPull = 0.0
    /// What the person typed into search.
    var searchText = ""

    /// The screen open over the Home Screen as a
    /// single-task cover: an app's settings, or
    /// Settings when the multitask window layer
    /// refused it and the cover fallback took over
    /// (2.0.0.105).
    var presentedScreen: HomePresentedScreen?

    /// Settings as a multitask window
    /// (2.0.0.105): the screens mounted in the root
    /// view tree as overlays, in open order. A
    /// mounted screen stays mounted while minimized
    /// in the dock, navigation state and all, until
    /// its dock entry closes it. `frontHostScreenID`
    /// is the one on stage; the rest are minimized.
    /// No second hosting controller is created for
    /// them — the .102/.103 mounts crashed on open —
    /// so they render with the desktop's own
    /// environment, in the same tree.
    var hostWindowScreens: [HomePresentedScreen] = []
    var frontHostScreenID: String?
    /// Counts host-window closes per screen so a delayed
    /// unmount (iOS zoom close, 2.0.0.112) never removes a
    /// screen that was reopened in the meantime.
    var hostCloseGeneration: [String: Int] = [:]
    /// Host screens whose next show/minimize/close
    /// lands instantly, no zoom morph (2.0.0.113):
    /// the card switcher already animated the card,
    /// a morph on top of it ghosted. Set by
    /// hostWindowAction for switcher-driven changes
    /// and cleared just after they land.
    var instantHostScreenIDs: Set<String> = []
    /// The last still of each host screen, taken as
    /// it left the stage, for its switcher card
    /// while minimized (2.0.0.113).
    @ObservationIgnored var hostCardSnapshots: [String: UIImage] = [:]

    /// Whether a host window (Settings) is
    /// on stage as a multitask window.
    var hasFrontHostScreen: Bool { frontHostScreenID != nil }
    /// Whether a screen covers the Home Screen completely, from the moment it
    /// opens until it has closed. The status bar then follows that screen's
    /// appearance instead of the Home Screen's dark one.
    var isCoveredByScreen = false

    /// The app the person asked to remove, while the question shows.
    var pendingRemoval: LCAppModel?
    /// Whether Customize is open, from edit mode's Edit menu.
    var isCustomizing = false
    /// Whether Files is open to pick an IPA to install.
    var isChoosingIPA = false
    /// Whether the photo picker is open to choose a wallpaper, from
    /// Settings' long-press menu (2.0.0.11).
    var isChoosingWallpaper = false
    /// Whether Files is open to pick a tendies package to import,
    /// from Settings' long-press menu (2.0.0.11).
    var isImportingTendies = false
    /// Why the last tendies import from the desktop failed.
    var tendiesFailure: String?
    /// Whether the question asking for an install link shows.
    var isEnteringInstallURL = false
    /// The install link being typed.
    var installURL = ""
    /// The Settings page Settings opens on next, when a menu
    /// asked for one (SideStore's 壁纸 item, 2.0.0.9).
    var settingsInitialPage: SettingsPage?
    /// Whether Files is open to pick an IPA for SideStore.
    var isChoosingSideStoreIPA = false
    /// Whether the question asking for a SideStore install link shows.
    var isEnteringSideStoreURL = false
    /// The SideStore install link being typed.
    var sideStoreInstallURL = ""
    /// An app asked to go on the iPhone's own Home Screen from its long-press
    /// menu, for AppShortcutPresenter to put there.
    var shortcutRequest: AppShortcutRequest?

    /// On iPhone, whether the split screen's first half holds an app and the
    /// second waits for one, which the Home Screen then offers there.
    var isPickingSplitApp = false
    /// The container of the app in the split screen's first half, which the
    /// apps offered for the second leave out.
    var splitFirstDataUUID: String?
    /// The container of the app a split-screen pick pairs with: the app
    /// that was showing when the dock's plus was long pressed, kept so
    /// the pick lands beside it even if its half is briefly lost while
    /// the picked app opens.
    var splitPartnerDataUUID: String?
    /// Whether an app picked for the split screen is on its way.
    var isOpeningSplitApp = false
    /// Whether the apps the multitask dock's plus offers show.
    var isAddingMultitaskApp = false
    /// What an app picked from those offers does: open on its own, or go
    /// into a half of the split screen.
    var multitaskAddMode: MultitaskAddMode = .plain
    /// Whether the desktop has presented its first
    /// frame. Layout syncs before it land without
    /// animation, so the first frame is the saved
    /// arrangement itself, never a reflow toward it
    /// (2.0.0.27). The springboard sets it once its
    /// first frames have presented.
    @ObservationIgnored var firstFramePresented = false

    /// The recent apps the iPad's dock keeps, as saved, including any that
    /// went into the dock since and don't show; `dockRecents` are those that do.
    var dockRecentsStore = HomeDockRecents()
    /// Whether the iPad's dock shows recent apps, as Settings > Appearance
    /// says. The Home Screen view keeps it up to date.
    var showsDockRecents = HomeDockRecents.isEnabled
    /// How many times the iPad's dock has bounced, for being full when an
    /// icon was held over it. The dock bounces each time it goes up.
    var dockBounces = 0
    /// The icon whose screen, Settings or an app's settings, zooms out of its
    /// place among the dock's recent apps rather than out of its own icon,
    /// while the screen it was opened with shows.
    var zoomsFromRecent: HomeItem?

    /// The new app the desktop still owes a page turn
    /// (2.0.0.47): set when an install adds an app,
    /// cleared once the turn lands. The install's
    /// announcement can arrive before the sync that
    /// places the icon, so the turn waits for the
    /// placement rather than racing it.
    @ObservationIgnored private var pendingNewAppKey: String?

    /// Loads the saved layout, or makes the first one from LiveContainer's
    /// custom order or the install order, and brings it in line with the apps.
    /// When zContainer comes back from an app, it opens on the page the app
    /// was opened from, as iOS does.
    init(coordinator: AppLaunchCoordinator) {
        self.coordinator = coordinator
        sharedModel = coordinator.sharedModel
        let apps = coordinator.sharedModel.apps
        let saved = HomeLayoutStorage.load()
        if let saved {
            layout = saved
        } else {
            layout = .firstLaunch(apps: apps)
            HomeLayoutStorage.save(layout)
        }
        // Cold start always lands on the first page
        // (2.0.0.134, Jonny): restoring the page an
        // app was opened from made a cold start
        // sometimes open on the last page. The saved
        // page is still taken (cleared) so it cannot
        // leak into a later launch.
        _ = HomeLayoutStorage.takeReturnPage()
        page = 0
        builtPages = (-1)...1
        syncApps(apps)
        loadDockRecents()
        prerenderReturnPageIcons(returnPage: 0)
        // Windows grow out of their desktop icon and
        // shrink back into it (the C open/close,
        // 2.0.0.50): the window layer asks here where
        // a guest's icon sits.
        MultitaskDockManager.iconFrameProvider = { [weak self] container in
            guard let self else {
                return nil
            }
            if container == "builtinSideStore" {
                return self.iconFrame(of: .sidestore)
            }
            // The host window anchors to its desktop
            // icon too (2.0.0.102).
            if container == MultitaskDockManager.builtinSettingsUUID {
                return self.iconFrame(of: .settings)
            }
            // The box guest anchors to its alias icon
            // (2.0.0.114), hidden copy included: its
            // own app item is never on the desktop.
            if let box = BundledSourceBox.guest(in: self.sharedModel),
               box.uiContainers.contains(where: { $0.folderName == container }) {
                return self.iconFrame(of: .sourcebox)
            }
            guard let app = self.apps.values.first(where: { app in
                app.uiContainers.contains { $0.folderName == container }
            }), let key = app.homeKey else {
                return nil
            }
            if let frame = self.iconFrame(of: .app(key)) {
                return frame
            }
            // In a folder that has closed (2.0.0.96):
            // the folder's own place on the desktop is
            // the anchor. While the folder is open the
            // frame above is the icon inside it. Off
            // the page showing both are nil and the
            // window layer anchors to the dock.
            if case .folder(let id, index: _) = self.layout.slot(of: .app(key)) {
                return self.iconFrame(of: .folder(id))
            }
            return nil
        }
        // The dock's Home button closes search on its
        // way home (2.0.0.98): the dock lives in the
        // window layer and can't see search, so the
        // host lends it this half of going home.
        MultitaskDockManager.goHomeHostHandler = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isSearching else { return }
                self.closeSearch()
            }
        }
        // The dock's half of the host windows
        // (2.0.0.105): show/minimize/close drive the
        // overlay state here; the manager owns the
        // dock entry and visibility.
        MultitaskDockManager.shared.hostWindowHandler = { [weak self] uuid, action, instant in
            MainActor.assumeIsolated {
                self?.hostWindowAction(uuid: uuid, action: action, instant: instant)
            }
        }
        // The switcher's host cards (2.0.0.113): a
        // still of the overlay screen, fresh while it
        // is front, the one taken as it minimized
        // while it sits in the dock.
        MultitaskDockManager.hostCardSnapshotProvider = { [weak self] uuid in
            MainActor.assumeIsolated {
                self?.hostCardSnapshot(uuid: uuid)
            }
        }
        // A finished install of a new app turns the
        // desktop to its page (2.0.0.47).
        NotificationCenter.default.addObserver(
            forName: Notification.Name("ZCNewAppInstalled"), object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let key = note.userInfo?["homeKey"] as? String else { return }
                self.pendingNewAppKey = key
                self.turnToPendingNewApp()
            }
        }
    }

    /// Turns to the page a just-installed app landed
    /// on, once the layout places it (2.0.0.47). An
    /// app with no page — hidden, or not yet placed
    /// — keeps the turn pending only until the sync
    /// that places it; a hidden app never places,
    /// and the next new install replaces the debt.
    private func turnToPendingNewApp() {
        guard let key = pendingNewAppKey,
              let targetPage = layout.slot(of: .app(key))?.page else {
            return
        }
        pendingNewAppKey = nil
        guard targetPage != (page ?? 0) else { return }
        withAnimation(.easeInOut(duration: 0.35)) {
            page = targetPage
        }
        LCUtils.zcLog("[ZC] desktop turned to page \(targetPage) for new app \(key)")
    }

    /// Masks the return page's icons before the first frame
    /// draws them (2.0.0.10): masking is per-icon image work
    /// that used to land inside the desktop's first frame and
    /// stretch the wallpaper dwell after a guest swap. Bounded
    /// to the return page and the dock; icons not yet drawn
    /// draw off the main thread and mask after.
    private func prerenderReturnPageIcons(returnPage: Int) {
        var keys: [String] = []
        if layout.pages.indices.contains(returnPage) {
            keys += layout.pages[returnPage].compactMap { item in
                if case .app(let key) = item { return key }
                return nil
            }
        }
        keys += layout.dock.compactMap { item in
            if case .app(let key) = item { return key }
            return nil
        }
        let models = Array(Set(keys)).prefix(40).compactMap { apps[$0] }
        // Only the variant on screen is drawn and
        // masked synchronously (2.0.0.49): drawing
        // both doubled the cold start's main-thread
        // icon work for a variant nobody sees until
        // the appearance flips, and the flip warms
        // its own icons behind the desktop
        // (prepareLaunchIcons' background pass).
        let isDark = Self.launchIsDark
        for app in models {
            // An icon with no saved drawing is drawn now,
            // synchronously (2.0.0.27): the async draw
            // left plain placeholder tiles on the first
            // frame, which read as a default desktop
            // swapping to the real one. Bounded to the
            // return page and the dock, as the masking is.
            if app.appInfo.cachedHomeScreenIconIsDarkIcon(isDark) == nil {
                _ = app.appInfo.homeScreenIconIsDarkIcon(isDark)
            }
            _ = app.homeScreenIcon(isDark: isDark)
        }
    }

    /// Whether the desktop opens with dark icons:
    /// the chosen appearance, or the system's when
    /// the choice is automatic — the same answer
    /// AppIconAppearance hands the views.
    static var launchIsDark: Bool {
        switch AppAppearance.saved {
        case .dark:
            true
        case .light:
            false
        case .automatic:
            UITraitCollection.current.userInterfaceStyle == .dark
        }
    }

    /// Draws the return page's and dock's icons —
    /// folder minis included — and warms their masks
    /// (2.0.0.45). The init-time prerender draws
    /// synchronously, but a draw IconServices refuses
    /// that early (or an icon never saved) used to
    /// land after the first frame, and the desktop
    /// opened with placeholder tiles that filled in
    /// over a second. Since 2.0.0.47 this warms
    /// behind the desktop instead of holding the
    /// launch cover: the desktop is interactive at
    /// once, and the draws are chunked with yields
    /// so they never block a frame of the opening
    /// zoom-through. The rest of the desktop warms
    /// behind it.
    func prepareLaunchIcons() async {
        var keys: [String] = []
        let returnPage = page ?? 0
        if layout.pages.indices.contains(returnPage) {
            for item in layout.pages[returnPage] {
                switch item {
                case .app(let key):
                    keys.append(key)
                case .folder(let id):
                    if let folder = layout.folders[id] {
                        keys += folder.items.prefix(9).compactMap { item in
                            if case .app(let key) = item { return key }
                            return nil
                        }
                    }
                case .settings, .sidestore, .sourcebox, .widget:
                    break
                }
            }
        }
        keys += layout.dock.compactMap { item in
            if case .app(let key) = item { return key }
            return nil
        }
        let models = Array(Set(keys)).compactMap { apps[$0] }
        // Chunked with yields (2.0.0.47): a draw is
        // main-actor work, and a solid run of them
        // used to starve the opening animation's
        // frames. A few icons, then a breath. Only
        // the shown variant rides this pass
        // (2.0.0.49); the other warms in the
        // background pass below, for the flip.
        let isDark = Self.launchIsDark
        var drawn = 0
        for app in models {
            await app.drawHomeScreenIcon(isDark: isDark)
            _ = app.homeScreenIcon(isDark: isDark)
            drawn += 1
            if drawn % 3 == 0 {
                await Task.yield()
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
        }
        Task(priority: .background) { @MainActor [weak self] in
            guard let self else { return }
            var warmed = 0
            for app in apps.values {
                await app.drawHomeScreenIcon(isDark: isDark)
                await app.drawHomeScreenIcon(isDark: !isDark)
                warmed += 1
                if warmed % 3 == 0 {
                    await Task.yield()
                    try? await Task.sleep(nanoseconds: 12_000_000)
                }
            }
        }
    }

    /// Reports every change to the list of apps the Home Screen shows. The
    /// Home Screen view passes each new list to `syncApps(_:)`.
    var appsPublisher: Published<[LCAppModel]>.Publisher {
        sharedModel.$apps
    }

    /// The guest behind an icon, or nil for the
    /// icons no guest stands behind. The box alias
    /// resolves to the box guest, hidden or not
    /// (2.0.0.114), so its long-press menu is the
    /// guest's own; opening it still goes through
    /// `openSourceBox`, which seeds it first when
    /// it was uninstalled.
    func appModel(for item: HomeItem) -> LCAppModel? {
        switch item {
        case .app(let key):
            apps[key]
        case .sourcebox:
            BundledSourceBox.guest(in: sharedModel)
        case .settings, .sidestore, .folder, .widget:
            nil
        }
    }

    /// The layout on screen: the saved one, or while an icon is dragged, the
    /// one with the icon where it would drop.
    var displayedLayout: HomeLayout {
        drag?.preview ?? layout
    }

    /// Whether an icon joined the one being dragged. Its place where the
    /// stack would land stays empty, its view hidden there, until it lands.
    private func isJoined(_ item: HomeItem) -> Bool {
        drag?.extras.contains(item) == true
    }

    /// The icons on the pages and where each one shows.
    var gridPlacements: [HomePlacement] {
        let shown = displayedLayout
        var placements: [HomePlacement] = []
        for (page, items) in shown.pages.enumerated() {
            for (index, item) in items.enumerated() where item != drag?.item {
                placements.append(HomePlacement(item: item, slot: .page(page, index: index), isLifted: isJoined(item)))
            }
        }
        if let drag, drag.origin.page != nil {
            // The dragged icon's view stays at the slot
            // the preview puts it in (a landing place
            // resolves to its index there, 2.0.0.101).
            let slot = drag.target.page != nil
                ? (shown.slot(of: drag.item) ?? drag.origin)
                : drag.origin
            placements.append(HomePlacement(item: drag.item, slot: slot, isLifted: true))
        }
        return placements
    }

    /// The icons in a folder and where each one shows. An icon dragged out of
    /// the folder keeps its view here, hidden, so its drag goes on.
    func folderPlacements(_ id: String) -> [HomePlacement] {
        let items = displayedLayout.folders[id]?.items ?? []
        var placements: [HomePlacement] = []
        for (index, item) in items.enumerated() where item != drag?.item {
            placements.append(HomePlacement(item: item, slot: .folder(id, index: index), isLifted: isJoined(item)))
        }
        if let drag, drag.origin.folder == id {
            let slot = drag.target.folder == id ? drag.target : drag.origin
            placements.append(HomePlacement(item: drag.item, slot: slot, isLifted: true))
        }
        return placements
    }

    /// The icons on the pages that are built, and the icon being dragged,
    /// whose view has to stay so its drag gesture goes on. The page showing
    /// and its neighbors always count as built, even before `builtPages`
    /// catches up with a new page.
    var visibleGridPlacements: [HomePlacement] {
        let current = page ?? 0
        let built = min(builtPages.lowerBound, current - 1)...max(builtPages.upperBound, current + 1)
        return gridPlacements.filter { placement in
            placement.isLifted || built.contains(placement.slot.page ?? 0)
        }
    }

    /// The icons in the dock and where each one shows.
    var dockPlacements: [HomePlacement] {
        let shown = displayedLayout
        var placements: [HomePlacement] = []
        for (index, item) in shown.dock.enumerated() where item != drag?.item {
            placements.append(HomePlacement(item: item, slot: .dock(index), isLifted: isJoined(item)))
        }
        if let drag, drag.origin.isInDock {
            let slot = drag.target.isInDock ? drag.target : drag.origin
            placements.append(HomePlacement(item: drag.item, slot: slot, isLifted: true))
        }
        return placements
    }

    /// How many pages there are to swipe through, including the page an app
    /// being installed will land on.
    var pageCount: Int {
        var count = displayedLayout.pages.count
        // An update rides on its app's icon and needs no page
        // of its own (2.0.0.9); only a new app's placeholder
        // can extend the pages.
        if coordinator.isInstalling, coordinator.installingIdentityKnown, !coordinator.installingHasInstalledCopy,
           coordinator.installingBundleIdentifier != BundledSourceBox.bundleID,
           let page = displayedLayout.nextFreeSlot.page {
            count = max(count, page + 1)
        }
        return max(count, 1)
    }

    /// Brings the layout in line with the apps the Home Screen shows: new
    /// apps take the next free slot, and removed or hidden apps leave theirs.
    /// When that leaves fewer pages, the last one shows instead of one that
    /// is gone.
    func syncApps(_ newApps: [LCAppModel]) {
        defer {
            clampPage()
        }
        var lookup: [String: LCAppModel] = [:]
        var keys: [String] = []
        for app in newApps {
            guard let key = app.homeKey, lookup[key] == nil else {
                continue
            }
            lookup[key] = app
            keys.append(key)
        }
        apps = lookup

        var updated = layout
        updated.reconcile(withAppKeys: keys)
        if updated != layout {
            // Syncs before the desktop's first presented
            // frame land without animation (2.0.0.27):
            // the apps publisher's opening emission runs
            // as the desktop first appears, and an animated
            // reflow there read as the desktop swapping
            // from a default arrangement to the saved one.
            if firstFramePresented {
                withAnimation(HomeDesign.reflow) {
                    layout = updated
                }
            } else {
                layout = updated
            }
            HomeLayoutStorage.save(updated)
        }
        // The sync that places a just-installed app
        // also turns to its page (2.0.0.47).
        turnToPendingNewApp()
        // A folder whose last app went away closes with it, and one that lost
        // its last page shows the page now last.
        if let openFolderID, updated.folders[openFolderID] == nil, drag == nil {
            self.openFolderID = nil
            isFolderShown = false
        } else if let openFolderID, let folder = updated.folders[openFolderID], let folderPage, folderPage >= folder.pageCount {
            self.folderPage = folder.pageCount - 1
        }

        guard var drag else {
            return
        }
        if updated.slot(of: drag.item) == nil {
            cancelDrag()
        } else {
            // An icon that joined and has gone since stays gone.
            drag.extras.removeAll { updated.slot(of: $0) == nil }
            drag.preview = updated.moving(drag.item, with: drag.extras, to: drag.target)
            self.drag = drag
        }
    }

    /// Ends edit mode, closes search and closes the screen open over the Home
    /// Screen, so it shows what a link just started, such as an install.
    func showHomeScreen() {
        dismissPresentedScreen()
        if isSearching {
            closeSearch()
        }
        if isEditing {
            endEditing()
        }
    }

    /// Follows a link zContainer was opened with: links that do something in
    /// an app, or bring up zContainer, show the Home Screen, as do
    /// certificates sent to zContainer and requests from Zeus, whose
    /// questions show over it.
    func handle(_ route: HomeRoute) {
        switch route {
        case .home, .app, .certificate, .certificateFile, .zeusRequests:
            showHomeScreen()
        }
    }
}
