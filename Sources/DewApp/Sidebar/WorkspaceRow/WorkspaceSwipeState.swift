import AppKit
import DewCore

/// The swipe's model is deliberately not Observable. A trackpad packet changes only a native layer transform; it must
/// never set off an update of the views round the column's NSTableView.
@MainActor
final class WorkspaceSwipeState {
  var offset: CGFloat = 0 { didSet { view?.move(to: offset) } }
  var pitch: CGFloat { (view?.bounds.width ?? 292) + 8 }
  private(set) var previous: Workspace?
  private(set) var next: Workspace?
  private(set) var handoff: Workspace?
  private(set) var isActive = false
  weak var view: WorkspaceSwipeView?

  func begin(previous: Workspace?, next: Workspace?) {
    self.previous = previous
    self.next = next
    handoff = nil
    isActive = true
    offset = 0
    view?.begin(previous: previous, next: next)
  }

  func land(on target: Workspace) {
    handoff = target
    view?.land(previous: target === previous)
    previous = nil
    next = nil
    // The landed preview stays where the fingers left it (`WorkspaceSwipeView.land`).
  }

  func end() {
    view?.end()
    previous = nil
    next = nil
    handoff = nil
    isActive = false
    offset = 0
  }
}
