import AppKit

/// The find bars' fields, for the keyboard (`KeyboardFocusResolver`): a key typed in one is typed in a field over its
/// page, not one of Dew's own fields, so ⌘W, ⌘T, ⌘L… still work there (`KeyboardFocusSnapshot.Responder.findField`),
/// on that page (`AppState.focusedArea`). Each bar registers its field with its page (`FindBar`). A field can also be
/// found by a probe view under it with the same frame (`FindFieldProbeView`): the field being edited is a find bar's
/// when it lies inside one of those probes in its window.
@MainActor
enum FindFieldRegistry {
  private static let probes = NSHashTable<FindFieldProbeView>.weakObjects()
  private static let fields = NSMapTable<NSTextField, FindFieldPage>.weakToStrongObjects()

  /// A find field's probe, as its view is made.
  static func register(_ probe: FindFieldProbeView) { probes.add(probe) }

  /// A find bar's own field (the app's), with its page: nil over a Peek.
  static func register(field: NSTextField, tabID: UUID?) { fields.setObject(FindFieldPage(tabID: tabID), forKey: field) }

  /// Whether `responder` is the field editor editing a find bar's field.
  static func isFindFieldEditor(_ responder: NSResponder) -> Bool { page(editingIn: responder) != nil }

  /// The page whose find bar's field `responder` edits: nil for a Peek's bar, or no find bar's field.
  static func tabID(editingIn responder: NSResponder) -> UUID? { page(editingIn: responder)?.tabID }

  private static func page(editingIn responder: NSResponder) -> FindFieldPage? {
    guard let textView = responder as? NSTextView, textView.isFieldEditor, let field = textView.delegate as? NSTextField,
          let window = field.window else { return nil }
    if let page = fields.object(forKey: field) { return page }
    let frame = field.convert(field.bounds, to: nil)
    return probes.allObjects.first { probe in
      probe.window === window && !probe.isHiddenOrHasHiddenAncestor && probe.convert(probe.bounds, to: nil).insetBy(dx: -4, dy: -4).contains(frame)
    }.map { FindFieldPage(tabID: $0.tabID) }
  }
}

/// The page a find field is over (`FindFieldRegistry`).
final class FindFieldPage {
  let tabID: UUID?
  init(tabID: UUID?) { self.tabID = tabID }
}

/// The view under a find field, with its frame and its page (`FindFieldRegistry`). Clicks go through it.
final class FindFieldProbeView: NSView {
  var tabID: UUID?
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
