import Foundation
import Observation

/// A press of the Search from anywhere hot key (`ShortcutStore.searchFromAnyAppPress`).
public enum SearchFromAnyAppPress: Equatable, Sendable {
  /// ⌥⌘N's bar, over the app in front.
  case search
  /// Dew is in front: the command these keys are on inside Dew.
  case inApp(CommandID)
  case nothing
}

/// Shortcut mappings: defaults (Modern/Classic), per-command remaps (persisted by command id), keyboard-layout
/// conversion.
@MainActor
@Observable
public final class ShortcutStore {
  @ObservationIgnored public let settings: CommandSettingsStore
  /// Remappable command ids in registry order (commands with a persisted id and a command-bar row).
  @ObservationIgnored public let remappableOrder: [CommandID]
  @ObservationIgnored public private(set) var remappableIDs: Set<CommandID>
  /// The person's own commands (`UserCommands`), remappable after Dew's: set as the tweaks change.
  @ObservationIgnored public var extraRemappableOrder: [CommandID] = [] {
    didSet {
      guard extraRemappableOrder != oldValue else { return }
      remappableIDs = Set(remappableOrder + extraRemappableOrder)
      rebuild()
    }
  }

  /// Default mapping with remaps applied; remapped commands are removed and re-appended (they move to the end).
  public private(set) var standardMapping: ShortcutMapping = ShortcutMapping()
  /// Standard mapping converted through the keyboard-layout table. What the dispatcher uses.
  public private(set) var appMapping: ShortcutMapping = ShortcutMapping()
  /// Layout table in effect (`nil` → physical US/ABC positions are matched).
  public private(set) var layoutTable: KeyboardLayoutTable?
  public private(set) var layoutID: String?
  @ObservationIgnored public var customLayoutTables: [KeyboardLayoutTable] = []
  /// The active keyboard layout's keys (the app's `SystemKeyTranslator`; `nil`: US/ABC labels). Labels ask it how a
  /// key reads (`keycap`), and every rebuild asks it for macOS's keys for the shortcuts in use
  /// (`KeyTranslating.prepareCommandKeys`), before menus and labels read them.
  @ObservationIgnored public weak var translator: (any KeyTranslating)? {
    didSet { prepareCommandKeys() }
  }

  /// How many favorite places Go to favorite binds keys for (`BrowserLibrary.favoriteLimit`, set by `BrowserActions`):
  /// one past them binds nothing, its default ⌥ digit and any key the person gave it, which stays saved and binds again
  /// once the rows come back. Six until told: today's ⌥1–⌥6.
  public var favoritePlaces = BrowserLibrary.defaultFavoriteLimit {
    didSet { if favoritePlaces != oldValue { rebuild() } }
  }

  /// Bumped on every mapping change (menus rebuild their key equivalents).
  public private(set) var revision = 0

  public init(settings: CommandSettingsStore, remappableOrder: [CommandID], layoutID: String? = nil) {
    self.settings = settings
    self.remappableOrder = remappableOrder
    self.remappableIDs = Set(remappableOrder)
    self.layoutID = layoutID
    self.settings.onKeysChange = { [weak self] in self?.rebuild() }
    rebuild()
  }

  public var mappingMode: ShortcutMappingMode { settings.settings.shortcutMappingMode }

  /// The mapping mode's defaults (`DefaultShortcuts.defaults(for:websiteFirst:)`), with Command line on ⇧⌘K under
  /// "Always the website". Kept per mode and that choice: every row of Preferences › Shortcuts asks for them (`isDefault`)
  /// each time it's drawn, and building them (`yieldingLast`) on each ask held the main thread while a recording redrew
  /// the rows. Go to favorite only for the places "Favorite rows" holds (`favoritePlaces`).
  public var defaultStandardMapping: ShortcutMapping {
    let mode = mappingMode, websiteFirst = settings.settings.websiteFirst, places = favoritePlaces
    if let cached = cachedDefaults, cached.mode == mode, cached.websiteFirst == websiteFirst, cached.places == places {
      return cached.mapping
    }
    var mapping = DefaultShortcuts.defaults(for: mode, websiteFirst: websiteFirst)
    Self.dropFavoritePlaces(from: places, in: &mapping)
    cachedDefaults = (mode, websiteFirst, places, mapping)
    return mapping
  }
  @ObservationIgnored private var cachedDefaults: (mode: ShortcutMappingMode, websiteFirst: Bool, places: Int, mapping: ShortcutMapping)?

  /// Go to favorite from place `first` on binds nothing (`favoritePlaces`).
  static func dropFavoritePlaces(from first: Int, in mapping: inout ShortcutMapping) {
    for place in first..<max(first, BrowserLibrary.favoriteCeiling) { mapping.remove(.goToFavorite(place)) }
  }

  // MARK: Queries

  public func shortcuts(for id: CommandID) -> [Shortcut] { standardMapping[id] ?? [] }

  /// Single-key shortcuts are disabled when "Allow single key shortcuts" is off.
  public func isDisabled(_ shortcut: Shortcut) -> Bool {
    !settings.settings.enableSingleKeyShortcuts && shortcut.isSingleKey
  }

