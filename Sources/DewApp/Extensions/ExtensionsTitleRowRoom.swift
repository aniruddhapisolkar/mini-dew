import AppKit
import DewCore

/// How much of a workspace title's row its pinned extensions take (`ExtensionTitleRowCluster`'s titles): no views, so the
/// app's title counts them the same way.
extension ExtensionsSystem {
  /// How many pinned icons a title shows, given how many `fit` beside its whole name: one fewer when a pinned extension
  /// that gave way is open, as its icon then shows beside them.
  func titleInlineLimit(fit: Int, in workspaceID: UUID) -> Int {
    let pinned = model.pinnedExtensions(in: workspaceID)
    var count = min(max(fit, 0), pinned.count, 3)
    if count > 0, let open = openExtensionID(in: workspaceID), let index = pinned.firstIndex(where: { $0.id == open }), index >= count {
      count -= 1
    }
    return count
  }
}

extension ExtensionsSystem {
  /// The pill's extensions for the workspace in front (`ExtensionPillLayout`).
  func pillLayout(in workspaceID: UUID, maxInline: Int = ExtensionPillLayout.maxPlaces) -> ExtensionPillLayout {
    let current = workspaceID == currentWorkspaceID
    return ExtensionPillLayout(pinned: model.pinnedExtensions(in: workspaceID).map(\.id), open: openExtensionID(in: workspaceID),
                               newlyInstalled: current ? model.newlyInstalledID : nil,
                               maxInline: maxInline, hasInstalled: !model.installed.isEmpty)
  }
}
