import AppKit
import DewCore

/// How the app's controls tag themselves for Tips: a control registers itself under its key (`HintAnchors.register`),
/// and `HintAnchors.visibleFrame` reads it (the window it's in, hidden or not, its scroll view's clip).
@MainActor
extension HintAnchors {
  /// Tips can point at `view` (`.hintAnchor(_:when:)`). `active` false: not tagged (a copy of the control that isn't
  /// the one to point at). The view stays the same view with its tag on or off.
  static func tag(_ view: NSView, _ id: HintAnchorID, when active: Bool = true) {
    retag(view, key: active ? key(id) : untagged)
  }

  /// Tips can point at this one of several like controls (`.hintAnchor(_:of:)`): the ✓ of `item`'s row, the tile of the
  /// workspace `item`.
  static func tag(_ view: NSView, _ id: HintAnchorID, of item: UUID) {
    retag(view, key: key(id, of: item))
  }

  /// The view is no longer a control Tips can point at.
  static func untag(_ view: NSView) { retag(view, key: untagged) }

  /// A view tagged again (a reused tile for another workspace, a tag switched off) leaves its old key.
  private static func retag(_ view: NSView, key: String) {
    let id = ObjectIdentifier(view)
    let old = HintTags.keys[id].flatMap { $0.view.view === view ? $0.key : nil } ?? untagged
    guard old != key else { return }
    unregister(view, key: old)
    register(view, key: key)
    HintTags.keys[id] = key == untagged ? nil : (HintTags.Weak(view), key)
    // (Gone views' entries are few: a tagged view lives as long as its control.)
    if HintTags.keys.count > 512 { HintTags.keys = HintTags.keys.filter { $0.value.view.view != nil } }
  }
}

/// The app's tags, by view (`HintAnchors.tag`).
@MainActor
private enum HintTags {
  final class Weak { weak var view: NSView?; init(_ view: NSView) { self.view = view } }
  static var keys: [ObjectIdentifier: (view: Weak, key: String)] = [:]
}

/// An empty view that stands for a part Tips point at where the app draws that part with several views of its own (the
/// sidebar's parts) or only a part of a view (a drop area's outline). Takes no clicks and says nothing to VoiceOver.
final class HintAnchorSpot: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { [] }
}