  /// Set by the environment: whether a command's keys reach Dew over a page whatever "When shortcuts clash" says (a global
  /// command runs before the page, a layer-behind one after it: `CommandEnvironment.isGlobal` / `isLayerBehind`).
  @ObservationIgnored public var commandRunsOverPages: (CommandID) -> Bool = { _ in false }

  /// A key of `id`'s that never runs while a page has the keyboard: under "Always the website" a single key (none or ⇧
  /// only) stays the page's, also when the page passes on it (`Shortcut.runsAfterPage`, the rule the key pipeline
  /// follows). It still runs from Dew's own UI and with the override key held, so it isn't disabled; but hints leave it
  /// out (`hintShortcut`) and Settings › Shortcuts shows it off (`offReason`), as single keys while they're off.
  public func isOffOverPages(_ shortcut: Shortcut, for id: CommandID) -> Bool {
    guard settings.settings.shortcutPreference == .preferWebsite else { return false }
    return !shortcut.runsAfterPage(everyKey: true, commandLayerBehind: commandRunsOverPages(id))
  }

  /// Why a shortcut is off, for its keys in Preferences › Shortcuts (tooltip and VoiceOver hint); nil while it works.
  /// `id`: its command, for a key that's off over pages (`isOffOverPages`), or a Search from anywhere key saved before the
  /// recorder refused it, which works inside Dew only (`systemWideProblem`).
  public func offReason(_ shortcut: Shortcut, for id: CommandID? = nil) -> String? {
    if isDisabled(shortcut) { return "Single-key shortcuts are off" }
    if id == .searchFromAnyApp, let problem = Self.systemWideProblem(shortcut, glyphs: glyphs(for: shortcut)) { return "Inside Dew only. \(problem)" }
    guard let id, isOffOverPages(shortcut, for: id) else { return nil }
    let control = settings.settings.overrideModifier == .control
    // The override key held makes it Dew's there; said only where macOS leaves that key to the app. With fn, for ↑ and ↓
    // only (Page Up / Down, which Dew reads as the arrows): fn with ← or → is Home or End, and macOS keeps fn with letters
    // (fn-A the Dock, fn-F full screen, fn-Q a Quick Note). With Control, not for Space or a plain arrow: macOS keeps
    // ⌃Space (the previous input source), ⌃↑ (Mission Control), ⌃↓ (the app's windows) and ⌃← / ⌃→ (Spaces).
    let arrow = [ShortcutKey.upArrow, .downArrow, .leftArrow, .rightArrow].contains(shortcut.key)
    let holds = control ? !(shortcut.modifiers.isEmpty && (arrow || shortcut.key == .space))
      : shortcut.key == .upArrow || shortcut.key == .downArrow
    let hold = holds ? " Hold \(control ? "Control" : "fn") to use it there." : ""
    return "Off while a page has the keyboard (When shortcuts clash: Always the website).\(hold)"
  }

  /// Whether the user changed the command's shortcuts (Preferences › Shortcuts).
  public func isRemapped(_ id: CommandID) -> Bool { settings.settings.remappedCommands[id.rawValue] != nil }

  /// The one shortcut every hint shows for a command right now (tooltips, keycaps, command bar rows, menus, toasts):
  /// `hintShortcut` as its key is on the active layout (`keycap`); `nil` when it has none.
  public func displayShortcut(for id: CommandID) -> Shortcut? {
    hintShortcut(for: id).map(keycap)
  }

  /// The command's shortcuts that do something here, in mapping order: not single keys while those are off
  /// (`isDisabled`), nor keys the page gets first (`isOffOverPages`). Hints pick from these, and so does
  /// `BrowserShortcutTable.lookup`.
  public func workingShortcuts(for id: CommandID) -> [Shortcut] {
    shortcuts(for: id).filter { !isDisabled($0) && !isOffOverPages($0, for: id) }
  }

  /// Which of the command's shortcuts hints show, before the layout (`displayShortcut`): in the active mapping with the
  /// user's remaps; `nil` when it has none, or only single keys while those are off or under "Always the website"
  /// (`isOffOverPages`). With more than one:
  /// - a remapped command: the user's own list, in their order (Classic: its first with ⌘ / ⌥ / ⌃, if any);
  /// - Modern: the first in the mapping's order (Dew's own keys come before the browser aliases);
  /// - Classic: the browser shortcut (Chrome's / the classic ones, with ⌘ / ⌥ / ⌃) with the fewest modifiers, the
  ///   command's own or its active-page twin's (`DefaultShortcuts.activePageTwins`: ⌘[ for Go back, ⌘W for Done, ⌘L
  ///   for Edit link), else the command's first with ⌘ / ⌥ / ⌃, else its first (Make subpage ⌥→, not ⇧>).
  public func hintShortcut(for id: CommandID) -> Shortcut? {
    let own = workingShortcuts(for: id)
    if isRemapped(id) {
      return mappingMode == .classic ? own.first { !$0.isSingleKey } ?? own.first : own.first
    }
    guard mappingMode == .classic else { return own.first }
    let browser = own.filter { !$0.isSingleKey && DefaultShortcuts.isBrowserShortcut($0, for: id) }
    // `min(by:)` keeps the first of equals: mapping order breaks ties.
    if let best = browser.min(by: { $0.modifiers.flagStrings.count < $1.modifiers.flagStrings.count }) { return best }
    if let twin = DefaultShortcuts.activePageTwins[id], let shortcut = hintShortcut(for: twin) { return shortcut }
    return own.first { !$0.isSingleKey } ?? own.first
  }

