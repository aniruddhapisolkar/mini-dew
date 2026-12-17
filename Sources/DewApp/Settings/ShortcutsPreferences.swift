import AppKit
import DewCore

/// Settings › Shortcuts: the Options group, then "N changed" once something is, the search field with "Reset to
/// default", and every remappable command by category, one card each, with its keys in boxes you click to record new
/// ones; a clash's count and "Show conflicts" under the list.
///
/// A command's row is made only once it comes near the list's visible part (`ShortcutCard`): opening Shortcuts, or a
/// change that builds the page again (a key recorded, the shortcut style), makes the dozen rows in sight, not all of
/// them: making every row made Shortcuts slow to open, and the Single-key shortcuts row slow to follow a style change.
///
/// The remove button says "Remove shortcut" in a tooltip.
@MainActor
final class ShortcutsPage: NSView {
  private let env: CommandEnvironment
  let app: AppState
  private let scroll = NSScrollView()
  private let column = SettingsPage.Flipped()
  private let fade = StillGradientLayer()
  private var parts: [NSView] = []
  private var observation: StateObservation?
  /// The accent, apart from what builds the page (`recolour`).
  private var accentObservation: StateObservation?
  /// The Options group and each command's row made so far: a new accent recolours these where they are.
  private var optionsGroup: SettingsGroupView?
  private var remapRows: [ShortcutRemapRow] = []
  /// Each category's card, as last built: they make their rows as the list shows them (`makeRowsInSight`).
  private var cards: [ShortcutCard] = []
  private let search: PrefSearchField
  /// The search field's row, made once and never taken out of the window: every letter typed builds the page again, and
  /// a row made again took the field out of the window with it, which took the keys from it after the first letter.
  private let searchRowView = SettingsPage.Flipped()
  private let reset = StandardButton()
  private let resetLabel = Label(labelWithString: "Reset to default")
  private let conflictText = Label(labelWithString: "")
  private let conflictButton = StandardButton()
  private let conflictLabel = Label(labelWithString: "")
  private var filterConflicts = false
  /// The command whose row the pointer is on (`ShortcutRemapRow.hovered`): one row's own hover, kept here so the row
  /// made again for a change (the page makes its rows again when the shortcuts or the recording change) keeps it. Set
  /// from where the pointer is (`hoverFromPointer`) on a row's enter or exit and on a scroll (`ScrollHover`).
  private lazy var hover: ScrollHover<CommandID> = ScrollHover(scroll, scrolled: { [weak self] _ in self?.hoverFromPointer() }, row: { [weak self] sample in
    guard let self else { return nil }
    // Rows made again and not yet laid out keep the hover as it was (`hoverFromPointer`).
    guard !self.remapRows.contains(where: { $0.bounds.isEmpty }) else { return self.hover.current }
    return sample.row(in: self.remapRows)?.command.id
  }, changed: { [weak self] old, new in
    for row in self?.remapRows ?? [] where row.command.id == old || row.command.id == new { row.hoverChanged() }
  })
  private let recordingPopover = RecordingPopover()

  private var store: ShortcutStore { env.shortcuts }

