import Foundation

/// A workspace's "always open in" rules, as a group: the group move's list (`BrowserActions.linkRuleGroups(movableTo:)`).
public struct LinkRuleGroup: Identifiable {
  public let id: UUID
  public let workspace: Workspace
  public let isArchived: Bool
  public let rules: [LinkRule]

  init(workspace: Workspace, isArchived: Bool, rules: [LinkRule]) {
    self.id = workspace.id
    self.workspace = workspace
    self.isArchived = isArchived
    self.rules = rules
  }
}

/// The group move: a workspace put on a profile other than the default one is
/// offered the rules of that profile's other workspaces, a workspace at a time — a project's new workspace taking over
/// the links of the one it replaces. Nothing moves until the user picks; one ⌘Z puts them back. Preferences › External
/// links moves any rule by hand.
extension BrowserActions {
  /// The rules of the other workspaces on `ws`'s profile (open ones first, then archived ones), by workspace. None when
  /// `ws` is on the default profile (most workspaces are: the offer would list everything), incognito or Dew's own.
  public func linkRuleGroups(movableTo ws: Workspace) -> [LinkRuleGroup] {
    guard !ws.isPrivate, !ws.isBuiltIn, library.contains(ws) else { return [] }
    let profile = library.profile(of: ws)
    guard profile.id != library.defaultProfileID else { return [] }
    return library.workspaces(onProfile: profile.id).compactMap { other in
      guard other !== ws, !other.isPrivate else { return nil }
      let rules = library.linkRules.filter { $0.workspaceID == other.id }
      guard !rules.isEmpty else { return nil }
      return LinkRuleGroup(workspace: other, isArchived: library.archivedWorkspaces.contains(other), rules: rules)
    }
  }

  /// The rules ticked when the group move's list opens: those of archived workspaces, which are
  /// paused anyway.
  public func linkRulesTickedFirst(in groups: [LinkRuleGroup]) -> Set<UUID> {
    Set(groups.filter(\.isArchived).flatMap(\.rules).map(\.id))
  }

  /// Points rules at `ws`. One ⌘Z (or the toast's Undo) points them back.
  public func moveLinkRules(_ ids: Set<UUID>, to ws: Workspace) {
    let before = library.moveLinkRules(ids: ids, to: ws.id)
    guard !before.isEmpty else { return }
    let title = "Links moved"
    // Unknown: it points rules back at workspaces, which may be gone.
    fx.registerUndo(title: title, menuName: "Move Links", stack: false, scope: .unknown, undo: { [weak self] in self?.library.restoreLinkRuleWorkspaces(before) }, cleanup: nil)
    let count = before.count
    fx.present(toast: .init(title: title, subtitle: "\(count) \("link".pluralize(count: count)) now open in \(ws.titleWithIcon())",
                            icon: "arrow.triangle.branch", showsUndo: true))
  }

  /// A workspace was put on another profile: the group move is offered when that profile's other workspaces have rules.
  func offerLinkRuleMoveIfAny(to ws: Workspace) {
    guard !linkRuleGroups(movableTo: ws).isEmpty else { return }
    fx.offerLinkRuleMove(to: ws)
  }
}
