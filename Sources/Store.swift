import Foundation

/// Keeps the spaces and their tabs on disk. Writing happens off the main thread and never leaves a half-written file,
/// there are always older copies to fall back on, and a file that can't be read is set aside instead of written over.
final class Store {
    static let shared = Store()
    private let queue = DispatchQueue(label: "local.parabola.store", qos: .utility)
    private let fm = FileManager.default
    private var written: Data?, backedUp: Date?          // only used on the queue
    /// Set when an unreadable file couldn't be moved out of the way: then nothing may be written over it.
    private var blocked = false
    private var failing = false
    /// Called on the main thread when saving starts to fail.
    var failed: (String) -> Void = { _ in }

    private static var previous: URL { Files.folder.appending(path: "state-previous.json") }
    private static var backups: URL { Files.folder.appending(path: "Backups") }
    private static var sessions: URL { Files.folder.appending(path: "Sessions") }
    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"; return f
    }()

    // MARK: Reading

    private func read(_ u: URL) -> SavedState? { (try? Data(contentsOf: u)).flatMap { try? JSONDecoder().decode(SavedState.self, from: $0) } }
    private func allBackups() -> [(url: URL, date: Date)] {
        ((try? fm.contentsOfDirectory(at: Store.backups, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { u in Store.stamp.date(from: u.deletingPathExtension().lastPathComponent).map { (u, $0) } }.sorted { $0.1 > $1.1 }
    }

    /// The saved state, or nil on the very first start. The text says what happened if it had to come from a copy.
    func load() -> (state: SavedState?, problem: String?) {
        if let s = read(Files.state) { return (s, nil) }
        let there = fm.fileExists(atPath: Files.state.path)
        var copies = allBackups()
        if let d = (try? fm.attributesOfItem(atPath: Store.previous.path))?[.modificationDate] as? Date { copies.insert((Store.previous, d), at: 0) }
        guard there || !copies.isEmpty else { return (nil, nil) }
        var kept = ""
        if there {
            let name = "state-unreadable \(Store.stamp.string(from: Date()))"
            var aside = Files.folder.appending(path: name + ".json"), n = 2
            while fm.fileExists(atPath: aside.path) { aside = Files.folder.appending(path: "\(name) \(n).json"); n += 1 }
            do { try fm.moveItem(at: Files.state, to: aside); kept = " The damaged file was kept as “\(aside.lastPathComponent)”." }
            catch { blocked = true; kept = " It couldn’t be moved, so nothing will be saved until that’s fixed: \(error.localizedDescription)" }
        }
        let what = there ? "The file with your spaces couldn’t be read." : "The file with your spaces was missing."
        for c in copies { if let s = read(c.url) { return (s, "\(what) They were brought back as they were on \(c.date.formatted(date: .abbreviated, time: .standard)).\(kept)") } }
        return (nil, "\(what) There was no older copy to bring back.\(kept)")
    }

    // MARK: Writing

    /// `wait` is for quitting.
    func save(_ s: SavedState, sessions: [UUID: (url: String, state: Data)] = [:], wait: Bool = false) {
        let work = { [self] in
            for (id, v) in sessions { write(session: v, id) }
            guard !blocked else { return }
            do {
                let e = JSONEncoder(); e.outputFormatting = .sortedKeys
                let d = try e.encode(s)
                if d != written { try replace(d); written = d }
                failing = false
                backUp()
            } catch {
                if !failing { failing = true; let m = error.localizedDescription; DispatchQueue.main.async { self.failed(m) } }
            }
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }
    var isFailing: Bool { queue.sync { failing } }

    /// Written in full beside the old file, then swapped in, so there's a complete file at every moment. The old one stays as a copy.
    private func replace(_ d: Data) throws {
        let new = Files.folder.appending(path: "state-new.json")
        guard fm.createFile(atPath: new.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        let h = try FileHandle(forWritingTo: new)
        do { try h.write(contentsOf: d); try h.synchronize(); try h.close() } catch { try? h.close(); throw error }
        if fm.fileExists(atPath: Files.state.path) { unlink(Store.previous.path); link(Files.state.path, Store.previous.path) }
        guard rename(new.path, Files.state.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Every ten minutes of use. Keeps the newest six, and one for each of the last seven days.
    private func backUp() {
        let now = Date()
        if backedUp == nil { backedUp = allBackups().first?.date ?? .distantPast }
        guard now.timeIntervalSince(backedUp!) > 600 || backedUp! > now else { return }
        try? fm.createDirectory(at: Store.backups, withIntermediateDirectories: true)
        do { try fm.copyItem(at: Files.state, to: Store.backups.appending(path: Store.stamp.string(from: now) + ".json")) } catch { return }
        backedUp = now
        var days = Set<Date>()
        for (i, b) in allBackups().enumerated() {
            let first = days.insert(Calendar.current.startOfDay(for: b.date)).inserted
            if i >= 6, !first || now.timeIntervalSince(b.date) > 7 * 86400 { try? fm.removeItem(at: b.url) }
        }
    }

    // MARK: Back and forward

    private struct Session: Codable { var url: String; var state: Data }
    private func file(_ id: UUID) -> URL { Store.sessions.appending(path: id.uuidString) }
    private func write(session v: (url: String, state: Data), _ id: UUID) {
        try? fm.createDirectory(at: Store.sessions, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let e = PropertyListEncoder(); e.outputFormat = .binary
        try? e.encode(Session(url: v.url, state: v.state)).write(to: file(id), options: .atomic)
    }
    /// Where the tab has been, if it's still at the address this was saved for.
    func session(_ id: UUID, at url: URL) -> Data? {
        queue.sync { (try? Data(contentsOf: file(id))).flatMap { try? PropertyListDecoder().decode(Session.self, from: $0) } }.flatMap { $0.url == url.absoluteString ? $0.state : nil }
    }
    func keep(_ id: UUID, at url: URL, _ state: Data) { queue.async { [self] in write(session: (url.absoluteString, state), id) } }
    func forget(_ id: UUID) { queue.async { [self] in try? fm.removeItem(at: file(id)) } }
    func forgetSessions(except ids: Set<UUID>) {
        queue.async { [self] in
            for u in (try? fm.contentsOfDirectory(at: Store.sessions, includingPropertiesForKeys: nil)) ?? [] where UUID(uuidString: u.lastPathComponent).map({ !ids.contains($0) }) ?? true { try? fm.removeItem(at: u) }
        }
    }
}
