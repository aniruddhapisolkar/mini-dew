import Foundation

/// An image's items in a page's context menu: the link's three ways to open it, then "Set as Workspace icon" and
/// "Set as Profile Photo". The engine leaves
/// out Chrome's own "Open image in new tab" (`kRemovedMenuIds`). Shown under a linked image's link items: the key sorts
/// after `links`.
extension TabRuntime {
  static let imageContextMenuKey = "media"

  enum ImageMenuItem: String {
    case workspaceIcon = "image.workspaceIcon"
    case profilePhoto = "image.profilePhoto"

    var action: ContextMenuAction {
      switch self {
      case .workspaceIcon: return ContextMenuAction(id: rawValue, title: "Set as Workspace Icon")
      case .profilePhoto: return ContextMenuAction(id: rawValue, title: "Set as Profile Photo")
      }
    }
  }

  /// The image items `tab` shows: none for an image no page can open (`data:`, `blob:`); the workspace icon and the
  /// profile photo only for a web image on a page that isn't private (both send its URL out: the icon loader, the
  /// account). The workspace icon only on a page of a workspace whose icon may be changed (not a favorite's, not Quick's
  /// or a shared one's viewer: `isSpecial`), the profile photo only while `profilePhoto` says it's available (an account is signed in).
  func imageMenuItems(in tab: BrowserTab, context: ContextMenuContext) -> [ContextMenuAction] {
    guard TabRuntime.opensAsPage(context.imageURL) else { return [] }
    var uses: [ImageMenuItem] = []
    if ["http", "https"].contains(context.imageURL?.scheme?.lowercased() ?? ""), !isPrivate(tab) {
      if !tab.isFavorite, let workspace = tab.workspace, !workspace.isSpecial { uses.append(.workspaceIcon) }
      if profilePhoto?.isAvailable() == true { uses.append(.profilePhoto) }
    }
    let opens = OpenAs.items(prefix: "image", noun: "Image")
    return uses.isEmpty ? opens : opens + [.separator] + uses.map(\.action)
  }

  func installImageContextMenu() {
    // Pointer action: image-right-click
    contextMenuProviders[Self.imageContextMenuKey] = PageContextMenuProvider(
      items: { [weak self] tab, context in self?.imageMenuItems(in: tab, context: context) ?? [] },
      perform: { [weak self] id, tab, context in
        guard let self, let url = context.imageURL else { return }
        if let place = OpenAs(id: id, prefix: "image") {
          self.openPage(url, from: tab, as: place)
        } else if let item = ImageMenuItem(rawValue: id) {
          self.useImage(url, from: tab, as: item)
        }
      })
  }

  /// The image as the source page's workspace icon, or as the profile photo.
  func useImage(_ url: URL, from source: BrowserTab, as item: ImageMenuItem) {
    switch item {
    case .workspaceIcon:
      guard let workspace = source.workspace else { return }
      actions.editWorkspace(workspace, iconURL: .some(url))
    case .profilePhoto:
      profilePhoto?.set(url)
    }
  }
}
