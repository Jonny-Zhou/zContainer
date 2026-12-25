//
//  DesktopUpdatePrompt.swift
//  LiveContainerSwiftUI
//

import Foundation
import Observation
import SwiftUI
import UIKit

/// The desktop's update prompt (2.0.0.10): pending module
/// updates and a newer zContainer both surface on the Home
/// Screen as one banner, the way the old desktop modules
/// announced them. Module state comes from ModuleUpdateCenter
/// (the same checks the badges use); the zContainer check
/// reads this build's own source — the combined build reads
/// the combined source, the standalone the standalone one.
/// Dismissing remembers the exact update set, so the banner
/// stays gone for those versions and returns when a newer
/// one appears.
@MainActor
@Observable
final class DesktopUpdateCenter {
    static let shared = DesktopUpdateCenter()

    struct ZCUpdate: Equatable {
        var version: String
        var notes: String
        var sourceURL: URL
    }

    private(set) var zcUpdate: ZCUpdate?
    private(set) var moduleUpdateCount = 0
    /// A newer 汉化词表 waiting on its channel (2.0.0.12).
    private(set) var tableUpdateVersion: String?
    @ObservationIgnored private var moduleSignature = ""
    @ObservationIgnored private var isRefreshing = false

    /// The update set the user dismissed, as observable
    /// state: dismiss() must change something SwiftUI can
    /// see, or the banner never leaves the screen
    /// (2.0.0.25). Persisted so a restart keeps it gone
    /// for the same versions.
    private(set) var dismissedSignature: String

    /// The update set the banner auto-hid itself for
    /// (2.0.0.47): like a system banner, it leaves on
    /// its own after a few seconds without being
    /// dismissed — the set stays pending (the badge
    /// still counts it), a newer set brings the banner
    /// back, and so does the next launch. Not
    /// persisted, unlike a manual dismissal.
    private(set) var autoHiddenSignature = ""

    private let defaults = UserDefaults.standard
    private static let dismissedKey = "ZCDesktopUpdateDismissed"
    private static let lastCheckKey = "ZCDesktopUpdateLastCheck"

    private init() {
        dismissedSignature = defaults.string(forKey: Self.dismissedKey) ?? ""
    }

    /// The exact update set on offer right now; dismissal is
    /// remembered against it.
    private var signature: String {
        "zc=\(zcUpdate?.version ?? "-");modules=\(moduleSignature);table=\(tableUpdateVersion ?? "-")"
    }

    var hasUpdates: Bool {
        zcUpdate != nil || moduleUpdateCount > 0 || tableUpdateVersion != nil
    }

    /// Every update waiting, counted the way the Settings
    /// icon's badge counts them: each module, the zContainer
    /// update and the 汉化词表 update (2.0.0.16).
    var pendingUpdateCount: Int {
        moduleUpdateCount + (zcUpdate == nil ? 0 : 1) + (tableUpdateVersion == nil ? 0 : 1)
    }

    /// This build's version, as the update sheet shows it.
    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    var shouldShowBanner: Bool {
        hasUpdates && signature != dismissedSignature && signature != autoHiddenSignature
    }

    /// The banner's auto-hide timer keys off this: a
    /// changed update set restarts the countdown.
    var bannerAutoHideToken: String {
        signature
    }

    /// The automatic-update round's report (2.0.0.50):
    /// one shared notice for the 汉化词表 and the
    /// StikJIT payload, each
    /// with its notes. Shown once per round, gone
    /// on its own after five seconds like a system
    /// banner; 查看更多 opens the full notes.
    private(set) var autoNoticeItems: [AutoUpdateCenter.NoticeItem] = []
    private(set) var autoNoticeDismissed = false
    private(set) var autoNoticeAutoHidden = false

    var shouldShowAutoNotice: Bool {
        !autoNoticeItems.isEmpty && !autoNoticeDismissed && !autoNoticeAutoHidden
    }

