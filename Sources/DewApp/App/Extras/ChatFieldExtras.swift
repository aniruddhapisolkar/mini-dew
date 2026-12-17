import AppKit
import DewCore

extension AppExtras {
  static var chatField: (any ChatFieldExtras)? { object as? any ChatFieldExtras }
}

/// What the chat's field (`DewAgentFieldTextView`) takes besides words: pictures and files dragged onto it, for Dew
/// Agent's and the agents' composers. Without it (nil) the field is a plain-text field: a drop is words or a path.
@MainActor
protocol ChatFieldExtras: AnyObject {
  /// The drag types of pictures and files the field registers too.
  var pictureDragTypes: [NSPasteboard.PasteboardType] { get }
  /// Whether `pasteboard` holds pictures or files (a drop of them is taken as attachments).
  func holdsPictures(_ pasteboard: NSPasteboard) -> Bool
}
