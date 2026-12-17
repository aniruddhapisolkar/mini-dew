import Foundation

/// A link's items in a page's context menu (these three). The engine leaves out Chrome's own "Open link in new tab /
/// window…" (`kRemovedMenuIds`), so without them a link could only be opened by a click. Shown under Dew Agent's items:
/// the key sorts after `dewAgent.chat`.
extension TabRuntime {
  static let linkContextMenuKey = "links"

  /// Where an "Open Link…" or "Open Image…" item opens its URL. The item's id is its menu's prefix (`link`, `image`), a
  /// dot and the raw value.
  enum OpenAs: String, CaseIterable {
    case subpage, splitScreen, separatePage

    func title(for noun: String) -> String {
      switch self {
      case .subpage: return "Open \(noun) as Subpage"
      case .splitScreen: return "Open \(noun) as Side Page"
      case .separatePage: return "Open \(noun) in Separate Page"
      }
    }

    /// The three items, as "Open <noun> as Subpage" etc.
    static func items(prefix: String, noun: String) -> [ContextMenuAction] {
      allCases.map { ContextMenuAction(id: "\(prefix).\($0.rawValue)", title: $0.title(for: noun)) }
    }

    init?(id: String, prefix: String) {
      guard id.hasPrefix(prefix + ".") else { return nil }
      self.init(rawValue: String(id.dropFirst(prefix.count + 1)))
    }
  }

  /// Links a page can open in a page of its own: not mail, phone or `javascript:` ones (Chrome's "Open link in new tab"
  /// is disabled on those too).
  static func opensAsPage(_ url: URL?) -> Bool {
    ["http", "https", "file"].contains(url?.scheme?.lowercased() ?? "")
  }

  func installLinkContextMenu() {
    // Pointer action: link-right-click
    contextMenuProviders[Self.linkContextMenuKey] = PageContextMenuProvider(
      items: { _, context in
        TabRuntime.opensAsPage(context.linkURL) ? OpenAs.items(prefix: "link", noun: "Link") : []
      },
      perform: { [weak self] id, tab, context in
        guard let self, let place = OpenAs(id: id, prefix: "link"), let url = context.linkURL else { return }
        self.openPage(url, from: tab, as: place)
      })
  }

  /// Opens a link as a subpage, in the split screen or as a page, in the workspace `source`'s links open in
  /// (`destination(forPagesOf:)`: a favorite's as top-level pages of its links' workspace). Only a split screen opened
  /// from a main page is switched to, and a subpage when `foreground` (a selection's search).
  func openPage(_ url: URL, from source: BrowserTab, as place: OpenAs, foreground switchesToSubpage: Bool = false) {
    guard let workspace = destination(forPagesOf: source) else { return }
    // `source` as the new page's parent or neighbor: only a page of that workspace.
    let page = source.workspace === workspace && !source.isFavorite ? source : nil
    let fromSide = page?.displayInSideView ?? false
    let placement = linkEdgePlacement(from: source, into: workspace)
    let tab: BrowserTab?
    switch place {
    case .subpage:
      // From a popped-out page, as a ⌘-click there (`askBeforeOpeningSubpage`): "Open subpage?" first, then a
      // switched-to subpage once the host returned the mini-window.
      if let page, page.liveState.miniWindowID != nil, let host,
         host.confirmSubpage(from: page, decide: { [weak self, weak page] open in
           guard open, let self, let page, let workspace = self.destination(forPagesOf: page),
                 let tab = self.actions.createTab(in: workspace, url: url, switchToTab: true, displayInSideView: page.displayInSideView,
                                                  parent: page) else { return }
           self.actions.goToTab(tab, userInitiated: false)
         }) {
        return
      }
      // A child of the page, in its pane, in the background (as a ⌘-click), or switched to.
      tab = actions.createTab(in: workspace, url: url, switchToTab: switchesToSubpage && workspace === library.currentWorkspace,
                              displayInSideView: fromSide, parent: page, placement: placement)
    case .splitScreen:
      // A side page; from a side page it stays in the background.
      tab = actions.createTab(in: workspace, url: url, switchToTab: !fromSide, displayInSideView: true, placement: placement)
    case .separatePage:
      // A main page, below this one when it's a main page too, in the background.
      tab = actions.createTab(in: workspace, url: url, belowTab: fromSide ? nil : page, placement: placement)
    }
    guard let tab else { return }
    let foreground = place == .splitScreen && !fromSide || place == .subpage && switchesToSubpage
    // A page opened in the background loads now, as a ⌘-click's does (only shown pages get a browser otherwise).
    if !foreground { ensureBrowser(for: tab, startsHidden: true) }
    didOpenPage(tab, from: source, foreground: foreground)
  }
}
