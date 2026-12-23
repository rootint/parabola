import AppKit
import WebKit

/// Links that belong to another app, such as tg: for Telegram.
enum Apps {
    /// Replaced in tests.
    static var launch: (URL) -> Void = { NSWorkspace.shared.open($0) }

    static func owns(_ u: URL) -> Bool {
        guard let s = u.scheme?.lowercased(), u.kind == "web", s != "webkit-extension" else { return false }
        return !WKWebView.handlesURLScheme(s)
    }
    /// The app that opens it, unless there is none or it's Parabola.
    static func name(for u: URL) -> String? {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: u), Bundle(url: app)?.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        return FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }
}

extension Browser {
    /// A page wants to open another app. Pages can do this without a click, so it always asks, except for a clicked email or phone link.
    func openApp(_ url: URL, from view: WKWebView, _ action: WKNavigationAction) {
        let clicked = action.navigationType == .linkActivated
        if clicked, let s = url.scheme?.lowercased(), ["mailto", "tel", "facetime"].contains(s) { return Apps.launch(url) }
        // Some pages try several ways at once: one question is enough.
        guard let w = view.window, w.attachedSheet == nil else { return }
        if !clicked, let r = refused, r.view == ObjectIdentifier(view), r.page == view.url { return }
        // WebKit can leave this empty, although Swift is told it never does.
        let origin = (action.value(forKey: "sourceFrame") as? WKFrameInfo)?.securityOrigin.host ?? ""
        let site = origin.isEmpty ? view.url?.shortHost ?? "This page" : origin
        let a = NSAlert()
        guard let app = Apps.name(for: url) else {
            guard clicked else { return }
            a.messageText = "No app can open this link"
            a.informativeText = "It starts with “\(url.scheme ?? ""):”, and no app on this Mac opens those."
            return a.beginSheetModal(for: w)
        }
        a.messageText = "Open \(app)?"; a.informativeText = "\(site) wants to open this link in \(app)."
        a.addButton(withTitle: "Open"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: w) { [weak self, weak view] in
            if $0 == .alertFirstButtonReturn { Apps.launch(url) }
            // Until the page changes, only a click asks again.
            if let view { self?.refused = (ObjectIdentifier(view), view.url) }
        }
    }
}
