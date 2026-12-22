import AppKit
import CommonCrypto
import CryptoKit
import LocalAuthentication
import SQLite3

struct Login: Codable, Identifiable {
    let id: UUID
    let site: String            // such as https://example.com
    let user: String
    fileprivate(set) var key: Data, secret: Data        // the password, sealed
    var created: Date, used: Date?
    var host: String { URL(string: site)?.shortHost ?? site }
}

/// Saved passwords. Anyone can add one, but reading takes a key that this Mac's Secure Enclave
/// only uses after Touch ID or the Mac's password. Site names and user names are readable in the file; passwords aren't.
final class Vault: ObservableObject {
    static let shared = Vault()
    private struct Store: Codable {
        var enclave: Data                               // only this Mac's Secure Enclave can use it
        var lockKey: Data, lockSecret: Data             // the private half of `publicKey`, sealed to the Enclave
        var publicKey: Data
        var logins: [Login] = [], never: [String] = []
    }
    @Published private var store: Store?
    @Published private(set) var isOpen = false
    /// Set if the file exists but can't be read. Nothing is written then, so it can't be overwritten.
    private(set) var damage: String?
    private var opened: P256.KeyAgreement.PrivateKey? { didSet { isOpen = opened != nil } }
    private var asking = false, closing: DispatchWorkItem?
    private static let file = Files.folder.appending(path: "passwords.json")
    private static let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256, info = Data("Parabola passwords 1".utf8)

    var logins: [Login] { store?.logins ?? [] }
    var never: [String] { store?.never ?? [] }

