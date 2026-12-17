import AppKit
import Carbon.HIToolbox

/// A key event, decoupled from `NSEvent` so the pipeline is testable and can be fed from the NSEvent monitor or from
/// the engine's unconsumed-key callback. Modifiers are read from the event itself (never from hardware state).
public struct KeyEvent: Sendable, Equatable {
  public var keyCode: UInt16
  /// Raw `NSEvent.modifierFlags` bits.
  public var modifiers: ShortcutModifiers
  public var characters: String?
  public var charactersIgnoringModifiers: String?
  public var isARepeat: Bool
  public var timestamp: TimeInterval

  public init(keyCode: UInt16, modifiers: ShortcutModifiers = [], characters: String?, charactersIgnoringModifiers: String? = nil,
              isARepeat: Bool = false, timestamp: TimeInterval) {
    self.keyCode = keyCode; self.modifiers = modifiers; self.characters = characters
    self.charactersIgnoringModifiers = charactersIgnoringModifiers ?? characters; self.isARepeat = isARepeat; self.timestamp = timestamp
  }

  /// From a `.keyDown` / `.keyUp` NSEvent (don't call with `.flagsChanged`: `characters` would throw).
  public init(_ event: NSEvent) {
    self.keyCode = event.keyCode
    self.modifiers = ShortcutModifiers(rawValue: event.modifierFlags.rawValue)
    self.characters = event.characters
    self.charactersIgnoringModifiers = event.charactersIgnoringModifiers
    self.isARepeat = event.isARepeat
    self.timestamp = event.timestamp
  }

  /// Modifiers that matter for shortcuts (⌘⌃⌥⇧fn).
  public var relevantModifiers: ShortcutModifiers { modifiers.intersection(.flagsThatMatter) }

  /// A key that switches the input source (`KeyCode.inputSourceKeys`): never a shortcut.
  public var switchesInputSource: Bool { KeyCode.inputSourceKeys.contains(keyCode) }

  /// Rebuild an NSEvent (the main menu's ⌘ + digit event, `KeyEventPipeline.menuEvent`).
  public func nsEvent(type: NSEvent.EventType, windowNumber: Int) -> NSEvent? {
    NSEvent.keyEvent(with: type, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: modifiers.rawValue), timestamp: timestamp,
                     windowNumber: windowNumber, context: nil, characters: characters ?? "", charactersIgnoringModifiers: charactersIgnoringModifiers ?? "",
                     isARepeat: isARepeat, keyCode: keyCode)
  }
}

public extension NSEvent {
  /// The character a ⌘ shortcut on this key-down is, lowercased: `characters`, which has the layout's ⌘ table (QWERTY
  /// on Dvorak – QWERTY ⌘, Latin on Russian, Greek, Hebrew…), falling back to `charactersIgnoringModifiers`. For quick
  /// ⌘Q / ⌘V checks outside the pipeline; the pipeline matches with `KeyTranslating`.
  var commandKeyCharacter: String? {
    let characters = self.characters?.lowercased()
    if let characters, characters.unicodeScalars.allSatisfy(\.isASCII), !characters.isEmpty { return characters }
    return charactersIgnoringModifiers?.lowercased() ?? characters
  }

  /// A key-down of Space with no other meaning: a focused button, row or switch takes it as a press. Not an input-source
  /// key, which types a space on a JIS keyboard (`KeyCode.inputSourceKeys`).
  var isSpaceKey: Bool { charactersIgnoringModifiers == " " && !KeyCode.inputSourceKeys.contains(keyCode) }
}

