import WebKit

/// Find on page, done in a script world the page can't see. WebKit's own search gives no match count and leaves its highlight behind.
enum Find {
    static let world = WKContentWorld.world(name: "find")
    /// Posted with a web view when its page changed and was searched again; `userInfo` has the new "at" and "of".
    static let changed = Notification.Name("ParabolaFindChanged")
    /// `step` 0 starts at the first match on screen; 1 and -1 move. An empty query clears everything. Returns [current, total], or nothing if a newer search took over.
    static let script = #"""
    const names = ['parabola-find', 'parabola-find-now'], run = window.pfRun = (window.pfRun ?? 0) + 1;
    // WebKit repaints when a range joins or leaves a highlight, but not when a whole highlight is swapped or removed. So these two stay, and only their ranges change.
    const marks = window.pfMarks ??= names.map((n, i) => { const h = new Highlight(); h.priority = i; return h; });
    names.forEach((n, i) => { if (CSS.highlights.get(n) !== marks[i]) CSS.highlights.set(n, marks[i]); });
    const fill = (h, ranges) => { const want = new Set(ranges); for (const r of [...h]) if (!want.has(r)) h.delete(r); for (const r of want) if (!h.has(r)) h.add(r); };
    // It also never colors text that can't be selected, so matches are made selectable while they are marked.
    const freed = window.pfFreed ??= new Map();
    const free = ranges => {
      const want = new Set();
      for (const r of ranges) for (const n of [r.startContainer, r.endContainer]) if (n.parentElement) want.add(n.parentElement);
      for (const [e, old] of freed) if (!want.has(e)) { freed.delete(e); if (old.none) e.removeAttribute('style'); else e.style.setProperty('-webkit-user-select', old.value, old.priority); }
      const fixed = [...want].filter(e => e.style && !freed.has(e) && getComputedStyle(e).webkitUserSelect === 'none');
      for (const e of fixed) {
        freed.set(e, { none: !e.getAttribute('style'), value: e.style.getPropertyValue('-webkit-user-select'), priority: e.style.getPropertyPriority('-webkit-user-select') });
        e.style.setProperty('-webkit-user-select', 'text', 'important');
      }
    };
    const unmark = () => { marks.forEach(h => fill(h, [])); free([]); };
    const stop = s => { if (s) { clearTimeout(s.soon); s.watch.disconnect(); removeEventListener('scroll', s.scrolled, true); } };
    if (!q.trim()) {
      stop(window.pf); unmark();
      window.pf = null; return [0, 0];
    }
    const inline = /^(A|ABBR|B|BDI|BDO|CITE|CODE|DEL|DFN|EM|FONT|I|INS|KBD|LABEL|MARK|Q|S|SAMP|SMALL|SPAN|STRONG|SUB|SUP|TIME|U|VAR)$/, skip = /^(SCRIPT|STYLE|NOSCRIPT|TEXTAREA|TITLE|TEMPLATE)$/;

