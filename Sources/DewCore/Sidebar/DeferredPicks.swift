import Foundation

/// A menu's picks waiting for its popover to go before they run (the sidebar's create menu, `SidebarCreateButton`): the
/// popover's disappearing runs whatever waits, and each pick's own fallback, for a popover that goes without saying so,
/// runs only that pick. Each pick has its own number, so an earlier pick's late fallback never runs a later pick before
/// that pick's popover has gone, and a pick still waiting when the next one comes runs first.
public struct DeferredPicks<Item: Equatable>: Sendable where Item: Sendable {
  /// The pick waiting to run, and its number.
  public private(set) var waiting: (item: Item, number: Int)?
  private var count = 0

  public init() {}

  /// Remembers `item` until it runs. Returns its number (for its fallback, `take(_:)`) and an earlier pick that was
  /// still waiting, to run now, first.
  public mutating func pick(_ item: Item) -> (number: Int, earlier: Item?) {
    let earlier = take(nil)
    count += 1
    waiting = (item, count)
    return (count, earlier)
  }

  /// The waiting pick, to run now, once: whichever waits (`nil`: its popover has gone), or only pick `number` (its own
  /// fallback; nil when that pick already ran or a later one waits).
  public mutating func take(_ number: Int?) -> Item? {
    guard let pending = waiting, number == nil || number == pending.number else { return nil }
    waiting = nil
    return pending.item
  }
}
