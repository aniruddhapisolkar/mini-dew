import AppKit
import DewCore

/// Tab between a modal layer's fields, as `MainWindow.linkLayerFields(around:)` does for a layer beside the root in the
/// window's frame view, outside the content view AppKit builds the key-view loop from: it links that layer's editable
/// fields in reading order, wrapping, before a Tab reaches a text field there. The app's layers (`ModalLayer`,
/// `ShellModalLayer`) are in the root, where that check doesn't reach them: a card's fields had only the links the card
/// set when it was built, and a Tab with none left the keys in the field. Before a Tab key press in a main window
/// reaches a field in one of them, this links the layer's fields the same way; AppKit's own Tab and ⇧Tab then move
/// along the links.
@MainActor
enum LayerTabLinks {
  private static var monitor: Any?

  /// Once, from the first layer made.
  static func install() {
    guard monitor == nil else { return }
    // Pointer action: none — keys only; the Tab goes on as it is
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      MainActor.assumeIsolated {
        if event.keyCode == 48, let window = event.window as? MainWindow, let editor = window.firstResponder as? NSTextView {
          link(around: editor)
        }
      }
      return event
    }
  }

  /// `linkLayerFields(around:)` for a field in a layer: its editable, enabled, shown fields in reading order (top to
  /// bottom, then left to right), each's next the one after, the last's the first.
  static func link(around editor: NSTextView) {
    guard editor.isFieldEditor, let field = editor.delegate as? NSTextField else { return }
    var layer: NSView? = field.superview
    while let v = layer, !(v is ModalLayer || v is ShellModalLayer) { layer = v.superview }
    guard let layer else { return }
    var fields: [(field: NSTextField, frame: NSRect)] = []
    func collect(_ v: NSView) {
      guard !v.isHidden else { return }
      if let f = v as? NSTextField, f.isEditable, f.isEnabled { fields.append((f, f.convert(f.bounds, to: nil))) }
      v.subviews.forEach(collect)
    }
    collect(layer)
    guard fields.count > 1 else { return }
    // Reading order: top to bottom (window y is up), then left to right.
    fields.sort { abs($0.frame.maxY - $1.frame.maxY) > 1 ? $0.frame.maxY > $1.frame.maxY : $0.frame.minX < $1.frame.minX }
    for (i, f) in fields.enumerated() { f.field.nextKeyView = fields[(i + 1) % fields.count].field }
  }
}
