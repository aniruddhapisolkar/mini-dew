import Foundation

// MARK: - Modifiers

/// Keyboard modifier set. Raw values are identical to `NSEvent.ModifierFlags` so persisted remaps
/// (`{key, modifier: UInt}`) decode unchanged and NSEvent flags convert with a plain `rawValue` copy.
public struct ShortcutModifiers: OptionSet, Hashable, Sendable, Codable {
  public let rawValue: UInt
  public init(rawValue: UInt) { self.rawValue = rawValue }

  public static let capsLock = ShortcutModifiers(rawValue: 1 << 16)
  public static let shift = ShortcutModifiers(rawValue: 1 << 17)
  public static let control = ShortcutModifiers(rawValue: 1 << 18)
  public static let option = ShortcutModifiers(rawValue: 1 << 19)
  public static let command = ShortcutModifiers(rawValue: 1 << 20)
  public static let numericPad = ShortcutModifiers(rawValue: 1 << 21)
  public static let help = ShortcutModifiers(rawValue: 1 << 22)
  public static let function = ShortcutModifiers(rawValue: 1 << 23)

  public static let flagsThatMatter: ShortcutModifiers = [.command, .control, .option, .shift, .function]

  /// Display tokens in their stored order (`shift command control option function`).
  public var flagStrings: [String] {
    var strings: [String] = []
    if contains(.shift) { strings.append("shift") }
    if contains(.command) { strings.append("command") }
    if contains(.control) { strings.append("control") }
    if contains(.option) { strings.append("option") }
    if contains(.function) { strings.append("function") }
    return strings
  }

  /// Keycap tokens as every key cap row draws them: the modifiers in the order macOS menus write them (fn ⌃ ⌥ ⇧ ⌘, as
  /// `glyphs`), the key last ("⌥⌘←", not "⌘⌥←"). Tooltips, toasts, the command bar, the cheat sheet, Settings and
  /// modals all go through it, so they agree. `flagStrings` keeps its own order: sync stores it and remaps
  /// compare it.
  public static func menuOrdered(_ tokens: [String]) -> [String] {
    let order = ["function", "control", "option", "shift", "command"]
    return order.filter(tokens.contains) + tokens.filter { !order.contains($0) }
  }

  public init?(flagStrings: [String]) {
    var flags: ShortcutModifiers = []
    for string in flagStrings {
      switch string {
      case "shift": flags.formUnion(.shift)
      case "command": flags.formUnion(.command)
      case "control": flags.formUnion(.control)
      case "option": flags.formUnion(.option)
      case "function": flags.formUnion(.function)
      default: return nil
      }
    }
    self = flags
  }

  /// Glyph form used in toasts / menus ("⇧⌘K"), in macOS's order: fn ⌃ ⌥ ⇧ ⌘.
  public var glyphs: String {
    var s = ""
    if contains(.function) { s += "fn" }
    if contains(.control) { s += "⌃" }
    if contains(.option) { s += "⌥" }
    if contains(.shift) { s += "⇧" }
    if contains(.command) { s += "⌘" }
    return s
  }
}

// MARK: - Key

/// A shortcut key: a single character, using the SwiftUI `KeyEquivalent` characters for special keys so
/// legacy persisted remaps (which stored `String(key.character)`) round-trip.
public struct ShortcutKey: Hashable, Sendable, CustomStringConvertible {
  public let character: Character
  public init(_ character: Character) { self.character = character }

  public static let upArrow = ShortcutKey("\u{F700}")
  public static let downArrow = ShortcutKey("\u{F701}")
  public static let leftArrow = ShortcutKey("\u{F702}")
  public static let rightArrow = ShortcutKey("\u{F703}")
  public static let space = ShortcutKey(" ")
  public static let escape = ShortcutKey("\u{1B}")
  public static let `return` = ShortcutKey("\r")
  public static let delete = ShortcutKey("\u{7F}")
  public static let deleteForward = ShortcutKey("\u{F728}")
  public static let tab = ShortcutKey("\t")
  public static let pageUp = ShortcutKey("\u{F72C}")
  public static let pageDown = ShortcutKey("\u{F72D}")
  public static let home = ShortcutKey("\u{F729}")
  public static let end = ShortcutKey("\u{F72B}")
  public static let clear = ShortcutKey("\u{F739}")

