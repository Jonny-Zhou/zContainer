//
//  SideStoreTokenImportView.swift
//  LiveContainerSwiftUI
//
//  导入登录 (2.0.0.136): SideStore's own sign-in is broken by
//  Apple's GrandSlam changes, so the login state is imported
//  instead. The person exports a BariStore session (account.plist,
//  anisette identity, team, anisette-server) and its .p12, picks
//  them here, and this page validates everything, then writes a
//  sign-in note into the built-in SideStore container. The guest
//  hooks deliver the note on SideStore's next launch (keychain,
//  defaults, CoreData activation) and delete it; SideStore itself
//  is untouched. The whole feature is this file plus the courier
//  section in SideStoreHooks.m, removable as one block once
//  upstream sign-in works again.
//
//  Nothing secret is logged: ZCSS.log gets field presence, the
//  token expiry and write results only — never the token, adiPb,
//  password or the full email.
//

import Security
import SwiftUI
import UniformTypeIdentifiers

struct SideStoreTokenImportView: View {
    @State private var pickingFolder = false
    @State private var pickingCertificate = false
    @State private var session: ImportedSession?
    @State private var certificate: Data?
    @State private var password = ""
    @State private var busy = false
    @State private var message: String?
    @State private var failed = false

    var body: some View {
        List {
            Section {
                Text("从 BariStore 导出的登录状态导入 SideStore，免输密码。先选 zc-token 文件夹，再选导出的 .p12 证书并填它的密码，点导入。导入后打开 SideStore 就是已登录状态。Anisette 身份随导入保留，SideStore 首次使用时自动补齐，需要 Anisette 服务器可用。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                Button {
                    pickingFolder = true
                } label: {
                    SettingsRow(title: "选择 zc-token 文件夹", systemImage: "folder.fill", color: .blue) {
                        if session != nil {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    }
                }
                .buttonStyle(.plain)

                Button {
                    pickingCertificate = true
                } label: {
                    SettingsRow(title: "选择 .p12 证书", systemImage: "lock.doc.fill", color: .indigo) {
                        if certificate != nil {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    }
                }
                .buttonStyle(.plain)

                SecureField("证书密码", text: $password)
            } footer: {
                if let session {
                    Text("账号 \(session.maskedEmail)，token 到期 \(session.expiryText)。")
                }
            }

            Section {
                Button {
                    runImport()
                } label: {
                    HStack {
                        Spacer()
                        if busy {
                            ProgressView()
                        } else {
                            Text("导入登录")
                        }
                        Spacer()
                    }
                }
                .disabled(busy || session == nil || certificate == nil)
            } footer: {
                Text("导入成功后请重启 zContainer，再打开 SideStore 查看登录状态。文件用完请从「文件」里删掉 zc-token 文件夹和 .p12。")
            }
        }
        .navigationTitle("导入登录")
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            folderPicked(result)
        }
        .fileImporter(isPresented: $pickingCertificate, allowedContentTypes: [.p12]) { result in
            certificatePicked(result)
        }
        .alert(failed ? "导入失败" : "导入完成", isPresented: Binding<Bool>.isPresented(for: $message), presenting: message) { _ in
            Button("好") { }
        } message: { text in
            Text(text)
        }
    }

    // MARK: - Picking

    private func folderPicked(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            session = try ImportedSession(folder: url)
            ZCSideStoreSupport.log("token import: session folder ok fields=complete expiry=\(session!.expiryText)")
        } catch {
            session = nil
            failed = true
            message = error.localizedDescription
            ZCSideStoreSupport.log("token import: session folder rejected (\(error.localizedDescription))")
        }
    }

