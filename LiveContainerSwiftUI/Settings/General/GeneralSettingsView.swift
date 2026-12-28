//
//  GeneralSettingsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Settings > General, laid out like the General page of the Settings app:
/// the card that says what the page is for, then rows with the Settings
/// app's icons for About zContainer (the credits and licenses), the space the
/// apps take and the tools that tidy their data, and Reset.
struct GeneralSettingsView: View {
    @EnvironmentObject private var sharedModel: SharedModel

    @State private var isCheckingUpdate = false
    @State private var showZCUpdate = false
    @State private var showModules = false
    @State private var showTranslator = false
    @State private var showUpToDate = false
    @State private var screenLockMasterOn = ScreenOrientationLock.masterEnabled
    @State private var showScreenLockPage = false
    @State private var keepAwakeMasterOn = KeepScreenAwake.masterEnabled
    @State private var showKeepAwakePage = false
    @State private var tableCenter = TranslatorTableCenter.shared

    var body: some View {
        List {
            SettingsPageHeader(page: .general, detail: "zc.settings.general.detail".loc)

            Section {
                NavigationLink {
                    LCAboutView()
                        .settingsPageMargins()
                } label: {
                    // The Settings app's About, which is about the device.
                    SettingsRow(title: "zc.settings.about".loc, systemImage: SharedModel.isPhone ? "iphone" : "ipad", color: .gray, graphicIcon: "com.apple.graphic-icon.about-current-device") {
                        Text(Self.version)
                    }
                }

                // Software Update, under About as in the
                // Settings app (2.0.0.16): the pending count
                // badges it, a tap checks and opens the update
                // sheet, or says the build is current.
                Button {
                    checkForUpdate()
                } label: {
                    SettingsRow(title: "zc.settings.softwareUpdate".loc, systemImage: "gearshape.fill", color: .gray) {
                        // No version here (2.0.0.26): About
                        // above already shows it; this row
                        // only says whether an update waits.
                        if isCheckingUpdate {
                            ProgressView()
                        } else if DesktopUpdateCenter.shared.pendingUpdateCount > 0 {
                            ModuleUpdateBadge(count: DesktopUpdateCenter.shared.pendingUpdateCount)
                        }
                    }
                    // The whole row checks, like the
                    // navigation rows around it (2.0.0.40):
                    // without the shape only the title's
                    // glyphs took the tap.
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(isCheckingUpdate)
            } footer: {
                Text("lc.settings.warning".loc)
            }

            // The built-in SideStore 汉化 (2.0.0.29): the
            // combined build's translator lives here, not
            // in module management — its toggle and the
            // 汉化词表 channel on one page. The standalone
            // build has no SideStore and no row.
            if ZCSideStoreSupport.isAvailable {
                Section {
                    NavigationLink {
                        TranslatorSettingsView()
                            .settingsPageMargins()
                    } label: {
                        SettingsRow(title: "SideStore 汉化", systemImage: "character.book.closed.fill", color: .indigo) {
                            if tableCenter.available != nil {
                                ModuleUpdateBadge(count: 1)
                            } else if let version = tableCenter.installedVersion {
                                Text(version)
                            }
                        }
                    }

                    // 导入登录 (2.0.0.136): import a BariStore
                    // session into the built-in SideStore while
                    // its own sign-in is broken upstream.
                    NavigationLink {
                        SideStoreTokenImportView()
                            .settingsPageMargins()
                    } label: {
                        SettingsRow(title: "SideStore 导入登录", systemImage: "person.crop.circle.badge.checkmark", color: .green)
                    }
                }
            }

            Section {
                // A second zContainer keeps no apps of its own to measure.
                if sharedModel.multiLCStatus != 2 {
                    NavigationLink {
                        LCStorageManagementView()
                            .settingsPageMargins()
                    } label: {
                        // iPhone Storage's.
                        SettingsRow(title: "zc.settings.storage".loc, systemImage: "internaldrive.fill", color: .gray, graphicIcon: "com.apple.graphic-icon.internal-drive")
                    }
                }

                NavigationLink {
                    LCDataManagementView()
                        .settingsPageMargins()
                } label: {
                    // A folder, for the apps' data folders it tidies.
                    SettingsRow(title: "lc.settings.dataManagement".loc, systemImage: "folder.fill", color: .cyan, graphicIcon: "com.apple.graphic-icon.file-sharing")
                }
            }

            // 屏幕锁定 (2.0.0.114), above 屏幕常亮 and
            // shaped like it: the switch sits here,
            // turning it on opens the page where apps
            // are picked to stay portrait, turning it
            // off is just off — the desktop and every
            // app follow the system again. The master
            // flag is a plain static the view does not
            // observe, so it is mirrored in @State.
            Section {
                Toggle(isOn: $screenLockMasterOn) {
                    Label {
                        Text("zc.screenLock.title".loc)
                    } icon: {
                        SettingsIcon(systemImage: "lock.rotation", color: .blue, graphicIcon: nil)
                    }
                }
                if screenLockMasterOn {
                    NavigationLink {
                        ScreenOrientationLockSettingsView()
                            .settingsPageMargins()
                    } label: {
                        Text("zc.screenLock.selectApps".loc)
                    }
                }
            }
            .navigationDestination(isPresented: $showScreenLockPage) {
                ScreenOrientationLockSettingsView()
                    .settingsPageMargins()
            }
            .onChange(of: screenLockMasterOn) { _, newValue in
                ScreenOrientationLock.masterEnabled = newValue
                if newValue {
                    showScreenLockPage = true
                }
            }

            // 屏幕常亮 (2.0.0.58; own page 2.0.0.62): the
            // switch sits here; turning it on opens the
            // page where apps are picked, turning it off
            // is just off. Inline, the list never
            // appeared: the master flag is a plain static
            // the view does not observe, so flipping the
            // toggle never re-ran the body that gates the
            // list section — the page mirrors it in
            // @State instead.
            Section {
                Toggle(isOn: $keepAwakeMasterOn) {
                    Label {
                        Text("zc.keepAwake.title".loc)
                    } icon: {
                        SettingsIcon(systemImage: "sun.max.fill", color: .orange, graphicIcon: nil)
                    }
                }
                if keepAwakeMasterOn {
                    NavigationLink {
                        KeepScreenAwakeSettingsView()
                            .settingsPageMargins()
                    } label: {
                        Text("zc.keepAwake.selectApps".loc)
                    }
                }
            }
            .navigationDestination(isPresented: $showKeepAwakePage) {
                KeepScreenAwakeSettingsView()
                    .settingsPageMargins()
            }
            .onChange(of: keepAwakeMasterOn) { _, newValue in
                KeepScreenAwake.masterEnabled = newValue
                if newValue {
                    showKeepAwakePage = true
                }
            }

            Section {
                NavigationLink {
                    ResetSettingsView()
                        .settingsPageMargins()
                } label: {
                    // Transfer or Reset iPhone's, or iPad's.
                    SettingsRow(title: "zc.settings.restore".loc, systemImage: "arrow.counterclockwise", color: .gray, graphicIcon: SharedModel.isPhone ? "com.apple.graphic-icon.transfer-or-reset-iphone" : "com.apple.graphic-icon.transfer-or-reset-ipad")
                }
            }
        }
        .navigationTitle("zc.settings.general".loc)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showZCUpdate) {
            if let zcUpdate = DesktopUpdateCenter.shared.zcUpdate {
                ZCUpdateSheet(update: zcUpdate)
            }
        }
        .sheet(isPresented: $showModules) {
            NavigationStack {
                LCTweakFolderView(baseUrl: LCPath.tweakPath, isRoot: true)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("lc.common.done".loc) { showModules = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showTranslator) {
            NavigationStack {
                TranslatorSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("lc.common.done".loc) { showTranslator = false }
                        }
                    }
            }
        }
        .onAppear {
            screenLockMasterOn = ScreenOrientationLock.masterEnabled
            keepAwakeMasterOn = KeepScreenAwake.masterEnabled
        }
        .task {
            if ZCSideStoreSupport.isAvailable {
                await tableCenter.check()
            }
        }
        .alert("zc.settings.softwareUpdate.upToDate".loc, isPresented: $showUpToDate) {
            Button("lc.common.ok".loc) { }
        } message: {
            Text("zc.settings.softwareUpdate.upToDateMessage %@".localizeWithFormat(Self.version))
        }
    }