public enum KeyCode {
  public static let escape: UInt16 = 53
  public static let leftArrow: UInt16 = 123
  public static let rightArrow: UInt16 = 124
  public static let downArrow: UInt16 = 125
  public static let upArrow: UInt16 = 126
  public static let arrows: Set<UInt16> = [123, 124, 125, 126]
  /// The keys that switch the input source instead of typing: JIS 英数 (Eisu, 102) and かな (Kana, 104), which are also
  /// where macOS puts the HID LANG2 / LANG1 keys (a Korean keyboard's 한자 Hanja and 한/영 Han/Yeong keys). On a JIS
  /// keyboard macOS gives them a space, in the event's characters and in the layout's table, so matched by character
  /// they'd be Space. The input method has them, never a shortcut, whatever the modifiers. Not ¥ (93), _ (94) or the
  /// keypad's comma (95): JIS keys that type their character. Caps Lock and fn (Globe), which can switch the input
  /// source too, send no key-down.
  public static let inputSourceKeys: Set<UInt16> = [UInt16(kVK_JIS_Eisu), UInt16(kVK_JIS_Kana)]
}

/// What a physical key stands for in shortcut matching, on the active keyboard layout.
public struct ShortcutKeyCharacters: Sendable, Equatable {
  /// The character the layout prints on the key, lowercased: what a shortcut follows (as in macOS). With ⌘
  /// held, the layout's ⌘ table (Dvorak – QWERTY ⌘ has QWERTY there). On a non-Latin layout (Russian, Greek, Hebrew,
  /// Korean…) always the ⌘ table, which is Latin, so single keys and ⌥ / ⌃ shortcuts work there too.
  public var label: Character?
  /// A digit-row key whose digit needs ⇧ (French AZERTY's & é " ' (…, Czech's + ě š…): that digit, for ⌥ / ⇧ / ⌃
  /// shortcuts on digits (⌥1–⌥9 favorites).
  public var digit: Character?
  /// The number-row key's digit by key code (US 1…0), on every layout but Dvorak – Left / Right Hand, whose number rows
  /// are rearranged: ⌘ alone + that key is ⌘ + the digit, whatever it types (Chrome's `cr_firesForKeyEquivalentEvent`;
  /// Czech's ⌘ + "+" is ⌘1, French PC's ⌘ + "-" is ⌘6).
  public var numberRowDigit: Character?

  public init(label: Character?, digit: Character? = nil, numberRowDigit: Character? = nil) {
    self.label = label; self.digit = digit; self.numberRowDigit = numberRowDigit
  }
}

/// Translates a physical key to the characters shortcuts are matched by, on the active keyboard layout.
@MainActor
public protocol KeyTranslating: AnyObject {
  /// `command`: ⌘ is held (the layout's ⌘ table applies).
  func shortcutCharacters(forKeyCode keyCode: UInt16, command: Bool) -> ShortcutKeyCharacters
  /// Whether some key of the layout types `character` (lowercased) without ⇧ or ⌥, or is that digit (`digit` above):
  /// labels show ⌘+ for ⌘= where the layout has a "+" key and no "=" key.
  func types(_ character: Character) -> Bool
  /// Current keyboard layout input source id (e.g. `com.apple.keylayout.French`).
  var currentLayoutID: String? { get }
  /// The key macOS gives a ⌘ shortcut on `character` when the layout has no key printing it under ⌘ (off the number
  /// row, which is digits under ⌘): AppKit's automatic key-equivalent localization, as macOS menus show it. French
  /// ⌘[ / ⌘] are ⌘ + the ^ / $ keys, German ⌘Ö / ⌘Ä, Spanish ⌘Ñ / ⌘´, French PC ⌘- (Zoom Out) ⌘). Nil when a key
  /// prints it, macOS gives it none, or it hasn't been asked for (`SystemKeyTranslator.prepareCommandKeys`).
  func commandKeyCode(for character: Character, modifiers: ShortcutModifiers) -> UInt16?
  /// The other way round: the character of the ⌘ shortcut macOS puts on `keyCode` with `modifiers`, if any.
  func commandCharacter(forKeyCode keyCode: UInt16, modifiers: ShortcutModifiers) -> Character?
  /// Ask macOS for its keys for `shortcuts` ahead of `commandKeyCode` / `commandCharacter` (`ShortcutStore` calls it
  /// after every rebuild).
  func prepareCommandKeys(for shortcuts: [Shortcut])
}

