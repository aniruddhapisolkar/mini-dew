import Foundation

/// What a page says about its language, read for the translator's offer: its visible prose by block, the language it
/// declares and whether it asks not to be translated. Read in the page's main world by `script` (the renderer helper's
/// `kLangSampleScript` is the same script, kept equal by `make lint`), without a DevTools session.
public struct PageLanguageSample: Equatable, Sendable, Decodable {
  /// Visible prose, one string per block (a paragraph, list item, cell, heading, link…), in page order, about 4000
  /// characters in all. Left out: code (`pre`, `code`, `kbd`, `samp`, `textarea`), text that isn't shown, and the
  /// page's own "don't translate" parts below `<body>` (`translate="no"`, `class="notranslate"`).
  public var blocks: [String]
  /// `<html lang>`, as written.
  public var lang: String?
  /// `<meta http-equiv="content-language">`, as written (the HTTP header isn't visible to the page).
  public var contentLanguage: String?
  /// The page asks not to be translated: `<meta name="google" content="notranslate">`, or `translate="no"` or
  /// `class="notranslate"` on `<html>` or `<body>`.
  public var noTranslate: Bool

  public init(blocks: [String], lang: String? = nil, contentLanguage: String? = nil, noTranslate: Bool = false) {
    self.blocks = blocks
    self.lang = lang
    self.contentLanguage = contentLanguage
    self.noTranslate = noTranslate
  }

  /// The sample from `script`'s answer (a JSON string).
  public static func decode(_ json: String) -> PageLanguageSample? {
    guard let data = json.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(PageLanguageSample.self, from: data)
  }

  /// Returns the sample as a JSON string, or null when it can't be read. Elements that are code, aren't shown
  /// (`checkVisibility()`) or are the page's own "don't translate" parts are passed over whole, subtree and all, except
  /// a `display: contents` wrapper, which draws no box of its own while its children show: only it is passed over; a text
  /// node is read only up to what's left of the budget, and the walk visits at most 30,000 nodes (a page whose first
  /// ones are hidden or code, such as a huge menu or a long log, is cut short; the budget usually ends it long before).
  public static let script = """
  (function(){
    try {
      const de = document.documentElement, body = document.body;
      const no = n => !!n && (n.getAttribute('translate') || '').trim().toLowerCase() === 'no';
      const marked = n => !!n && !!n.classList && n.classList.contains('notranslate');
      let contentLanguage = null, noTranslate = no(de) || no(body) || marked(de) || marked(body);
      if (document.head) {
        for (const m of document.head.children) {
          if (m.tagName !== 'META') continue;
          const value = (m.getAttribute('content') ?? m.getAttribute('value') ?? '').trim().toLowerCase();
          if ((m.getAttribute('name') || '').toLowerCase() === 'google' && value === 'notranslate') noTranslate = true;
          if (contentLanguage === null && (m.getAttribute('http-equiv') || '').toLowerCase() === 'content-language') {
            contentLanguage = m.getAttribute('content');
          }
        }
      }
      const CODE = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'SVG', 'PRE', 'CODE', 'KBD', 'SAMP', 'TEXTAREA']);
      const BLOCK = 'p,li,td,th,dd,dt,blockquote,h1,h2,h3,h4,h5,h6,figcaption,caption,summary,label,button,a,article,' +
        'section,nav,header,footer,aside,main,div,form,body';
      // `display: contents` draws no box (checkVisibility() is false) while its children and text show.
      const boxless = el => getComputedStyle(el).display === 'contents';
      const blocks = new Map();
      let left = 4000, visited = 0;
      if (body) {
        const w = document.createTreeWalker(body, 5, {
          acceptNode(n) {
            visited++;
            if (n.nodeType !== 1) return 1;
            if (CODE.has(n.nodeName.toUpperCase()) || marked(n) || no(n)) return 2;
            if (n.checkVisibility && !n.checkVisibility()) return boxless(n) ? 3 : 2;
            return 3;
          }
        });
        let n;
        while (left > 0 && visited < 30000 && (n = w.nextNode())) {
          const el = n.parentElement;
          let s = n.nodeValue;
          if (s.length > left + 200) s = s.slice(0, left + 200);
          s = s.trim().slice(0, left);
          if (!s || !el) continue;
          if (el.checkVisibility && !el.checkVisibility({visibilityProperty: true}) &&
              !(boxless(el) && getComputedStyle(el).visibility !== 'hidden')) continue;
          const b = el.closest(BLOCK) || el;
          blocks.set(b, (blocks.get(b) || '') + s + ' ');
          left -= s.length + 1;
        }
      }
      return JSON.stringify({blocks: [...blocks.values()].map(s => s.trim()), lang: de ? de.getAttribute('lang') : null,
                             contentLanguage, noTranslate});
    } catch (e) {
      return null;
    }
  })()
  """
}