  public static let arrowKeys: [ShortcutKey] = [.upArrow, .downArrow, .leftArrow, .rightArrow]

  public var isArrow: Bool { Self.arrowKeys.contains(self) }

  /// The token used by keycaps and remap search.
  public var string: String {
    switch self {
    case .upArrow: return "arrow.up"
    case .downArrow: return "arrow.down"
    case .leftArrow: return "arrow.left"
    case .rightArrow: return "arrow.right"
    case .space: return "space"
    case .escape: return "escape"
    case .return: return "return"
    case .delete: return "delete"
    case .deleteForward: return "deleteForward"
    case .tab: return "tab"
    case .pageDown: return "pageDown"
    case .pageUp: return "pageUp"
    case .home: return "home"
    case .end: return "end"
    case .clear: return "clear"
    default: return String(character)
    }
  }

  public init?(string: String) {
    switch string {
    case "arrow.up": self = .upArrow
    case "arrow.down": self = .downArrow
    case "arrow.left": self = .leftArrow
    case "arrow.right": self = .rightArrow
    case "space": self = .space
    case "escape": self = .escape
    case "return": self = .return
    case "delete": self = .delete
    case "deleteForward": self = .deleteForward
    case "tab": self = .tab
    case "pageDown": self = .pageDown
    case "pageUp": self = .pageUp
    case "home": self = .home
    case "end": self = .end
    case "clear": self = .clear
    default:
      guard let character = string.first else { return nil }
      self.init(character)
    }
  }

  /// The control characters `UCKeyTranslate` returns
  /// for arrow keys are mapped to the arrow `KeyEquivalent`s (used when recording a shortcut).
  public static func fromTranslated(_ character: Character) -> ShortcutKey {
    switch character {
    case "\u{1C}", "\u{01}": return .leftArrow
    case "\u{1D}", "\u{04}": return .rightArrow
    case "\u{1E}", "\u{0B}": return .upArrow
    case "\u{1F}", "\u{0C}": return .downArrow
    default: return ShortcutKey(character)
    }
  }

  public var description: String { string }
}

// MARK: - Shortcut

/// A keyboard shortcut. Equality/hash ignore the dispatch flags `layerBehind` and `reserved`.
public struct Shortcut: Hashable, Sendable, Codable, CustomStringConvertible {
  public let key: ShortcutKey
  public let modifiers: ShortcutModifiers
  /// Display-only key string (e.g. "click" for the "⌘ click" documentation rows). Never matches events.
  public let displayKey: String?
  /// "The website's own shortcut always has priority": only fires if web content did not consume the key.
  public var layerBehind: Bool
  /// Chrome's reserved shortcut (Classic, `ChromeKeyPriority.reserved`): runs before the page, which never gets it.
  public var reserved: Bool

  public init(_ key: ShortcutKey, _ modifiers: ShortcutModifiers = [], layerBehind: Bool = false, reserved: Bool = false) {
    self.key = key
    self.modifiers = modifiers
    self.displayKey = nil
    self.layerBehind = layerBehind
    self.reserved = reserved
  }

  public init(_ character: Character, _ modifiers: ShortcutModifiers = [], layerBehind: Bool = false) {
    self.init(ShortcutKey(character), modifiers, layerBehind: layerBehind)
  }

  /// Display-only shortcut, e.g. `⌘ click`.
  public init(fake keyString: String, _ modifiers: ShortcutModifiers = []) {
    self.key = ShortcutKey("\0")
    self.modifiers = modifiers
    self.displayKey = keyString
    self.layerBehind = false
    self.reserved = false
  }

  public var isFake: Bool { displayKey != nil }

  /// ⌘Q and ⌥⌘Q: the keyboard pipeline takes them for quitting (hold or double-tap) before it matches any shortcut
  /// (`KeyEventPipeline`, step 7), so a command given them would never run. Settings › Shortcuts and Dew Agent Help refuse
  /// them; a mapping that already has them (saved or synced) just never fires.
  public static func quitsDew(_ modifiers: ShortcutModifiers, _ character: Character?) -> Bool {
    modifiers.subtracting(.option) == .command && character == "q"
  }

