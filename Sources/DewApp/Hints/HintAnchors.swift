import AppKit
import DewCore

/// Where the controls Tips point at are on screen: an always-on copy of the `E2EViewFrames` idea (that one only exists
/// under `--e2e`). A control tags itself with `.hintAnchor(...)`; the tag is a background view that takes no clicks and
/// doesn't affect layout, and its frame is read only when a hint asks (nothing is measured per frame).
///
/// Page rows are recycled table cells that scroll by the thousand: nothing is added to them. The two row anchors
/// (`activePageRow`, `playgroundPageRow`) resolve to whichever page `HintSystem` says they mean right now, and that
/// page's row is asked of the sidebar's own table (`pageRowFrame`).
///
/// One of several like controls (a row's ✓, a workspace's tile) tags itself with what it belongs to
/// (`.hintAnchor(_:of:)`), and its anchor (`practiceDoneButton`, `homeWorkspaceTile`) resolves to the one `HintSystem`
/// names, the same way.
@MainActor
enum HintAnchors {
  private final class Weak { weak var view: NSView?; init(_ view: NSView) { self.view = view } }
  private static var views: [String: [Weak]] = [:]

  /// The page (or workspace) each anchor that is one of several stands for in a window (by window number), set by
  /// `HintSystem` before it asks.
  static var targets: [Int: [HintAnchorID: UUID]] = [:]

  /// A probe that tags nothing now (`hintAnchor(_:when:)` with its tag off): never registered.
  static let untagged = ""

  /// Called when a control probe mounts in a window so `HintSystem` can recheck waiting anchored hints.
  static var onRegister: (@MainActor () -> Void)?

  static func register(_ view: NSView, key: String) {
    guard key != untagged else { return }
    var list = views[key, default: []].filter { $0.view != nil && $0.view !== view }
    list.append(Weak(view))
    views[key] = list
    onRegister?()
  }

  static func unregister(_ view: NSView, key: String) {
    guard key != untagged else { return }
    let left = views[key]?.filter { $0.view != nil && $0.view !== view } ?? []
    views[key] = left.isEmpty ? nil : left
  }

  static func key(_ id: HintAnchorID) -> String { id.rawValue }

  /// Dew Agent's chat shows in `window`'s side panel.
  private static func dewAgentPanelShown(in window: NSWindow) -> Bool {
    guard let app = (NSApp.delegate as? AppDelegate)?.services?.windows.open.first(where: { $0.window === window }) else { return false }
    return app.rightPanel.showing && !app.rightPanel.showHover && app.rightPanel.sideViewType == .assistant
  }

  /// The controls that are in the sidebar (`Sidebar/`): the page rows, the workspaces, the sidebar's parts and its
  /// buttons.
  static let inSidebar: Set<HintAnchorID> = [
    .newPageButton, .activePageRow, .playgroundPageRow, .folderTarget, .practiceDoneButton, .homeWorkspaceTile, .workspaceRow, .tidyBroom,
    .clearButton, .allWorkspacesButton, .quickButton, .sidebarCreateButton, .nowPlayingCard, .agentsHubButton,
    .recentWorkspaceButton, .agentsNewChatButton, .sidebarParts, .sidebarPinned, .sidebarPages, .sidebarSide,
  ]

  /// `window`'s sidebar is on screen: shown, or held out over the page (a drag, a popover of it, a Help guide).
  static func sidebarOnScreen(in window: NSWindow) -> Bool {
    (NSApp.delegate as? AppDelegate)?.services?.windows.open.first { $0.window === window }?.layout.sidebarVisible ?? true
  }
  /// The tag of one of several like controls: the ✓ of this page's row, this workspace's tile.
  static func key(_ id: HintAnchorID, of item: UUID) -> String { "\(id.rawValue).\(item.uuidString)" }

