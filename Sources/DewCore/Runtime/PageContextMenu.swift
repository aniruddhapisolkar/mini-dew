import Foundation

/// Items a feature adds to a page's context menu (the engine's `BrowserHandleDelegate.browser(_:contextMenuActionsFor:)`
/// hook, forwarded by `TabRuntime`). Items are shown at the top of the menu, providers in key order with a separator
/// between them; `.selection` items go with the selection's own items instead (`ContextMenuAction.Placement`). `items`
/// must give the same list for the same context: the engine asks again when an item is picked and maps it by position.
public struct PageContextMenuProvider {
  public var items: @MainActor (BrowserTab, ContextMenuContext) -> [ContextMenuAction]
  public var perform: @MainActor (_ id: String, BrowserTab, ContextMenuContext) -> Void

  public init(items: @escaping @MainActor (BrowserTab, ContextMenuContext) -> [ContextMenuAction],
              perform: @escaping @MainActor (_ id: String, BrowserTab, ContextMenuContext) -> Void) {
    self.items = items
    self.perform = perform
  }
}

extension TabRuntime {
  /// The providers a Peek's or a pop-up's page shows, for the page under it (`popupSource(of:)`): its links and images
  /// open from that page, as a ⌘-click in it does. Not the ones about the page itself (Dew Agent, agents): it has no tab.
  static let popupContextMenuKeys: Set<String> = [linkContextMenuKey, imageContextMenuKey, selectionContextMenuKey]
  /// The providers a WebKit page's menu shows (WebKit's own menu, `DewWebView`): the others reach into Chromium's page.
  static let webKitContextMenuKeys: Set<String> = [webKitRoutingMenuKey, selectionContextMenuKey]

  /// Every provider's items for a right-click in `tab`, a separator between providers (`keys`: only those providers);
  /// the `.selection` ones after them, with no separator (the engine puts them with the selection's own items).
  public func contextMenuActions(for tab: BrowserTab, context: ContextMenuContext, keys: Set<String>? = nil) -> [ContextMenuAction] {
    let lists = providerKeys(keys).compactMap { contextMenuProviders[$0]?.items(tab, context) }
    let groups = lists.map { $0.filter { $0.placement == .top } }.filter { !$0.isEmpty }
    return Array(groups.joined(separator: [ContextMenuAction.separator])) + lists.flatMap { $0.filter { $0.placement == .selection } }
  }

  private func providerKeys(_ keys: Set<String>?) -> [String] {
    contextMenuProviders.keys.sorted().filter { keys?.contains($0) ?? true }
  }

  /// Runs the picked item's provider.
  public func performContextMenuAction(_ id: String, tab: BrowserTab, context: ContextMenuContext, keys: Set<String>? = nil) {
    for key in providerKeys(keys) {
      guard let provider = contextMenuProviders[key], provider.items(tab, context).contains(where: { $0.id == id }) else { continue }
      provider.perform(id, tab, context)
      return
    }
  }
}