  public var quitsDew: Bool { !isFake && Self.quitsDew(modifiers, key.character) }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.key == rhs.key && lhs.modifiers == rhs.modifiers && lhs.displayKey == rhs.displayKey
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(key.character)
    hasher.combine(modifiers.rawValue)
    hasher.combine(displayKey)
  }

  /// Keycap tokens: modifiers (shift, command, control, option, function) then the key token.
  public var strings: [String] {
    let keyString = displayKey ?? key.string
    return modifiers.flagStrings + (keyString.isEmpty ? [] : [keyString])
  }

  public init?(strings: [String]) {
    var flagStrings = strings
    guard let keyString = flagStrings.popLast(), let key = ShortcutKey(string: keyString),
          let modifiers = ShortcutModifiers(flagStrings: flagStrings) else { return nil }
    self.init(key, modifiers)
  }

  /// A shortcut is "single key" if it has no modifier other than ⇧.
  public var isSingleKey: Bool { modifiers.subtracting(.shift).isEmpty }

  /// Whether Dew runs it after a page that had the key first passes on it (`KeyEventPipeline.secondPassMatch`): a ⌘
  /// shortcut, a layer-behind or reserved one, and under "Always the website" (`everyKey`) any with ⌥ or ⌃. Never a single
  /// key there: Blink reports a key-down it didn't cancel as unhandled even when it acts on the key later, so the key
  /// would run in the page and in Dew. `commandLayerBehind`: its command's keys all wait for the page
  /// (`CommandEnvironment.isLayerBehind`), asked last.
  public func runsAfterPage(everyKey: Bool, commandLayerBehind: @autoclosure () -> Bool) -> Bool {
    modifiers.contains(.command) || layerBehind || reserved || (everyKey && !isSingleKey) || commandLayerBehind()
  }

  public var description: String { strings.joined(separator: " ") }

  /// Human readable glyph form, e.g. "⇧⌘T", "D", "⌥Space".
  public var glyphDescription: String {
    let keyText: String
    switch key {
    case .upArrow: keyText = "↑"
    case .downArrow: keyText = "↓"
    case .leftArrow: keyText = "←"
    case .rightArrow: keyText = "→"
    case .space: keyText = "Space"
    case .escape: keyText = "⎋"
    case .return: keyText = "⏎"
    case .tab: keyText = "⇥"
    case .delete: keyText = "⌫"
    // Keys typed as private-use characters print nothing: written out instead (key caps draw their SF Symbols).
    case .deleteForward: keyText = "⌦"
    case .pageUp: keyText = "Page Up"
    case .pageDown: keyText = "Page Down"
    case .home: keyText = "Home"
    case .end: keyText = "End"
    case .clear: keyText = "Clear"
    default: keyText = displayKey ?? String(key.character).uppercased()
    }
    return modifiers.glyphs + keyText
  }

  // Legacy Codable format: `{ "key": String(character), "modifier": UInt }` (the dispatch flags aren't persisted).
  enum CodingKeys: String, CodingKey { case key, modifier }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    guard let character = try container.decode(String.self, forKey: .key).first else {
      throw DecodingError.dataCorruptedError(forKey: .key, in: container, debugDescription: "empty key")
    }
    self.init(ShortcutKey(character), ShortcutModifiers(rawValue: try container.decode(UInt.self, forKey: .modifier)))
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(String(key.character), forKey: .key)
    try container.encode(modifiers.rawValue, forKey: .modifier)
  }
}

public extension Shortcut {
  /// The modifier set used for matching: arrow and Page Up / Page Down shortcuts implicitly include `.function` (macOS
  /// sets fn on their key events) unless fn is the override modifier (in which case it is stripped from events instead).
  func matchingModifiers(overrideFlag: ShortcutModifiers) -> ShortcutModifiers {
    var flags = modifiers
    if (key.isArrow || key == .pageUp || key == .pageDown) && overrideFlag != .function { flags.formUnion(.function) }
    return flags
  }
}