public extension KeyTranslating {
  func commandKeyCode(for character: Character, modifiers: ShortcutModifiers) -> UInt16? { nil }
  func commandCharacter(forKeyCode keyCode: UInt16, modifiers: ShortcutModifiers) -> Character? { nil }
  func prepareCommandKeys(for shortcuts: [Shortcut]) {}
}

/// One keyboard layout's `uchr` data, translated key by key with `UCKeyTranslate`.
/// Built from an input source without selecting it, so tests can load any installed layout
/// (`KeyboardLayoutCharacters(sourceID: "com.apple.keylayout.Dvorak")`).
@MainActor
public final class KeyboardLayoutCharacters {
  public let sourceID: String?
  public let isASCIICapable: Bool
  private let layoutData: Data?
  private var cache: [Int: ShortcutKeyCharacters] = [:]
  /// The physical keyboard type the layout is read for (`LMGetKbdType`'s, the default): tests read a JIS keyboard's keys
  /// on any Mac. Set before the first translation (results are cached).
  var keyboardType: UInt32?
  private lazy var typedCharacters: Set<Character> = computeTyped()

  /// The main block's keys (letters, digits, punctuation, ISO § key), the ones a layout puts characters on.
  nonisolated public static let mainBlockKeyCodes: [UInt16] = Array(0...50).filter { ![36, 48, 49].contains($0) }
  /// The digit row, 1…0.
  nonisolated public static let digitRowKeyCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]

  /// The digit a number-row key is under ⌘ alone (`ShortcutKeyCharacters.numberRowDigit`).
  nonisolated public static func numberRowDigit(_ keyCode: UInt16, layoutID: String?) -> Character? {
    guard let index = digitRowKeyCodes.firstIndex(of: keyCode) else { return nil }
    if let layoutID, ["com.apple.keylayout.Dvorak-Left", "com.apple.keylayout.Dvorak-Right"].contains(layoutID) { return nil }
    return Character("\((index + 1) % 10)")
  }

  public init(source: TISInputSource) {
    sourceID = Self.property(source, kTISPropertyInputSourceID) as? String
    isASCIICapable = (Self.property(source, kTISPropertyInputSourceIsASCIICapable) as? Bool) ?? true
    layoutData = Self.property(source, kTISPropertyUnicodeKeyLayoutData) as? Data
  }

  /// An installed layout by input source id, or nil.
  public convenience init?(sourceID: String) {
    let properties = [kTISPropertyInputSourceID as String: sourceID] as CFDictionary
    guard let sources = TISCreateInputSourceList(properties, true)?.takeRetainedValue() as? [TISInputSource],
          let source = sources.first else { return nil }
    self.init(source: source)
  }

  public func shortcutCharacters(forKeyCode keyCode: UInt16, command: Bool) -> ShortcutKeyCharacters {
    let cacheKey = Int(keyCode) << 1 | (command ? 1 : 0)
    if let cached = cache[cacheKey] { return cached }
    // An input-source key stands for nothing: its JIS space isn't Space.
    if KeyCode.inputSourceKeys.contains(keyCode) { return ShortcutKeyCharacters(label: nil) }
    var result = ShortcutKeyCharacters(label: nil, numberRowDigit: Self.numberRowDigit(keyCode, layoutID: sourceID))
    let modifiers = command || !isASCIICapable ? cmdKey : 0
    result.label = translate(keyCode, modifiers: modifiers) ?? USKeyLayout.characters[keyCode]
    if Self.digitRowKeyCodes.contains(keyCode), let label = result.label, !label.isNumber,
       let shifted = translate(keyCode, modifiers: modifiers | shiftKey), shifted.isASCII, shifted.isNumber {
      result.digit = shifted
    }
    cache[cacheKey] = result
    return result
  }

  public func types(_ character: Character) -> Bool { typedCharacters.contains(character) }

  /// Whether a ⌘ shortcut on `character` has its key without macOS's help: a key prints it under ⌘ off the number row
  /// (it follows that key's label), or it's a digit the number row is under ⌘ (by key code). French PC's "-" is only on
  /// the 6 key, a digit under ⌘, so ⌘- isn't.
  public func typesUnderCommand(_ character: Character) -> Bool {
    commandTyped.contains(character)
      || (character.isNumber && Self.digitRowKeyCodes.contains { Self.numberRowDigit($0, layoutID: sourceID) == character })
  }

  /// The ⌘ shortcuts among `shortcuts` on a character whose key only macOS can give on this layout
  /// (`typesUnderCommand` is false): what `SystemKeyTranslator.prepareCommandKeys` asks AppKit about. Not arrows,
  /// Space, Return and the like: they're keys, the same on every layout.
  public func commandShortcutsNoKeyPrints(_ shortcuts: [Shortcut]) -> [Shortcut] {
    shortcuts.filter { shortcut in
      let character = shortcut.key.character
      let printing = !character.isWhitespace
        && character.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value) }
      return shortcut.modifiers.contains(.command) && printing && !typesUnderCommand(character)
    }
  }

  private lazy var commandTyped: Set<Character> = Set(Self.mainBlockKeyCodes.compactMap { keyCode in
    Self.numberRowDigit(keyCode, layoutID: sourceID) == nil ? shortcutCharacters(forKeyCode: keyCode, command: true).label : nil
  })

  private func computeTyped() -> Set<Character> {
    var typed = Set<Character>()
    for keyCode in Self.mainBlockKeyCodes {
      for command in [false, true] {
        let characters = shortcutCharacters(forKeyCode: keyCode, command: command)
        if let label = characters.label { typed.insert(label) }
        if let digit = characters.digit { typed.insert(digit) }
      }
    }
    return typed
  }

  /// `UCKeyTranslate` with dead keys off, lowercased (`modifiers`: Carbon `cmdKey` / `shiftKey` bits).
  func translate(_ keyCode: UInt16, modifiers: Int) -> Character? {
    guard let string = rawTranslate(keyCode, modifiers: modifiers), !string.isEmpty else { return nil }
    return string.lowercased().first
  }

  /// The characters a key press produces with `flags` (⌘ ⇧ ⌥ ⌃), as `NSEvent.characters` has them: tests build the
  /// events a layout would deliver.
  public func eventCharacters(forKeyCode keyCode: UInt16, flags: ShortcutModifiers) -> String? {
    var modifiers = 0
    if flags.contains(.command) { modifiers |= cmdKey }
    if flags.contains(.shift) { modifiers |= shiftKey }
    if flags.contains(.option) { modifiers |= optionKey }
    if flags.contains(.control) { modifiers |= controlKey }
    // A dead key types nothing yet (its accent waits for the next key), as its NSEvent has it.
    return rawTranslate(keyCode, modifiers: modifiers, deadKeys: true)
  }

  private func rawTranslate(_ keyCode: UInt16, modifiers: Int, deadKeys: Bool = false) -> String? {
    guard let layoutData else { return nil }
    var deadKeyState: UInt32 = 0
    var length = 0
    var buffer = [UniChar](repeating: 0, count: 4)
    let status = layoutData.withUnsafeBytes { bytes -> OSStatus in
      guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return -1 }
      return UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDown), UInt32(modifiers >> 8) & 0xFF, keyboardType ?? UInt32(LMGetKbdType()),
                            OptionBits(deadKeys ? 0 : kUCKeyTranslateNoDeadKeysMask), &deadKeyState, 4, &length, &buffer)
    }
    guard status == noErr else { return nil }
    return String(utf16CodeUnits: buffer, count: length)
  }

  /// The key a person presses for `shortcut` on this layout, the one the pipeline matches it on: ⌘ + a digit is its
  /// number-row key (by key code, but on Dvorak – Left / Right Hand), anything else the key printing its character
  /// (with ⌘'s table when it has ⌘), or the digit-row key whose shifted digit it is. Nil when no key types it without
  /// more modifiers (German ⌘[: no key prints [). For system hot keys, which go by key code.
  public func keyCode(for shortcut: Shortcut) -> UInt16? {
    let character = Character(String(shortcut.key.character).lowercased())
    let command = shortcut.modifiers.contains(.command)
    if command, character.isNumber,
       let keyCode = Self.digitRowKeyCodes.first(where: { Self.numberRowDigit($0, layoutID: sourceID) == character }) {
      return keyCode
    }
    return keyCode(typing: character, command: command)
      ?? Self.digitRowKeyCodes.first { shortcutCharacters(forKeyCode: $0, command: command).digit == character }
  }

  /// The key code that types `character` (lowercased, no ⇧ / ⌥) on this layout, preferring the main block.
  public func keyCode(typing character: Character, command: Bool = false) -> UInt16? {
    Self.mainBlockKeyCodes.first { shortcutCharacters(forKeyCode: $0, command: command).label == character }
  }

  private static func property(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
    guard let pointer = TISGetInputSourceProperty(source, key) else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
  }
}