  /// Keycap tokens of the command's hint shortcut (`displayShortcut`), `[]` when it has none: what tooltips and rows
  /// show.
  public func keycaps(for id: CommandID) -> [String] {
    displayShortcut(for: id)?.strings ?? []
  }

  /// The hint shortcut's text form ("⌘[", "⌥Space"), `nil` when it has none: what sentences show.
  public func glyphs(for id: CommandID) -> String? {
    displayShortcut(for: id)?.glyphDescription
  }

  // MARK: Labels

  /// Keycap tokens of a shortcut on the active layout (`["command", "^"]` for French ⌘[): `keycap(_:)`'s spelling.
  public func keycaps(for shortcut: Shortcut) -> [String] { keycap(shortcut).strings }

  /// A shortcut's text form on the active layout ("⌘&" for AZERTY ⌘1): the text twin of `keycaps(for:)`.
  public func glyphs(for shortcut: Shortcut) -> String { keycap(shortcut).glyphDescription }

  /// A shortcut as the person presses it on the active layout: the one label function for keycaps, tooltips and menus.
  /// Moved by the layout table (German ⌥[ is ⌥5); a ⌘ shortcut whose character no key prints on the key macOS gives
  /// it (French ⌘[ is ⌘^, German ⌘Ö); ⌘ + a digit on the number-row key that is it (AZERTY ⌘1 is ⌘&, as macOS's
  /// menus show it); ⌘= as ⌘+ where the layout has a "+" key and macOS gives "=" none (German, Nordic: Zoom In).
  /// Letters and other characters show as they are.
  public func keycap(_ shortcut: Shortcut) -> Shortcut {
    guard !shortcut.isFake else { return shortcut }
    let converted = layoutTable?.convert(shortcut) ?? shortcut
    if converted.modifiers.intersection(.flagsThatMatter) == .command, converted.key.character.isNumber,
       let key = numberRowLabel(converted.key.character), !key.isNumber {
      return Shortcut(ShortcutKey(key), converted.modifiers, layerBehind: converted.layerBehind, reserved: converted.reserved)
    }
    if converted.modifiers.contains(.command),
       let key = translator?.commandKeyCode(for: converted.key.character, modifiers: converted.modifiers).flatMap(label(ofKeyCode:)) {
      return Shortcut(ShortcutKey(key), converted.modifiers, layerBehind: converted.layerBehind, reserved: converted.reserved)
    }
    if converted.key.character == "=", !types("="), types("+") {
      return Shortcut(ShortcutKey("+"), converted.modifiers, layerBehind: converted.layerBehind, reserved: converted.reserved)
    }
    return converted
  }

  /// A shortcut converted through the layout table, as the dispatcher's mapping has it.
  public func onLayout(_ shortcut: Shortcut) -> Shortcut { layoutTable?.convert(shortcut) ?? shortcut }

  /// Whether the active layout types a character without ⇧ / ⌥ (`KeyTranslating.types`; US/ABC without a translator).
  private func types(_ character: Character) -> Bool { translator?.types(character) ?? USKeyLayout.typed.contains(character) }

  /// The label of `keyCode` on the active layout.
  private func label(ofKeyCode keyCode: UInt16) -> Character? {
    translator?.shortcutCharacters(forKeyCode: keyCode, command: false).label
  }

  /// The label of the number-row key that is `digit` under ⌘ (AZERTY's & key for 1).
  private func numberRowLabel(_ digit: Character) -> Character? {
    guard let translator else { return nil }
    return KeyboardLayoutCharacters.digitRowKeyCodes.first { translator.shortcutCharacters(forKeyCode: $0, command: true).numberRowDigit == digit }
      .flatMap(label(ofKeyCode:))
  }

  public func isDefault(_ id: CommandID) -> Bool {
    (defaultStandardMapping[id] ?? []) == (standardMapping[id] ?? [])
  }

  public var isDefaultMapping: Bool { standardMapping == defaultStandardMapping }

  /// Dew's commands and the person's own (`extraRemappableOrder`) with saved keys: what "Reset to default" resets.
  public var remappedCount: Int {
    (remappableOrder + extraRemappableOrder).filter { settings.settings.remappedCommands[$0.rawValue] != nil }.count
  }

  /// Search from anywhere's key in other apps (`QuickSearchHotKey`): its first key other apps can give up
  /// (`systemWideProblem`), unless its switch in Preferences › Shortcuts is off. Inside Dew its keys are an ordinary
  /// command's, switch or not.
  public var searchFromAnyAppShortcut: Shortcut? {
    settings.settings.searchFromAnyApp ? searchFromAnyAppKeys : nil
  }

  /// Search from anywhere's key in other apps while its switch is on: the one Settings › Shortcuts names on the switch.
  public var searchFromAnyAppKeys: Shortcut? {
    shortcuts(for: .searchFromAnyApp).first { Self.systemWideProblem($0, glyphs: "") == nil }
  }