    private init() {
        if FileManager.default.fileExists(atPath: Vault.file.path) {
            do { store = try JSONDecoder().decode(Store.self, from: Data(contentsOf: Vault.file)) } catch { damage = "The password file can’t be read: \(error.localizedDescription)" }
        }
        let close: (Notification) -> Void = { [weak self] _ in self?.close() }
        for n in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] { NSWorkspace.shared.notificationCenter.addObserver(forName: n, object: nil, queue: .main, using: close) }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: close)
    }

    private struct Problem: LocalizedError { let errorDescription: String? }
    private func write(_ s: Store) throws {
        if let damage { throw Problem(errorDescription: damage) }
        try JSONEncoder().encode(s).write(to: Vault.file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Vault.file.path)
        store = s
    }

    // MARK: Keys

    private static func newEnclaveKey() throws -> (saved: Data, open: P256.KeyAgreement.PublicKey) {
        var e: Unmanaged<CFError>?
        guard let rule = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], &e) else { throw e!.takeRetainedValue() as Error }
        let k = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: rule)
        return (k.dataRepresentation, k.publicKey)
    }
    /// Shows the Touch ID prompt, so never call it on the main thread.
    private static func openLock(_ s: Store, _ context: LAContext) throws -> P256.KeyAgreement.PrivateKey {
        let k = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: s.enclave, authenticationContext: context)
        var r = try HPKE.Recipient(privateKey: k, ciphersuite: suite, info: info, encapsulatedKey: s.lockKey)
        return try P256.KeyAgreement.PrivateKey(rawRepresentation: r.open(s.lockSecret))
    }
    private func ready() throws -> Store {
        if let damage { throw Problem(errorDescription: damage) }
        if let store { return store }
        let e = try Vault.newEnclaveKey(), k = P256.KeyAgreement.PrivateKey()
        var s = try HPKE.Sender(recipientKey: e.open, ciphersuite: Vault.suite, info: Vault.info)
        let sealed = try s.seal(k.rawRepresentation)
        return Store(enclave: e.saved, lockKey: s.encapsulatedKey, lockSecret: sealed, publicKey: k.publicKey.rawRepresentation)
    }

    /// Asks for Touch ID, unless the vault is already open. `fresh` always asks. It closes again after ten minutes.
    func open(to reason: String, fresh: Bool = false, done: @escaping (Bool, String?) -> Void) {
        if isOpen && !fresh { return done(true, nil) }
        guard let s = store, !asking else { return done(false, damage) }
        asking = true
        let c = LAContext(); c.localizedReason = reason
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try Vault.openLock(s, c) }
            DispatchQueue.main.async { [self] in
                asking = false
                switch r {
                case .success(let k):
                    opened = k
                    closing?.cancel()
                    let w = DispatchWorkItem { [weak self] in self?.close() }
                    closing = w; DispatchQueue.main.asyncAfter(deadline: .now() + 600, execute: w)
                    done(true, nil)
                case .failure(let e):
                    let canceled = [LAError.userCancel, .systemCancel, .appCancel].contains { ($0.rawValue, LAError.errorDomain) == ((e as NSError).code, (e as NSError).domain) }
                    done(false, canceled ? nil : e.localizedDescription)
                }
            }
        }
    }
    func close() { closing?.cancel(); opened = nil }

    // MARK: Passwords

    /// Ties a password to its site, so entries can't be swapped around inside the file.
    private static func tag(_ id: UUID, _ site: String, _ user: String) -> Data { Data("\(id)\n\(site)\n\(user)".utf8) }

    func password(of l: Login) -> String? {
        guard let opened, var r = try? HPKE.Recipient(privateKey: opened, ciphersuite: Vault.suite, info: Vault.info, encapsulatedKey: l.key),
              let d = try? r.open(l.secret, authenticating: Vault.tag(l.id, l.site, l.user)) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    struct Entry { var site: String, user: String, password: String, created = Date(), used: Date? = nil }
    /// Adds passwords. With `replacing`, one already saved for the same site and user gets the new password. Returns how many went in.
    @discardableResult func add(_ entries: [Entry], replacing: Bool) throws -> Int {
        var s = try ready(), n = 0
        let to = try P256.KeyAgreement.PublicKey(rawRepresentation: s.publicKey)
        var place = Dictionary(s.logins.enumerated().map { ($1.site + "\n" + $1.user, $0) }, uniquingKeysWith: { a, _ in a })
        for e in entries where !e.password.isEmpty {
            let name = e.site + "\n" + e.user, old = place[name]
            if old != nil && !replacing { continue }
            let id = old.map { s.logins[$0].id } ?? UUID()
            var h = try HPKE.Sender(recipientKey: to, ciphersuite: Vault.suite, info: Vault.info)
            let secret = try h.seal(Data(e.password.utf8), authenticating: Vault.tag(id, e.site, e.user))
            let l = Login(id: id, site: e.site, user: e.user, key: h.encapsulatedKey, secret: secret, created: old.map { s.logins[$0].created } ?? e.created, used: e.used)
            if let old { s.logins[old] = l } else { place[name] = s.logins.count; s.logins.append(l) }
            n += 1
        }
        try write(s)
        return n
    }
    func remove(_ l: Login) { change { $0.logins.removeAll { $0.id == l.id } } }
    func touch(_ l: Login) { change { s in if let i = s.logins.firstIndex(where: { $0.id == l.id }) { s.logins[i].used = Date() } } }
    func setNever(_ site: String, _ on: Bool) { change { $0.never.removeAll { $0 == site }; if on { $0.never.append(site) } } }
    private func change(_ f: (inout Store) -> Void) { if var s = try? ready() { f(&s); try? write(s) } }

    // MARK: Which site

    /// The part of a host someone registers: example.co.uk for login.example.co.uk. Nil if macOS can't tell.
    static func domain(_ host: String) -> String? {
        typealias IsSuffix = @convention(c) (CFString) -> Bool
        guard let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_CFHostIsDomainTopLevel") else { return nil }
        let isSuffix = unsafeBitCast(f, to: IsSuffix.self), parts = host.lowercased().split(separator: ".")
        guard parts.count > 1, Int(parts.last!) == nil else { return nil }
        for i in 1..<parts.count where isSuffix(parts[i...].joined(separator: ".") as CFString) { return parts[(i - 1)...].joined(separator: ".") }
        return nil
    }
    /// Logins for exactly this site first, then for others on the same domain. A login saved on https is never offered on http.
    func logins(for site: String) -> [Login] {
        guard let u = URL(string: site), let host = u.host() else { return [] }
        let mine = logins.filter { $0.site == site || (URL(string: $0.site)?.scheme == u.scheme && URL(string: $0.site)?.port == u.port && $0.host == u.shortHost) }
        var near: [Login] = []
        if u.scheme == "https", let d = Vault.domain(host) {
            near = logins.filter { l in !mine.contains { $0.id == l.id } && l.site.hasPrefix("https:") && URL(string: l.site)?.host().flatMap(Vault.domain) == d }
        }
        let recent: (Login, Login) -> Bool = { ($0.used ?? $0.created) > ($1.used ?? $1.created) }
        return mine.sorted(by: recent) + near.sorted(by: recent)
    }

    static func site(of address: String) -> String? {
        guard let u = URL(string: address), let s = u.scheme?.lowercased(), ["http", "https"].contains(s), let h = u.host(), !h.isEmpty else { return nil }
        return "\(s)://\(h.lowercased())" + (u.port.map { ($0 == 443 && s == "https") || ($0 == 80 && s == "http") ? "" : ":\($0)" } ?? "")
    }
}

// MARK: Import and export

enum PasswordFiles {
    struct Problem: LocalizedError { let errorDescription: String? }