/// The active keyboard layout's shortcut characters. Follows the input source as it changes: the layout is looked up
/// on every key (one `TISCopyCurrentKeyboardLayoutInputSource`), its translations are cached per layout id.
/// `layoutID` pins one installed layout instead (tests).
@MainActor
public final class SystemKeyTranslator: KeyTranslating {
  private let pinnedLayoutID: String?
  private var layouts: [String: KeyboardLayoutCharacters] = [:]
  /// macOS's keys for ⌘ shortcuts no key prints, by layout id (`prepareCommandKeys`). Kept across invalidations: a
  /// layout id's keys don't change.
  private var commandKeys: [String: CommandKeys] = [:]

  private struct CommandKeys {
    /// Modifiers' raw value → key code → character.
    var characters: [UInt: [UInt16: Character]] = [:]
    /// "character|modifiers" → key code.
    var keyCodes: [String: UInt16] = [:]
    /// The "character|modifiers" asked for (with or without an answer).
    var asked: Set<String> = []
  }

  public init(layoutID: String? = nil) {
    pinnedLayoutID = layoutID
  }

  public var currentLayoutID: String? {
    if let pinnedLayoutID { return pinnedLayoutID }
    guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
    return Self.sourceID(source)
  }

  /// Drop cached translations (keyboard input source changed: a custom layout may have been reinstalled). macOS's keys
  /// (`commandKeys`) stay: asking AppKit costs 25–40 ms a layout, and this runs on every input source change, so
  /// dropping them would ask again on each switch back; AppKit gives a layout id the same keys each time. (A custom
  /// layout reinstalled under the same id with other keys keeps its old answers until Dew restarts.)
  public func invalidate() { layouts = [:] }

