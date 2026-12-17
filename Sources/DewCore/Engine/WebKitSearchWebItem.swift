import AppKit

/// WebKit's own "Search With <engine>" in a WebKit page's menu on a selection: it hands the words to macOS's Services,
/// which search Safari's engine in the default browser, not a page of Dew's. Once the selection reads, Dew's selection
/// items take its place, and none when Dew offers none (an address that isn't a web page's, as in Chromium); WebKit's
/// stays only when the selection can't be read.
public enum WebKitSearchWebItem {
  public static let identifier = "WKMenuItemIdentifierSearchWeb"

  /// Replaces WebKit's item in `menu` with `items(selection)`'s `.selection` ones, as `make` makes them. `selection` is
  /// read only when the item is there. False: no such item, or no selection read (WebKit's item stays).
  @MainActor @discardableResult
  public static func replace(in menu: NSMenu, selection: () -> String?, items: (String) -> [ContextMenuAction],
                             make: (ContextMenuAction, String) -> NSMenuItem) -> Bool {
    guard let index = menu.items.firstIndex(where: { $0.identifier?.rawValue == identifier }),
          let selection = selection(), !selection.isEmpty else { return false }
    menu.removeItem(at: index)
    let actions = items(selection).filter { $0.placement == .selection && !$0.isSeparator }
    for (offset, action) in actions.enumerated() { menu.insertItem(make(action, selection), at: index + offset) }
    // Nothing in its place between two lines: one line.
    if actions.isEmpty, index > 0, index < menu.numberOfItems, menu.items[index - 1].isSeparatorItem, menu.items[index].isSeparatorItem {
      menu.removeItem(at: index)
    }
    return true
  }
}