    /// Restarts the notice's five-second countdown
    /// whenever the round's report changes.
    var autoNoticeToken: String {
        autoNoticeItems.map { "\($0.id)=\($0.version ?? "-")\($0.failed ? "!" : "")" }.joined(separator: ",")
    }

    func presentAutoNotice(_ items: [AutoUpdateCenter.NoticeItem]) {
        autoNoticeItems = items
        autoNoticeDismissed = false
        autoNoticeAutoHidden = false
    }

    func dismissAutoNotice() {
        autoNoticeDismissed = true
    }

    func autoHideAutoNotice() {
        autoNoticeAutoHidden = true
    }

    /// Re-reads the auto-updated channels'
    /// pending state without the network (2.0.0.50):
    /// after an automatic round, what just updated
    /// must stop counting as waiting at once.
    func syncFromCenters() {
        syncModules()
        if ZCSideStoreSupport.isAvailable {
            tableUpdateVersion = TranslatorTableCenter.shared.available?.version
        }
    }

    /// Hides the banner for this update set; a newer version
    /// of anything changes the signature and brings it back.
    func dismiss() {
        dismissedSignature = signature
        defaults.set(signature, forKey: Self.dismissedKey)
    }

    /// The banner's own timeout (2.0.0.47): it steps
    /// aside for this update set without dismissing
    /// it — tapping and the close button keep their
    /// meanings, and a newer set (or the next launch)
    /// shows the banner again.
    func autoHideBanner() {
        autoHiddenSignature = signature
    }

    /// Shows the last known module updates at once, without
    /// the network.
    func refreshKnown() {
        ModuleUpdateCenter.shared.refreshKnown()
        syncModules()
    }

    /// Checks modules and the zContainer source, throttled to
    /// half an hour between network rounds.
    func refresh(force: Bool = false) async {
        guard !isRefreshing else {
            return
        }
        if !force,
           let last = defaults.object(forKey: Self.lastCheckKey) as? Date,
           Date().timeIntervalSince(last) < 1800 {
            syncModules()
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        await ModuleUpdateCenter.shared.checkAll()
        syncModules()
        if ZCSideStoreSupport.isAvailable {
            await TranslatorTableCenter.shared.check()
            tableUpdateVersion = TranslatorTableCenter.shared.available?.version
        }
        await checkZCUpdate()
        defaults.set(Date(), forKey: Self.lastCheckKey)
        appendZCUpdateToAutoNotice()
    }

    /// zContainer's own update joins the shared
    /// auto-update notice (2.0.0.58) once its check
    /// lands: one notice for them all. It cannot
    /// install itself, so the item carries its
    /// notes and says it waits for the manual
    /// update route. No notice round this launch,
    /// no item — the update banner still carries
    /// it on its own.
    private func appendZCUpdateToAutoNotice() {
        guard let zcUpdate, !autoNoticeItems.isEmpty,
              !autoNoticeItems.contains(where: { $0.id == "zc" }) else {
            return
        }
        autoNoticeItems.append(AutoUpdateCenter.NoticeItem(
            id: "zc",
            name: "zContainer（需手动更新）",
            version: zcUpdate.version,
            notes: zcUpdate.notes,
            failed: false
        ))
        autoNoticeAutoHidden = false
    }

    private func syncModules() {
        let updates = ModuleUpdateCenter.shared.updates
        moduleUpdateCount = updates.count
        moduleSignature = updates.keys.sorted()
            .map { "\($0)=\(updates[$0] ?? "")" }
            .joined(separator: ",")
    }

    private func checkZCUpdate() async {
        let source = ZCSideStoreSupport.isAvailable
            ? "https://raw.githubusercontent.com/Jonny-Zhou/zContainer/release/zc-ss.json"
            : "https://raw.githubusercontent.com/Jonny-Zhou/zContainer/release/zc.json"
        guard let url = URL(string: source),
              let data = try? await ZCDownloadEngine.shared.data(from: url, bypassCache: true),
              let probe = try? JSONDecoder().decode(ZCSourceProbe.self, from: data),
              let app = probe.apps.first else {
            return
        }
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        if ModuleVersion.compare(app.version, current) == .orderedDescending {
            zcUpdate = ZCUpdate(version: app.version, notes: app.versionDescription ?? "", sourceURL: url)
        } else {
            zcUpdate = nil
        }
    }
}

private struct ZCSourceProbe: Decodable {
    struct App: Decodable {
        var version: String
        var versionDescription: String?
    }
    var apps: [App]
}

/// The banner itself, dressed as an iOS notification
/// (2.0.0.25): app icon, title and body on liquid glass,
/// the proportions of a system heads-up banner. Tapping
/// opens the update flow — a zContainer update its sheet,
/// otherwise module management. The close button and a
/// swipe up both dismiss this update set.
struct DesktopUpdateBanner: View {
    @State private var showModules = false
    @State private var showTranslator = false
    @State private var showZCUpdate = false
    @State private var dragOffset: CGFloat = 0