  init(env: CommandEnvironment, app: AppState) {
    self.env = env
    self.app = app
    search = PrefSearchField(app: app, placeholder: "Search shortcuts")
    super.init(frame: .zero)
    wantsLayer = true
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    // The scroller is overlay, hidden at rest, so a legacy one doesn't stand beside the card on a Mac with a mouse
    // (19 Nov).
    scroll.scrollerStyle = .overlay
    scroll.documentView = column
    addSubview(scroll)
    // A scroll moves rows under a still pointer: their enter and exit come late, out of order or not at all.
    _ = hover
    fade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
    scroll.wantsLayer = true
    scroll.layer?.mask = fade
    search.changed = { [weak self] in self?.rebuild() }
    ViewAnchors.anchor(search, "preferences.shortcuts.search")
    DewType.track(resetLabel, NSFont.systemFontSize)
    reset.content.addSubview(resetLabel)
    reset.action = { [weak self] in self?.confirmReset() }
    reset.setAccessibilityLabel("Reset to default")
    DewType.track(conflictText, NSFont.systemFontSize, weight: .medium)
    addSubview(conflictText)
    DewType.track(conflictLabel, NSFont.systemFontSize)
    conflictLabel.alignment = .center
    conflictButton.content.addSubview(conflictLabel)
    conflictButton.action = { [weak self] in
      guard let self else { return }
      self.filterConflicts.toggle()
      // Turning it on clears the search, so every clashing row shows (a search could hide the other side of a
      // clash). Turning it off keeps the search.
      if self.filterConflicts { self.search.clearText() }
      self.rebuild()
    }
    addSubview(conflictButton)
    ViewAnchors.tag(scroll, "preferences.shortcuts.list")
    observation = StateObservation(read: { [weak self] in self?.readState() }, changed: { [weak self] _ in self?.rebuild() })
    accentObservation = StateObservation(value: { [weak app] in app?.palette.accent }, changed: { [weak self] _ in self?.recolour() })
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// What the page shows, read so a change to it builds the page again.
  private func readState() {
    _ = store.revision
    _ = env.settings.settings
    _ = env.keyboard.recording.map { "\($0.id.rawValue)\(String(describing: $0.shortcut))" }
  }

  /// A new accent (Magic following the page in front): the Options switches, the key boxes and the conflicts button
  /// take it where they are. Building the page again for it replaced an Options switch pressed as the accent changed
  /// before the release, and it lost its click.
  private func recolour() {
    if let optionsGroup { _ = optionsGroup.update(options()) }
    let accent = app.palette.accent
    for row in remapRows { row.takeAccent(accent) }
    conflictButton.color = (filterConflicts ? accent : NSColor.secondaryLabelColor).opacity(0.3)
    conflictButton.hoveredColor = accent.opacity(0.2)
    needsLayout = true
  }

  // MARK: Sections

  /// Commands with a row, a persisted id and no fixed shortcut, in palette order, grouped by category; commands with a
  /// default shortcut first within each category.
  private func sections(_ commands: [PaletteCommand], conflicting: Set<Shortcut>) -> [(CommandCategory, [PaletteCommand])] {
    let remappable = store.remappableIDs
    let terms = search.text.lowercased().split(separator: " ", omittingEmptySubsequences: true)
    var result: [(CommandCategory, [PaletteCommand])] = []
    for command in commands where remappable.contains(command.id) && !command.immutableShortcut {
      let haystack = (command.row.title.lowercased() + " " + (command.row.keywords ?? "") + " " + command.shortcutStrings.joined(separator: " "))
        .split(separator: " ", omittingEmptySubsequences: true)
      if let last = terms.last {
        guard terms.dropLast().allSatisfy({ haystack.contains($0) }), haystack.contains(where: { $0.hasPrefix(last) }) else { continue }
      }
      // Its own keys shared with another command (`conflictingCommandIDs`).
      if filterConflicts, !store.conflictingCommandIDs.contains(command.id) { continue }
      if let index = result.firstIndex(where: { $0.0 == command.row.category }) {
        result[index].1.append(command)
      } else {
        result.append((command.row.category, [command]))
      }
    }
    let defaults = store.defaultStandardMapping
    return result.map { category, commands in
      (category, commands.filter { defaults[$0.id] != nil } + commands.filter { defaults[$0.id] == nil })
    }
  }

  private func rebuild() {
    let conflicting = store.conflictingShortcuts
    if filterConflicts, conflicting.isEmpty { filterConflicts = false }
    let conflictingSet = Set(conflicting)
    // Every command whose keys can be set here (Classic v1's groups too).
    let paletteCommands = env.shortcutSettingsCommands()
    // Every command's name, to name the other side of a clash: its row may be searched or filtered away, or not exist.
    let titles = conflicting.isEmpty ? [:] : env.shortcutNames(paletteCommands)
    for part in parts where part !== searchRowView { part.removeFromSuperview() }
    parts = []
    parts.append(PrefSectionLabel("How shortcuts work", top: 4))
    let optionsGroup = SettingsGroupView(app: app, group: options()) { [weak self] in self?.rebuild() }
    self.optionsGroup = optionsGroup
    parts.append(optionsGroup)
    remapRows = []
    cards = []
    if store.remappedCount > 0 { parts.append(PrefSectionLabel("\(store.remappedCount) changed", top: 4)) }
    parts.append(searchRow())
    for (category, commands) in sections(paletteCommands, conflicting: conflictingSet) {
      parts.append(PrefSectionLabel(category.sectionTitle, top: 12))
      let card = ShortcutCard(commands: commands) { [unowned self] command in
        ShortcutRemapRow(page: self, command: command, conflicting: conflictingSet, titles: titles)
      }
      cards.append(card)
      parts.append(card)
    }
    for part in parts where part.superview !== column { column.addSubview(part) }
    // Under the list: how many clash, and the filter.
    conflictText.isHidden = conflicting.isEmpty
    conflictButton.isHidden = conflicting.isEmpty
    conflictText.stringValue = conflicting.count == 1 ? "1 shortcut shares its keys." : "\(conflicting.count) shortcuts share keys."
    conflictLabel.stringValue = filterConflicts ? "Clear filter" : "Show conflicts"
    conflictButton.color = (filterConflicts ? app.palette.accent : NSColor.secondaryLabelColor).opacity(0.3)
    conflictButton.hoveredColor = app.palette.accent.opacity(0.2)
    needsLayout = true
    // The rows in sight made now, laid out where the list is scrolled to: the popover below hangs from one of them.
    if !bounds.isEmpty { layoutSubtreeIfNeeded() }
    // The recording popover follows the recording.
    recordingPopover.update(env: env, app: app, anchor: recordingAnchor())
  }

  private func options() -> Settings.Group {
    let settings = env.settings
    let modes = ShortcutMappingMode.allCases
    let clashes = ShortcutModePreference.allCases
    var rows = [Settings.Row(title: "Shortcut style",
                                 control: .picker(id: "Preferred Shortcut System", titles: modes.map(\.title),
                                                  selected: { modes.firstIndex(of: settings.settings.shortcutMappingMode) ?? 0 },
                                                  pick: { [env] in env.setMappingMode(modes[$0]) }))]
    if settings.settings.shortcutMappingMode == .classic {
      rows.append(Settings.Row(title: "Single-key shortcuts",
                                   control: .toggle(id: "Allow single key shortcuts", disabled: false, disabledValue: false,
                                                    get: { settings.settings.enableSingleKeyShortcuts },
                                                    set: { settings.settings.enableSingleKeyShortcuts = $0 })))
    }
    let keys = store.searchFromAnyAppKeys.map { " with \(store.glyphs(for: $0))" } ?? ""
    rows.append(Settings.Row(title: "Search from anywhere\(keys)",
                                 subtitle: "What you pick opens in a mini-window.",
                                 control: .toggle(id: nil, disabled: false, disabledValue: false, get: { settings.settings.searchFromAnyApp },
                                                  set: { settings.settings.searchFromAnyApp = $0 })))
    rows.append(Settings.Row(title: "One shortcut enters and leaves Focus mode",
                                 control: .toggle(id: "Enter and Leave Focus mode with the same shortcut", disabled: false, disabledValue: false,
                                                  get: { settings.settings.mergeEnterAndExitFocusMode },
                                                  set: { settings.settings.mergeEnterAndExitFocusMode = $0 })))
    var clash = Settings.Row(title: "When shortcuts clash", subtitle: "Which wins when a website uses the same keys.",
                                 control: .picker(id: "If shortcuts conflict…", titles: clashes.map(\.text),
                                                  selected: { clashes.firstIndex(of: settings.settings.shortcutPreference) ?? 0 },
                                                  pick: { [env] in env.setShortcutPreference(clashes[$0]) }))
    clash.controlWidth = 260
    rows.append(clash)
    rows.append(Settings.Row(title: "Use Control as the override key",
                                 subtitle: settings.settings.overrideModifier == .control ? "Update any shortcuts of yours that use Control."
                                   : "Use it if the Globe (fn) key doesn't work for you.",
                                 control: .toggle(id: "Use control as override modifier", disabled: false, disabledValue: false,
                                                  get: { settings.settings.overrideModifier == .control },
                                                  set: { settings.settings.overrideModifier = $0 ? .control : .function })))
    return Settings.Group(title: nil, footer: nil, rows: rows)
  }

  /// The search field, and "Reset to default" after it while anything is changed (10 pt above and below). The same row
  /// each time (`searchRowView`), so the field keeps the keys while the list under it changes.
  private func searchRow() -> NSView {
    let row = searchRowView
    if search.superview !== row { row.addSubview(search) }
    if !store.isDefaultMapping {
      if reset.superview !== row { row.addSubview(reset) }
      reset.color = NSColor.secondaryLabelColor.opacity(0.3)
      reset.hoveredColor = NSColor.alert.opacity(0.2)
    } else {
      reset.removeFromSuperview()
    }
    return row
  }

  private func confirmReset() {
    let count = store.remappedCount
    let noun = count == 1 ? "shortcut" : "shortcuts"
    let alert = NSAlert()
    alert.messageText = "Are you sure?"
    alert.informativeText = "This will reset \(count) \(noun) to the default."
    alert.addButton(withTitle: "Reset \(count) \(noun)")
    alert.addButton(withTitle: "Cancel")
    guard let window else { return }
    alert.beginSheetModal(for: window) { [weak self] response in
      if response == .alertFirstButtonReturn { self?.store.resetAll() }
    }
  }

  // MARK: Rows' state

  func isHovered(_ id: CommandID) -> Bool { hover.current == id }

  /// The hover is the row under the pointer now, or none: a row's enter and exit and each scroll ask, so an enter or exit
  /// that comes late or out of order in a scroll (the next row's enter before the last one's exit) can't leave a row lit
  /// or dark wrongly. The row it moves off redraws too. Rows made again and not yet laid out (a rebuild shortens the list
  /// and the clip view moves) keep the hover as it was, and it asks once more after that layout.
  func hoverFromPointer() {
    makeRowsInSight()
    if remapRows.contains(where: { $0.bounds.isEmpty }) { hover.syncSoon() } else { hover.sync() }
  }

  /// How far past the list's visible part rows are made (a little, so a scroll's next rows are there before it shows them).
  static let rowsMargin: CGFloat = 90

  /// The rows that are in sight, or nearly, made in their cards (a scroll calls it before the new rows are drawn).
  private func makeRowsInSight() {
    guard !cards.isEmpty else { return }
    var sight = scroll.documentVisibleRect
    if sight.height < 1 { sight = CGRect(x: 0, y: 0, width: column.bounds.width, height: scroll.bounds.height) }
    sight = sight.insetBy(dx: 0, dy: -Self.rowsMargin)
    var made: [ShortcutRemapRow] = []
    for card in cards where card.superview === column { made += card.makeRows(in: column.convert(sight, to: card)) }
    remapRows += made
  }

  private func recordingAnchor() -> NSView? {
    guard let recording = env.keyboard.recording else { return nil }
    return remapRows.first { $0.command.id == recording.id }?.box(for: recording.shortcut)
  }

  // MARK: Layout

  override func layout() {
    super.layout()
    // The conflicts line under the list, 15 pt below it.
    var listHeight = bounds.height
    if !conflictText.isHidden {
      let ls = conflictLabel.intrinsicContentSize
      let bs = CGSize(width: 120 + 20, height: ls.height + 16)
      listHeight -= bs.height + 15
      let ts = conflictText.intrinsicContentSize
      conflictText.textColor = .labelColor
      conflictText.frame = CGRect(x: -2, y: listHeight + 15 + (bs.height - ts.height) / 2, width: ts.width, height: ts.height)
      // The button is centered in the second half of what the text leaves (a `Spacer` and a full-width frame share it).
      let rest = bounds.width - (ts.width - 4)
      let center = (ts.width - 4) + rest * 0.75
      conflictButton.frame = CGRect(x: center - bs.width / 2, y: listHeight + 15, width: bs.width, height: bs.height)
      conflictLabel.frame = CGRect(x: 10, y: (bs.height - ls.height) / 2, width: 120, height: ls.height)
    }
    scroll.frame = CGRect(x: 0, y: 0, width: bounds.width + 14, height: listHeight)
    fade.frame = scroll.bounds
    let h = max(1, listHeight)
    fade.locations = [0, NSNumber(value: Double((h - 24) / h)), 1]
    // The rows reach the page's edge, as every other page's cards: the scroller is an overlay (`scrollerStyle`) in the
    // 14 pt past it, so a Mac with a mouse no longer ends them 15 pt short.
    let width = bounds.width
    var y: CGFloat = 0
    for (k, part) in parts.enumerated() {
      let ph: CGFloat
      switch part {
      case let label as PrefSectionLabel:
        ph = label.height
      case let group as SettingsGroupView:
        ph = group.height(width: width)
      case let card as ShortcutCard:
        ph = card.height
      default:
        // The search row.
        let fs = search.fittingSize
        ph = 10 + fs.height + 10
        var end = width
        if reset.superview === part {
          let ls = resetLabel.intrinsicContentSize
          let bs = CGSize(width: ls.width - 4 + 20, height: ls.height + 16)
          reset.frame = CGRect(x: width - bs.width, y: 10 + (fs.height - bs.height) / 2, width: bs.width, height: bs.height)
          resetLabel.frame = CGRect(x: 8, y: 8, width: ls.width, height: ls.height)
          end = reset.frame.minX - 5
        }
        search.frame = CGRect(x: 0, y: 10, width: end, height: fs.height)
      }
      part.frame = CGRect(x: 0, y: y, width: width, height: ph)
      y += ph
      // Options' card, then 14 pt; each category's card, then 12 pt.
      if part is SettingsGroupView || part is ShortcutCard { y += k == 1 ? 24 - 10 : 24 - 12 }
    }
    y += 100
    column.frame = CGRect(x: 0, y: 0, width: width, height: max(listHeight, y))
    makeRowsInSight()
  }
}

/// One category's card of command rows (`ShortcutRemapRow`s): drawn as `SettingsGroupView` draws a card of 44 pt rows
/// (`SettingsCardLook`: the fill, its edge and the hairlines between rows), but a row is made only when `makeRows(in:)`
/// reaches it, as rows come into sight. Making every command's row (labels, buttons, tooltips and tracking areas for
/// some 200 commands), putting it in the window and taking it down again was what kept Shortcuts from opening and held
/// each change to it.
@MainActor
final class ShortcutCard: NSView {
  /// A command's row: its keys half again the bar's size (`KeyBox`, 37 pt with their room) and 5 pt over and under.
  static let rowHeight: CGFloat = 48
  let commands: [PaletteCommand]
  private let make: (PaletteCommand) -> ShortcutRemapRow
  /// The rows made so far, by place.
  private var rows: [Int: ShortcutRemapRow] = [:]
  private let card = StillLayer()
  private let edge = StillShapeLayer()
  private var hairlines: [CALayer] = []