    // Reads the page in short turns, so it stays responsive and a newer search can take over. Styles are only looked up for text that matches, which is what's slow.
    const collect = async stale => {
      const re = new RegExp(q.trim().replace(/[.*+?^${}()|[\]\\\/]/g, '\\$&').replace(/\s+/g, '\\s+'), 'giu');
      const out = [], roots = new Set([document]), seen = new Map(), guess = new Map(), real = new Map();
      const visible = e => { if (!seen.has(e)) seen.set(e, e.checkVisibility({visibilityProperty: true})); return seen.get(e); };
      const isInline = e => inline.test(e.tagName);
      const near = e => { if (!guess.has(e)) guess.set(e, e.parentElement && isInline(e) ? near(e.parentElement) : e); return guess.get(e); };
      const block = e => { if (!real.has(e)) real.set(e, e.parentElement && getComputedStyle(e).display.startsWith('inline') ? block(e.parentElement) : e); return real.get(e); };
      let nodes = [], text = '', current = null, turn = performance.now();
      const flush = () => {
        let i = 0, base = 0;
        for (const m of text.matchAll(re)) {
          if (out.length >= 5000) break;
          const end = m.index + m[0].length;
          while (m.index >= base + nodes[i].length) base += nodes[i++].length;
          let j = i, b = base;
          while (end > b + nodes[j].length) b += nodes[j++].length;
          const used = nodes.slice(i, j + 1), home = i === j ? null : block(nodes[i].parentElement);
          if (!used.every(n => visible(n.parentElement) && (!home || block(n.parentElement) === home))) continue;
          const r = document.createRange();
          r.setStart(nodes[i], m.index - base); r.setEnd(nodes[j], end - b); out.push(r);
        }
        nodes = []; text = '';
      };
      const stack = [document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT)];
      while (stack.length && out.length < 5000) {
        const n = stack.at(-1).nextNode();
        if (!n) { flush(); current = null; stack.pop(); continue; }
        if (n.nodeType === 1) {
          if (n.shadowRoot) { flush(); current = null; roots.add(n.shadowRoot); stack.push(document.createTreeWalker(n.shadowRoot, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT)); }
          else if (n.tagName === 'BR') { flush(); current = null; }
        } else if (n.length) {
          const p = n.parentElement;
          if (p && skip.test(p.tagName)) continue;
          const b = p ? near(p) : n.parentNode;
          if (b !== current) { flush(); current = b; }
          if (p) { nodes.push(n); text += n.data; }
        }
        if (performance.now() - turn > 12) { await new Promise(f => { const c = new MessageChannel(); c.port1.onmessage = f; c.port2.postMessage(0); }); if (stale()) return null; turn = performance.now(); }
      }
      flush();
      return { out: out.filter(r => r.startContainer.isConnected && r.endContainer.isConnected), roots };
    };

    // Coloring thousands of matches is slow, so only those around the visible part get it, and more as the page scrolls.
    const draw = (s, fresh) => {
      if (!s.ranges.length) return unmark();
      fill(marks[1], [s.ranges[s.i]]);
      const n = s.ranges.length, at = n <= 1000 ? 0 : Math.max(0, s.ranges.findIndex(r => r.getBoundingClientRect().bottom > 0));
      if (!fresh && (n <= 1000 || at >= s.from + (s.from && 100) && at + 300 < s.to || s.to === n && at >= s.from + 100)) return;
      s.from = n <= 1000 ? 0 : Math.max(0, at - 300); s.to = Math.min(n, s.from + 1000);
      const some = s.ranges.slice(s.from, s.to);
      free([...some, s.ranges[s.i]]); fill(marks[0], some);
    };
    const take = (s, r) => { s.ranges = r.out; s.roots = r.roots; s.dirty = false; for (const x of s.roots) s.watch.observe(x === document ? document.body : x, {childList: true, subtree: true, characterData: true}); };
    const refresh = async s => {
      clearTimeout(s.soon); s.soon = 0;
      const was = s.ranges[s.i], node = was?.startContainer, at = was?.startOffset, t = performance.now(), r = await collect(() => window.pf !== s);
      if (!r || window.pf !== s) return;
      s.last = performance.now(); s.cost = s.last - t; take(s, r);
      const same = s.ranges.findIndex(x => x.startContainer === node && x.startOffset === at);
      s.i = same >= 0 ? same : Math.max(0, Math.min(s.i, s.ranges.length - 1));
      draw(s, true);
      window.webkit?.messageHandlers?.find?.postMessage([s.ranges.length ? s.i + 1 : 0, s.ranges.length]);
    };

    let s = window.pf, fresh = false;
    if (s && s.q === q) { if (s.dirty) await refresh(s); }
    else {
      const t = performance.now(), r = await collect(() => window.pfRun !== run);
      if (!r || window.pfRun !== run) return null;
      stop(window.pf);
      const mine = s = window.pf = { q, i: 0, cost: performance.now() - t, last: performance.now() };
      // The page changed: search it again right away, but not more often than it can take.
      s.watch = new MutationObserver(() => { mine.dirty = true; if (!mine.soon) mine.soon = setTimeout(() => refresh(mine), Math.max(0, mine.last + Math.max(50, mine.cost * 5) - performance.now())); });
      mine.scrolled = () => { mine.moving ??= setTimeout(() => { mine.moving = null; if (window.pf === mine && mine.ranges.length > 1000) draw(mine); }, 60); };
      addEventListener('scroll', mine.scrolled, {capture: true, passive: true});
      take(s, r); fresh = true;
      s.i = Math.max(0, s.ranges.findIndex(r => r.getBoundingClientRect().bottom > 0)); step = 0;
    }
    if (window.pfRun !== run) return null;
    const n = s.ranges.length;
    if (n) s.i = (Math.min(s.i, n - 1) + step + n) % n;
    if (!n) { unmark(); return [0, 0]; }
    draw(s, fresh);
    const now = s.ranges[s.i], off = () => {
      const r = now.getBoundingClientRect(); if (r.top < 60 || r.bottom > innerHeight - 20 || r.left < 0 || r.right > innerWidth) return true;
      const e = now.startContainer.parentElement, hit = e.getRootNode().elementFromPoint((r.left + r.right) / 2, (r.top + r.bottom) / 2);
      return hit && !hit.contains(e) && !e.contains(hit);      // under a bar of the site's own
    };
    if (off()) now.startContainer.parentElement.scrollIntoView({block: 'center', inline: 'nearest', behavior: 'instant'});
    if (off()) scrollBy({top: now.getBoundingClientRect().top - innerHeight / 2, behavior: 'instant'});
    draw(s);
    return [s.i + 1, n];
    """#

    /// The colors. As a style sheet of the browser's own they reach every part of a page, and sites can't remove them. Private; without it nothing is colored.
    static func addColors(to c: WKUserContentController) {
        typealias Make = @convention(c) (AnyObject, Selector, NSString, Bool) -> Unmanaged<AnyObject>
        let make = NSSelectorFromString("initWithSource:forMainFrameOnly:"), add = NSSelectorFromString("_addUserStyleSheet:")
        guard let k = NSClassFromString("_WKUserStyleSheet") as? NSObject.Type, c.responds(to: add), let m = class_getMethodImplementation(k, make), k.instancesRespond(to: make),
              let raw = (k as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() else { return }
        let css = "::highlight(parabola-find){background-color:#ffe066;color:#000}::highlight(parabola-find-now){background-color:#ff9632;color:#000}"
        c.perform(add, with: unsafeBitCast(m, to: Make.self)(raw, make, css as NSString, false).takeUnretainedValue())
    }

    static func run(_ q: String, step: Int, in page: WKWebView, done: @escaping (Int, Int) -> Void) {
        page.callAsyncJavaScript(script, arguments: ["q": q, "step": step], in: nil, in: world) { r in
            if case .success(let v) = r, let a = v as? [Int], a.count == 2 { done(a[0], a[1]) } else if case .failure = r { done(0, 0) }
        }
    }
}

/// Hears from pages that were searched again because they changed.
final class FindListener: NSObject, WKScriptMessageHandler {
    static let shared = FindListener()
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        if let v = m.webView, let a = m.body as? [Int], a.count == 2 { NotificationCenter.default.post(name: Find.changed, object: v, userInfo: ["at": a[0], "of": a[1]]) }
    }
}