    /// Checks every update channel now, then opens the flow
    /// for what is waiting — the zContainer sheet first, then
    /// wherever the waiting update is taken: module
    /// management for module updates, the 汉化 page for the
    /// table — or says the build is current.
    private func checkForUpdate() {
        isCheckingUpdate = true
        Task {
            await DesktopUpdateCenter.shared.refresh(force: true)
            isCheckingUpdate = false
            let center = DesktopUpdateCenter.shared
            if center.zcUpdate != nil {
                showZCUpdate = true
            } else if center.moduleUpdateCount > 0 {
                showModules = true
            } else if center.tableUpdateVersion != nil {
                showTranslator = true
            } else {
                showUpToDate = true
            }
        }
    }

    /// zContainer's version, as About shows it in full.
    private static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }
}

/// Settings > General > 屏幕常亮 (2.0.0.62): the master
/// switch and, under it, one switch per app. The master
/// and SideStore flags are plain statics backed by
/// defaults, so the page mirrors them in @State — the
/// inline version on the General page bound the toggles
/// straight to the statics, the body never re-ran, and
/// the app list never appeared. With the master off the
/// list is not shown.
struct KeepScreenAwakeSettingsView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss

    @State private var masterOn = KeepScreenAwake.masterEnabled
    @State private var sideStoreOn = KeepScreenAwake.sideStoreEnabled
    @State private var showHiddenApps = false

    var body: some View {
        List {
            Section {
                Toggle(isOn: $masterOn) {
                    Text("zc.keepAwake.title".loc)
                }
            } footer: {
                Text(masterOn
                    ? "zc.keepAwake.footer".loc
                    : "zc.keepAwake.footer".loc + "\n" + "zc.keepAwake.footerOff".loc)
            }

            if masterOn {
                Section {
                    if ZCSideStoreSupport.isAvailable {
                        Toggle(isOn: $sideStoreOn) {
                            HStack(spacing: 12) {
                                if let icon = BuiltInSideStoreAppInfo.shared.homeScreenIconIsDarkIcon(false) {
                                    Image(uiImage: icon)
                                        .resizable()
                                        .frame(width: 29, height: 29)
                                        .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                                }
                                Text("SideStore")
                            }
                        }
                    }
                    ForEach(keepAwakeApps, id: \.appInfo.relativeBundlePath) { app in
                        Toggle(isOn: Binding(
                            get: { app.uiKeepScreenAwake },
                            set: { app.uiKeepScreenAwake = $0 }
                        )) {
                            HStack(spacing: 12) {
                                Image(uiImage: app.appInfo.homeScreenIconIsDarkIcon(false))
                                    .resizable()
                                    .frame(width: 29, height: 29)
                                    .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                                Text(app.appInfo.displayName())
                            }
                        }
                    }
                } footer: {
                    Text("zc.keepAwake.listFooter".loc)
                }
                // Hidden apps never list directly
                // (2.0.0.115, Jonny, as Settings >
                // Apps): the entry at the bottom
                // asks Face ID, then a page of its
                // own shows them.
                if !keepAwakeHiddenApps.isEmpty {
                    Section {
                        Button {
                            Task {
                                showHiddenApps = (try? await LCUtils.authenticateUser()) ?? false
                            }
                        } label: {
                            SettingsDisclosureLabel(title: "lc.appList.hiddenApps".loc)
                        }
                    }
                }
            }
        }
        .navigationDestination(isPresented: $showHiddenApps) {
            List {
                ForEach(keepAwakeHiddenApps, id: \.appInfo.relativeBundlePath) { app in
                    Toggle(isOn: Binding(
                        get: { app.uiKeepScreenAwake },
                        set: { app.uiKeepScreenAwake = $0 }
                    )) {
                        HStack(spacing: 12) {
                            Image(uiImage: app.appInfo.homeScreenIconIsDarkIcon(false))
                                .resizable()
                                .frame(width: 29, height: 29)
                                .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                            Text(app.appInfo.displayName())
                        }
                    }
                }
            }
            .navigationTitle("lc.appList.hiddenApps".loc)
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationTitle("zc.keepAwake.title".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: masterOn) { _, newValue in
            KeepScreenAwake.masterEnabled = newValue
            // Off is off: the page's job is picking
            // apps while the master is on, so turning
            // it off here returns to General.
            if !newValue {
                dismiss()
            }
        }
        .onChange(of: sideStoreOn) { _, newValue in
            KeepScreenAwake.sideStoreEnabled = newValue
        }
    }

    /// The apps 屏幕常亮 can pick (2.0.0.58): every
    /// installed app but shortcuts, which open
    /// outside zContainer.
    private var keepAwakeApps: [LCAppModel] {
        sharedModel.apps
            .filter { app in
                !app.uiIsShortcutApp
            }
            .sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedAscending }
    }

    private var keepAwakeHiddenApps: [LCAppModel] {
        sharedModel.hiddenApps
            .filter { !$0.uiIsShortcutApp }
            .sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedAscending }
    }
}

