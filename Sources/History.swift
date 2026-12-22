import AppKit
import SQLite3
import WebKit

/// Every page visited, kept in a database on this Mac. Also serves the ⌘Y page at parabola://history.
final class History: NSObject, WKURLSchemeHandler, WKScriptMessageHandlerWithReply {
    static let shared = History()
    static let page = URL(string: "parabola://history")!
    struct Page { let url: URL, title: String }
    private var db: OpaquePointer?

    private override init() {
        super.init()
        guard sqlite3_open(Files.folder.appending(path: "history.sqlite").path, &db) == SQLITE_OK else { sqlite3_close(db); db = nil; return }
        for s in ["PRAGMA journal_mode=WAL", "PRAGMA synchronous=NORMAL",
                  "CREATE TABLE IF NOT EXISTS pages(id INTEGER PRIMARY KEY, url TEXT UNIQUE, host TEXT, title TEXT, search TEXT, count INTEGER, last REAL)",
                  "CREATE TABLE IF NOT EXISTS visits(id INTEGER PRIMARY KEY AUTOINCREMENT, page INTEGER, time REAL)",
                  "CREATE INDEX IF NOT EXISTS visits_page ON visits(page)", "CREATE INDEX IF NOT EXISTS pages_host ON pages(host)"] { run(s) }
    }