  /// The part of a page's row that's in sight in `window`'s sidebar, in window coordinates: from the list's table, not
  /// under its section's label stuck on the top edge. Nil when the page has no row there (another workspace, a closed
  /// folder), the row is scrolled out, or the sidebar is hidden.
  static func pageRowFrame(_ page: UUID, in window: NSWindow) -> NSRect? {
    guard let app = (NSApp.delegate as? AppDelegate)?.services?.windows.open.first(where: { $0.window === window }),
          let list = app.dragController.tabList, list.table != nil, let index = list.rowIndex(ofTab: page),
          let (table, row) = list.place(ofRow: index), row < table.numberOfRows, table.window === window,
          !table.isHiddenOrHasHiddenAncestor else { return nil }
    var visible = table.visibleRect
    if let labelBottom = list.stuckLabelBottom(in: table), labelBottom > visible.minY {
      visible.size.height = max(0, visible.maxY - labelBottom)
      visible.origin.y = labelBottom
    }
    let shown = table.rect(ofRow: row).intersection(visible)
    guard !shown.isNull, shown.height >= 8 else { return nil }
    var frame = table.convert(shown, to: nil)
    // (A hidden sidebar is laid out past the window's left edge.)
    if let content = window.contentView { frame = frame.intersection(content.convert(content.bounds, to: nil)) }
    return !frame.isNull && frame.width >= 8 && frame.height >= 8 ? frame : nil
  }

  /// The part of the control that's in sight, in `window` coordinates: inside its scroll view's visible part and the
  /// window's content. Nil when it isn't in that window, is hidden, scrolled out of its list, or past the window's left
  /// edge (a hidden sidebar stays mounted there): a hint waits for its control, it never brings it into view.
  static func visibleFrame(_ id: HintAnchorID, in window: NSWindow) -> NSRect? {
    // Dew Agent's panel closed slides out past the window's right edge on Core Animation, its views left where they were:
    // its controls are in sight only while it shows (the card rang the empty page where its prompt had been).
    if id == .dewAgentSetupPrompt || id == .dewAgentNewChat || id == .dewAgentSetupPlan, !dewAgentPanelShown(in: window) { return nil }
    // A control in a hidden sidebar is never in sight, wherever its view was left (some of them still read as inside
    // the window: the ring was drawn over the page, by the window's left edge).
    if inSidebar.contains(id), !sidebarOnScreen(in: window) { return nil }
    let key: String
    switch id {
    case .activePageRow, .playgroundPageRow, .folderTarget:
      return targets[window.windowNumber]?[id].flatMap { pageRowFrame($0, in: window) }
    case .practiceDoneButton, .homeWorkspaceTile:
      guard let item = targets[window.windowNumber]?[id] else { return nil }
      key = Self.key(id, of: item)
    case .newPageButton, .workspaceRow, .tidyBroom, .clearButton, .dewAgentButton, .allWorkspacesButton, .quickButton,
         .focusModeButton, .sidebarCreateButton, .nowPlayingCard, .agentsHubButton, .recentWorkspaceButton,
         .agentsNewChatButton, .sidebarParts, .sidebarPinned, .sidebarPages, .sidebarSide, .dewAgentSetupPrompt, .dewAgentNewChat,
         .dewAgentSetupPlan,
         .sidebarToggle:
      key = Self.key(id)
    }
    // A part of the sidebar is the one in the sidebar that shows: the workspace swipe keeps the neighboring
    // workspaces' columns laid out beside it, out of sight but inside the window (their favorites' box was ringed over the
    // page).
    let column: NSRect? = switch id {
    case .sidebarPinned, .sidebarPages, .sidebarSide, .newPageButton: visibleFrame(.sidebarParts, in: window)
    default: nil
    }
    for entry in (views[key] ?? []).reversed() {
      guard let view = entry.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
      var rect = view.convert(view.bounds, to: nil)
      var scroll = view.enclosingScrollView
      // (Cut by each enclosing scroll view's clip view, nested ones too.)
      while let clip = scroll?.contentView {
        rect = rect.intersection(clip.convert(clip.bounds, to: nil))
        scroll = scroll?.enclosingScrollView
      }
      if let content = window.contentView { rect = rect.intersection(content.convert(content.bounds, to: nil)) }
      if let column, !(column.insetBy(dx: -4, dy: -4).contains(CGPoint(x: rect.midX, y: rect.midY))) { continue }
      // At least a sliver worth pointing at.
      if !rect.isNull, rect.width >= 8, rect.height >= 8 { return rect }
    }
    return nil
  }
}
