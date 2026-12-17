import AppKit
import DewCore

extension AppExtras {
  static var hindsight: (any HindsightExtras)? { object as? any HindsightExtras }
}

/// What Hindsight says of Dew Agent, which reads what it kept when asked. Without it (nil) Hindsight's words say only
/// that it's kept on this Mac.
@MainActor
protocol HindsightExtras: AnyObject {
  /// Under a kept page's text (`HindsightKeptPanel`): where it's kept, and what of it reaches Dew Agent.
  var keptNote: String { get }
}