/// Settings > General > 屏幕方向锁定 (2.0.0.114): the
/// master switch and, under it, one switch per app,
/// mirroring the 屏幕常亮 page. The master and
/// SideStore flags and the picked bundle identifiers
/// are plain statics backed by defaults, so the page
/// mirrors them in @State. With the master off the
/// list is not shown and everything follows the
/// system. Settings is not listed: opened, it
/// follows the system like an unpicked app. The
/// box guest is listed like any guest.
struct ScreenOrientationLockSettingsView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss

    @State private var masterOn = ScreenOrientationLock.masterEnabled
    @State private var sideStoreOn = ScreenOrientationLock.sideStoreEnabled
    @State private var lockedBundleIDs = ScreenOrientationLock.lockedBundleIDs
    @State private var showHiddenApps = false

    var body: some View {
        List {
            Section {
                Toggle(isOn: $masterOn) {
                    Text("zc.screenLock.title".loc)
                }
            } footer: {
                Text(masterOn
                    ? "zc.screenLock.footer".loc
                    : "zc.screenLock.footer".loc + "\n" + "zc.screenLock.footerOff".loc)
            }

            if masterOn {
                Section {
                    if ZCSideStoreSupport.isAvailable {
                        Toggle(isOn: $sideStoreOn) {
                            HStack(spacing: 12) {
                                if let icon = BuiltInSideStoreAppInfo.shared.homeScreenIconIsDarkIcon(false) {
                                    Image(uiImage: icon)
                                        .resizable()
                                        .frame(width: 29, height: 29)
                                        .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                                }
                                Text("SideStore")
                            }
                        }
                    }
                    ForEach(screenLockApps, id: \.appInfo.relativeBundlePath) { app in
                        Toggle(isOn: Binding(
                            get: { lockedBundleIDs.contains(app.appInfo.bundleIdentifier() ?? "") },
                            set: { newValue in
                                guard let bundleID = app.appInfo.bundleIdentifier() else { return }
                                if newValue {
                                    lockedBundleIDs.insert(bundleID)
                                } else {
                                    lockedBundleIDs.remove(bundleID)
                                }
                                ScreenOrientationLock.lockedBundleIDs = lockedBundleIDs
                            }
                        )) {
                            HStack(spacing: 12) {
                                Image(uiImage: app.appInfo.homeScreenIconIsDarkIcon(false))
                                    .resizable()
                                    .frame(width: 29, height: 29)
                                    .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                                Text(app.appInfo.displayName())
                            }
                        }
                    }
                } footer: {
                    Text("zc.screenLock.listFooter".loc)
                }
                if !screenLockHiddenApps.isEmpty {
                    Section {
                        Button {
                            Task {
                                showHiddenApps = (try? await LCUtils.authenticateUser()) ?? false
                            }
                        } label: {
                            SettingsDisclosureLabel(title: "lc.appList.hiddenApps".loc)
                        }
                    }
                }
            }
        }
        .navigationDestination(isPresented: $showHiddenApps) {
            List {
                ForEach(screenLockHiddenApps, id: \.appInfo.relativeBundlePath) { app in
                    Toggle(isOn: Binding(
                        get: { lockedBundleIDs.contains(app.appInfo.bundleIdentifier() ?? "") },
                        set: { newValue in
                            guard let bundleID = app.appInfo.bundleIdentifier() else { return }
                            if newValue {
                                lockedBundleIDs.insert(bundleID)
                            } else {
                                lockedBundleIDs.remove(bundleID)
                            }
                            ScreenOrientationLock.lockedBundleIDs = lockedBundleIDs
                        }
                    )) {
                        HStack(spacing: 12) {
                            Image(uiImage: app.appInfo.homeScreenIconIsDarkIcon(false))
                                .resizable()
                                .frame(width: 29, height: 29)
                                .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                            Text(app.appInfo.displayName())
                        }
                    }
                }
            }
            .navigationTitle("lc.appList.hiddenApps".loc)
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationTitle("zc.screenLock.title".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: masterOn) { _, newValue in
            ScreenOrientationLock.masterEnabled = newValue
            // Off is off, as on the 屏幕常亮 page.
            if !newValue {
                dismiss()
            }
        }
        .onChange(of: sideStoreOn) { _, newValue in
            ScreenOrientationLock.sideStoreEnabled = newValue
        }
    }

    /// The apps 屏幕锁定 can pick (2.0.0.114): every
    /// installed app but shortcuts, which open
    /// outside zContainer, and apps with no bundle
    /// identifier to persist the pick by. Two copies
    /// of one bundle identifier share a pick.
    private var screenLockApps: [LCAppModel] {
        sharedModel.apps
            .filter { app in
                !app.uiIsShortcutApp
                    && !(app.appInfo.bundleIdentifier() ?? "").isEmpty
            }
            .sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedAscending }
    }

    private var screenLockHiddenApps: [LCAppModel] {
        sharedModel.hiddenApps
            .filter { app in
                !app.uiIsShortcutApp
                    && !(app.appInfo.bundleIdentifier() ?? "").isEmpty
            }
            .sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedAscending }
    }
}
