import AppKit
import WebKit

/// Userscripts: every *.user.js file in the Scripts folder. Each runs in its own world, out of the page's sight.
final class Scripts: NSObject, ObservableObject, WKScriptMessageHandlerWithReply {
    static let shared = Scripts()

    struct Script: Identifiable {
        let id: String, code: String, fields: [String: [String]]
        var name: String { fields["name"]?.first ?? id }
        var summary: String { fields["description"]?.first ?? "" }
        init(id: String, code: String) {
            self.id = id; self.code = code
            var f: [String: [String]] = [:], inside = false
            for line in code.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
                if line.contains("==UserScript==") { inside = true; continue }
                if line.contains("==/UserScript==") { break }
                guard inside, let at = line.range(of: "// @") else { continue }
                let p = line[at.upperBound...].split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
                if let key = p.first { f[key, default: []].append(p.count > 1 ? p[1].trimmingCharacters(in: .whitespaces) : "") }
            }
            fields = f
        }
    }

    @Published private(set) var all: [Script] = []
    /// Shared by every page, so a change applies the next time a page loads.
    let content = WKUserContentController()
    let folder = Files.folder.appending(path: "Scripts")
    private var added: [WKUserScript] = [], worlds: Set<String> = [], listening = false
    private var off: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "scriptsOff") ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: "scriptsOff") }
    }
    func isOn(_ s: Script) -> Bool { !off.contains(s.id) }
    func set(_ s: Script, on: Bool) { if on { off.remove(s.id) } else { off.insert(s.id) }; reload() }

    func reload() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        all = files.filter { $0.lastPathComponent.hasSuffix(".user.js") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { f in (try? String(contentsOf: f, encoding: .utf8)).map { Script(id: f.lastPathComponent, code: $0) } }
        // Remove only our own scripts: removeAllUserScripts() could also drop what extensions added.
        let remove = NSSelectorFromString("_removeUserScript:")
        if content.responds(to: remove) { added.forEach { content.perform(remove, with: $0) } } else { content.removeAllUserScripts() }
        if !listening { listening = true; content.add(Autofill.shared, contentWorld: Autofill.world, name: "passwords"); Find.addColors(to: content); content.add(FindListener.shared, contentWorld: Find.world, name: "find"); content.add(Memory.shared, contentWorld: Memory.world, name: "memory"); content.add(Peek.shared, contentWorld: Peek.world, name: "peek") }
        added = all.filter(isOn).map(build) + [Autofill.script, Peek.script, Memory.script]
        added.forEach(content.addUserScript)
    }

    private func build(_ s: Script) -> WKUserScript {
        let inPage = s.fields["inject-into"]?.first == "page"
        let world = inPage ? WKContentWorld.page : .world(name: "script:" + s.id)
        if !inPage, worlds.insert(s.id).inserted { content.addScriptMessageHandler(self, contentWorld: world, name: "gm") }
        let yes = (s.fields["match"] ?? []).compactMap(Scripts.pattern) + (s.fields["include"] ?? []).map(Scripts.glob)
        let no = (s.fields["exclude-match"] ?? []).compactMap(Scripts.pattern) + (s.fields["exclude"] ?? []).map(Scripts.glob)
        let source = """
        (function () {
          const hit = l => l.some(r => new RegExp(r).test(location.href));
          if (!hit(\(Scripts.json(yes))) || hit(\(Scripts.json(no)))) return;
          const send = (op, key, value) => webkit.messageHandlers.gm.postMessage({ op, key, value });
          const GM = { info: { script: \(Scripts.json(["name": s.name, "version": s.fields["version"]?.first ?? ""])) },
            addStyle: css => { const e = document.createElement('style'); e.textContent = css; (document.head || document.documentElement).append(e); return e; } };
          if (!\(inPage)) Object.assign(GM, {
            getValue: async (k, d) => { const v = await send('get', String(k)); return typeof v === 'string' ? JSON.parse(v) : d; },
            setValue: async (k, v) => { await send('set', String(k), JSON.stringify(v)); },
            deleteValue: async k => { await send('delete', String(k)); }, listValues: () => send('list', '') });
          const GM_info = GM.info, GM_addStyle = GM.addStyle;
          (function () {
        \(s.code)
          })();
        })();
        """
        return WKUserScript(source: source, injectionTime: s.fields["run-at"]?.first == "document-start" ? .atDocumentStart : .atDocumentEnd,
                            forMainFrameOnly: s.fields["noframes"] != nil, in: world)
    }

    private static func json(_ v: Any) -> String { String(data: try! JSONSerialization.data(withJSONObject: v), encoding: .utf8)! }
    private static func glob(_ g: String) -> String {
        if g.count > 2, g.hasPrefix("/"), g.hasSuffix("/") { return String(g.dropFirst().dropLast()) }
        return "^" + g.components(separatedBy: "*").map(NSRegularExpression.escapedPattern).joined(separator: ".*") + "$"
    }
    /// A match pattern such as *://*.youtube.com/* as a regular expression.
    private static func pattern(_ p: String) -> String? {
        if p == "<all_urls>" { return "^https?://" }
        guard let r = p.range(of: "://") else { return nil }
        let scheme = String(p[..<r.lowerBound]), rest = p[r.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let host = String(rest[..<slash]), path = String(rest[slash...])
        let h = host == "*" ? "[^/]+" : host.hasPrefix("*.") ? "([^/]+\\.)?" + NSRegularExpression.escapedPattern(for: String(host.dropFirst(2))) : NSRegularExpression.escapedPattern(for: host)
        return "^" + (scheme == "*" ? "https?" : scheme) + "://" + h + "(:\\d+)?" + path.components(separatedBy: "*").map(NSRegularExpression.escapedPattern).joined(separator: ".*") + "$"
    }

    // MARK: Saved values

    private var values: [String: [String: String]] = [:]
    private func file(_ id: String) -> URL { Files.folder.appending(path: "ScriptData").appending(path: id + ".json") }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage, replyHandler reply: @escaping (Any?, String?) -> Void) {
        guard let w = m.world.name, w.hasPrefix("script:"), let b = m.body as? [String: Any], let op = b["op"] as? String, let key = b["key"] as? String else { return reply(nil, "Bad request") }
        let id = String(w.dropFirst(7))
        var v = values[id] ?? (try? Data(contentsOf: file(id))).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        switch op {
        case "get": values[id] = v; return reply(v[key] ?? NSNull(), nil)
        case "list": values[id] = v; return reply(v.keys.sorted(), nil)
        case "set": v[key] = b["value"] as? String
        case "delete": v[key] = nil
        default: return reply(nil, "Unknown request")
        }
        values[id] = v
        try? FileManager.default.createDirectory(at: file(id).deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try JSONEncoder().encode(v).write(to: file(id), options: .atomic); reply(NSNull(), nil) } catch { reply(nil, error.localizedDescription) }
    }
}