  public func shortcutCharacters(forKeyCode keyCode: UInt16, command: Bool) -> ShortcutKeyCharacters {
    current?.shortcutCharacters(forKeyCode: keyCode, command: command)
      ?? ShortcutKeyCharacters(label: USKeyLayout.characters[keyCode], numberRowDigit: KeyboardLayoutCharacters.numberRowDigit(keyCode, layoutID: nil))
  }

  public func types(_ character: Character) -> Bool {
    current?.types(character) ?? USKeyLayout.typed.contains(character)
  }

  /// Asks AppKit which keys macOS gives `shortcuts`' ⌘ shortcuts that no key prints on the active layout: a menu item
  /// per such shortcut (localization on, its default), and each main-block key's event, as the system makes it, made
  /// once per modifier set; the item a key's event fires (`performKeyEquivalent`) is the shortcut macOS put there.
  /// Cached per layout id, so a layout costs it once and a shortcut asked for before nothing. Call when the layout or
  /// the mapping changes (`ShortcutStore.rebuild`), not per key.
  public func prepareCommandKeys(for shortcuts: [Shortcut]) {
    guard let current, let id = current.sourceID, id == liveLayoutID else { return }
    var keys = commandKeys[id] ?? CommandKeys()
    var bySet: [UInt: Set<Character>] = [:]
    for shortcut in current.commandShortcutsNoKeyPrints(shortcuts) {
      let set = shortcut.modifiers.intersection([.command, .shift, .option, .control]).rawValue
      if keys.asked.insert("\(shortcut.key.character)|\(set)").inserted { bySet[set, default: []].insert(shortcut.key.character) }
    }
    guard !bySet.isEmpty else { return }
    let source = CGEventSource(stateID: .hidSystemState)
    for (set, characters) in bySet {
      let flags = NSEvent.ModifierFlags(rawValue: set)
      let menus = characters.map { character -> (Character, NSMenu) in
        let menu = NSMenu()
        let item = NSMenuItem(title: "", action: #selector(KeyEquivalentProbe.fire(_:)), keyEquivalent: String(character))
        item.keyEquivalentModifierMask = flags
        item.target = KeyEquivalentProbe.shared
        menu.addItem(item)
        return (character, menu)
      }
      for keyCode in KeyboardLayoutCharacters.mainBlockKeyCodes {
        guard let cg = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) else { continue }
        cg.flags = CGEventFlags(rawValue: UInt64(set))
        guard let event = NSEvent(cgEvent: cg), let (character, _) = menus.first(where: { $0.1.performKeyEquivalent(with: event) }) else { continue }
        keys.characters[set, default: [:]][keyCode] = character
        if keys.keyCodes["\(character)|\(set)"] == nil { keys.keyCodes["\(character)|\(set)"] = keyCode }
      }
    }
    commandKeys[id] = keys
  }

