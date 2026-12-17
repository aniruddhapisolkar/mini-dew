import AppKit

/// A window that moves to a screen of another scale (a Retina display and a 1x one) lays every view in it out again, so
/// pictures drawn at the window's scale in `layout()` (SF Symbols through `SymbolImages`, glyphs, favicons) are drawn
/// again at the new one. A view only gets `viewDidChangeBackingProperties`, which most don't override, and a layer's
/// bitmap keeps the scale it was drawn at: moved from 1x to 2x, the sidebar's "+" stayed a 1x bitmap, soft (before/after
/// sweep, 2026-11-30). Symbols drawn as shape layers (the outline tables, gone since) hid it.
@MainActor
enum BackingScaleRelayout {
  private static var observer: NSObjectProtocol?

  static func install() {
    guard observer == nil else { return }
    observer = NotificationCenter.default.addObserver(forName: NSWindow.didChangeBackingPropertiesNotification, object: nil,
                                                      queue: .main) { note in
      let window = note.object as? NSWindow
      MainActor.assumeIsolated {
        guard let view = window?.contentView else { return }
        relayout(view)
      }
    }
  }

  /// `view` and every view under it.
  private static func relayout(_ view: NSView) {
    view.needsLayout = true
    for sub in view.subviews { relayout(sub) }
  }
}