  /// Why `shortcut` can't be Search from anywhere's key while another app is in front, or nil. A Carbon hot key takes its
  /// keys from every app: measured on macOS 26 and 27 (2026-11-27), a background app holding J, Space, ⇧K, F5, ⌥L or ⌃U
  /// got every press and the app in front typed none of them. So it needs ⌘, ⌥ or ⌃, and never a key macOS, text
  /// editing or quitting Dew has (`HelpShortcutRules.macOS` / `.editing`,
  /// `Shortcut.quitsDew`: ⌘V taken would stop pasting in every app), nor fn (F-keys come with it: Dew's shortcuts have
  /// none yet). `glyphs` writes it as the person reads it.
  public static func systemWideProblem(_ shortcut: Shortcut, glyphs: String) -> String? {
    let plain = Shortcut(shortcut.key, shortcut.modifiers)
    if plain.quitsDew { return "\(glyphs) quits Dew." }
    if HelpShortcutRules.macOS.contains(plain) { return "\(glyphs) belongs to macOS." }
    if HelpShortcutRules.editing.contains(plain) { return "\(glyphs) is for copying, pasting and undoing text everywhere." }
    if plain.modifiers.contains(.function) { return "\(glyphs): fn and Globe shortcuts are macOS's." }
    guard !plain.modifiers.isDisjoint(with: [.command, .option, .control]) else { return "Add ⌘, ⌥ or ⌃, so other apps keep their keys." }
    return nil
  }

  /// What a press of the Search from anywhere hot key does (`QuickSearchHotKey`). Once registered, macOS sends it to Dew
  /// whichever app is in front, and AppKit's active state, which says when it's registered, lags the app in front: macOS
  /// puts Dew in front before AppKit makes it active (about 50 ms on an idle Mac, longer while Dew is busy), and a
  /// non-activating panel changes it with no notification (⌥⌘N's bar over another app). A press in between (⌘⇥ to Dew,
  /// then ⌥⌘N) showed the search over Dew, and the bar closed again as Dew's activation took the keyboard. The press goes
  /// by the app macOS has in front (`dewInFront`):
  /// - Dew: what the keys do inside Dew (Search from anywhere's own Lazy Search, or the command that wins a clash on them).
  /// - another app, with Dew holding the keyboard over it (`dewActive`: ⌥⌘N's bar is up): nothing.
  /// - another app: the search.
  public func searchFromAnyAppPress(dewInFront: Bool, dewActive: Bool) -> SearchFromAnyAppPress {
    guard let keys = searchFromAnyAppShortcut else { return .nothing }
    if dewInFront {
      let command = standardMapping.entries.first { !DefaultShortcuts.popupOnly.contains($0.id) && $0.shortcuts.contains(keys) }
      return command.map { .inApp($0.id) } ?? .nothing
    }
    return dewActive ? .nothing : .search
  }

  /// Shortcuts appearing more than once within the app mapping or within the popup mapping (each occurrence listed).
  public var conflictingShortcuts: [Shortcut] {
    func duplicates(in entries: [ShortcutMapping.Entry]) -> [Shortcut] {
      let all = entries.flatMap(\.shortcuts)
      var seen = Set<Shortcut>()
      var conflicting = Set<Shortcut>()
      for shortcut in all where !seen.insert(shortcut).inserted { conflicting.insert(shortcut) }
      return all.filter { conflicting.contains($0) }
    }
    let appEntries = standardMapping.entries.filter { !DefaultShortcuts.popupOnly.contains($0.id) }
    // A Peek-only key on a key that works over a Peek (`appCommandsTaken`): the Peek's row says so, once per key.
    let overPeek = popupOnlyEntries.flatMap(\.shortcuts).filter { !appCommandsTaken(by: $0).isEmpty }
    return duplicates(in: appEntries) + duplicates(in: popupMapping.entries) + overPeek
  }

  /// Commands whose shortcuts conflict with another command's in the same context (app or popup), and the Peek-only ones
  /// whose keys take an app command's over a Peek (`appCommandsTaken`).
  public var conflictingCommandIDs: Set<CommandID> {
    let appEntries = standardMapping.entries.filter { !DefaultShortcuts.popupOnly.contains($0.id) }
    func ids(in entries: [ShortcutMapping.Entry]) -> Set<CommandID> {
      var seen = Set<Shortcut>()
      var dupes = Set<Shortcut>()
      for s in entries.flatMap(\.shortcuts) where !seen.insert(s).inserted { dupes.insert(s) }
      return Set(entries.filter { $0.shortcuts.contains { dupes.contains($0) } }.map(\.id))
    }
    let overPeek = Set(popupOnlyEntries.filter { $0.shortcuts.contains { !appCommandsTaken(by: $0).isEmpty } }.map(\.id))
    return ids(in: appEntries).union(ids(in: popupMapping.entries).intersection(DefaultShortcuts.popupOnly)).union(overPeek)
  }

  /// The other commands that have `shortcut` too, in mapping order (Preferences › Shortcuts names them on a clashing
  /// row, whatever the search shows). Peek-only keys check popup peers, then the app commands they take over a Peek.
  public func commands(sharing shortcut: Shortcut, with id: CommandID) -> [CommandID] {
    if DefaultShortcuts.popupOnly.contains(id) {
      let peers = popupMapping.entries
        .filter { $0.id != id && $0.shortcuts.contains(shortcut) }
        .map { entry in DefaultShortcuts.popupBorrowing.first { $0.0 == entry.id }?.1 ?? entry.id }
      return peers + appCommandsTaken(by: shortcut).filter { !peers.contains($0) }
    }
    return standardMapping.entries
      .filter { $0.id != id && !DefaultShortcuts.popupOnly.contains($0.id) && $0.shortcuts.contains(shortcut) }
      .map(\.id)
  }

