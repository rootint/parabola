import AppKit
import WebKit

/// Offers saved passwords in login forms, and offers to save new ones. The page's own code can't see or call any of this.
final class Autofill: NSObject, WKScriptMessageHandler {
    static let shared = Autofill()
    static let world = WKContentWorld.world(name: "passwords")
    static let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)

    private func browser(of view: WKWebView) -> Browser? { view.navigationDelegate as? Browser }
    /// The window showing this page, if it's the page in view there.
    func host(of view: WKWebView) -> PageHost? { (view.window?.contentView as? PageHost)?.front.nilUnless { $0.page?.webView === view } }
    private struct Attempt { weak var view: WKWebView?; let site: String, user: String, password: String }
    private var attempt: Attempt?, turn = 0
    private var names: [ObjectIdentifier: (site: String, user: String)] = [:]      // from sites that ask for the name on a page of its own
    private var filled: (view: ObjectIdentifier, password: String)?
    private var vault: Vault { .shared }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let view = m.webView, let b = m.body as? [String: Any], let op = b["op"] as? String else { return }
        // The site comes from WebKit, never from the page.
        let o = m.frameInfo.securityOrigin
        guard let site = Vault.site(of: "\(o.protocol)://\(o.host.contains(":") ? "[\(o.host)]" : o.host)" + (o.port > 0 ? ":\(o.port)" : "")) else { return }
        switch op {
        case "focus":
            guard let root = host(of: view), root.command.isHidden, view.window?.isKeyWindow == true else { return }
            let found = vault.logins(for: site)
            guard !found.isEmpty else { return root.fill.hide() }
            var spot = NSRect(origin: root.convert(view.window!.mouseLocationOutsideOfEventStream, from: nil), size: .zero)     // inside an embedded form
            if m.frameInfo.isMainFrame, let x = b["x"] as? Double, let y = b["y"] as? Double, let w = b["width"] as? Double, let h = b["height"] as? Double {
                let z = view.pageZoom * view.magnification
                spot = root.convert(NSRect(x: x * z, y: y * z, width: w * z, height: h * z), from: view)
            }
            root.fill.show(Array(found.prefix(5)), at: spot, in: root.content.frame) { [weak self, weak view] in if let view { self?.fill($0, view, m.frameInfo, site) } }
        case "hide": host(of: view)?.fill.hide()
        case "name": if let u = b["user"] as? String { names[ObjectIdentifier(view)] = (site, u) }
        case "login":
            guard let p = b["password"] as? String, !p.isEmpty, var u = b["user"] as? String else { return }
            if u.isEmpty, let n = names[ObjectIdentifier(view)], n.site == site { u = n.user }
            attempt = Attempt(view: view, site: site, user: u, password: p)
            turn += 1; wait(turn, 20)
        default: break
        }
    }

    private func fill(_ l: Login, _ view: WKWebView, _ frame: WKFrameInfo, _ site: String) {
        vault.open(to: "fill in your password for \(l.host)") { [weak self, weak view] ok, problem in
            guard let self, let view else { return }
            guard ok, let p = vault.password(of: l) else { if let problem { self.host(of: view)?.toast.show(problem) }; return }
            // The frame may have moved on while Touch ID was up, so the script checks the site again.
            view.callAsyncJavaScript("return globalThis.parabolaFill?.(user, password, site)", arguments: ["user": l.user, "password": p, "site": site], in: frame, in: Autofill.world) { r in
                if case .success(let v) = r, v as? Bool == true { self.filled = (ObjectIdentifier(view), p); if self.browser(of: view)?.kind != .secret { self.vault.touch(l) } }
            }
            view.window?.makeFirstResponder(view)
        }
    }

    // MARK: Saving

    /// Waits for the login form to go away, which usually means the password was right.
    private func wait(_ mine: Int, _ left: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, mine == turn, left > 0, let a = attempt, let view = a.view else { return }
            if view.isLoading { return wait(mine, left - 1) }
            view.callAsyncJavaScript("return globalThis.parabolaWaiting?.() ?? false", arguments: [:], in: nil, in: Autofill.world) { r in
                guard mine == self.turn else { return }
                if case .success(let v) = r, v as? Bool == false { self.offer(a) } else { self.wait(mine, left - 1) }
            }
        }
    }
    private func offer(_ a: Attempt) {
        attempt = nil
        // A private window fills passwords in but doesn't offer to save them.
        guard let view = a.view, let browser = browser(of: view), browser.kind != .secret, let root: PageHost = host(of: view) ?? (browser.window?.contentView as? PageHost), vault.damage == nil, !vault.never.contains(a.site) else { return }
        if let f = filled, f.view == ObjectIdentifier(view), f.password == a.password { return }
        let old = vault.logins(for: a.site).first { $0.user == a.user }
        if let old, vault.password(of: old) == a.password { return }
        let site = old?.site ?? a.site
        root.save.offer(host: URL(string: site)?.shortHost ?? site, user: a.user, update: old != nil, tab: browser.tab(for: view), shown: root.page) { [weak self] answer in
            guard let self else { return }
            switch answer {
            case .save:
                do { try vault.add([.init(site: site, user: a.user, password: a.password, used: Date())], replacing: true); root.toast.show(old == nil ? "Password Saved" : "Password Updated") }
                catch { root.toast.show("Couldn’t save: \(error.localizedDescription)") }
            case .never: vault.setNever(a.site, true)
            case .notNow: break
            }
        }
    }

    private static let source = #"""
    (() => {
      if (globalThis.parabolaFill) return;
      const send = m => webkit.messageHandlers.passwords.postMessage(m);
      const seen = e => e.isConnected && !e.disabled && e.getClientRects().length > 0 && getComputedStyle(e).visibility === 'visible';
      const isInput = e => e instanceof HTMLInputElement, isPass = e => isInput(e) && e.type === 'password';
      const isText = e => isInput(e) && ['text', 'email', 'tel'].includes(e.type), hint = e => e.getAttribute('autocomplete') || '';
      const isNew = e => /new-password/.test(hint(e)), area = e => e.form || e.getRootNode();
      const inputs = s => [...s.querySelectorAll('input')].filter(seen);
      const nameFor = p => { const l = inputs(area(p)); return l.find(e => isText(e) && /username/.test(hint(e))) || l.slice(0, l.indexOf(p)).reverse().find(isText) };
      const isName = e => isText(e) && (inputs(area(e)).some(p => isPass(p) && !isNew(p) && nameFor(p) === e) || /username|webauthn/.test(hint(e))
        || /user.?name|login|sign.?in|identif/i.test(e.name + ' ' + e.id) || (e.type === 'email' && /log.?in|sign.?in|auth|account|sso/i.test(location.pathname + ' ' + (e.form?.getAttribute('action') || ''))));
      let field = null, waiting = null, filling = false;

      const show = ev => {
        const e = ev.composedPath()[0]; if (!ev.isTrusted || filling) return;
        if ((isPass(e) && !isNew(e)) || isName(e)) { field = e; const r = e.getBoundingClientRect(); send({ op: 'focus', x: r.x, y: r.y, width: r.width, height: r.height }) }
      };
      const hide = () => { if (field && !filling) send({ op: 'hide' }) };
      addEventListener('focusin', show, true); addEventListener('click', show, true);
      for (const n of ['focusout', 'scroll', 'pagehide', 'resize']) addEventListener(n, hide, true);
      addEventListener('input', e => { if (e.isTrusted) hide() }, true);

      const submitted = from => {
        let s = from.closest?.('form') || from.form || from.getRootNode(), l = inputs(s).filter(e => isPass(e) && e.value);
        if (l.length) {
          const p = l.find(isNew) || (l.length === 3 ? l[1] : l.length === 2 && l[0].value !== l[1].value ? l[1] : l[0]);
          waiting = p;
          const user = nameFor(l[0]) || [...s.querySelectorAll('input')].find(e => !isPass(e) && /username/.test(hint(e)));
          send({ op: 'login', user: user?.value || '', password: p.value });
        } else { const n = inputs(s).find(e => isName(e) && e.value); if (n) send({ op: 'name', user: n.value }) }
      };
      addEventListener('submit', e => submitted(e.target), true);
      addEventListener('keydown', e => { const t = e.composedPath()[0]; if (e.isTrusted && e.key === 'Enter' && isInput(t)) submitted(t) }, true);
      addEventListener('click', e => { const b = e.isTrusted && e.composedPath()[0].closest?.('button, input[type=submit], input[type=button], [role=button]'); if (b) submitted(b) }, true);
      globalThis.parabolaWaiting = () => !!(waiting && seen(waiting)) || inputs(document).some(isPass);

      globalThis.parabolaFill = (user, password, site) => {
        if (location.origin !== site || !field || !seen(field)) return false;
        const put = (e, v) => {
          if (!e || e.readOnly) return; e.focus();
          Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(e, v);
          e.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertReplacementText', data: v })); e.dispatchEvent(new Event('change', { bubbles: true }));
        };
        filling = true;
        try {
          const p = isPass(field) ? field : inputs(area(field)).find(e => isPass(e) && !isNew(e));
          if (user) put(p ? nameFor(p) : field, user);
          if (p) put(p, password);
        } finally { filling = false }
        return true;
      };
    })();
    """#
}

/// Saved logins, listed under the field being filled in.
final class FillMenu: FlippedView {
    private var rows: [Row] = [], picked: Int?, choose: (Login) -> Void = { _ in }
    private lazy var manage = Row(symbol("key", 12), "Manage Passwords…", "") { [unowned self] in hide(); managePasswords() }
    var managePasswords: () -> Void = {}
    override init(frame: NSRect) { super.init(frame: frame); dress(self, radius: 10); isHidden = true }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ logins: [Login], at field: NSRect, in page: NSRect, choose: @escaping (Login) -> Void) {
        subviews.forEach { $0.removeFromSuperview() }
        rows = logins.map { l in
            Row(URL(string: l.site).flatMap(Favicons.cached) ?? globe, l.user.isEmpty ? "No user name" : l.user, l.host) { [unowned self] in hide(); choose(l) }
        } + [manage]
        picked = nil
        let w = min(max(280, field.width), 380), h = CGFloat(rows.count) * 34 + 8
        for (i, r) in rows.enumerated() { r.picked = false; r.frame = NSRect(x: 4, y: 4 + CGFloat(i) * 34, width: w - 8, height: 34); addSubview(r) }
        let below = field.maxY + 4 + h <= page.maxY
        frame = NSRect(x: max(page.minX + 4, min(field.minX, page.maxX - w - 4)), y: max(page.minY, below ? field.maxY + 4 : field.minY - 4 - h), width: w, height: h)
        isHidden = false
    }
    func hide() { isHidden = true }

    /// ↓, ↑, Return and Escape while the list is up. Returns true if the key was used.
    func handle(_ e: NSEvent) -> Bool {
        guard !isHidden, e.modifierFlags.intersection(Shortcut.mask).isEmpty else { return false }
        switch e.keyCode {
        case 125, 126:
            let by = e.keyCode == 125 ? 1 : -1
            picked = picked.map { ($0 + by + rows.count) % rows.count } ?? (by > 0 ? 0 : rows.count - 1)
            for (i, r) in rows.enumerated() { r.picked = i == picked }
        case 36, 76: guard let picked else { return false }; rows[picked].run()
        case 53: hide()
        default: return false
        }
        return true
    }

    private final class Row: HoverView {
        let run: () -> Void
        var picked = false { didSet { hoverChanged() } }
        private let icon = NSImageView(), name: NSTextField, site: NSTextField
        init(_ image: NSImage?, _ name: String, _ site: String, run: @escaping () -> Void) {
            self.run = run; self.name = label(name, .systemFont(ofSize: 13), Style.bright); self.site = label(site, .systemFont(ofSize: 12), Style.dim)
            super.init(frame: .zero)
            wantsLayer = true; layer?.cornerRadius = 6; layer?.cornerCurve = .continuous
            icon.image = image; icon.contentTintColor = Style.dim; icon.imageScaling = .scaleProportionallyUpOrDown
            self.site.alignment = .right
            [icon, self.name, self.site].forEach(addSubview)
            setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(site.isEmpty ? name : "\(name), \(site)")
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() {
            super.layout()
            let s = min(ceil(site.intrinsicContentSize.width) + 4, bounds.width * 0.5)
            icon.frame = NSRect(x: 9, y: 9, width: 16, height: 16); site.frame = NSRect(x: bounds.width - s - 10, y: 9, width: s, height: 16)
            name.frame = NSRect(x: 34, y: 8.5, width: site.frame.minX - 8 - 34, height: 17)
        }
        override func hoverChanged() { layer?.backgroundColor = hovering || picked ? Style.hover.cgColor : nil }
        override func hitTest(_ p: NSPoint) -> NSView? { frame.contains(p) ? self : nil }
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { run() } }
        override func accessibilityPerformPress() -> Bool { run(); return true }
    }
}

/// "Save password?" in the page's top right corner. It belongs to one tab and only shows there.
final class SaveCard: FlippedView {
    enum Answer { case save, never, notNow }
    private let icon = NSImageView(), title = label("", .systemFont(ofSize: 13, weight: .semibold), Style.bright), user = label("", .systemFont(ofSize: 13), Style.dim)
    private var answer: (Answer) -> Void = { _ in }
    private weak var tab: Tab?
    private lazy var buttons = [("Never", Answer.never), ("Not Now", .notNow), ("Save", .save)].map { t, a in
        let b = NSButton(title: t, target: self, action: #selector(press(_:))); b.bezelStyle = .rounded; b.refusesFirstResponder = true
        b.tag = a == .never ? 0 : a == .notNow ? 1 : 2; if a == .save { b.bezelColor = .controlAccentColor }
        return b
    }
    override init(frame: NSRect) {
        super.init(frame: frame); dress(self, radius: 12); isHidden = true
        icon.image = symbol("key.fill", 14); icon.contentTintColor = Style.title
        ([icon, title, user] + buttons).forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) {}
    func place(in page: NSRect) {
        let w: CGFloat = 340
        frame = NSRect(x: page.maxX - w - 16, y: page.minY + 16, width: w, height: 112)
        icon.frame = NSRect(x: 16, y: 17, width: 20, height: 20)
        title.frame = NSRect(x: 44, y: 16, width: w - 60, height: 17); user.frame = NSRect(x: 44, y: 37, width: w - 60, height: 17)
        var x = w - 12
        for b in buttons.reversed() { let bw = max(76, ceil(b.intrinsicContentSize.width)); x -= bw; b.frame = NSRect(x: x, y: 70, width: bw, height: 28); x -= 4 }
    }
    func offer(host: String, user name: String, update: Bool, tab: Tab?, shown: Tab?, answer: @escaping (Answer) -> Void) {
        title.stringValue = update ? "Update password for \(host)?" : "Save password for \(host)?"
        user.stringValue = name.isEmpty ? "No user name" : name
        buttons[2].title = update ? "Update" : "Save"; buttons[0].isHidden = update
        self.tab = tab; self.answer = answer
        tabChanged(to: shown); superview?.needsLayout = true
    }
    func tabChanged(to t: Tab?) { isHidden = tab == nil || tab !== t }
    @objc private func press(_ b: NSButton) { isHidden = true; tab = nil; let a = answer; answer = { _ in }; a([.never, .notNow, .save][b.tag]) }
}