    private func certificatePicked(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            certificate = try Data(contentsOf: url)
        } catch {
            certificate = nil
            failed = true
            message = error.localizedDescription
        }
    }

    // MARK: - Import

    private func runImport() {
        guard let session, let certificate else { return }
        busy = true
        let password = password
        Task.detached(priority: .userInitiated) {
            let outcome: Result<Void, Error>
            do {
                try SideStoreTokenImporter.import(session: session, certificate: certificate, password: password)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            await MainActor.run {
                busy = false
                switch outcome {
                case .success:
                    failed = false
                    message = "已写入。重启 zContainer 后打开 SideStore，应为已登录状态。若仍显示未登录，把 Documents/Logs/ZCSS.log 发给 Muse。"
                    self.password = ""
                case .failure(let error):
                    failed = true
                    message = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Parsed BariStore export

/// One BariStore account export, fully validated at parse time so
/// the import itself never writes half a state.
struct ImportedSession {
    let email: String
    let adsid: String
    let xcodeToken: String
    let expiry: Date
    let firstName: String
    let lastName: String
    /// base64 of the 16-byte anisette identifier, the form
    /// SideStore's keychain `identifier` expects.
    let identifier: String
    /// base64 of the raw adi_pb blob, SideStore's `adiPb` form.
    let adiPb: String
    let teamID: String
    let teamName: String
    let teamIsFree: Bool
    let anisetteURL: String
    let clientInfo: String
    let userAgent: String
    /// GrandSlam session kept host-side for a future passwordless
    /// token renewal; not handed to SideStore.
    let gsIdmsToken: String?
    let sessionKey: Data?
    let sessionC: Data?

    var maskedEmail: String {
        guard let at = email.firstIndex(of: "@") else { return "***" }
        let head = email[..<at]
        return "\(head.prefix(2))***\(email[at...])"
    }

    var expiryText: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: expiry)
    }

    init(folder: URL) throws {
        let fm = FileManager.default
        func plist(_ name: String) throws -> [String: Any] {
            let url = folder.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else {
                throw ImportError("读不到 \(name)，确认选的是 zc-token 文件夹。")
            }
            return dict
        }
        func text(_ name: String) throws -> [String] {
            let url = folder.appendingPathComponent(name)
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
                throw ImportError("读不到 \(name)，确认选的是 zc-token 文件夹。")
            }
            return raw.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }

        let account = try plist("account.plist")
        func field(_ key: String) throws -> String {
            guard let value = account[key] as? String, !value.isEmpty else {
                throw ImportError("account.plist 缺 \(key)，先在 BariStore 里刷新一次再重新导出。")
            }
            return value
        }
        email = try field("email")
        adsid = try field("adsid")
        xcodeToken = try field("xcodeToken")
        firstName = (account["firstName"] as? String) ?? ""
        lastName = (account["lastName"] as? String) ?? ""
        gsIdmsToken = account["GsIdmsToken"] as? String
        sessionKey = account["sk"] as? Data
        sessionC = account["c"] as? Data

        let expiryMs: Double
        if let number = account["xcodeExpiry"] as? NSNumber {
            expiryMs = number.doubleValue
        } else if let string = account["xcodeExpiry"] as? String, let value = Double(string) {
            expiryMs = value
        } else {
            throw ImportError("account.plist 缺 xcodeExpiry，先在 BariStore 里刷新一次再重新导出。")
        }
        expiry = Date(timeIntervalSince1970: expiryMs / 1000)
        guard expiry > Date().addingTimeInterval(600) else {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            throw ImportError("token 已过期（\(formatter.string(from: expiry))）。先在 BariStore 里刷新一次，再重新导出。")
        }

        // The anisette identity file is named after its server;
        // take the one matching anisette-server's URL host.
        // BariStore writes anisette-server as URL / claim /
        // client_info / user_agent with no trailing newline, and
        // routes saved before 1.4.4 have only URL / claim
        // (gsa.py _save_route / saved_route). Only the URL is
        // required; missing client_info / user_agent stay empty
        // so SideStore uses the server's advertised values.
        let serverLines = try text("anisette-server")
        guard let first = serverLines.first, !first.isEmpty,
              let parsed = URL(string: first), parsed.host != nil else {
            throw ImportError("anisette-server 第 1 行不是服务器地址（读到 \(serverLines.count) 行），重新导出。")
        }
        anisetteURL = first
        clientInfo = serverLines.count > 2 ? serverLines[2] : ""
        userAgent = serverLines.count > 3 ? serverLines[3] : ""
        let host = URL(string: anisetteURL)?.host ?? ""
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        let identityName = names.first { $0.hasPrefix("anisette-") && $0.hasSuffix(".plist") && (host.isEmpty || $0.contains(host)) }
            ?? names.first { $0.hasPrefix("anisette-") && $0.hasSuffix(".plist") }
        guard let identityName else {
            throw ImportError("文件夹里没有 anisette 身份文件，重新导出。")
        }
        let identity = try plist(identityName)
        guard let rawIdentifier = identity["keychain_identifier"] as? Data, rawIdentifier.count == 16 else {
            throw ImportError("anisette 身份文件缺 keychain_identifier，重新导出。")
        }
        guard let rawAdiPb = identity["adi_pb"] as? Data, !rawAdiPb.isEmpty else {
            throw ImportError("anisette 身份文件缺 adi_pb，重新导出。")
        }
        identifier = rawIdentifier.base64EncodedString()
        adiPb = rawAdiPb.base64EncodedString()

        // BariStore writes team as id / name / free|paid with no
        // trailing newline (app.py); only the id is required.
        let teamLines = try text("team")
        guard let firstTeam = teamLines.first, !firstTeam.isEmpty else {
            throw ImportError("team 第 1 行缺团队 ID（读到 \(teamLines.count) 行），重新导出。")
        }
        teamID = firstTeam
        teamIsFree = teamLines.count < 3 || teamLines[2] != "paid"
        let rawTeamName = teamLines.count > 1 ? teamLines[1] : ""
        teamName = rawTeamName.isEmpty ? (teamIsFree ? "Personal Team" : teamID) : rawTeamName
    }
}

struct ImportError: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

// MARK: - Writing the note

enum SideStoreTokenImporter {
    /// Validates the certificate, then writes the sign-in note and
    /// the anisette alignment into the SideStore container. Every
    /// check runs before the first write.
    static func `import`(session: ImportedSession, certificate: Data, password: String) throws {
        try validateCertificate(certificate, password: password)

        let container = ZCSideStoreSupport.containerURL
        let preferences = container.appendingPathComponent("Library/Preferences", isDirectory: true)
        try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: true)

        var keychain: [String: Any] = [
            "appleIDEmailAddress": session.email,
            "appleIDAdsid": session.adsid,
            "appleIDXcodeToken": session.xcodeToken,
            // 2.0.0.140: keep BariStore's identifier (base64 of the
            // 16 bytes). SideStore's resolveDeviceIdentifier parses
            // that form into the same UUID, so the device identity
            // the token was issued under stays intact; only adiPb
            // is cleared below so SideStore re-provisions it in
            // hex form on the server (-45061 in .138, Apple 1100
            // with a fresh UUID in .139).
            "identifier": session.identifier,
            "signingCertificate": certificate,
            "signingCertificatePassword": password,
        ]
        if let udid = knownDeviceUDID() {
            keychain["deviceUDID"] = udid
        }

        var defaults: [String: Any] = [
            "isDeviceRegistered": true,
            "useOnDeviceAnisette": false,
            "menuAnisetteURL": session.anisetteURL,
            "disableAnisetteRotation": true,
        ]
        if session.teamIsFree {
            defaults["activeAppsLimit"] = 3
        }
        if !session.clientInfo.isEmpty {
            defaults["customAnisetteClientInfo"] = session.clientInfo
        }
        if !session.userAgent.isEmpty {
            defaults["customAnisetteUserAgent"] = session.userAgent
        }

        let note: [String: Any] = [
            "format": 1,
            "until": min(Date().addingTimeInterval(7 * 24 * 3600), session.expiry),
            // The guest claims app.reiko.zcontainer as its bundle
            // ID, but older items may sit under SideStore's own;
            // write both, as iLoaderX does for LiveContainer.
            "services": ["app.reiko.zcontainer", "com.SideStore.SideStore"],
            // 2.0.0.140: clear only adiPb. The identifier above
            // is BariStore's, so SideStore re-provisions adiPb
            // under the same device identity (hex form) instead
            // of inventing a new one Apple rejects (1100).
            "clearKeychain": ["adiPb"],
            "keychain": keychain,
            "defaults": defaults,
            "account": [
                "identifier": session.teamID,
                "appleID": session.email,
                "firstName": session.firstName,
                "lastName": session.lastName,
            ],
            "team": [
                "identifier": session.teamID,
                "name": session.teamName,
                "type": session.teamIsFree ? 1 : 2,
            ],
        ]
        let noteData = try PropertyListSerialization.data(fromPropertyList: note, format: .binary, options: 0)
        try noteData.write(to: preferences.appendingPathComponent("signin-courier.plist"), options: [.atomic, .completeFileProtection])

        // Anisette alignment also lands where SideStore reads it
        // before the note is delivered: its standard-defaults
        // plist in the guest container, the config JSON, and the
        // shared suite as a mirror. The serial override is
        // removed — BariStore has no serial, SideStore's default
        // is what the identity was issued under.
        mergeDefaultsPlist(at: preferences.appendingPathComponent("com.SideStore.SideStore.plist"), values: defaults)
        mergeAnisetteConfig(container: container, session: session)
        ensureServerListed(container: container, session: session)
        let shared = LCUtils.appGroupUserDefault
        for (key, value) in defaults {
            shared.set(value, forKey: key)
        }
        shared.removeObject(forKey: "customAnisetteSerialNumber")
        shared.synchronize()

        saveSessionBackup(session)
        ZCSideStoreSupport.log("token import: note written expiry=\(session.expiryText) udid=\(keychain["deviceUDID"] != nil) free=\(session.teamIsFree)")
    }

    private static func validateCertificate(_ data: Data, password: String) throws {
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password] as CFDictionary
        let status = SecPKCS12Import(data as CFData, options, &items)
        guard status == errSecSuccess, let items, CFArrayGetCount(items) > 0 else {
            throw ImportError("证书打不开，确认 .p12 和密码对得上（密码是 BariStore 导出时给的那个）。")
        }
    }

    private static func knownDeviceUDID() -> String? {
        let shared = LCUtils.appGroupUserDefault
        for key in ["ZCDeviceUDID", "LCDeviceUDID"] {
            if let udid = shared.string(forKey: key), udid.count >= 20 {
                return udid
            }
        }
        return nil
    }

    private static func mergeDefaultsPlist(at url: URL, values: [String: Any]) {
        var dict: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let existing = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            dict = existing
        }
        for (key, value) in values {
            dict[key] = value
        }
        dict.removeValue(forKey: "customAnisetteSerialNumber")
        if let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func mergeAnisetteConfig(container: URL, session: ImportedSession) {
        let url = container.appendingPathComponent("Library/anisette-config.json")
        var dict: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            dict = existing
        }
        if !session.clientInfo.isEmpty { dict["clientInfo"] = session.clientInfo }
        if !session.userAgent.isEmpty { dict["userAgent"] = session.userAgent }
        dict.removeValue(forKey: "customSerialNumber")
        if let data = try? JSONSerialization.data(withJSONObject: dict) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// If SideStore already cached a server list without this
    /// server, it would reset the selection to the list's first
    /// entry; make sure the imported server is listed.
    private static func ensureServerListed(container: URL, session: ImportedSession) {
        let url = container.appendingPathComponent("Documents/anisette-servers.json")
        guard let data = try? Data(contentsOf: url),
              var list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return }
        let listed = list.contains { ($0["address"] as? String) == session.anisetteURL }
        guard !listed else { return }
        list.append(["name": "SideStore (New)", "address": session.anisetteURL, "isHidden": false])
        if let out = try? JSONSerialization.data(withJSONObject: list) {
            try? out.write(to: url, options: .atomic)
        }
    }

    /// The GrandSlam session stays host-side in the keychain under
    /// zContainer's own service, for a future passwordless token
    /// renewal. This build does not renew; it only keeps the
    /// material so the next import is not the only way back.
    private static func saveSessionBackup(_ session: ImportedSession) {
        let service = "app.reiko.zcontainer.token-import"
        var values: [String: Data] = [:]
        if let token = session.gsIdmsToken { values["GsIdmsToken"] = Data(token.utf8) }
        if let key = session.sessionKey { values["sk"] = key }
        if let c = session.sessionC { values["c"] = c }
        values["adsid"] = Data(session.adsid.utf8)
        values["identifier"] = Data(session.identifier.utf8)
        values["adiPb"] = Data(session.adiPb.utf8)
        for (account, data) in values {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(query as CFDictionary)
            var add = query
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            add[kSecValueData as String] = data
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}
