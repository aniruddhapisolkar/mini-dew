import Foundation

/// A selection's item in a page's context menu, with the selection's own items (after Copy), as in Chrome: "Go to
/// <address>" when the selection is one the address bar would open (`SearchNavigation.address`), else "Search <engine>
/// for “<selection>”", never both. The engine leaves out Chrome's own (`kRemovedMenuIds`): they open a Chrome tab, and
/// its search is Chrome's engine. These search the person's engine (`searchEngine`) and open in a page of Dew's.
extension TabRuntime {
  static let selectionContextMenuKey = "selection"
  static let selectionSearchID = "selection.search"
  static let selectionGoToID = "selection.goTo"

  /// The selection's item and the address it opens: none for a selection of only spaces, and, as in Chrome, none for an
  /// address that isn't a web page's (`mailto:`, a file) or that is the right-clicked link itself.
  static func selectionItem(_ context: ContextMenuContext, engine: SearchEngine) -> (action: ContextMenuAction, url: URL)? {
    guard let selection = context.selectionText.map(SelectionSearch.oneLine), !selection.isEmpty else { return nil }
    if let address = SearchNavigation.address(for: selection) {
      guard SelectionSearch.isWebAddress(address), !SelectionSearch.sameAddress(address, context.linkURL) else { return nil }
      return (ContextMenuAction(id: selectionGoToID, title: SelectionSearch.goToTitle(for: selection), placement: .selection), address)
    }
    guard let url = SelectionSearch.url(for: selection, engine: engine) else { return nil }
    return (ContextMenuAction(id: selectionSearchID, title: SelectionSearch.title(for: selection, engine: engine), placement: .selection), url)
  }

  func installSelectionContextMenu() {
    // Pointer action: selection-right-click
    contextMenuProviders[Self.selectionContextMenuKey] = PageContextMenuProvider(
      items: { [weak self] _, context in
        Self.selectionItem(context, engine: self?.searchEngine?() ?? .google).map { [$0.action] } ?? []
      },
      perform: { [weak self] id, tab, context in
        guard let self, let item = Self.selectionItem(context, engine: self.searchEngine?() ?? .google), item.action.id == id else { return }
        // A subpage of the page, switched to: Chrome opens it in a new tab in front.
        self.openPage(item.url, from: tab, as: .subpage, foreground: true)
      })
  }
}

/// The selection as "Search <engine> for" and "Go to" show and open it.
public enum SelectionSearch {
  /// Chrome's longest selection in the menu (`kMaxSelectionTextLength`).
  static let maxLength = 50

  /// The selection on one line: runs of spaces, tabs and line breaks as one space, none at the ends.
  public static func oneLine(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
  }

  /// Chrome's shortening (`gfx::TruncateString`, word break): a selection longer than 50 characters is cut at the last
  /// word break before the 50th, or at the 49th in a word that long, and ends with "…".
  public static func excerpt(_ text: String) -> String {
    let chars = Array(oneLine(text))
    guard chars.count > maxLength else { return String(chars) }
    func inWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" || c == "'" || c == "’" }
    let cut = (1..<maxLength).last { !(inWord(chars[$0 - 1]) && inWord(chars[$0])) } ?? maxLength - 1
    // Design exception W2: the ellipsis stands for the page's words left out of the quote, as in Chrome's item
    // (maintainer's word, 2026-12-09).
    return String(chars[..<cut]).trimmingCharacters(in: .whitespaces) + "…"
  }

  /// "Search Google for “flowers”", in `engine`'s name: a custom engine's site, or "Search for “flowers”" for one
  /// without a site to name.
  public static func title(for selection: String, engine: SearchEngine) -> String {
    let quote = "“\(excerpt(selection))”"
    if case .custom = engine, engine.name == "Custom" { return "Search for \(quote)" }
    return "Search \(engine.name) for \(quote)"
  }

  /// "Go to example.com": the selection itself, shortened as the search's quote is (Chrome's label).
  public static func goToTitle(for selection: String) -> String {
    "Go to \(excerpt(selection))"
  }

  /// An address a page may open (Chrome's web-safe schemes, of those "Go to" gives): not `mailto:`, `file:` or the like.
  static func isWebAddress(_ url: URL) -> Bool {
    ["http", "https"].contains(url.scheme?.lowercased() ?? "")
  }

  /// The same page's address, as Chrome compares them: the scheme and host in any case, an empty path as "/".
  static func sameAddress(_ a: URL, _ b: URL?) -> Bool {
    func normal(_ url: URL) -> String? {
      guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
      parts.scheme = parts.scheme?.lowercased()
      parts.host = parts.host?.lowercased()
      if parts.path.isEmpty { parts.path = "/" }
      return parts.string
    }
    guard let b else { return false }
    return normal(a) == normal(b)
  }

  /// `engine`'s results for the whole selection, on one line.
  public static func url(for selection: String, engine: SearchEngine) -> URL? {
    let text = oneLine(selection)
    return text.isEmpty ? nil : engine.searchURL(for: text)
  }
}