  public func commandKeyCode(for character: Character, modifiers: ShortcutModifiers) -> UInt16? {
    guard let id = currentLayoutID else { return nil }
    return commandKeys[id]?.keyCodes["\(character)|\(modifiers.intersection([.command, .shift, .option, .control]).rawValue)"]
  }

  public func commandCharacter(forKeyCode keyCode: UInt16, modifiers: ShortcutModifiers) -> Character? {
    guard let id = currentLayoutID else { return nil }
    return commandKeys[id]?.characters[modifiers.intersection([.command, .shift, .option, .control]).rawValue]?[keyCode]
  }

  private var liveLayoutID: String? {
    guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
    return Self.sourceID(source)
  }

  /// `KeyboardLayoutCharacters.keyCode(for:)` on the active layout (US positions without one).
  public func keyCode(for shortcut: Shortcut) -> UInt16? {
    guard let current else { return USKeyLayout.keyCode(for: Character(String(shortcut.key.character).lowercased())) }
    return current.keyCode(for: shortcut)
  }

  private var current: KeyboardLayoutCharacters? {
    guard let id = currentLayoutID else { return nil }
    if let layout = layouts[id] { return layout }
    let layout: KeyboardLayoutCharacters?
    if pinnedLayoutID != nil {
      layout = KeyboardLayoutCharacters(sourceID: id)
    } else if let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() {
      layout = KeyboardLayoutCharacters(source: source)
    } else {
      layout = nil
    }
    layouts[id] = layout
    return layout
  }

  private static func sourceID(_ source: TISInputSource) -> String? {
    guard let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
  }
}

/// The target of `SystemKeyTranslator.prepareCommandKeys`' menu items: an item needs one to match (it does nothing).
@MainActor
private final class KeyEquivalentProbe: NSObject {
  static let shared = KeyEquivalentProbe()
  @objc func fire(_ sender: NSMenuItem) {}
}
