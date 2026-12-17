import Foundation

#if DEW_E2E
/// E2E: what a strip pill's drag saw (`StripDrag` fills it; the top strip's tests read it through `@testable import
/// Dew`).
@MainActor
enum StripPillDragProbe {
  static var changes = 0
  static var translation: CGSize = .zero
  static var handOffs = 0
  static var afterHandOff = false
  static var ends: [String] = []
  /// Where the dragged pill would land now (`StripTarget`, described), and whether a held page's folder is up.
  static var target = ""
  static var holdReady = false
  static var waitingOnPage = false
  /// Over the drop areas at the strip's end (`StripDrag.overFavorites`, `overPin`).
  static var overFavorites = false
  static var overPin = false
  static var overMain = false
  /// The slot in the Pinned section (its outline lit, `StripDrag.slotInPinned`).
  static var slotInPinned = false
  /// Each target the drag asked for, with the pointer and the pills near it (strip space), newest last.
  static var trace: [String] = []
}
#endif

#if DEW_E2E
/// E2E: Tidy and Clear's comings and goings in the strip (`StripRow`), for its E2E.
@MainActor
enum StripTidyProbe {
  static var events: [String] = []
  static func note(_ line: String) {
    events.append(line)
    if events.count > 200 { events.removeFirst(events.count - 200) }
  }
}
#endif