    var body: some View {
        let center = DesktopUpdateCenter.shared
        if center.shouldShowAutoNotice {
            AutoUpdateNoticeBanner()
        } else if center.shouldShowBanner {
            HStack(alignment: .top, spacing: 10) {
                appIcon
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("有更新可用")
                            .font(.system(.subheadline).weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Text("现在")
                            .font(.system(.footnote))
                            .foregroundStyle(.secondary)
                        Button {
                            center.dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(.caption2).weight(.bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                                .homeGlass(.circle, isInteractive: true)
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("忽略本次更新提示")
                    }
                    Text(bodyText(center))
                        .font(.system(.subheadline))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .homeGlass(.rounded(24))
            .shadow(color: .black.opacity(0.18), radius: 20, y: 8)
            .padding(.horizontal, 10)
            .contentShape(.rect)
            .onTapGesture {
                // Land where the waiting update is taken
                // (2.0.0.29): module management only for
                // module updates; the table opens its
                // own settings page.
                if center.zcUpdate != nil {
                    showZCUpdate = true
                } else if center.moduleUpdateCount > 0 {
                    showModules = true
                } else if center.tableUpdateVersion != nil {
                    showTranslator = true
                }
            }
            .offset(y: dragOffset)
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        dragOffset = min(0, value.translation.height)
                    }
                    .onEnded { value in
                        if value.translation.height < -36 {
                            center.dismiss()
                        }
                        dragOffset = 0
                    }
            )
            .transition(.move(edge: .top).combined(with: .opacity))
            // A system banner's own lifetime (2.0.0.47):
            // about five seconds on screen, then it
            // steps aside on its own. The countdown
            // restarts when the update set changes,
            // while a sheet it opened is up, and while
            // a finger holds it — the key carries all
            // three, so any of them changing starts
            // the five seconds over.
            .task(id: autoHideKey(center)) {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else {
                    return
                }
                center.autoHideBanner()
            }
            .sheet(isPresented: $showModules) {
                NavigationStack {
                    LCTweakFolderView(baseUrl: LCPath.tweakPath, isRoot: true)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { showModules = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showTranslator) {
                NavigationStack {
                    TranslatorSettingsView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { showTranslator = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showZCUpdate) {
                if let zcUpdate = center.zcUpdate {
                    ZCUpdateSheet(update: zcUpdate)
                }
            }
        }
    }

    /// The app's own icon at notification size, as a system
    /// banner shows it; a symbol tile stands in when the
    /// bundle icon cannot be read.
    private var appIcon: some View {
        Group {
            if let icon = UIImage(named: "AppIcon60x60") {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(.tint)
                    .overlay {
                        Image(systemName: "arrow.down.app.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                    }
            }
        }
        .frame(width: 38, height: 38)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    /// What restarts the auto-hide countdown: the
    /// update set, a sheet standing open, or a finger
    /// holding the banner mid-drag.
    private func autoHideKey(_ center: DesktopUpdateCenter) -> String {
        let sheetUp = showModules || showTranslator || showZCUpdate
        return "\(center.bannerAutoHideToken)|\(sheetUp)|\(dragOffset != 0)"
    }

    /// Every waiting update in one body line, the way a
    /// notification's body reads.
    private func bodyText(_ center: DesktopUpdateCenter) -> String {
        var parts: [String] = []
        if let zcUpdate = center.zcUpdate {
            parts.append("zContainer \(zcUpdate.version) 可用")
        }
        if center.moduleUpdateCount > 0 {
            parts.append("\(center.moduleUpdateCount) 个模块有更新")
        }
        if let tableVersion = center.tableUpdateVersion {
            parts.append("汉化词表 \(tableVersion) 可用")
        }
        return parts.joined(separator: " · ")
    }
}

/// The automatic-update round's notice (2.0.0.50):
/// the same notification dress as the update
/// banner, reporting what just updated — each item
/// with the first lines of its notes — and a
/// 查看更多 that opens the full notes. Five
/// seconds on screen, then it steps aside like a
/// system banner; the countdown pauses while the
/// notes sheet is up or a finger holds it.
struct AutoUpdateNoticeBanner: View {
    @State private var showNotes = false
    @State private var dragOffset: CGFloat = 0

    var body: some View {
        let center = DesktopUpdateCenter.shared
        let items = center.autoNoticeItems
        HStack(alignment: .top, spacing: 10) {
            appIcon
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(items.contains { $0.failed } ? "自动更新" : "已自动更新")
                        .font(.system(.subheadline).weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                    Text("现在")
                        .font(.system(.footnote))
                        .foregroundStyle(.secondary)
                    Button {
                        center.dismissAutoNotice()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(.caption2).weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .homeGlass(.circle, isInteractive: true)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭更新通知")
                }
                ForEach(items) { item in
                    itemView(item)
                }
                if items.contains(where: { $0.notes?.isEmpty == false }) {
                    Button {
                        showNotes = true
                    } label: {
                        Label("zc.update.showMore".loc, systemImage: "chevron.down")
                            .font(.system(.subheadline).weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .homeGlass(.rounded(24))
        .shadow(color: .black.opacity(0.18), radius: 20, y: 8)
        .padding(.horizontal, 10)
        .contentShape(.rect)
        .onTapGesture {
            if items.contains(where: { $0.notes?.isEmpty == false }) {
                showNotes = true
            }
        }
        .offset(y: dragOffset)
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    dragOffset = min(0, value.translation.height)
                }
                .onEnded { value in
                    if value.translation.height < -36 {
                        center.dismissAutoNotice()
                    }
                    dragOffset = 0
                }
        )
        .transition(.move(edge: .top).combined(with: .opacity))
        .task(id: "\(center.autoNoticeToken)|\(showNotes)|\(dragOffset != 0)") {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, !showNotes else {
                return
            }
            center.autoHideAutoNotice()
        }
        .sheet(isPresented: $showNotes) {
            AutoUpdateNotesSheet(items: items)
        }
    }

    private func itemView(_ item: AutoUpdateCenter.NoticeItem) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(item.failed
                 ? "\(item.name) 更新失败，下次打开重试"
                 : "\(item.name) \(item.version ?? "")")
                .font(.system(.subheadline).weight(.semibold))
                .foregroundStyle(item.failed ? Color.orange : Color.primary)
            if !item.failed, let preview = Self.notesPreview(item.notes) {
                Text(preview)
                    .font(.system(.subheadline))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The first lines of an item's notes for the
    /// banner: the release-notes header lines
    /// （更新时间/文件大小） are skipped, then two to
    /// three content lines stand in for the whole.
    static func notesPreview(_ notes: String?) -> String? {
        guard let notes else {
            return nil
        }
        let lines = notes
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("更新时间") && !$0.hasPrefix("文件大小") }
        guard !lines.isEmpty else {
            return nil
        }
        return lines.prefix(3).joined(separator: "\n")
    }

    private var appIcon: some View {
        Group {
            if let icon = UIImage(named: "AppIcon60x60") {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(.tint)
                    .overlay {
                        Image(systemName: "arrow.down.app.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                    }
            }
        }
        .frame(width: 38, height: 38)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

/// The full notes behind 查看更多 (2.0.0.50):
/// every item of the round with its channel's
/// complete update notes, scrollable.
struct AutoUpdateNotesSheet: View {
    let items: [AutoUpdateCenter.NoticeItem]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.failed
                                 ? "\(item.name) 更新失败"
                                 : "\(item.name) \(item.version ?? "")")
                                .font(.system(.headline))
                            if item.failed {
                                Text("这次没更新成，下次打开 zContainer 会再试。")
                                    .font(.system(.subheadline))
                                    .foregroundStyle(.secondary)
                            } else if let notes = item.notes, !notes.isEmpty {
                                Text(notes)
                                    .font(.system(.subheadline))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Text("已更新到最新版本。")
                                    .font(.system(.subheadline))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .navigationTitle("更新说明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// The store the update sheet opens the source in
/// (2.0.0.40): Classic first and the first-run default,
/// then SideStore and BariStore. The store picked last
/// is remembered as the default for the next sheet.
private enum ZCUpdateStore: String, CaseIterable {
    case classic
    case sideStore
    case bariStore

    var name: String {
        switch self {
        case .classic: "Classic"
        case .sideStore: "SideStore"
        case .bariStore: "BariStore"
        }
    }

    private static let key = "ZCUpdateStore"

    static var saved: ZCUpdateStore {
        get {
            ZCUpdateStore(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .classic
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// The zContainer update sheet: what is new, and the ways
/// into the install — open the source in the store picked
/// below the main button, or copy its address for any
/// source-capable installer.
struct ZCUpdateSheet: View {
    let update: DesktopUpdateCenter.ZCUpdate
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var notesExpanded = false
    @State private var notesTruncated = false
    @State private var store = ZCUpdateStore.saved
    @State private var unavailableMessage: String?
    /// The sheet's opening height, fitted to its content
    /// (2.0.0.49): the plain medium detent left the sheet
    /// one line short, so the notes' 显示更多 row hid
    /// behind the install buttons until the sheet was
    /// dragged up. The fitted height puts the whole
    /// button block one line lower — the toggle is in
    /// view the moment the sheet opens. Measured from
    /// the collapsed content and the footer, so larger
    /// text sizes fit too; 520 stands in until the
    /// first measurement lands.
    @State private var fittedHeight: CGFloat = 520
    @State private var contentHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Image(systemName: "app.badge.fill")
                            .font(.system(.largeTitle))
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("zContainer \(update.version)")
                                .font(.system(.headline))
                            Text("当前版本 \(currentVersion)")
                                .font(.system(.subheadline))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !update.notes.isEmpty {
                        notesSection
                    }
                }
                .padding(20)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: SheetHeightsKey.self,
                            value: SheetHeights(content: proxy.size.height)
                        )
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                footer
            }
            .navigationTitle("zContainer 更新")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后") {
                        DesktopUpdateCenter.shared.dismiss()
                        dismiss()
                    }
                }
            }
            .alert(
                "打不开所选商店",
                isPresented: Binding(
                    get: { unavailableMessage != nil },
                    set: { if !$0 { unavailableMessage = nil } }
                )
            ) {
                Button("好") { }
            } message: {
                Text(unavailableMessage ?? "")
            }
        }
        .onPreferenceChange(SheetHeightsKey.self) { heights in
            if heights.content > 0 {
                contentHeight = heights.content
            }
            if heights.footer > 0 {
                footerHeight = heights.footer
            }
            refitHeight()
        }
        .presentationDetents([.height(fittedHeight), .large])
    }

    /// Recomputes the opening height from the measured
    /// parts: navigation bar and grabber, the collapsed
    /// content, and the footer. Only the collapsed
    /// layout refits — expanding the notes scrolls
    /// inside the sheet (or drags to large) instead of
    /// resizing it under the finger. The floor keeps a
    /// short changelog's sheet near the old medium.
    private func refitHeight() {
        guard !notesExpanded, contentHeight > 0, footerHeight > 0 else {
            return
        }
        let fitted = contentHeight + footerHeight + 62
        fittedHeight = min(max(fitted, 470), 720)
    }

    /// The release notes, capped at six lines so a long
    /// changelog cannot push the install buttons off the
    /// sheet (2.0.0.30): 显示更多 opens the rest in its own
    /// bounded scroll area, and the toggle only appears
    /// when the cap actually cuts the text.
    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if notesExpanded {
                ScrollView {
                    Text(update.notes)
                        .font(.system(.subheadline))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
            } else {
                Text(update.notes)
                    .font(.system(.subheadline))
                    .lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if notesTruncated {
                Button {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        notesExpanded.toggle()
                    }
                } label: {
                    Label(
                        notesExpanded ? "zc.update.showLess".loc : "zc.update.showMore".loc,
                        systemImage: notesExpanded ? "chevron.up" : "chevron.down"
                    )
                    .font(.system(.subheadline).weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
            }
        }
        .background {
            // Hidden copies of the notes at full length and
            // capped at six lines: the toggle shows only
            // when the full text runs taller than the cap.
            ZStack {
                Text(update.notes)
                    .font(.system(.subheadline))
                    .lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: NotesHeightKey.self,
                                value: NotesHeights(capped: proxy.size.height)
                            )
                        }
                    }
                Text(update.notes)
                    .font(.system(.subheadline))
                    .fixedSize(horizontal: false, vertical: true)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: NotesHeightKey.self,
                                value: NotesHeights(full: proxy.size.height)
                            )
                        }
                    }
            }
            .hidden()
            .onPreferenceChange(NotesHeightKey.self) { heights in
                notesTruncated = heights.full > heights.capped + 1
            }
        }
    }

    /// The install actions, pinned under the notes so they
    /// stay on screen however long the changelog runs. The
    /// main button opens the source in the default store;
    /// the picker under it switches stores, and the store
    /// picked becomes the default (2.0.0.40).
    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                open(in: store)
            } label: {
                Label("在 \(store.name) 中打开更新源", systemImage: "arrow.up.forward.app")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Picker("更新商店", selection: $store) {
                ForEach(ZCUpdateStore.allCases, id: \.self) { store in
                    Text(store.name).tag(store)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: store) { _, newValue in
                ZCUpdateStore.saved = newValue
            }
            Button {
                UIPasteboard.general.string = update.sourceURL.absoluteString
                copied = true
            } label: {
                Label(copied ? "已复制" : "复制更新源地址", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            Text("更新通过所选商店覆盖安装，应用和数据都会保留。")
                .font(.system(.footnote))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 20)
        .background(.bar)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: SheetHeightsKey.self,
                    value: SheetHeights(footer: proxy.size.height)
                )
            }
        }
    }

    private var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    private func open(in store: ZCUpdateStore) {
        switch store {
        case .classic:
            openInClassic()
        case .sideStore:
            openInSideStore()
        case .bariStore:
            openInBariStore()
        }
    }

    private func openInClassic() {
        // altstore-classic:// is Classic's own scheme (2.2+);
        // altstore:// is claimed by AltStore PAL where both
        // are installed, which answers with a marketplace
        // error. Older Classics without the scheme fall back
        // to the Classic jump page.
        var components = URLComponents()
        components.scheme = "altstore-classic"
        components.host = "source"
        components.queryItems = [URLQueryItem(name: "url", value: update.sourceURL.absoluteString)]
        guard let url = components.url else {
            return
        }
        UIApplication.shared.open(url, options: [:]) { opened in
            if !opened, let jump = URL(string: "https://htmlpreview.github.io/?https://raw.githubusercontent.com/Jonny-Zhou/Source/main/links/open-classic.html") {
                UIApplication.shared.open(jump)
            }
        }
    }

    private func openInSideStore() {
        // sidestore://source?url= is SideStore's documented
        // source link. The combined build's SideStore is
        // the built-in guest, which no system open can
        // reach, so the link goes through zContainer's own
        // launch link and the guest opens with the
        // coordinator as its delegate, as a sidestore://
        // link from outside would. The standalone build
        // opens the link for a SideStore installed beside
        // it.
        var components = URLComponents()
        components.scheme = "sidestore"
        components.host = "source"
        components.queryItems = [URLQueryItem(name: "url", value: update.sourceURL.absoluteString)]
        guard let link = components.url else {
            return
        }
        if ZCSideStoreSupport.isAvailable {
            var launch = URLComponents()
            launch.scheme = "zcontainer"
            launch.host = "livecontainer-launch"
            launch.queryItems = [
                URLQueryItem(name: "bundle-name", value: "builtinSideStore"),
                URLQueryItem(name: "open-url", value: Data(link.absoluteString.utf8).base64EncodedString()),
            ]
            guard let url = launch.url else {
                return
            }
            dismiss()
            UIApplication.shared.open(url)
        } else {
            UIApplication.shared.open(link, options: [:]) { opened in
                if !opened {
                    storeUnavailable("这台设备上没有 SideStore，更新源地址已复制，可在商店里手动添加。")
                }
            }
        }
    }

    private func openInBariStore() {
        // BariStore runs inside a-Shell; its developer
        // links open a source with
        // ashell://baristore open source <url>, the source
        // address percent-encoded whole.
        let encoded = update.sourceURL.absoluteString.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        ) ?? update.sourceURL.absoluteString
        guard let url = URL(string: "ashell://baristore%20open%20source%20\(encoded)") else {
            return
        }
        UIApplication.shared.open(url, options: [:]) { opened in
            if !opened {
                storeUnavailable("这台设备上没有 a-Shell（BariStore 在 a-Shell 中运行），更新源地址已复制，可手动添加。")
            }
        }
    }

    /// The picked store isn't on this device: the source
    /// address goes to the pasteboard for a manual add,
    /// and the sheet says why nothing opened.
    private func storeUnavailable(_ message: String) {
        UIPasteboard.general.string = update.sourceURL.absoluteString
        copied = true
        unavailableMessage = message
    }
}

/// The update sheet's notes measurements: full height vs
/// the six-line cap, gathered from hidden copies so the
/// 显示更多 toggle appears only when the cap cuts text.
private struct NotesHeights: Equatable {
    var capped: CGFloat = 0
    var full: CGFloat = 0
}

private struct NotesHeightKey: PreferenceKey {
    static let defaultValue = NotesHeights()

    static func reduce(value: inout NotesHeights, nextValue: () -> NotesHeights) {
        let next = nextValue()
        value.capped = max(value.capped, next.capped)
        value.full = max(value.full, next.full)
    }
}

/// The update sheet's fitted-height measurements: the
/// scroll content and the footer, gathered so the
/// opening detent can fit both plus the navigation bar
/// (2.0.0.49).
private struct SheetHeights: Equatable {
    var content: CGFloat = 0
    var footer: CGFloat = 0
}

private struct SheetHeightsKey: PreferenceKey {
    static let defaultValue = SheetHeights()

    static func reduce(value: inout SheetHeights, nextValue: () -> SheetHeights) {
        let next = nextValue()
        value.content = max(value.content, next.content)
        value.footer = max(value.footer, next.footer)
    }
}