  // MARK: Over a Peek

  /// The Peek-only commands' entries (`closePeek`, `keepPopupAsPage`) as `popupMapping` holds them.
  private var popupOnlyEntries: [ShortcutMapping.Entry] {
    popupMapping.entries.filter { DefaultShortcuts.popupOnly.contains($0.id) }
  }

  /// The app commands whose keys work over a Peek (`DefaultShortcuts.overPeekCommands`) that a Peek-only key `shortcut`
  /// takes there (`peekMapping` leaves them out), compared as they're dispatched. `.peek` keeps both Peek-only commands
  /// and every command `.miniWindowPeek` lets through, so it alone is checked.
  private func appCommandsTaken(by shortcut: Shortcut) -> [CommandID] {
    let overrideFlag = settings.settings.overrideModifier.flag
    return overPeekEntries.entries
      .filter { entry in entry.shortcuts.contains { Self.dispatchesAlike($0, shortcut, overrideFlag: overrideFlag) } }
      .map(\.id)
  }

  /// The app's keys that work over a Peek, as the main window dispatches them (`appMapping`, through the layout table),
  /// before a Peek key takes any: no single key (none or ⇧ only), which stays the Peek's page's (it scrolls, it types).
  private var overPeekEntries: ShortcutMapping {
    var mapping = ShortcutMapping()
    for entry in appMapping.entries where DefaultShortcuts.overPeekCommands.contains(entry.id) {
      let keys = entry.shortcuts.filter { !$0.isSingleKey }
      if !keys.isEmpty { mapping.set(keys, for: entry.id) }
    }
    return mapping
  }

  /// A Peek in front: its own keys (`popupMapping`; in a mini-window without Keep as page and Open as side page, which
  /// refuse there), then the app's that work over it (`overPeekEntries`; in a mini-window only the mini-window's
  /// commands), less any a Peek key takes. Taken out, not ordered behind: the reserved pass runs the first reserved key a
  /// tier matches (`KeyEventPipeline.reservedCommand`), so ⌘T kept on New Page would beat Close Peek put on ⌘T. Kept per
  /// mapping revision and override key (it changes how arrows and Page Up / Down match).
  public func peekMapping(inMiniWindow: Bool) -> ShortcutMapping {
    let overrideFlag = settings.settings.overrideModifier.flag
    if let cached = peekMappings, cached.revision == revision, cached.overrideFlag == overrideFlag {
      return inMiniWindow ? cached.miniWindow : cached.main
    }
    let passThrough = overPeekEntries
    let main = Self.peekMapping(own: popupMapping, passThrough: passThrough, overrideFlag: overrideFlag)
    let miniWindow = Self.peekMapping(
      own: popupMapping.filter { $0.id != .keepPopupAsPage && $0.id != .sendPopupToSideView },
      passThrough: passThrough.filter { DefaultShortcuts.miniWindowCommands.contains($0.id) }, overrideFlag: overrideFlag)
    peekMappings = (revision, overrideFlag, main, miniWindow)
    return inMiniWindow ? miniWindow : main
  }
  @ObservationIgnored private var peekMappings: (revision: Int, overrideFlag: ShortcutModifiers, main: ShortcutMapping, miniWindow: ShortcutMapping)?

  private static func peekMapping(own: ShortcutMapping, passThrough: ShortcutMapping, overrideFlag: ShortcutModifiers) -> ShortcutMapping {
    let taken = own.entries.flatMap(\.shortcuts)
    var mapping = own
    for entry in passThrough.entries {
      let keys = entry.shortcuts.filter { key in !taken.contains { dispatchesAlike(key, $0, overrideFlag: overrideFlag) } }
      if !keys.isEmpty { mapping.set(keys, for: entry.id) }
    }
    return mapping
  }

  /// Two keys the pipeline can't tell apart: the same key with the same modifiers as matched (arrows and Page Up / Down
  /// carry fn unless fn is the override key, `matchingModifiers`).
  static func dispatchesAlike(_ a: Shortcut, _ b: Shortcut, overrideFlag: ShortcutModifiers) -> Bool {
    a.key == b.key && a.matchingModifiers(overrideFlag: overrideFlag) == b.matchingModifiers(overrideFlag: overrideFlag)
  }

  /// Popup-modal mapping: borrowed commands and Peek's own editable keys (`popupOnlyOrder`).
  public var popupMapping: ShortcutMapping {
    var mapping = ShortcutMapping()
    for (popupCommand, source) in DefaultShortcuts.popupBorrowing {
      if let shortcuts = standardMapping[source] { mapping.set(shortcuts, for: popupCommand) }
    }
    for id in DefaultShortcuts.popupOnlyOrder {
      if let own = standardMapping[id], !own.isEmpty { mapping.set(own, for: id) }
    }
    return mapping
  }

  /// Pop-out mini-window mapping: the mini-window commands of the app mapping (remaps applied and converted through the
  /// keyboard layout like in the main window).
  public var miniWindowMapping: ShortcutMapping {
    appMapping.filter { DefaultShortcuts.miniWindowCommands.contains($0.id) }
  }

