import CoreGraphics

/// The modifier keys (⌘ ⇧ ⌥ ⌃) a Quartz flags word says are held, and the key-up events that let them go.
///
/// The E2E runner reads `CGEventSource.flagsState` after every test: a test that posted a modifier down and then failed,
/// timed out or was canceled before its key-up leaves the key held for the whole Mac, and every later click becomes a
/// ⌘-click (a test Mac, 2026-11-15: ⌘ stayed down 26 minutes after a run failed partway).
public enum HeldModifierKeys {
  public struct Key: Equatable, Sendable {
    public let symbol: String
    public let keyCode: CGKeyCode
    let maskRaw: UInt64
    public var mask: CGEventFlags { CGEventFlags(rawValue: maskRaw) }

    init(symbol: String, keyCode: CGKeyCode, mask: CGEventFlags) { self.symbol = symbol; self.keyCode = keyCode; maskRaw = mask.rawValue }
  }

  /// In the order a release goes (the order a press puts them down, reversed: ⌃ ⌥ ⇧ ⌘).
  public static let all: [Key] = [
    Key(symbol: "⌃", keyCode: 59, mask: .maskControl),
    Key(symbol: "⌥", keyCode: 58, mask: .maskAlternate),
    Key(symbol: "⇧", keyCode: 56, mask: .maskShift),
    Key(symbol: "⌘", keyCode: 55, mask: .maskCommand),
  ]

  /// The four modifiers in a flags word, nothing else (caps lock, fn, numeric pad and the device bits don't count).
  public static var mask: CGEventFlags { [.maskControl, .maskAlternate, .maskShift, .maskCommand] }

  /// The keys `flags` holds, in release order.
  public static func held(in flags: CGEventFlags) -> [Key] { all.filter { flags.contains($0.mask) } }

  public static func held(inRaw raw: UInt64) -> [Key] { held(in: CGEventFlags(rawValue: raw)) }

  /// "⌘⇧" for display (press order: ⌘ ⇧ ⌥ ⌃), "" when none.
  public static func symbols(_ keys: [Key]) -> String { keys.reversed().map(\.symbol).joined() }

  /// The events that let `flags`' held modifiers go: for each key, a tap (down, then up) with the flags it leaves
  /// behind, so the last one carries none. A tap is what the test Macs' own fix posts and is proven to clear the HID
  /// state (a lone key-up for a key the system thinks is down is not); a bare modifier tap does nothing in an app.
  public static func releaseSequence(for flags: CGEventFlags) -> [(keyCode: CGKeyCode, down: Bool, flags: CGEventFlags)] {
    var current = flags.intersection(mask)
    var out: [(keyCode: CGKeyCode, down: Bool, flags: CGEventFlags)] = []
    for key in held(in: flags) {
      out.append((key.keyCode, true, current))
      current.remove(key.mask)
      out.append((key.keyCode, false, current))
    }
    return out
  }
}