    @discardableResult private func run(_ sql: String, _ values: [Any] = []) -> [[Any]] {
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(q) }
        for (i, v) in values.enumerated() {
            let n = Int32(i + 1)
            switch v {
            case let s as String: sqlite3_bind_text(q, n, s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case let k as Int: sqlite3_bind_int64(q, n, Int64(k))
            case let d as Double: sqlite3_bind_double(q, n, d)
            default: sqlite3_bind_null(q, n)
            }
        }
        var rows: [[Any]] = []
        while sqlite3_step(q) == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(q)).map { c in
                switch sqlite3_column_type(q, c) {
                case SQLITE_INTEGER: Int(sqlite3_column_int64(q, c))
                case SQLITE_FLOAT: sqlite3_column_double(q, c)
                case SQLITE_TEXT: String(cString: sqlite3_column_text(q, c))
                default: ""
                }
            })
        }
        return rows
    }

    // MARK: Recording

    /// Lowercased here because SQLite only ignores case for English letters.
    private func searchText(_ u: URL, _ title: String) -> String {
        let path = u.path(percentEncoded: false) + (u.query(percentEncoded: false).map { "?" + $0 } ?? "")
        return "\(title) \(u.shortHost)\(path)".lowercased()
    }
    func visit(_ u: URL) {
        let now = Date().timeIntervalSince1970
        run("INSERT INTO pages(url, host, title, search, count, last) VALUES(?, ?, '', ?, 1, ?) ON CONFLICT(url) DO UPDATE SET count = count + 1, last = excluded.last",
            [u.absoluteString, u.shortHost.lowercased(), searchText(u, ""), now])
        run("INSERT INTO visits(page, time) SELECT id, ? FROM pages WHERE url = ?", [now, u.absoluteString])
    }
    func name(_ u: URL, _ title: String) { run("UPDATE pages SET title = ?, search = ? WHERE url = ?", [title, searchText(u, title), u.absoluteString]) }

    // MARK: Looking up

    /// One condition per word, so words match in any order.
    private func words(_ q: String) -> (sql: String, values: [Any]) {
        let w = q.lowercased().split(whereSeparator: \.isWhitespace).map { "%" + $0.replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_") + "%" }
        return (w.map { _ in " AND search LIKE ? ESCAPE '\\'" }.joined(), w)
    }

    /// Pages for the command bar, often and recently visited ones first.
    func pages(matching q: String, limit: Int) -> [Page] {
        let w = words(q)
        let rows = run("SELECT url, title, host FROM pages WHERE 1\(w.sql) ORDER BY min(count, 20) / (1 + (? - last) / 604800.0) DESC LIMIT 60", w.values + [Date().timeIntervalSince1970])
        var seen = Set<String>(), found: [Page] = []
        for r in rows {
            guard let s = r[0] as? String, let u = URL(string: s), let title = r[1] as? String, let host = r[2] as? String else { continue }
            if seen.insert(title.isEmpty ? s : host + " " + title).inserted { found.append(Page(url: u, title: title.isEmpty ? host : title)) }
            if found.count == limit { break }
        }
        return found
    }

    /// The site to complete while typing its name. One visit isn't enough, or ordinary words would turn into addresses.
    func site(startingWith q: String) -> URL? {
        guard let host = run("SELECT host FROM pages WHERE substr(host, 1, ?) = ? GROUP BY host HAVING sum(count) > 1 ORDER BY sum(count) DESC LIMIT 1", [q.count, q.lowercased()]).first?.first as? String,
              let s = run("SELECT url FROM pages WHERE host = ? ORDER BY last DESC LIMIT 1", [host]).first?.first as? String else { return nil }
        return URL(string: s)?.site
    }

    // MARK: The page

    /// Its own configuration: the page can ask for history, so nothing else may run in it.
    func configuration(for url: URL) -> WKWebViewConfiguration? {
        guard url.scheme == "parabola" else { return nil }
        let c = WKWebViewConfiguration()
        c.setURLSchemeHandler(self, forURLScheme: "parabola")
        c.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "history")
        return c
    }

    func webView(_ v: WKWebView, start task: any WKURLSchemeTask) {
        let u = task.request.url!, isIcon = u.path().hasPrefix("/icon/")
        var data = Data(History.html.utf8)
        if isIcon {
            let host = String(u.path(percentEncoded: false).dropFirst(6)), size = NSSize(width: 32, height: 32)
            guard let icon = URL(string: "https://" + host).flatMap(Favicons.cached) else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
            let i = NSImage(size: size, flipped: false) { icon.draw(in: $0); return true }
            data = i.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]) ?? Data()
        }
        task.didReceive(URLResponse(url: u, mimeType: isIcon ? "image/png" : "text/html", expectedContentLength: data.count, textEncodingName: isIcon ? nil : "utf-8"))
        task.didReceive(data); task.didFinish()
    }
    func webView(_ v: WKWebView, stop task: any WKURLSchemeTask) {}

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage, replyHandler reply: @escaping (Any?, String?) -> Void) {
        guard m.frameInfo.isMainFrame, m.frameInfo.securityOrigin.protocol == "parabola", let b = m.body as? [String: Any], let op = b["op"] as? String else { return reply(nil, "Not allowed") }
        switch op {
        case "list":
            let w = words(b["search"] as? String ?? "")
            let rows = run("SELECT v.id, url, title, host, time FROM visits v JOIN pages p ON p.id = v.page WHERE v.id < ?\(w.sql) ORDER BY v.id DESC LIMIT 100", [b["before"] as? Int ?? Int.max] + w.values)
            reply(rows.map { ["id": $0[0], "url": $0[1], "title": $0[2], "host": $0[3], "time": $0[4]] }, nil)
        case "delete":
            guard let id = b["id"] as? Int, let page = run("SELECT page FROM visits WHERE id = ?", [id]).first?.first as? Int else { return reply(nil, "Not found") }
            run("DELETE FROM visits WHERE id = ?", [id])
            run("UPDATE pages SET count = count - 1 WHERE id = ?", [page])
            run("DELETE FROM pages WHERE id = ? AND NOT EXISTS (SELECT 1 FROM visits WHERE page = ?)", [page, page])
            reply(true, nil)
        case "clear": run("DELETE FROM visits"); run("DELETE FROM pages"); run("VACUUM"); reply(true, nil)
        default: reply(nil, "Unknown request")
        }
    }

    private static let html = """
    <!doctype html><meta charset="utf-8"><title>History</title>
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src parabola:">
    <style>
      :root { color-scheme: dark } * { box-sizing: border-box }
      body { margin: 0; background: #1e1e1e; color: #d9d9d9; font: 13px system-ui; -webkit-user-select: none; cursor: default }
      main { max-width: 766px; margin: 0 auto; padding: 48px 20px 80px }
      header { display: flex; align-items: center; gap: 12px; margin-bottom: 20px } h1 { font-size: 22px; margin: 0; flex: 1; color: #f0f0f0 }
      input, button.clear { font: inherit; color: inherit; border: 0; border-radius: 10px; background: #ffffff1a; height: 32px; padding: 0 12px }
      input { width: 260px; outline: none } input:focus { background: #ffffff26 } button.clear:hover { background: #ffffff26 }
      h2 { font-size: 13px; font-weight: 600; color: #969696; margin: 26px 12px 8px }
      .row { display: flex; align-items: center; border-radius: 12px } .row:hover { background: #ffffff14 }
      a { flex: 1; min-width: 0; display: flex; align-items: center; gap: 12px; height: 40px; padding-left: 12px; color: inherit; text-decoration: none; cursor: default }
      time { width: 62px; color: #787878; font-variant-numeric: tabular-nums; flex: none }
      img { width: 16px; height: 16px; border-radius: 3px; flex: none } img.none { visibility: hidden }
      .name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-size: 14px } .host { color: #787878; white-space: nowrap; margin-left: auto; padding-left: 12px }
      .remove { visibility: hidden; border: 0; background: none; color: #969696; font-size: 16px; width: 40px; height: 40px } .row:hover .remove, .remove:focus-visible { visibility: visible } .remove:hover { color: #fff }
      .empty { color: #969696; text-align: center; margin-top: 90px }
    </style>
    <main><header><h1>History</h1><input id="q" type="search" placeholder="Search History…" autofocus><button class="clear">Clear History…</button></header><div id="list"></div></main>
    <script>
      const list = document.getElementById('list'), q = document.getElementById('q'), ask = m => webkit.messageHandlers.history.postMessage(m);
      const make = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text) e.textContent = text; return e };
      let last = null, day = '', more = true, busy = false, turn = 0;
      const dayName = d => { const t = new Date(), y = new Date(); y.setDate(t.getDate() - 1); const s = d.toDateString();
        return (s === t.toDateString() ? 'Today — ' : s === y.toDateString() ? 'Yesterday — ' : '') + d.toLocaleDateString('en', { weekday: 'long', month: 'long', day: 'numeric', year: 'numeric' }) };
      async function load(fresh) {
        if (fresh) { turn++; busy = false; more = true; last = null } if (busy || !more) return;
        busy = true; const mine = turn, rows = await ask({ op: 'list', search: q.value, ...(last ? { before: last } : {}) }); if (mine !== turn) return;
        if (fresh) { list.replaceChildren(); day = '' }
        for (const r of rows) {
          const d = new Date(r.time * 1000), name = dayName(d); if (name !== day) list.append(make('h2', '', day = name));
          const row = make('div', 'row'), a = make('a'), img = make('img'), x = make('button', 'remove', '×');
          a.href = r.url; a.title = r.url; img.src = '/icon/' + encodeURIComponent(r.host); img.onerror = () => img.className = 'none';
          a.append(make('time', '', d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })), img, make('span', 'name', r.title || r.url), make('span', 'host', r.host));
          x.title = 'Remove from History'; x.onclick = async () => { await ask({ op: 'delete', id: r.id }); const h = row.previousElementSibling, n = row.nextElementSibling; row.remove(); if (h?.tagName === 'H2' && n?.tagName !== 'DIV') h.remove() };
          row.append(a, x); list.append(row); last = r.id;
        }
        more = rows.length === 100; busy = false;
        if (!list.children.length) list.append(make('p', 'empty', q.value ? 'Nothing found.' : 'Pages you visit will appear here.'));
        if (more && document.documentElement.scrollHeight < innerHeight + 400) load();
      }
      q.oninput = () => load(true); onscroll = () => { if (innerHeight + scrollY > document.documentElement.scrollHeight - 800) load() };
      document.querySelector('.clear').onclick = async () => { if (confirm('Clear all history? This can’t be undone.')) { await ask({ op: 'clear' }); load(true) } };
      document.onvisibilitychange = () => { if (!document.hidden && scrollY < 50) load(true) };
      load(true);
    </script>
    """
}