  public func mapping(for state: ShortcutMappingState) -> ShortcutMapping {
    switch state {
    case .app: return appMapping
    case .popup: return popupMapping
    case .popout: return miniWindowMapping
    case .peek: return peekMapping(inMiniWindow: false)
    case .miniWindowPeek: return peekMapping(inMiniWindow: true)
    }
  }

  /// The Modern-mode classic alias entry matching a shortcut (for the "Next time, try the Dew way!" nudge).
  public func modernClassicAlias(for shortcut: Shortcut) -> ClassicShortcut? {
    guard mappingMode == .modern else { return nil }
    return DefaultShortcuts.classic.first { $0.shortcut == shortcut }
  }

  // MARK: Remapping

  /// Why recording `shortcut` for `id` is refused, as the "Recording shortcut…" popover says it, or nil. ⌘Q and ⌥⌘Q quit
  /// Dew before any shortcut runs (`Shortcut.quitsDew`); Search from anywhere takes only keys other apps can give up
  /// (`systemWideProblem`).
  public func refusal(_ shortcut: Shortcut, for id: CommandID? = nil) -> String? {
    if id == .searchFromAnyApp { return Self.systemWideProblem(shortcut, glyphs: glyphs(for: shortcut)) }
    return shortcut.quitsDew ? "\(glyphs(for: shortcut)) quits Dew." : nil
  }

  /// Replace `oldShortcut` (or append when nil / not found) — recording a shortcut in the remap UI. Refused keys
  /// (`refusal`) change nothing.
  public func update(_ shortcut: Shortcut, replacing oldShortcut: Shortcut?, for id: CommandID) {
    guard refusal(shortcut, for: id) == nil else { return }
    if knowUserCommand(id, (settings.settings.remappedCommands[id.rawValue] ?? []).filter { $0 != oldShortcut } + [shortcut]) { return }
    guard remappableIDs.contains(id) else { return }
    var shortcuts = standardMapping[id] ?? []
    if let oldShortcut, let index = shortcuts.firstIndex(of: oldShortcut) {
      shortcuts[index] = shortcut
    } else {
      shortcuts.append(shortcut)
    }
    // A key it already has (recorded in another of its boxes) is listed once, where it was first.
    var seen = Set<Shortcut>()
    shortcuts = shortcuts.filter { seen.insert($0).inserted }
    // Its keys as they are (a key it holds pressed again): nothing to save, also when a default of its gave way to
    // another command's key and so its keys aren't the defaults.
    guard shortcuts != (standardMapping[id] ?? []) else { return }
    persistEdit(shortcuts, for: id)
  }

  /// Replace all shortcuts of a command.
  public func setShortcuts(_ shortcuts: [Shortcut], for id: CommandID) {
    if knowUserCommand(id, shortcuts) { return }
    guard remappableIDs.contains(id) else { return }
    persistRemap(shortcuts, for: id)
  }

  public func clear(_ shortcut: Shortcut, for id: CommandID) {
    guard remappableIDs.contains(id), var shortcuts = standardMapping[id], let index = shortcuts.firstIndex(of: shortcut) else { return }
    shortcuts.remove(at: index)
    persistEdit(shortcuts, for: id)
  }

  /// A shortcut set for one of the person's own commands the store doesn't follow (yet: `UserCommands.follow` runs a
  /// moment after a tweak changes; or it's off) is saved with the remaps, and matched once its command is active.
  private func knowUserCommand(_ id: CommandID, _ shortcuts: [Shortcut]) -> Bool {
    guard !remappableIDs.contains(id), UserCommands.tweakID(of: id) != nil else { return false }
    settings.settings.remappedCommands[id.rawValue] = shortcuts
    return true
  }

  public func resetToDefault(_ id: CommandID) {
    settings.settings.remappedCommands.removeValue(forKey: id.rawValue)
    rebuild()
  }

  public func resetAll() {
    settings.settings.remappedCommands = [:]
    rebuild()
  }

  /// An edit in Settings › Shortcuts (a key recorded or taken away) that leaves the command's own keys as they come:
  /// it has no remap then, so it isn't counted as changed and keeps its place and hint. `setShortcuts` saves the list
  /// as given (a whole list another Mac must take, even one that matches the defaults here).
  private func persistEdit(_ shortcuts: [Shortcut], for id: CommandID) {
    if shortcuts == (defaultStandardMapping[id] ?? []) {
      resetToDefault(id)
    } else {
      persistRemap(shortcuts, for: id)
    }
  }

  /// Commands whose keys, once this Dew saves them, read as saved (`CommandSettings.keysSavedSinceAnywhere`, `rebuild`).
  public static let keysSavedSinceAnywhereIDs: Set<CommandID> = [.newWindow, .createWorkspace, .lazySearch, .undoLastAction, .reopenClosedPage]

  private func persistRemap(_ shortcuts: [Shortcut], for id: CommandID) {
    var next = settings.settings
    next.remappedCommands[id.rawValue] = shortcuts
    if Self.keysSavedSinceAnywhereIDs.contains(id) { next.keysSavedSinceAnywhere.insert(id.rawValue) }
    settings.settings = next
    rebuild()
  }

  // MARK: Layout

  /// Call when the keyboard input source changes.
  public func setKeyboardLayout(_ layoutID: String?) {
    guard layoutID != self.layoutID else { return }
    self.layoutID = layoutID
    rebuild()
  }