  init(commands: [PaletteCommand], make: @escaping (PaletteCommand) -> ShortcutRemapRow) {
    self.commands = commands
    self.make = make
    super.init(frame: .zero)
    wantsLayer = true
    // As `SettingsGroupView`'s (`SettingsCardLook`): the card, its edge, then a hairline over each row but the first.
    SettingsCardLook.setUp(card: card, edge: edge)
    layer?.addSublayer(card)
    layer?.addSublayer(edge)
    for _ in commands.dropFirst() {
      let line = StillLayer()
      layer?.addSublayer(line)
      hairlines.append(line)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Its rows and the hairlines between them.
  var height: CGFloat { CGFloat(commands.count) * Self.rowHeight + CGFloat(max(0, commands.count - 1)) }

  private func rowFrame(_ index: Int) -> CGRect {
    CGRect(x: 0, y: CGFloat(index) * (Self.rowHeight + 1), width: bounds.width, height: Self.rowHeight)
  }

  /// Makes the rows not made yet that meet `rect` (this card's coordinates), each in its place; returns them.
  func makeRows(in rect: CGRect) -> [ShortcutRemapRow] {
    guard !commands.isEmpty, bounds.width > 0, rect.maxY > 0, rect.minY < height else { return [] }
    let first = max(0, Int((rect.minY / (Self.rowHeight + 1)).rounded(.down)))
    let last = min(commands.count - 1, Int((rect.maxY / (Self.rowHeight + 1)).rounded(.down)))
    guard first <= last else { return [] }
    var made: [ShortcutRemapRow] = []
    for index in first...last where rows[index] == nil {
      let row = make(commands[index])
      row.frame = rowFrame(index)
      // In the list's order among its siblings, whichever way the list scrolled (VoiceOver reads subviews in order).
      if let next = rows.filter({ $0.key > index }).min(by: { $0.key < $1.key })?.value {
        addSubview(row, positioned: .below, relativeTo: next)
      } else {
        addSubview(row)
      }
      rows[index] = row
      made.append(row)
    }
    return made
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    for (index, row) in rows { row.frame = rowFrame(index) }
    for (k, line) in hairlines.enumerated() {
      SettingsCardLook.layout(hairline: line, y: rowFrame(k + 1).minY - 1, width: bounds.width, appearance: appearance)
    }
    card.isHidden = commands.isEmpty
    edge.isHidden = commands.isEmpty
    SettingsCardLook.layout(card: card, edge: edge, cardRect: CGRect(x: 0, y: 0, width: bounds.width, height: height), bounds: bounds,
                                appearance: appearance)
  }
}

/// A group label over a hand-built list (`PrefSectionHeader`): the group label's font and gray, 14 pt in, `top` above
/// and 8 pt below.
@MainActor
final class PrefSectionLabel: NSView {
  private let label = Label(labelWithString: "")
  private let top: CGFloat

  init(_ title: String, top: CGFloat) {
    self.top = top
    super.init(frame: .zero)
    label.font = Settings.groupLabelFont
    label.stringValue = title
    addSubview(label)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  var height: CGFloat { top + ceil(label.intrinsicContentSize.height) + 8 }

  override func layout() {
    super.layout()
    label.textColor = Settings.groupLabelText
    let s = label.intrinsicContentSize
    label.frame = CGRect(x: 14 - 2, y: top, width: s.width, height: s.height)
  }
}

/// `PrefSearchField`: a magnifier and a plain 13 pt field, 8 pt in on the left, 5 on the right, 8 above and below, on
/// the primary at 7 % (no theme tint: the theme's background a step lighter read as a peach or blue slab on Settings'
/// glass under Magic), r5; a clear button (✕ circle) at the end while there's text.
@MainActor
final class PrefSearchField: NSView, NSTextFieldDelegate {
  private let glass = StillLayer()
  private let field = NSTextField()
  private let clear = BasicButton(symbol: "xmark.circle.fill")
  var changed: (() -> Void)?

  var text: String { field.stringValue }

  /// `PrefSearchField(compact: true)` (a list page in a sheet): 24 pt high on the primary at 7 %, r6, a 12 pt gray glass
  /// 8 pt in, 6 pt to the text, the ✕ beside the text.
  var compact = false {
    didSet {
      layer?.cornerRadius = compact ? compactRadius : 5
      needsLayout = true
    }
  }
  /// The compact field's height, corner and inset on both sides (Settings' search field in the title row: 28, r7, 9).
  var compactHeight: CGFloat = 24 { didSet { needsLayout = true } }
  var compactRadius: CGFloat = 6 { didSet { if compact { layer?.cornerRadius = compactRadius } } }
  var compactInset: CGFloat = 8 { didSet { needsLayout = true } }

  /// ↑, ↓, Return and the like typed in the field (`control(_:textView:doCommandBy:)`): true, taken. Nil: the field's own.
  var command: ((Selector) -> Bool)?

  /// The keys to the field (⌘F, Settings opened plain).
  func focus() {
    guard let window, !isFocused else { return }
    window.makeFirstResponder(field)
  }

  /// The field is being typed in.
  var isFocused: Bool {
    guard let editor = field.currentEditor() else { return false }
    return window?.firstResponder === editor
  }

  /// Sets the words, as typing would (`changed` runs).
  func setText(_ text: String) {
    guard field.stringValue != text else { return }
    put(text)
    textChanged()
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
    command?(commandSelector) ?? false
  }

  /// The field's ids: the accessibility id on the text field, the E2E frame on this view.
  func identify(_ id: String) {
    AccessibilityFixes.setIdentifier(id, on: field)
    ViewAnchors.tag(self, id)
  }

  /// Empties the field (its ✕), as typing would.
  func clearText() {
    guard !field.stringValue.isEmpty else { return }
    put("")
    textChanged()
  }

  /// The words in the field, and in its editor while it's being typed in: a field that keeps the keys while the page
  /// changes under it (Settings › Shortcuts) would otherwise go on showing the old words.
  private func put(_ text: String) {
    if let editor = field.currentEditor() as? NSTextView {
      editor.string = text
      // The typing it replaces goes from Undo too: its steps name ranges of the old words, and ⌘Z would run them on the
      // new ones (an out-of-range exception). The field's own undo, never the window's.
      if let undo = editor.undoManager {
        if undo !== window?.undoManager { undo.removeAllActions() } else if let storage = editor.textStorage { undo.removeAllActions(withTarget: storage) }
      }
    }
    field.stringValue = text
  }

  init(app: AppState, placeholder: String) {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 5
    layer?.cornerCurve = .continuous
    glass.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glass)
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    DewType.track(field, 13)
    field.placeholderString = placeholder
    field.delegate = self
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    addSubview(field)
    clear.action = { [weak self] in
      guard let self else { return }
      self.put("")
      self.textChanged()
    }
    clear.setAccessibilityLabel("Clear")
    addSubview(clear)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize { NSSize(width: 200, height: compact ? compactHeight : ceil(field.intrinsicContentSize.height) + 16) }

  /// The fill and the magnifier are resolved in layout: a new appearance lays them out again.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  func controlTextDidChange(_ obj: Notification) { textChanged() }

  private func textChanged() {
    needsLayout = true
    changed?()
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    if compact {
      layoutCompact(appearance: appearance, scale: scale)
      return
    }
    layer?.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
    var x: CGFloat = 8
    if let g = SymbolImages.image("magnifyingglass", pointSize: 13, color: .labelColor, appearance: appearance, scale: scale) {
      g.apply(to: glass)
      glass.frame = CGRect(x: x, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
      x += g.size.width + 5
    }
    let cs = clear.fittingSize
    clear.frame = CGRect(x: bounds.width - 5 - 3 - cs.width, y: (bounds.height - cs.height) / 2, width: cs.width, height: cs.height)
    clear.isHidden = field.stringValue.isEmpty
    let fh = field.intrinsicContentSize.height
    field.frame = CGRect(x: x - 2, y: (bounds.height - fh) / 2, width: max(0, bounds.width - 5 - x + 2), height: fh)
  }

  /// `compactBody`: `HStack(spacing: 6)` of the glass, the field and (with text) the ✕, `compactInset` in on both sides.
  private func layoutCompact(appearance: NSAppearance, scale: CGFloat) {
    layer?.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
    var x: CGFloat = compactInset
    if let g = SymbolImages.image("magnifyingglass", pointSize: 12, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
      g.apply(to: glass)
      glass.frame = CGRect(x: x, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
      x += g.size.width + 6
    }
    var end = bounds.width - compactInset
    clear.isHidden = field.stringValue.isEmpty
    if !clear.isHidden {
      let cs = clear.fittingSize
      clear.frame = CGRect(x: end - cs.width, y: (bounds.height - cs.height) / 2, width: cs.width, height: cs.height)
      end = clear.frame.minX - 6
    }
    let fh = field.intrinsicContentSize.height
    field.frame = CGRect(x: x - 2, y: (bounds.height - fh) / 2, width: max(0, end - x + 4), height: fh)
  }
}

/// `.buttonStyle(.basic)`: what's in it at 70 %, 90 % while hovered, 100 % pressed (interactive spring).
@MainActor
final class BasicButton: NSView {
  private let glyph = StillLayer()
  private let label = Label(labelWithString: "")
  private var symbol: String?
  private var workspace: (glyph: SpecialWorkspaceGlyph, drawing: SpringGlyph, hover: HoverIntent)?
  private let pointSize: CGFloat
  private let weight: NSFont.Weight
  private var color: NSColor
  var action: (() -> Void)?
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?

  init(symbol: String, pointSize: CGFloat = 13, color: NSColor = .labelColor, weight: NSFont.Weight = .regular) {
    self.symbol = symbol
    self.pointSize = pointSize
    self.weight = weight
    self.color = color
    super.init(frame: .zero)
    commonInit()
  }

  init(workspaceGlyph: SpecialWorkspaceGlyph, side: CGFloat) {
    pointSize = side
    weight = .regular
    color = .labelColor
    super.init(frame: .zero)
    commonInit()
    let drawing = SpringGlyph(), hover = HoverIntent()
    workspace = (workspaceGlyph, drawing, hover)
    layer?.addSublayer(drawing.layer)
    hover.onChange = { [weak self] _ in self?.needsLayout = true }
    onHover = { hover.setHovering($0) }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      workspace?.hover.reset()
      workspace?.drawing.stop()
    }
  }

  /// Words at `size` that follow Text size live (`DewType.track`).
  convenience init(title: String, size: CGFloat, weight: NSFont.Weight = .regular) {
    self.init(title: title, font: DewType.font(size, weight: weight))
    DewType.track(label, size, weight: weight)
  }

  init(title: String, font: NSFont) {
    symbol = nil
    pointSize = font.pointSize
    weight = .regular
    color = .labelColor
    super.init(frame: .zero)
    label.font = font
    label.stringValue = title
    addSubview(label)
    commonInit()
  }

  private func commonInit() {
    wantsLayer = true
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    layer?.opacity = 0.7
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    // Enabled to VoiceOver from the start (a view answers no until it's told).
    setAccessibilityEnabled(isEnabled)
    Pointer.button(self) { [weak self] in self?.isEnabled ?? false }
  }

  /// Its label is its name: its words are no element of their own, and a symbol alone is named by AppKit's
  /// description in title case. That is the symbol's name ("add" → "Add") for some symbols on every macOS, and for
  /// others only on some (gearshape and questionmark.circle have none on macOS 26.7): a symbol button VoiceOver must
  /// name sets its label where it's made (Dew Agent's gear, ? and folder).
  override func accessibilityChildren() -> [Any]? { AccessibilityFixes.withoutTexts(super.accessibilityChildren() ?? []) }
  override func accessibilityLabel() -> String? {
    if let label = super.accessibilityLabel(), !label.isEmpty { return label }
    guard let symbol else { return label.stringValue.isEmpty ? nil : label.stringValue }
    // AppKit's description, in SwiftUI's title case ("add" → "Add").
    return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.accessibilityDescription?.capitalized
  }

  /// Off: deaf to clicks, no pointing hand, disabled to VoiceOver; it looks the same (its words keep their color).
  var isEnabled = true {
    didSet {
      guard isEnabled != oldValue else { return }
      setAccessibilityEnabled(isEnabled)
      Pointer.refresh(self)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  /// The first click into a window that isn't key presses it: without that, with Dew behind another app, a click on
  /// Dew Agent's gear, ? or + ran nothing and only brought the window forward. As the top bar's buttons (`TopBarButton`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  private var rendered: SymbolImages.Rendered? {
    symbol.flatMap { SymbolImages.image($0, pointSize: pointSize, weight: weight, color: color, appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) }
  }

  override var fittingSize: NSSize {
    if workspace != nil { return NSSize(width: pointSize, height: pointSize) }
    if symbol != nil { return rendered?.size ?? .zero }
    let s = label.intrinsicContentSize
    return NSSize(width: s.width - 4, height: s.height)
  }

  /// The middle of the symbol's ink, down from the top of its `fittingSize` frame (points): what a glyph beside a line of
  /// text is centered by (rule: an icon beside text sits on the text's center line). Nil for a title.
  var inkMiddle: CGFloat? {
    if workspace != nil { return pointSize / 2 }
    guard let symbol, let r = rendered else { return nil }
    let key = "\(symbol)|\(pointSize)|\(weight.rawValue)|\(r.scale)"
    if let known = Self.inkMiddles[key] { return known }
    let w = r.image.width, h = r.image.height
    guard w > 0, h > 0 else { return nil }
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.draw(r.image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { return nil }
    // The context's rows run from the top of the picture.
    var top = h, bottom = -1
    for row in 0..<h where (0..<w).contains(where: { pixels[row * w * 4 + $0 * 4 + 3] > 32 }) {
      top = min(top, row)
      bottom = max(bottom, row)
    }
    guard bottom >= top else { return nil }
    let middle = (CGFloat(top) + CGFloat(bottom + 1)) / 2 / r.scale * (r.size.height * r.scale / CGFloat(h))
    Self.inkMiddles[key] = middle
    return middle
  }

  private static var inkMiddles: [String: CGFloat] = [:]

  /// The middle of its words' capitals, down from the top of its `fittingSize` frame (points): what a title's words
  /// beside a line of text are centered by. Nil for a symbol.
  var capitalsMiddle: CGFloat? {
    guard symbol == nil, let font = label.font else { return nil }
    return label.firstBaselineOffsetFromTop - font.capHeight / 2
  }

  override func layout() {
    super.layout()
    if let workspace {
      workspace.drawing.show(workspace.glyph, open: workspace.hover.isActive && hovering, frame: bounds, color: color,
                             appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2, host: self)
    } else if let r = rendered {
      glyph.contents = r.image
      glyph.contentsScale = r.scale
      glyph.frame = CGRect(x: (bounds.width - r.size.width) / 2, y: (bounds.height - r.size.height) / 2, width: r.size.width, height: r.size.height)
    } else {
      label.textColor = color
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: -2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
    }
  }

  /// A title led by a symbol: the symbol as a template image in the text, so it takes the title's color.
  func setTitle(symbol: String, title: String, font: NSFont) {
    let text = NSMutableAttributedString()
    if let image = NSImage.symbol(named: symbol)?
      .withSymbolConfiguration(.init(pointSize: font.pointSize, weight: .regular)) {
      image.isTemplate = true
      let attachment = NSTextAttachment()
      attachment.image = image
      text.append(NSAttributedString(attachment: attachment))
      text.append(NSAttributedString(string: " "))
    }
    text.append(NSAttributedString(string: title))
    text.addAttribute(.font, value: font, range: NSRange(location: 0, length: text.length))
    label.attributedStringValue = text
    needsLayout = true
  }

  /// Other words in its place (an agent line's Show message / Hide message).
  func setLabel(_ title: String) {
    label.stringValue = title
    setAccessibilityLabel(title)
    needsLayout = true
  }

  /// Another color for its glyph (Send's accent once there's text).
  func setColor(_ new: NSColor) {
    color = new
    needsLayout = true
  }

  /// Another glyph in its place (a copy button's ✓).
  func setSymbol(_ name: String) {
    symbol = name
    needsLayout = true
  }

  /// `.buttonStyle(.plain)`: always at full strength.
  var plain = false { didSet { layer?.opacity = plain ? 1 : Float(restOpacity) } }

  /// `.basic(invertHoverOpacity:)`: false rests at 0.2, 0.5 hovered, 0.6 pressed; true (the default) 0.7, 0.9, 1. A
  /// change eases on the interactive spring; set before the button is in a window, it's at once.
  var invertHoverOpacity = true {
    didSet {
      guard invertHoverOpacity != oldValue, !plain else { return }
      if window == nil { layer?.opacity = Float(restOpacity) } else { refresh() }
    }
  }

  /// The basic style's opacity for the hover and the press.
  private var restOpacity: CGFloat {
    if invertHoverOpacity { return hovering ? (pressed ? 1 : 0.9) : 0.7 }
    return hovering ? (pressed ? 0.6 : 0.5) : 0.2
  }

  private func refresh() {
    guard !plain else { return }
    LayerMotion.set(layer!, "opacity", to: restOpacity, animation: AnimationPolicy.app(.interactiveSpring()))
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// The pointer came or went (a button that changes its look on hover).
  var onHover: ((Bool) -> Void)?
  var isHovering: Bool { hovering }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = true; refresh(); onHover?(true) }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; refresh(); onHover?(false) }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { pressed = true; refresh() }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    pressed = false
    refresh()
    if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }

  /// VoiceOver's press (AXPress) runs its action, as a click does; not while it's off (Dew Agent's Send / Stop).
  override func accessibilityPerformPress() -> Bool {
    // Only while it shows: a cached element of a hover-only button that hid, or of a card fading out, presses nothing.
    guard isEnabled, let action, window != nil, AccessibilityFixes.isDrawn(self) else { return false }
    action()
    return true
  }
}

/// One command (`ShortcutRemapRow`): 44 pt, its keys side by side at the end, each in a box, "or" between two (either
/// shortcut runs it, not both in turn); hovered or while it
/// records, "Revert to Default" (when changed) and a remove ✕ before each key; a clash's warning sign before the name
/// (medium when changed or clashing). Right-click: Duplicate.
///
/// One row's hover at a time (`ShortcutsPage.hover`, the row under the pointer on a row's enter or exit and
/// on a scroll), redrawing the row it leaves and the row it reaches; while it records it stays active whatever the
/// pointer does, so its buttons don't come and go and move the keys the popover hangs from; its title keeps to one
/// line, cut off in a crowded row and shown whole in a tooltip on hover, so hover never changes the row's height.
@MainActor
final class ShortcutRemapRow: NSView {
  private weak var page: ShortcutsPage?
  let command: PaletteCommand
  /// Its keys another command shares (`store.commands(sharing:with:)`), read when the row is made.
  private let sharedKeys: Set<Shortcut>
  private let warning = StillLayer()
  private let title = Label(labelWithString: "")
  /// What its clashing keys are shared with ("Same keys as Close window"), under the title; nil without a clash.
  private let clashLine: String?
  private var clash: Label?
  private var clashTip: ToolTip?
  private let revert = BasicButton(title: "Revert to Default", size: 12)
  private var boxes: [KeyBox] = []
  /// "or" between two boxes: `ors[k]` sits between box k and box k + 1.
  private var ors: [Label] = []
  private var removes: [BasicButton?] = []
  private var removeTips: [ToolTip] = []
  /// The title's reveal (`dewToolTipReveal`), made on the row's first hover.
  private var titleTip: ToolTip?
  private var tracking: NSTrackingArea?
  /// Read when the row is made (the page makes its rows again when the shortcuts or the recording change): layout and
  /// the boxes read these, not the `@Observable` store and keyboard.
  private let isDefault: Bool
  private let recording: (id: CommandID, shortcut: Shortcut?)?

  private var env: CommandEnvironment? { page.map { $0.envForRows } }

  /// A new accent for the key boxes, in place (the page's `recolour`).
  func takeAccent(_ accent: NSColor) {
    for box in boxes { box.accent = accent }
  }

  init(page: ShortcutsPage, command: PaletteCommand, conflicting: Set<Shortcut>, titles: [CommandID: String]) {
    self.page = page
    self.command = command
    clashLine = Self.clashLine(command.id, store: page.envForRows.shortcuts, conflicting: conflicting, titles: titles)
    let keys = page.envForRows.shortcuts
    sharedKeys = Set(keys.shortcuts(for: command.id).filter { !keys.commands(sharing: $0, with: command.id).isEmpty })
    isDefault = page.envForRows.shortcuts.isDefault(command.id)
    recording = page.envForRows.keyboard.recording.map { (id: $0.id, shortcut: $0.shortcut) }
    super.init(frame: .zero)
    wantsLayer = true
    warning.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(warning)
    title.font = Settings.titleFont
    title.stringValue = command.row.title
    title.lineBreakMode = .byTruncatingTail
    addSubview(title)
    ViewAnchors.anchor(self, "preferences.shortcuts.row.\(command.id.rawValue)")  // `.uiAnchor` on ShortcutRemapRow
    if let clashLine {
      // Subtitle font, secondary, one line (cut off, it shows whole in a tooltip on hover).
      let clash = Label(labelWithString: clashLine)
      clash.font = Settings.subtitleFont
      clash.textColor = Settings.secondaryText
      clash.lineBreakMode = .byTruncatingTail
      addSubview(clash)
      ViewAnchors.anchor(clash, "preferences.shortcuts.clash.\(command.id.rawValue)")
      self.clash = clash
    }
    let env = page.envForRows
    let store = env.shortcuts
    revert.action = { store.resetToDefault(command.id) }
    addSubview(revert)
    for (index, shortcut) in slots(env).enumerated() {
      let box = KeyBox(row: self, shortcut: shortcut, store: store, accent: page.palette.accent, app: page.app)
      boxes.append(box)
      addSubview(box)
      ViewAnchors.tag(box, "preferences.shortcuts.keys.\(command.id.rawValue).\(index)")  // `.e2eFrame` on its keys
      if let shortcut {
        let remove = BasicButton(symbol: "multiply.circle.fill", color: .secondaryLabelColor)
        remove.action = { store.clear(shortcut, for: command.id) }
        remove.setAccessibilityLabel("Remove shortcut")
        removeTips.append(ToolTip(on: remove, app: page.app, text: { "Remove shortcut" }))
        removes.append(remove)
        addSubview(remove)
      } else {
        removes.append(nil)
      }
    }
    // Subtitle font in the secondary color, as the row's other quiet words.
    ors = boxes.dropFirst().map { _ in
      let or = Label(labelWithString: "or")
      or.font = Settings.subtitleFont
      or.textColor = Settings.secondaryText
      addSubview(or)
      return or
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// What `id`'s clashing keys are shared with: "Same keys as Close window", or per key when several clash ("⇧⌘W same as
  /// Close window · J same as Done"). Nil without a clash (`ShortcutRemapRow.clashLine`).
  private static func clashLine(_ id: CommandID, store: ShortcutStore, conflicting: Set<Shortcut>, titles: [CommandID: String]) -> String? {
    let clashes = store.shortcuts(for: id).filter(conflicting.contains).compactMap { shortcut -> (Shortcut, String)? in
      let others = store.commands(sharing: shortcut, with: id)
      guard !others.isEmpty else { return nil }
      // A command without a name still says the keys are taken. Once each: a hidden twin goes by its visible twin's title.
      var seen = Set<String>()
      let names = others.map { titles[$0] ?? "another command" }.filter { seen.insert($0).inserted }
      return (shortcut, ListFormatter.localizedString(byJoining: names))
    }
    switch clashes.count {
    case 0: return nil
    case 1: return "Same keys as \(clashes[0].1)"
    default: return clashes.map { "\(store.glyphs(for: $0.0)) same as \($0.1)" }.joined(separator: " · ")
    }
  }

  private func slots(_ env: CommandEnvironment) -> [Shortcut?] {
    let shortcuts = env.shortcuts.shortcuts(for: command.id)
    let recording = env.keyboard.recording
    let duplicating = recording?.id == command.id && recording?.shortcut == nil
    return shortcuts + (shortcuts.isEmpty || duplicating ? [nil] : [])
  }

  /// Its buttons show: hovered, or while its keys are being recorded.
  var active: Bool { (page?.isHovered(command.id) ?? false) || recording?.id == command.id }

  func box(for shortcut: Shortcut?) -> NSView? { boxes.first { $0.shortcut == shortcut } }

  fileprivate func isRecording(_ shortcut: Shortcut?) -> Bool {
    guard let recording else { return false }
    return recording.id == command.id && recording.shortcut == shortcut
  }

  /// The recording keeps the row active (`active`); the page makes its rows again for it.
  fileprivate func record(_ shortcut: Shortcut?) {
    env?.keyboard.recording = (command.id, shortcut)
  }

  fileprivate func isConflicting(_ shortcut: Shortcut?) -> Bool { shortcut.map(sharedKeys.contains) ?? false }

  /// The page moved its hover onto or off this row.
  func hoverChanged() {
    guard let page else { return }
    let on = page.isHovered(command.id)
    if on, titleTip == nil {
      titleTip = ToolTip.reveal(on: title, app: page.app, text: { [command] in command.row.title }, font: { [weak title] in title?.font })
    }
    if on, clashTip == nil, let clash, let clashLine {
      clashTip = ToolTip.reveal(on: clash, app: page.app, text: { clashLine }, font: { Settings.subtitleFont })
    }
    needsLayout = true
    for box in boxes { box.needsLayout = true }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let conflicted = boxes.contains { isConflicting($0.shortcut) }
    let active = self.active
    // From the end: the boxes (each with its ✕ 3 pt before it while hovered), "or" 6 pt from the boxes on each side of
    // it; 8 pt before the first box.
    var end = bounds.width - 14
    for (k, box) in boxes.enumerated().reversed() {
      let bs = box.fittingSize
      box.frame = CGRect(x: end - bs.width, y: (bounds.height - bs.height) / 2, width: bs.width, height: bs.height)
      end = box.frame.minX
      if let remove = removes[k] {
        remove.isHidden = !active
        if active {
          let rs = remove.fittingSize
          remove.frame = CGRect(x: end - 3 - rs.width, y: (bounds.height - rs.height) / 2, width: rs.width, height: rs.height)
          end = remove.frame.minX
        }
      }
      if k > 0 {
        let or = ors[k - 1]
        let os = or.intrinsicContentSize
        // 1 pt up from the box's middle: its letters have no ascenders, so they sit low in the line's box.
        or.frame = CGRect(x: end - 6 - os.width, y: ((bounds.height - os.height) / 2).rounded() - 1, width: os.width, height: os.height)
        end = or.frame.minX - 6
      } else {
        end -= 8
      }
    }
    revert.isHidden = !(active && !isDefault)
    if !revert.isHidden {
      let rs = revert.fittingSize
      revert.frame = CGRect(x: end - rs.width, y: (bounds.height - rs.height) / 2, width: rs.width, height: rs.height)
      end = revert.frame.minX - 8
    }
    var x: CGFloat = 14
    warning.isHidden = !conflicted
    if conflicted, let w = SymbolImages.image("exclamationmark.triangle.fill", pointSize: 13, color: .alert, appearance: appearance, scale: scale) {
      w.apply(to: warning)
      warning.frame = CGRect(x: x, y: (bounds.height - w.size.height) / 2, width: w.size.width, height: w.size.height)
      x += w.size.width + 8
    }
    DewType.track(title, 13, weight: conflicted || !isDefault ? .medium : .regular)
    title.textColor = .labelColor
    let ts = title.intrinsicContentSize
    let room = max(0, end - 8 - x + 4)
    if let clash {
      // The title over the clash line, 1 pt apart, the two centered in the row.
      let cs = clash.intrinsicContentSize
      let top = (bounds.height - (ts.height + 1 + cs.height)) / 2
      title.frame = CGRect(x: x - 2, y: top, width: min(ts.width, room), height: ts.height)
      clash.frame = CGRect(x: x - 2, y: top + ts.height + 1, width: min(cs.width, room), height: cs.height)
    } else {
      title.frame = CGRect(x: x - 2, y: (bounds.height - ts.height) / 2, width: min(ts.width, room), height: ts.height)
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { page?.hoverFromPointer() }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { page?.hoverFromPointer() }

  // Pointer action: shortcut-row-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    let id = command.id
    return Menus.menu([.button("Duplicate") { [weak self] in self?.env?.keyboard.recording = (id, nil) }])
  }

  /// One shortcut's keys, a place you click to record new keys: the glass keycaps of Lazy Search half again as big
  /// (`BarKeys`, emphasized, `.large`: 27 pt keys), nothing behind them, 4 pt of room round them. While recording, the
  /// keys are held down in the accent; an empty slot (no keys yet) is an add slot's dashed outline (design rule G8); a
  /// clash is outlined in the alert red at 70 %, r10 round the keys' r8.
  @MainActor
  final class KeyBox: NSView {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    // No first mouse: the click that makes the window key doesn't press it (the first-click spec's tap areas).
    private weak var row: ShortcutRemapRow?
    let shortcut: Shortcut?
    private let edge = StillShapeLayer()
    private let glassKeys = BarKeys()
    /// Read when the box is made (its row is made again on a change): the keys and why they're switched off (nil: they
    /// work). A key that's off is the same chip, its keys at 40 % and its fill halved, and says why on hover and to
    /// VoiceOver (`ShortcutStore.offReason`).
    private let keycaps: [String]
    private let offReason: String?
    private var off: Bool { offReason != nil }
    /// The reason's tooltip, on an off key only.
    private var offTip: ToolTip?
    /// The accent as the page last read it (`recolour`: a new one recolours the box where it is).
    var accent: NSColor {
      didSet {
        guard accent != oldValue else { return }
        if drawnRecording { redraw() }  // the held keys' tint
        needsLayout = true
      }
    }
    /// The appearance and scale the keys were last drawn for (drawn when those change, not in layout).
    private var drawnFor: (appearance: NSAppearance.Name, scale: CGFloat)?

    init(row: ShortcutRemapRow, shortcut: Shortcut?, store: ShortcutStore, accent: NSColor, app: AppState) {
      self.row = row
      self.shortcut = shortcut
      keycaps = shortcut.map { store.keycaps(for: $0) } ?? []
      offReason = shortcut.flatMap { store.offReason($0, for: row.command.id) }
      self.accent = accent
      super.init(frame: .zero)
      wantsLayer = true
      layer?.masksToBounds = false
      edge.fillColor = nil
      layer?.addSublayer(edge)
      layer?.addSublayer(glassKeys.layer)
      // Its keys read as `KeycapText` says them ("shift command K"), not as anonymous pictures.
      setAccessibilityElement(true)
      setAccessibilityRole(.staticText)
      if let offReason {
        setAccessibilityHelp(offReason)
        offTip = ToolTip(on: self, app: app) { [DewToolTip(offReason)] }
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The keys' size, drawn first if the appearance or scale changed.
    private func drawn() -> CGSize {
      let scale = window?.backingScaleFactor ?? 2
      if let drawnFor, drawnFor.appearance == effectiveAppearance.name, drawnFor.scale == scale { return glassKeys.size }
      redraw()
      return glassKeys.size
    }

    /// The keys for the appearance and scale now: when the box comes into a window or its appearance changes (and the
    /// first time it's measured), never for each layout. A cap per key, modifiers in macOS's order (⌥⌘←); an off key's
    /// too, dimmed.
    private func redraw() {
      let scale = window?.backingScaleFactor ?? 2
      let appearance = effectiveAppearance
      let keys = shortcut == nil ? [] : ShortcutModifiers.menuOrdered(keycaps)
      // Recording: every key held down, in the accent (the keys being replaced).
      let recording = row?.isRecording(shortcut) == true
      drawnFor = (appearance.name, scale)
      drawnRecording = recording
      glassKeys.update(keys, emphasized: true, pressed: recording ? Set(keys) : [], tint: recording ? accent : nil, appearance: appearance,
                       scale: scale, metrics: .large)
    }
    /// Whether the keys were last drawn held down (recording).
    private var drawnRecording = false

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window != nil { redraw() }
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      redraw()
      needsLayout = true
    }

    /// A large key's height, its side included (`BarKeycap.Metrics.large`), and the room round the keys.
    static let keysHeight = BarKeycap.Metrics.large.minHeight + BarKeycap.travel
    static let room: CGFloat = 4

    override var fittingSize: NSSize {
      NSSize(width: max(BarKeycap.Metrics.large.minWidth, drawn().width) + Self.room * 2, height: Self.keysHeight + Self.room * 2)
    }

    override func layout() {
      super.layout()
      guard let row else { return }
      let appearance = effectiveAppearance
      if drawnRecording != row.isRecording(shortcut) { redraw() }
      // No box behind the keys: only a clash's red outline, or an empty slot's dashed one (accent while recording).
      edge.frame = bounds
      let empty = shortcut == nil
      edge.path = Shapes.continuous(bounds.insetBy(dx: empty ? 1 : 0.5, dy: empty ? 1 : 0.5), radius: BarKeycap.Metrics.large.radius + Self.room / 2)
      edge.lineWidth = empty ? 2 : 1
      edge.lineDashPattern = empty ? [4, 6] : nil
      edge.lineCap = .round
      let edgeColor: NSColor = empty ? (row.isRecording(shortcut) ? accent : NSColor.labelColor.opacity(0.25))
        : row.isConflicting(shortcut) ? NSColor.alert.opacity(0.7) : .clear
      edge.strokeColor = edgeColor.cgColor(in: appearance)
      let spoken = shortcut == nil ? "" : Keycap.spokenKeys(keycaps) + (off ? ", off" : "")
      // (An empty slot isn't a stop for VoiceOver.)
      setAccessibilityElement(!spoken.isEmpty)
      setAccessibilityLabel(spoken)
      let size = drawn()
      let scale = window?.backingScaleFactor ?? 2
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      glassKeys.layer.opacity = off ? 0.4 : 1  // `.opacity(0.4)` on an off key's keys
      // Centered, on the pixel grid.
      glassKeys.place(at: CGPoint(x: ((bounds.width - size.width) / 2 * scale).rounded() / scale,
                                  y: ((bounds.height - size.height) / 2 * scale).rounded() / scale))
      CATransaction.commit()
    }

    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      row?.record(shortcut)
    }
  }
}

extension ShortcutsPage {
  var envForRows: CommandEnvironment { env }
  var palette: Palette { app.palette }
}

/// "Recording shortcut…" with the modifier keys held (the override key left out), glass caps, 20 pt in and 15 above and
/// below, in a popover under the box being recorded; closing it stops the recording.
@MainActor
final class RecordingPopover: NSObject, NSPopoverDelegate {
  private var popover: DewPopover?
  private weak var env: CommandEnvironment?
  private var key: String?
  /// The box it hangs from: the newest one. The page makes its rows again on every change, so a box can be replaced
  /// before the popover is shown; the popover was then shown from the old box, out of the window, so never, and a later
  /// change with the same recording kept it unshown (ui/shortcuts "recording keys…": recording, no popover).
  private weak var anchor: NSView?

  func update(env: CommandEnvironment, app: AppState, anchor: NSView?) {
    self.env = env
    guard let anchor, let recording = env.keyboard.recording else { return close() }
    let key = "\(recording.id.rawValue)|\(String(describing: recording.shortcut))"
    self.anchor = anchor
    if popover != nil, key == self.key { return }
    close()
    self.key = key
    let content = Content(env: env, app: app)
    content.resized = { [weak self] size in self?.popover?.contentSize = size }
    let controller = NSViewController()
    controller.view = content
    content.frame = CGRect(origin: .zero, size: content.fittingSize)
    let popover = DewPopover()
    popover.contentViewController = controller
    popover.contentSize = content.frame.size
    popover.behavior = .transient
    popover.animates = app.preferences.enableAnimations
    popover.delegate = self
    popover.appearance = NSAppearance(named: app.palette.resolvedColorScheme == .dark ? .darkAqua : .aqua)
    self.popover = popover
    show(popover, tries: 0)
  }

  /// Shows `popover` from the newest box once that box is in a window, laid out and in sight. Until then it tries again
  /// each frame, for half a second (rows settling after a change or a scroll); a box that never comes into sight is
  /// shown from anyway, as before.
  private func show(_ popover: DewPopover, tries: Int) {
    // The first try once this turn's rows are laid out (the next turn), the rest a frame apart.
    if tries == 0 {
      DispatchQueue.main.async { [weak self] in self?.tryShowing(popover, tries: tries) }
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in self?.tryShowing(popover, tries: tries) }
    }
  }

  private func tryShowing(_ popover: DewPopover, tries: Int) {
    guard self.popover === popover, !popover.isShown else { return }
    guard let anchor, anchor.window != nil else {
      if tries < 30 { show(popover, tries: tries + 1) }
      return
    }
    if anchor.bounds.isEmpty || anchor.visibleRect.isEmpty, tries < 30 {
      show(popover, tries: tries + 1)
      return
    }
    // `arrowEdge: .top`: above the keys, its tip down at them (`.maxY` is the bottom of a flipped anchor: it hung below).
    popover.show(relativeTo: anchor.bounds, of: anchor, side: .top)
  }

  private func close() {
    guard let popover else { return }
    self.popover = nil
    key = nil
    popover.delegate = nil
    popover.performClose(nil)
  }

  func popoverDidClose(_ notification: Notification) {
    guard popover != nil else { return }
    popover = nil
    key = nil
    env?.keyboard.recording = nil
  }

  @MainActor
  final class Content: NSView {
    private let env: CommandEnvironment
    private let app: AppState
    private let label = Label(labelWithString: "Recording shortcut…")
    /// Why the last keys were refused (⌘Q: `ShortcutStore.refusal`), in the warning style of a clashing row: ⚠︎ in the
    /// alert color and the words, 11 pt, 4 pt apart, while it goes on recording.
    private let refusal = Label(labelWithString: "")
    private let refusalIcon = StillLayer()
    /// The keys held, as the glass keycaps of the rows (`BarKeys`).
    private let heldKeys = BarKeys()
    private var observation: StateObservation?
    /// The caps' line grew or shrank: the popover takes the new size.
    var resized: ((NSSize) -> Void)?
    /// The modifier keys held, as last read (the keyboard is `@Observable`).
    private var flags: [String] = []

    init(env: CommandEnvironment, app: AppState) {
      self.env = env
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      DewType.track(label, NSFont.systemFontSize)
      addSubview(label)
      layer?.addSublayer(heldKeys.layer)
      refusal.font = Settings.subtitleFont
      AccessibilityFixes.setIdentifier("preferences.shortcuts.refused", on: refusal)
      addSubview(refusal)
      layer?.addSublayer(refusalIcon)
      flags = Self.held(env)
      refusal.stringValue = Self.refused(env) ?? ""
      anchorRefusal()
      redraw()
      observation = StateObservation(value: { [weak self] in self.map { Self.held($0.env) + [Self.refused($0.env) ?? ""] } ?? [] }, changed: { [weak self] _ in
        guard let self else { return }
        self.flags = Self.held(self.env)
        self.refusal.stringValue = Self.refused(self.env) ?? ""
        self.anchorRefusal()
        self.redraw()
        let size = self.fittingSize
        if size != self.frame.size {
          self.frame.size = size
          self.resized?(size)
        }
        self.needsLayout = true
      })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The refusal's anchor (`.uiAnchor("preferences.shortcuts.refused")`) only while it shows.
    private func anchorRefusal() {
      if refusal.stringValue.isEmpty { ViewAnchors.untag(refusal) } else { ViewAnchors.tag(refusal, "preferences.shortcuts.refused") }
    }

    /// Why the last keys were refused, if they were.
    private static func refused(_ env: CommandEnvironment) -> String? {
      env.keyboard.recordingRefused.flatMap { env.shortcuts.refusal($0, for: env.keyboard.recording?.id) }
    }

    /// The modifier keys held, the override key left out.
    private static func held(_ env: CommandEnvironment) -> [String] {
      env.keyboard.currentModifiers.subtracting(env.overrideFlag).flagStrings
    }

    /// The caps for the keys held, in the popover's appearance and scale (not in layout).
    private func redraw() {
      heldKeys.update(ShortcutModifiers.menuOrdered(flags), emphasized: true, appearance: effectiveAppearance,
                      scale: window?.backingScaleFactor ?? 2)
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard window != nil else { return }
      frost()
      redraw()
      needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      frost()
      redraw()
      needsLayout = true
    }

    /// The fallback fill (`DewPopoverFill`; the recording popover has no fill of its own): the theme's background at
    /// the frame's glass fill under it, over the tip too. Without it the bubble was bare glass, its window all but
    /// clear (alpha 11 in a capture of its window, against the reference's 141).
    private func frost() {
      DewPopoverFill.paint(.frost, DewPopoverFill.Colors(app.palette), under: self)
    }

    override var fittingSize: NSSize {
      let ls = label.intrinsicContentSize
      // The caps' line is as tall as its caps (none while no key is held: the popover grows as keys come), and the 8 pt
      // above it stays even while it's empty (measured: the reference popover is 54 pt with no key held;
      // without the 8 pt it was 46).
      let keys = flags.isEmpty ? .zero : heldKeys.size
      let w = max(ls.width - 4, keys.width)
      // One slot under the title: the held keys, then the refusal, 8 apart. The outer stack's 8 pt above that slot
      // stays even while it's empty (see above).
      let rs = refusal.stringValue.isEmpty ? .zero : refusal.intrinsicContentSize
      let rw = rs == .zero ? 0 : 11 + 4 + rs.width - 4
      let slot = keys.height + (rs == .zero ? 0 : (flags.isEmpty ? 0 : 8) + rs.height)
      return NSSize(width: max(w, rw) + 40, height: 15 + ls.height + 8 + slot + 15)
    }

    override func layout() {
      super.layout()
      label.textColor = .labelColor
      let ls = label.intrinsicContentSize
      label.frame = CGRect(x: (bounds.width - ls.width) / 2, y: 15, width: ls.width, height: ls.height)
      let keys = flags.isEmpty ? .zero : heldKeys.size
      let scale = window?.backingScaleFactor ?? 2
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      heldKeys.layer.isHidden = flags.isEmpty
      heldKeys.place(at: CGPoint(x: ((bounds.width - keys.width) / 2 * scale).rounded() / scale, y: 15 + ls.height + 8))
      CATransaction.commit()
      let capsHeight = keys.height
      refusal.isHidden = refusal.stringValue.isEmpty
      refusalIcon.isHidden = refusal.isHidden
      guard !refusal.isHidden else { return }
      refusal.textColor = .labelColor
      let rs = refusal.intrinsicContentSize
      let y = 15 + ls.height + (flags.isEmpty ? 0 : 8 + capsHeight) + 8
      let iconSize: CGFloat = 11
      let rowWidth = iconSize + 4 + rs.width - 4
      let rx = (bounds.width - rowWidth) / 2
      if let image = SymbolImages.image("exclamationmark.triangle.fill", pointSize: 11, weight: .regular, color: .alert,
                                       appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        refusalIcon.contents = image.image
        refusalIcon.contentsScale = image.scale
        refusalIcon.frame = CGRect(x: rx, y: y + (rs.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
      }
      refusal.frame = CGRect(x: rx + iconSize + 4 - 2, y: y, width: rs.width, height: rs.height)
    }
  }
}
