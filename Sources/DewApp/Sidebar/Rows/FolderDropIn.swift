import AppKit
import DewCore

/// Pages dropped into a closed folder or divider: the dragged preview
/// shrinks into the row's icon (`DragPreviewPanel.gulp`), then the icon gives one small bounce, the row glows once in the
/// accent and its count ticks up. Under half a second; with animations off or Reduce Motion, only the count changes.
struct FolderDropIn: Equatable {
  /// The closed folder's or divider's row.
  let itemID: UUID
  /// Its count before the drop: what the row shows until the page has gone in.
  let countBefore: Int

  /// The preview's way into the icon.
  static let gulpDuration: TimeInterval = 0.26
  /// How far through the gulp the page is in (most of the way, shrunk to a third and fading): the bounce, the glow and
  /// the count start then.
  static let landsAt = 0.85

  /// The count a closed row shows: the one before the drop while its page is on its way in.
  @MainActor
  static func shownCount(_ count: Int, of id: UUID, _ app: AppState) -> Int {
    guard let dropIn = app.sidebar.dropIn, dropIn.itemID == id else { return count }
    return min(count, dropIn.countBefore)
  }

  /// Bumped for a row each time a page lands in it: the trigger of its bounce and glow (never reset, so a row whose
  /// value is unchanged doesn't play again).
  @MainActor
  static func landings(of id: UUID, _ app: AppState) -> Int { app.sidebar.dropInLandings[id] ?? 0 }

  /// E2E only: when each step happened (`CACurrentMediaTime`), for the drop-in's clip.
  @MainActor static var trace: [(step: String, at: Double)] = []
  @MainActor static func mark(_ step: String) {
    if UIAnchors.underE2E { trace.append((step, CACurrentMediaTime())) }
  }

  /// Moving things play it: the app's animations on (the preference the sidebar's rows read, `SidebarRowSupport`), Reduce
  /// Motion off.
  @MainActor
  static func plays(_ app: AppState) -> Bool {
    app.preferences.enableAnimations && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  }
}

/// The folder and divider icons on screen, by their item's id (a pinned copy of a row registers too: the one in view
/// wins).
@MainActor
enum FolderIconAnchors {
  private final class Box { weak var view: NSView?; init(_ view: NSView) { self.view = view } }
  private static var views: [UUID: [Box]] = [:]

  static func register(_ view: NSView, id: UUID) {
    var list = (views[id] ?? []).filter { $0.view != nil && $0.view !== view }
    list.append(Box(view))
    views[id] = list
  }

  static func unregister(_ view: NSView, id: UUID) {
    views[id] = (views[id] ?? []).filter { $0.view != nil && $0.view !== view }
    if views[id]?.isEmpty == true { views[id] = nil }
  }

  /// The icon's center on screen, in `window`; nil when it isn't shown there.
  static func screenCenter(of id: UUID, in window: NSWindow) -> CGPoint? {
    for box in (views[id] ?? []).reversed() {
      guard let view = box.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
      let rect = view.convert(view.bounds, to: nil)
      if let clip = view.enclosingScrollView?.contentView, !clip.convert(clip.bounds, to: nil).intersects(rect) { continue }
      let screen = window.convertToScreen(rect)
      return CGPoint(x: screen.midX, y: screen.midY)
    }
    return nil
  }
}

final class FolderIconAnchorView: NSView {
  var id: UUID?
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard let id else { return }
    if window != nil { FolderIconAnchors.register(self, id: id) } else { FolderIconAnchors.unregister(self, id: id) }
  }
}