    /// Reads Arc's own password files. macOS asks the user before handing over Arc's key.
    static func fromArc(_ folder: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Arc/User Data"), secret: String? = nil) throws -> (entries: [Vault.Entry], unreadable: Int) {
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .flatMap { p in ["Login Data", "Login Data For Account"].map { p.appending(path: $0) } }.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { throw Problem(errorDescription: "Arc’s passwords weren’t found on this Mac.") }
        let key = try derive(secret ?? arcSecret())
        var found: [Vault.Entry] = [], unreadable = 0
        for f in files {
            var db: OpaquePointer?, q: OpaquePointer?
            defer { sqlite3_finalize(q); sqlite3_close(db) }
            // "immutable" reads the file even while Arc has it locked, and never writes to it.
            guard sqlite3_open_v2(f.absoluteString + "?immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(db, "SELECT origin_url, username_value, password_value, date_created, date_last_used FROM logins WHERE blacklisted_by_user = 0 ORDER BY date_last_used DESC", -1, &q, nil) == SQLITE_OK
            else { throw Problem(errorDescription: "Arc’s password file couldn’t be opened.") }
            while sqlite3_step(q) == SQLITE_ROW {
                let text = { (c: Int32) in sqlite3_column_text(q, c).map { String(cString: $0) } ?? "" }
                let date = { (c: Int32) -> Date? in let t = sqlite3_column_int64(q, c); return t > 0 ? Date(timeIntervalSince1970: Double(t) / 1e6 - 11_644_473_600) : nil }
                let blob = sqlite3_column_blob(q, 2).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(q, 2))) } ?? Data()
                guard !blob.isEmpty, let site = Vault.site(of: text(0)) else { continue }
                guard let p = decrypt(blob, key), !p.isEmpty else { unreadable += 1; continue }
                found.append(.init(site: site, user: text(1), password: p, created: date(3) ?? Date(), used: date(4)))
            }
        }
        return (found, unreadable)
    }
    private static func arcSecret() throws -> String {
        var out: CFTypeRef?
        let s = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: "Arc Safe Storage", kSecAttrAccount: "Arc", kSecReturnData: true] as CFDictionary, &out)
        guard s == errSecSuccess, let d = out as? Data, let t = String(data: d, encoding: .utf8) else {
            throw Problem(errorDescription: s == errSecUserCanceled || s == errSecAuthFailed ? "Nothing was imported, because macOS wasn’t allowed to share Arc’s key." : (SecCopyErrorMessageString(s, nil) as String? ?? "Arc’s key couldn’t be read."))
        }
        return t
    }
    // Chromium's format on the Mac: AES-128-CBC with a key made from the keychain secret.
    private static func derive(_ secret: String) throws -> [UInt8] {
        var key = [UInt8](repeating: 0, count: 16); let salt = Array("saltysalt".utf8)
        guard CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), secret, secret.utf8.count, salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, 16) == kCCSuccess else { throw Problem(errorDescription: "Arc’s key couldn’t be used.") }
        return key
    }
    private static func decrypt(_ d: Data, _ key: [UInt8]) -> String? {
        guard d.starts(with: Data("v10".utf8)) else { return nil }
        let body = Array(d.dropFirst(3)), iv = [UInt8](repeating: 32, count: 16)
        var out = [UInt8](repeating: 0, count: body.count + 16), n = 0
        guard CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), key, 16, iv, body, body.count, &out, out.count, &n) == kCCSuccess else { return nil }
        return String(bytes: out[..<n], encoding: .utf8)
    }

    /// CSV files exported by Safari, Passwords, Chrome, Arc or Firefox.
    static func fromCSV(_ text: String) throws -> [Vault.Entry] {
        var rows: [[String]] = [[""]], quoted = false, i = text.startIndex
        while i < text.endIndex {
            let c = text[i], next = text.index(after: i)
            if quoted {
                if c != "\"" { rows[rows.count - 1][rows.last!.count - 1].append(c) }
                else if next < text.endIndex, text[next] == "\"" { rows[rows.count - 1][rows.last!.count - 1].append(c); i = next }
                else { quoted = false }
            } else if c == "\"" { quoted = true } else if c == "," { rows[rows.count - 1].append("") } else if c.isNewline { rows.append([""]) }
            else { rows[rows.count - 1][rows.last!.count - 1].append(c) }
            i = text.index(after: i)
        }
        let head = rows.removeFirst().map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " \u{feff}")) }
        guard let u = head.firstIndex(of: "url"), let n = head.firstIndex(of: "username"), let p = head.firstIndex(of: "password") else { throw Problem(errorDescription: "This file has no url, username and password columns.") }
        return rows.compactMap { r in r.count > max(u, n, p) ? Vault.site(of: r[u]).map { .init(site: $0, user: r[n], password: r[p]) } : nil }
    }
    static func csv(_ rows: [(Login, String)]) -> String {
        let q = { (s: String) in "\"" + s.replacing("\"", with: "\"\"") + "\"" }
        return "name,url,username,password\n" + rows.map { [$0.host, $0.site + "/", $0.user, $1].map(q).joined(separator: ",") + "\n" }.joined()
    }
}
