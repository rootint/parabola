import AppKit
import WebKit

/// Shift-clicking a link opens it in a card on top of the page.
final class Peek: NSObject, WKScriptMessageHandler {
    static let shared = Peek()
    static let world = WKContentWorld.world(name: "peek")

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        if let view = m.webView, let s = m.body as? String, let u = URL(string: s) { (view.navigationDelegate as? Browser)?.peek(u, from: view) }
    }

    /// Catches the click before the site does. Sites that open links with their own code would otherwise replace the page.
    static let script = WKUserScript(source: #"""
    (() => {
      if (globalThis.parabolaPeek) return;
      globalThis.parabolaPeek = true;
      const link = e => {
        if (!e.isTrusted || !e.shiftKey || e.metaKey || e.ctrlKey || e.altKey || e.button) return null;
        const a = e.composedPath().find(n => n instanceof HTMLAnchorElement || n instanceof HTMLAreaElement);
        return a && /^https?:$/.test(a.protocol) && !a.hasAttribute('download') && !a.isContentEditable ? a : null;
      };
      for (const n of ['pointerdown', 'pointerup', 'mouseup']) addEventListener(n, e => { if (link(e)) e.stopImmediatePropagation(); }, true);
      addEventListener('mousedown', e => { if (link(e)) { e.preventDefault(); e.stopImmediatePropagation(); } }, true);      // or Shift would select text
      addEventListener('click', e => {
        const a = link(e);
        if (a) { e.preventDefault(); e.stopImmediatePropagation(); webkit.messageHandlers.peek.postMessage(a.href); }
      }, true);
    })();
    """#, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
}

/// The darkened page around the card. A click on it closes the card.
final class PeekShade: FlippedView {
    var clicked: () -> Void = {}
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.backgroundColor = NSColor(white: 0, alpha: 0.45).cgColor; layer?.cornerRadius = Style.contentRadius; layer?.cornerCurve = .continuous
        isHidden = true
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel("Close Peek")
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) { clicked() }
    override func scrollWheel(with event: NSEvent) {}
    override func accessibilityPerformPress() -> Bool { clicked(); return true }
}

extension WKWebView {
    /// Pages keep following the pointer even under other views. Private, and skipped if it ever goes away.
    func ignorePointer(_ on: Bool) {
        let s = NSSelectorFromString("_setIgnoresMouseMoveEvents:")
        guard responds(to: s), let m = method(for: s) else { return }
        unsafeBitCast(m, to: (@convention(c) (AnyObject, Selector, Bool) -> Void).self)(self, s, on)
    }
}
