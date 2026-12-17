import Foundation

/// A link whose address is broken only by junk after its site's name opens that site, instead of Chromium's blank
/// `about:blank#blocked` page.
///
/// Forum posts write a link typed as "site.test\" as `href="http://www.site.test%5C"`: an escaped backslash in the
/// host, which makes the whole address invalid. Chromium (Chrome 157 too, measured with a real click) turns a click on an
/// invalid address into `about:blank#blocked`, and the address the page gave is gone by the time the engine hears of
/// the navigation. So a main-world script repairs the link in the page as it's clicked (left, middle, ⌘-click,
/// right-click for its menu): it runs first (a capture listener on the window, added at document start), before the
/// page's own handlers and the link's default action, which read the repaired `href`.
///
/// A person's click (`event.isTrusted`) is looked for along its whole path, into shadow roots. A click a script dispatches
/// (a page clicking its own link from a card's handler, a keyboard-link extension) is repaired only when it lands on the
/// link itself: two property reads, so a page that clicks by script thousands of times pays almost nothing (measured: the
/// path search on every click cost 1.1 Speedometer points on the M4, an empty listener in its place nothing).
///
/// Only a written-out `http(s)://` address that the browser can't parse is touched, and only when what follows the
/// site's name in its host is junk: escapes and characters a host can't have, no letters or digits (`%5C`, `%22`, a
/// space, `")`). The site's name must have a dot, and the repaired address must parse. Any other link is left as the
/// page wrote it.
public enum BrokenLinkRepair {
  public static let userScript = UserScript(name: "dew-broken-link-repair", source: source, injectionTime: .documentStart,
                                            allFrames: true)

  /// `(href, base) -> repaired address or null`, without the page: `new URL` tells what the browser can parse.
  static let repairFunction = #"""
  function (raw, base) {
    if (typeof raw !== 'string') return null;
    const m = /^\s*(https?:\/\/)([^\/?#]*)([\s\S]*)$/i.exec(raw);
    if (!m) return null;
    try { new URL(raw, base); return null; } catch (e) {}
    const authority = m[2];
    const cut = authority.search(/[^A-Za-z0-9\-._~:@\[\]\u0080-￿]/);
    if (cut <= 0) return null;
    let tail;
    try { tail = decodeURIComponent(authority.slice(cut)); } catch (e) { return null; }
    if (/[\p{L}\p{N}]/u.test(tail)) return null;
    const host = authority.slice(0, cut);
    if (!/[^.]\.[^.]/.test(host)) return null;
    try { return new URL(m[1] + host + m[3]).href; } catch (e) { return null; }
  }
  """#

  static let source = """
  (() => {
    if (window.__dewBrokenLinkRepair) return;
    try { Object.defineProperty(window, '__dewBrokenLinkRepair', { value: true }); } catch (e) { return; }
    const repair = \(repairFunction);
    const fix = (event) => {
      // A script's click: only the link it was dispatched on, without building the event's path or allocating an array
      // (Speedometer's suites click thousands of times).
      if (!event.isTrusted) {
        const t = event.target;
        if (!t || (t.localName !== 'a' && t.localName !== 'area') || !t.getAttribute) return;
        const href = t.getAttribute('href');
        if (!href) return;
        const c0 = href.charCodeAt(0);
        if (c0 !== 104 && c0 !== 72 && c0 > 32 && c0 < 128) return;
        const fixed = repair(href, t.baseURI);
        if (fixed) { try { t.setAttribute('href', fixed); } catch (e) {} }
        return;
      }
      const path = event.composedPath ? event.composedPath() : [event.target];
      for (const node of path) {
        if (!node || (node.localName !== 'a' && node.localName !== 'area') || !node.getAttribute) continue;
        const href = node.getAttribute('href');
        if (href === null) continue;
        if (!href) return;
        const c0 = href.charCodeAt(0);
        if (c0 !== 104 && c0 !== 72 && c0 > 32 && c0 < 128) return;
        const fixed = repair(href, node.baseURI);
        if (fixed) { try { node.setAttribute('href', fixed); } catch (e) {} }
        return;
      }
    };
    for (const type of ['click', 'auxclick', 'contextmenu']) { window.addEventListener(type, fix, true); }
  })();
  """
}
