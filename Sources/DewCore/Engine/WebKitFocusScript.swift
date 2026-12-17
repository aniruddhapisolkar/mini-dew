import Foundation

/// A WebKit page's editable focus (`BrowserState.isEditableFocused`), as a Chromium page reports it from its renderer
/// (`OnFocusedNodeChanged` in the helper): the keyboard pipeline holds Dew's single-key shortcuts back while a field
/// has it, so typing D into a sign-in field types a D instead of closing the page.
///
/// Run in every frame, in Dew's own content world. Each frame's document says whether its focused element is editable,
/// with a key of its own, when that changes: an input that takes text (text, search, email, password, url, tel, number:
/// Blink's text fields), a textarea, a select, anything contenteditable or with the role "textbox", inside an open
/// shadow root too. A frame element itself isn't editable: the frame's own document says what has its focus. Checked on
/// focus moves (a field losing it is checked once the focus settled; a move inside an open shadow root is heard on that
/// root), and again after a key or a click (a focused field taken out of the document fires no event). A document going
/// away (`pagehide`) says it has none; one back from the back/forward cache says what it has again (its commit started
/// the page's frames over). A closed shadow root's field shows as its host, not editable: those miss, as nothing
/// outside the root can see in.
public enum WebKitFocusScript {
  /// Input types Blink counts as text fields (`InputType::IsTextField`).
  private static let textFieldTypes = ["text", "search", "email", "password", "url", "tel", "number"]

  /// The watcher, posting `{"f": <frame key>, "e": <editable>}` (JSON) to the message handler `handler`.
  public static func source(handler: String) -> String {
    let types = textFieldTypes.map { "'\($0)'" }.joined(separator: ", ")
    return """
    (() => {
      const handlers = (window.webkit && window.webkit.messageHandlers) || {};
      const key = Math.random().toString(36).slice(2) + Date.now().toString(36);
      const text = new Set([\(types)]);
      // A focus move inside one shadow root stops at that root (its target and related target are both the host
      // outside it): each open root the focus went into is listened to as well.
      const roots = new WeakSet();
      const deepActive = () => {
        let a = document.activeElement;
        while (a && a.shadowRoot && a.shadowRoot.activeElement) {
          if (!roots.has(a.shadowRoot)) { roots.add(a.shadowRoot); listen(a.shadowRoot); }
          a = a.shadowRoot.activeElement;
        }
        return a;
      };
      const editable = el => !!el && el.nodeType === 1 && (el.isContentEditable || el instanceof HTMLTextAreaElement ||
        el instanceof HTMLSelectElement || (el instanceof HTMLInputElement && text.has(el.type)) ||
        String(el.getAttribute('role') || '').toLowerCase() === 'textbox');
      let said = false;
      const say = now => {
        said = now;
        try { handlers['\(handler)'] && handlers['\(handler)'].postMessage(JSON.stringify({ f: key, e: now })); } catch (e) {}
      };
      const check = () => { const now = editable(deepActive()); if (now !== said) say(now); };
      const later = () => setTimeout(check, 0);
      function listen(target) {
        target.addEventListener('focusin', check, true);
        target.addEventListener('focusout', later, true);
      }
      listen(document);
      for (const t of ['keyup', 'pointerup']) document.addEventListener(t, later, true);
      window.addEventListener('pagehide', () => { if (said) say(false); }, true);
      window.addEventListener('pageshow', e => { if (e.persisted) { said = false; check(); } }, true);
    })();
    """
  }
}