  // MARK: Build

  /// Recompute standard + app mappings (after pref/remap/layout changes).
  public func rebuild() {
    var mapping = defaultStandardMapping
    // Remaps in registry order: remove and re-append (moves remapped commands to the end of the priority order).
    var remaps = settings.settings.remappedCommands
    let savedSinceAnywhere = settings.settings.keysSavedSinceAnywhere
    let optionN = Shortcut("n", [.command, .option]), commandN = Shortcut("n", .command)
    // ⌘N was Modern's alias for New Workspace until New Window took it: a
    // remap of New Workspace saved before lists it. In Modern it reads as gone, here and for the keys that give way
    // below, so ⌘N is New Window's. Once this Dew saves New Workspace's keys (`keysSavedSinceAnywhere`), a ⌘N recorded
    // there is theirs. Classic's New Window always had ⌘N, so a ⌘N saved on New Workspace there was chosen.
    let commandShiftT = Shortcut("t", [.command, .shift])
    // ⌘J is the quick search's in both styles (`DefaultShortcuts.quickSearchKey`). A remap of Lazy Search saved by a Dew
    // that didn't record it (`keysSavedSinceAnywhere`) lists neither ⌘J nor ⇧⌘T, and reads with ⌘J added; one saved
    // while ⇧⌘T was the quick search's lists ⇧⌘T, and reads with ⌘J in its place. Not when another command's saved keys
    // have ⌘J. Once this Dew saves Lazy Search's keys without ⇧⌘T, they read as saved: ⌘J taken away stays away.
    let quickSearchID = CommandID.lazySearch.rawValue
    let oldHolders = Set([CommandID.undoLastAction.rawValue, CommandID.reopenClosedPage.rawValue].filter { !savedSinceAnywhere.contains($0) })
    func holdsCommandShiftT(_ list: [Shortcut]) -> Bool { list.contains { Shortcut($0.key, $0.modifiers) == commandShiftT } }
    let commandJ = DefaultShortcuts.quickSearchKey
    func holdsCommandJ(_ list: [Shortcut]) -> Bool { list.contains { Shortcut($0.key, $0.modifiers) == commandJ } }
    if var saved = remaps[quickSearchID], !holdsCommandJ(saved),
       !remaps.contains(where: { $0.key != quickSearchID && holdsCommandJ($0.value) }) {
      if !savedSinceAnywhere.contains(quickSearchID) {
        remaps[quickSearchID] = saved + [commandJ]
      } else if let index = saved.firstIndex(where: { Shortcut($0.key, $0.modifiers) == commandShiftT }) {
        saved[index] = commandJ
        remaps[quickSearchID] = saved
      }
    }
    let newWorkspace = CommandID.createWorkspace.rawValue
    if mappingMode == .modern, !savedSinceAnywhere.contains(newWorkspace), let saved = remaps[newWorkspace] {
      remaps[newWorkspace] = saved.filter { Shortcut($0.key, $0.modifiers) != commandN }
    }
    // Defaults added after people had remapped (`DefaultShortcuts.givingWayToRemaps`: `b` and ⌘S for Save page) give way
    // to a key the person added to another command: a new Dew never takes a key they already use. Only keys they added,
    // not the defaults a remap keeps; and only these commands' defaults, so any other clash still shows as a conflict to
    // resolve (`conflictingShortcuts`).
    var added = Set<Shortcut>()
    let builtIn = defaultStandardMapping
    let givingWay = DefaultShortcuts.givingWayToRemaps(mappingMode)
    // New Window gives way only for the ⌘N it took in Modern; the keys a person put on it still take the place of the
    // other new defaults' (`b` for Save page), as before it gave way.
    for (raw, shortcuts) in remaps where !givingWay.contains(CommandID(raw)) || CommandID(raw) == .newWindow {
      // Only commands this Dew has (or a person's own command): a remap synced from a newer Dew, or kept for a command
      // since removed, binds nothing here and so takes no key either.
      let id = CommandID(raw)
      guard remappableIDs.contains(id) || UserCommands.tweakID(of: id) != nil else { continue }
      let own = builtIn[id] ?? []
      for shortcut in shortcuts where !own.contains(shortcut) { added.insert(Shortcut(shortcut.key, shortcut.modifiers)) }
    }
    // Single new keys that give way the same way (`DefaultShortcuts.keysGivingWayToRemaps`), on commands not remapped.
    let keysGivingWay = DefaultShortcuts.keysGivingWayToRemaps(mappingMode).filter {
      remaps[$0.command.rawValue] == nil && added.contains($0.shortcut)
    }
    // Reopen closed page holds ⇧⌘T unless its ⇧⌘T gave way (Modern, to a ⇧⌘T an older Undo list has: Undo keeps it).
    let reopenGaveWay = keysGivingWay.contains { $0.command == .reopenClosedPage }
    let reopenHoldsCommandShiftT = remaps[CommandID.reopenClosedPage.rawValue].map(holdsCommandShiftT)
      ?? (!reopenGaveWay && holdsCommandShiftT(mapping[.reopenClosedPage] ?? []))
    let quickSearch = remaps[quickSearchID] ?? mapping[.lazySearch] ?? []
    let quickSearchHoldsCommandShiftT = holdsCommandShiftT(quickSearch)
    for id in remappableOrder + extraRemappableOrder {
      guard let shortcuts = remaps[id.rawValue] else { continue }
      // Remaps aren't saved with dispatch flags, and one recorded in the other mapping holds that mapping's: a default
      // shortcut the remap keeps gets this mapping's flags (Chrome's order in Classic, Modern's layer-behind
      // aliases), any other shortcut none.
      let defaults = mapping[id] ?? []
      // ⇧⌘T was Undo's in Classic, then Reopen closed page's, then the quick search's for a while, and is Reopen closed
      // page's again. A remap of Undo or Reopen closed page saved before lists it. While the quick search holds it (keys
      // saved with it, read as saved), neither holds it or shows it as its hint; while Reopen closed page does, Undo
      // doesn't. Once this Dew saves their keys, they read as saved: a ⇧⌘T recorded there now is theirs, a clash
      // shown like any other.
      var kept = shortcuts
      if oldHolders.contains(id.rawValue), quickSearchHoldsCommandShiftT || (id == .undoLastAction && reopenHoldsCommandShiftT) {
        kept.removeAll { Shortcut($0.key, $0.modifiers) == commandShiftT }
      }
      // ⌥⌘N was Modern's New Window until Search from anywhere took it inside Dew too and New Window moved to ⌘N: a
      // remap of New Window saved before lists it. While Search from anywhere keeps ⌥⌘N, that ⌥⌘N reads
      // as ⌘N, unless the person put ⌘N on another command (then it's dropped). Not a clash they never made. Once this
      // Dew saves New Window's keys (`keysSavedSinceAnywhere`), they read as saved: ⌥⌘N recorded now clashes.
      if id == .newWindow, !savedSinceAnywhere.contains(id.rawValue),
         remaps[CommandID.searchFromAnyApp.rawValue] == nil, mapping[.searchFromAnyApp]?.contains(optionN) == true,
         let index = kept.firstIndex(of: optionN) {
        let elsewhere = remaps.contains { $0.key != id.rawValue && $0.value.contains(commandN) }
        if elsewhere || kept.contains(commandN) { kept.remove(at: index) } else { kept[index] = commandN }
      }
      mapping.remove(id)
      mapping.set(kept.map { shortcut in defaults.first { $0 == shortcut } ?? Shortcut(shortcut.key, shortcut.modifiers) }, for: id)
    }
    if !added.isEmpty {
      for id in givingWay where remaps[id.rawValue] == nil {
        guard let shortcuts = mapping[id] else { continue }
        let kept = shortcuts.filter { !added.contains($0) }
        if kept.count != shortcuts.count { mapping.set(kept, for: id) }
      }
    }
    for (id, key) in keysGivingWay {
      guard let shortcuts = mapping[id] else { continue }
      mapping.set(shortcuts.filter { Shortcut($0.key, $0.modifiers) != key }, for: id)
    }
    // Command line's key moves with "Always the website" (⌘K, or ⇧⌘K there: `DefaultShortcuts.commandLineKey`). The one it
    // has now gives way to the same key the person put on another command in use here (no other default has either key),
    // so a key they chose while it was free stays theirs when the choice changes (the Firefox preset's ⌘K for Lazy Search,
    // saved under "Always the website"). Not to a Peek-only key: those never match in a window.
    let commandLineKey = settings.settings.websiteFirst ? DefaultShortcuts.commandLineKeyWebsiteFirst : DefaultShortcuts.commandLineKey
    if remaps[CommandID.lazySearchCommands.rawValue] == nil, let shortcuts = mapping[.lazySearchCommands],
       mapping.entries.contains(where: { entry in
         entry.id != .lazySearchCommands && !DefaultShortcuts.popupOnly.contains(entry.id)
           && entry.shortcuts.contains { Shortcut($0.key, $0.modifiers) == commandLineKey }
       }) {
      mapping.set(shortcuts.filter { Shortcut($0.key, $0.modifiers) != commandLineKey }, for: .lazySearchCommands)
    }
    // A key the person gave a place past the rows binds nothing either (it stays saved).
    Self.dropFavoritePlaces(from: favoritePlaces, in: &mapping)
    let remappedIDs = Set(remaps.keys.map { CommandID($0) })
    standardMapping = DefaultShortcuts.yieldingLast(mapping, except: remappedIDs)
    layoutTable = KeyboardLayouts.table(forLayoutID: layoutID, custom: customLayoutTables)

    // Peek-only shortcuts stay in `popupMapping`. Search from anywhere is an ordinary command inside Dew, in both styles
    // and whether or not other apps' keys are Dew's.
    var app = ShortcutMapping()
    for entry in standardMapping.entries where !DefaultShortcuts.popupOnly.contains(entry.id) {
      app.set(entry.shortcuts, for: entry.id)
    }
    if let table = layoutTable {
      app = app.mapShortcuts { table.convert($0) }
    }
    appMapping = app
    revision += 1
    prepareCommandKeys()
  }

  /// macOS's keys for the shortcuts in use, asked when the layout or the mapping changes, not on a key.
  private func prepareCommandKeys() {
    guard let translator else { return }
    translator.prepareCommandKeys(for: appMapping.entries.flatMap(\.shortcuts) + popupMapping.entries.flatMap(\.shortcuts))
  }
}
