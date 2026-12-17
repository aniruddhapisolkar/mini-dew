import AppKit
import DewCore

/// A row of a list modal (Modals/Design/ModalSearchList.swift's `ModalOption`, its color on NSColor).
struct ModalOption {
  var id = UUID()
  var title: String
  var subtitle: String?
  var rightText: String?
  var icon: IconSpec
  var iconColor: NSColor?
  var shortcutLabels: [String]?
  var disabled = false
  /// What the highlighted row says while ⌥ is held, and what ⌥⏎ or an ⌥-click does instead (the shelf picker's "Also
  /// here"). Nil: ⌥ chooses as a plain pick does.
  var optionRightText: String? = nil
  var optionAction: (@MainActor () -> Void)? = nil
  var action: @MainActor () -> Void

  /// ⌥ held for the event choosing it (⌥⏎, an ⌥-click), or now (`ModalOption.optionHeld`).
  @MainActor static var optionHeld: Bool {
    // Pointer action: none — ⌥ held as a row is chosen (⌥⏎ or an ⌥-click) takes its ⌥ choice; the click itself is the row's
    (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.option)
  }
}

/// The "icon + field + list" modal (Modals/Design/ModalSearchList.swift's `ModalSearchList`, in AppKit), in Lazy Search's
/// look (design rule K24): on the panel glass (r14, its rim 1 pt in) with the panel outline, Lazy Search's 60 pt header
/// (its icon and field where `LazySearch.headerIconX` and `headerFieldX` put them, the field 18 pt; a fixed placeholder
/// like "Free pages in" before what's typed, faded while it's empty), then Lazy Search's rows (`LazySearchRow`'s recipe,
/// `LazySearch.rowHeight`): the icon in its 20 pt box, the 13 pt title and the subtitle after it in secondary ink on one
/// line (it gives way first, design rule W10), the right text and the number keys at the end; the highlighted one on the
/// raised glass key (`LazySearchRaisedRow`). The list ends on a whole row with 8 pt under it, at most `maxContentHeight`
/// tall and never past the window (`offeredHeight`). With no rows the card is the header alone, or, when the list says
/// what's missing (`emptyText`), that line in a row of its own (its icon, `emptyIcon`, and its words in secondary ink,
/// not choosable) and under it the way on (`emptyAction`), a row like the others, so the list is never a dead end, as
/// Lazy Search's isn't. Typing filters (key labels first, then titles, then subtitles); ↑/↓ move, ⏎ or a click chooses:
/// the modal closes and the row acts at once, as Lazy Search's do. Esc closes it. A hint pill can come above it.
///
/// Options under the field (`settingsView`, the tags' colors): shown on opening (`showSettingsOnOpen`), or as the
/// highlighted row asks (`showSettingsOverride`), with a hairline under them; the field's icon in the highlighted row's
/// color (`iconColorOverride`).
///
/// Not built yet: the popover and history styles, the settings gear (`Stub`).
@MainActor
final class ModalSearchList: NSView {
  struct Hint {
    var title: String
    var icon = "💡"
    var showAfter: TimeInterval = 2
    var fadeInDuration: TimeInterval = 1
  }

  enum Style { case compact, standard }

  private let env: CommandEnvironment
  private let app: AppState
  private let fixedPlaceholder: String?
  private let placeholder: String
  private let style: Style
  private let iconName: String?
  private let primary: Bool
  private let maxContentHeight: CGFloat
  private var options: [ModalOption]
  private let searchOverride: ((String) -> [ModalOption])?
  /// What the list says when it shows no row, for what's typed (nil: the header alone), with `emptyIcon`; and the row
  /// offered under it then (`emptyAction`).
  private let emptyText: ((String) -> String?)?
  private let emptyIcon: IconSpec
  private let emptyAction: ModalOption?
  private let cancelAction: (() -> Void)?
  private let iconColorOverride: ((ModalOption?) -> NSColor?)?
  private let showSettingsOverride: ((ModalOption?) -> Bool?)?
  private let settingsView: NSView?
  private let settingsDivider = StillLayer()
  private var showSettings: Bool
  private var text: String
  private var highlight = 0
  /// A row was chosen: the modal is closing, and nothing more is chosen.
  private var chosen = false
  /// `HighlightState`'s pointer: a hover takes the highlight only once the pointer has moved since the rows last changed
  /// under it (`RestingPointer`: the list appeared, the text changed, the keyboard scrolled it).
  private var pointer = RestingPointer()
  /// The row under the pointer, by index, read again as the list scrolls under a still pointer (momentum too) and on a
  /// row's enter or exit (`ScrollHover`): it takes the highlight as a row's enter did (`hovered`). A scroll under a
  /// pointer resting since the keys (or the rows) last moved under it reads nothing: the keys' highlight stays until the
  /// pointer really moves (`RestingPointer`, the rule a row's enter follows too). From then on the highlight follows the
  /// rows under the pointer as they scroll.
  private lazy var hover: ScrollHover<Int> = ScrollHover(scroll, scrolled: { [weak self] sync in
    guard let self, self.pointer.pointerMoved() else { return }
    sync()
  }, row: { [weak self] sample in
    guard let self, let row = sample.row(in: self.rows) else { return nil }
    return self.rows.firstIndex { $0 === row }
  }, changed: { [weak self] _, index in
    if let index { self?.hovered(index) }
  })
  /// ⌥ is held: the highlighted row says what its ⌥ choice does (`optionRightText`). Watched only while a row has one.
  private var optionHeld = false {
    didSet { if optionHeld != oldValue { rows.forEach { $0.optionHeld = optionHeld } } }
  }
  private var flagsMonitor: Any?
  private let glass: PanelGlass
  private let outline = StillShapeLayer()
  private let headerIcon = StillLayer()
  private let fixed = Label(labelWithString: "")
  private var navigable: NavigableField!
  private let scroll = NSScrollView()
  private let list = FlippedList()
  private var rows: [Row] = []
  /// The quiet line in the first row's place (`emptyText`): a row's icon and title, in secondary ink, never highlighted.
  /// Made the first time it shows.
  private var emptyRow: Row?
  private var hintView: HintPill?
  /// The palette's colors as last read (layout reads this copy), and the header's icon drawn from what it
  /// shows (placed by `layout()`, its frame from the icon box's leading edge and the row's middle).
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?
  private var headerDrawn: (image: CGImage, scale: CGFloat, frame: CGRect)?
  /// The rows' remote icons as they load (`CommandImageCache` entries are observable), made again with each set of rows.
  private var iconObservation: StateObservation?

  /// The room the modal layer leaves the card under its top, in the window (nil: not placed yet). The list stops 20 pt
  /// short of the window's bottom.
  var offeredHeight: CGFloat? {
    didSet { if offeredHeight != oldValue { needsLayout = true } }
  }
  static let windowMargin: CGFloat = 20

  static let width: CGFloat = Metrics.modalWidthSkinny
  /// Lazy Search's row, grown with Text size (`DewType.height`).
  static var rowHeight: CGFloat { LazySearch.rowHeight }

  private func rowFrame(_ k: Int, width: CGFloat) -> CGRect {
    CGRect(x: 0, y: CGFloat(k) * Self.rowHeight, width: width, height: Self.rowHeight)
  }

  /// Draws the rows again when a drawn icon's outline is made (`CommandIcons.changed`).
  private var iconsWatch: CommandIconsWatch?

  init(env: CommandEnvironment, app: AppState, fixedPlaceholder: String? = nil, placeholder: String = "", initialText: String? = nil,
       style: Style = .standard, iconName: String? = nil, primary: Bool = true, maxContentHeight: CGFloat = 250,
       options: [ModalOption], searchOptionsOverride: ((String) -> [ModalOption])? = nil, emptyText: ((String) -> String?)? = nil,
       emptyIcon: IconSpec = .symbol("magnifyingglass"), emptyAction: ModalOption? = nil,
       hint: Hint? = nil, cancel: (() -> Void)? = nil, iconColorOverride: ((ModalOption?) -> NSColor?)? = nil, showSettingsOnOpen: Bool = false,
       showSettingsOverride: ((ModalOption?) -> Bool?)? = nil, settingsView: NSView? = nil) {
    self.env = env
    self.app = app
    self.fixedPlaceholder = fixedPlaceholder
    self.placeholder = placeholder
    self.style = style
    self.iconName = iconName
    self.primary = primary
    self.maxContentHeight = maxContentHeight
    self.options = options
    searchOverride = searchOptionsOverride
    self.emptyText = emptyText
    self.emptyIcon = emptyIcon
    self.emptyAction = emptyAction
    cancelAction = cancel
    self.iconColorOverride = iconColorOverride
    self.showSettingsOverride = showSettingsOverride
    self.settingsView = settingsView
    showSettings = showSettingsOnOpen
    text = initialText ?? ""
    glass = PanelGlass(app: app)
    colors = PaletteColors(app.palette)
    super.init(frame: .zero)
    // A drawn icon's outline made after the rows drew: drawn again then (`CommandIcons.changed`).
    iconsWatch = CommandIconsWatch { [weak self] in self?.rebuild() }
    wantsLayer = true
    glass.cornerRadius = 14
    glass.rimInset = 1
    addSubview(glass)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    layer?.addSublayer(outline)
    headerIcon.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(headerIcon)
    // Over the glass subview's layer (a sublayer of the view's own layer is drawn under its subviews').
    headerIcon.zPosition = 10
    DewType.track(fixed, 18)
    addSubview(fixed)
    navigable = NavigableField(config())
    addSubview(navigable.field)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.documentView = list
    addSubview(scroll)
    // A scroll reads the row under the pointer (`hover`).
    _ = hover
    if let hint {
      let pill = HintPill(app: app, hint: hint)
      addSubview(pill)
      hintView = pill
    }
    if let settingsView {
      addSubview(settingsView)
      settingsDivider.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "backgroundColor": NSNull()]
      layer?.addSublayer(settingsDivider)
    }
    setAccessibilityIdentifier("modal.list")
    // Made as the list is: it appears under the pointer where it is now (`HighlightState.init`).
    pointer.rest()
    if let forced = showSettingsOverride?(searched.first) { showSettings = forced }
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      guard let self else { return }
      self.colors = colors
      self.rebuild()
    }
    rebuild()
    // A Text size change: the rows measured and shown again at the new size.
    DewType.observe(self) { [weak self] in self?.rebuild() }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    rebuild()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    rebuild()
  }

  /// The header's icon: the list's symbol in `iconColorOverride`'s color for the highlighted option (else the label
  /// color), drawn as Lazy Search's magnifier is. Drawn here, from `rebuild` and the highlight's moves, not in `layout()`.
  private func drawHeader() {
    guard let iconName else { headerDrawn = nil; return }
    let scale = window?.backingScaleFactor ?? 2
    let options = searched
    let color = iconColorOverride?(options.indices.contains(highlight) ? options[highlight] : nil) ?? .labelColor
    headerDrawn = IconGlyph.draw(.symbol(iconName), .init(color: color, fontSize: 20, weight: .medium, size: 20, height: 20),
                                 cache: nil, offline: false, appearance: effectiveAppearance, scale: scale)
      .map { ($0.image, scale, $0.frame) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// What's typed matches (`matched`), or the way on (`emptyAction`) while nothing does and the list says so.
  private var searched: [ModalOption] {
    let result = matched
    guard result.isEmpty, let emptyAction, emptyText?(text) != nil else { return result }
    return [emptyAction]
  }

  /// `ModalSearchList.filter`.
  private var matched: [ModalOption] {
    var result: [ModalOption] = []
    if text.isEmpty {
      result = options
    } else if !options.isEmpty {
      let lower = text.lowercased()
      var shortcuts: [ModalOption] = [], titles: [ModalOption] = [], subtitles: [ModalOption] = []
      for option in options {
        if let labels = option.shortcutLabels, labels.map({ $0.lowercased() }).contains(lower) { shortcuts.append(option); continue }
        if option.title.lowercased().contains(lower) { titles.append(option); continue }
        if option.subtitle?.lowercased().contains(lower) ?? false { subtitles.append(option) }
      }
      shortcuts.sort { ($0.shortcutLabels?.count ?? 0) < ($1.shortcutLabels?.count ?? 0) }
      result = shortcuts + titles + subtitles
    }
    if let searchOverride { result += searchOverride(text) }
    return result
  }

  private func config() -> NavigableField.Config {
    NavigableField.Config(placeholder: placeholder, text: { [weak self] in self?.text ?? "" }, setText: { [weak self] value in
      guard let self, value != self.text else { return }
      // `HighlightState.resting(_:)`: the text changes the rows under the pointer; rested here, before they're drawn.
      self.pointer.rest()
      self.text = value
      let moved = self.highlight != 0
      self.highlight = 0
      // `onChange(of: text)`, then `onChange(of: highlight.index)` when the highlight went back to the top.
      let first = self.searched.first
      if self.showSettingsOverride?(first) == false { self.showSettings = false }
      if moved, let forced = self.showSettingsOverride?(first) { self.showSettings = forced }
      self.rebuild()
    }, fontSize: 18, insertionColor: primary ? colors.accent : colors.accentAlt, numberOfOptions: searched.count,
    highlightedIndex: { [weak self] in self?.highlight ?? 0 }, setHighlightedIndex: { [weak self] index in
      guard let self else { return }
      self.setHighlight(index, byMouse: false)
    }, choose: { [weak self] index in self?.choose(index) }, cancel: { [weak self] in self?.dismiss() }, disabled: chosen)
  }

  private func setHighlight(_ index: Int, byMouse mouse: Bool) {
    guard index != highlight else { return }
    let previous = highlight
    highlight = index
    for (k, row) in rows.enumerated() { row.setHighlighted(k == index) }
    if showSettingsOverride != nil || iconColorOverride != nil {
      let options = searched
      if let forced = showSettingsOverride?(options.indices.contains(index) ? options[index] : nil) { showSettings = forced }
      drawHeader()
      superview?.needsLayout = true
      needsLayout = true
    }
    guard !mouse else { return }
    // `ModalOptionList`: keyboard moves keep the next row in view.
    let options = searched
    guard !options.isEmpty else { return }
    let target = index > previous ? min(index + 1, options.count - 1) : max(index - 1, 0)
    // The keyboard scrolls the rows under the pointer.
    pointer.rest()
    list.scrollToVisible(rowFrame(target, width: list.bounds.width))
  }

  /// A row's hover (`HighlightState.hover`): it takes the highlight once the pointer has moved since the rows last
  /// changed under it.
  private func hovered(_ index: Int) {
    guard pointer.pointerMoved(), index != highlight else { return }
    setHighlight(index, byMouse: true)
  }

  /// A move on a row (`ModalOptionList`'s one `.onContinuousHover` on the list): while a hover is held back, the first
  /// move counts in the row the pointer rested on too, which sends no new enter, so that row takes the highlight without
  /// the pointer leaving it. Once the pointer has moved, a move does nothing.
  private func movedOnRow(_ index: Int) {
    guard pointer.restingAt != nil else { return }
    hovered(index)
  }

  /// A row's enter or exit at `windowPoint`: the hover is read from there (`hover`); an exit lights no row.
  private func pointerCrossed(at windowPoint: NSPoint, entered: Bool) {
    if entered { hover.sync(at: windowPoint) } else { hover.left(at: windowPoint) }
  }

  /// The row acts as Lazy Search's do: the modal closes, then the row's action runs, at once.
  private func choose(_ index: Int) {
    let options = searched
    guard !options.isEmpty, !chosen else { return }
    let option = options[min(index, options.count - 1)]
    guard !option.disabled else { return }
    let action = ModalOption.optionHeld ? (option.optionAction ?? option.action) : option.action
    chosen = true
    env.modals.dismiss()
    action()
  }

  /// `ModalSearchList`'s `.onAppear` / `.onDisappear`: only a list with an ⌥ choice watches the key, while it's shown.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
      flagsMonitor = nil
      optionHeld = false
    } else if flagsMonitor == nil, options.contains(where: { $0.optionAction != nil }) {
      flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
        self?.optionHeld = event.modifierFlags.contains(.option)
        return event
      }
    }
  }

  private func dismiss() {
    if let cancelAction { cancelAction() } else { env.modals.dismiss() }
  }

  override func cancelOperation(_ sender: Any?) { dismiss() }

  /// New options in place of the old (worked out again when what they read changes), what's typed kept.
  func replaceOptions(_ options: [ModalOption]) {
    self.options = options
    rebuild()
  }

  /// The line shown in the first row's place: what `emptyText` says for what's typed, while nothing matches.
  private var emptyMessage: String? {
    guard matched.isEmpty else { return nil }
    return emptyText?(text)
  }

  /// The quiet line's row over the rows, while it shows.
  private var emptyHeight: CGFloat { emptyMessage == nil ? 0 : Self.rowHeight }

  private func rebuild() {
    let options = searched
    while rows.count < options.count {
      let row = Row(app: app)
      let k = rows.count
      row.pointerCrossed = { [weak self] point, entered in self?.pointerCrossed(at: point, entered: entered) }
      row.onMove = { [weak self] in self?.movedOnRow(k) }
      row.onClick = { [weak self] in self?.choose(k) }
      list.addSubview(row)
      rows.append(row)
    }
    while rows.count > options.count { rows.removeLast().removeFromSuperview() }
    let cache = app.commandSystem?.imageCache
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    for (k, (row, option)) in zip(rows, options).enumerated() {
      row.show(option, highlighted: k == highlight, cache: cache, appearance: appearance, scale: scale)
      row.optionHeld = optionHeld
    }
    if let message = emptyMessage {
      let row = emptyRow ?? Row(app: app)
      if emptyRow == nil {
        row.quiet = true
        // Under the rows' scroll view in the subviews, so VoiceOver reads the line before the row offered under it.
        addSubview(row, positioned: .below, relativeTo: scroll)
        emptyRow = row
      }
      row.show(ModalOption(title: message, icon: emptyIcon, iconColor: .secondaryLabelColor, action: {}), highlighted: false,
               cache: cache, appearance: appearance, scale: scale)
      row.setAccessibilityRole(.staticText)
      row.isHidden = false
    } else {
      emptyRow?.isHidden = true
    }
    // Follow the rows' remote icons as they load: draw the rows again when one comes, or when a look ends with none (a
    // page's row then shows the Dew mark, not the square for "still looking": `IconGlyph.remote` reads both).
    // In dark mode its accent too, for the plate behind a near-black one (asked only then: asking starts its extraction).
    let urls = options.compactMap(\.icon.imageURL)
    let dark = ColorMath.isDark(appearance)
    iconObservation?.cancel()
    iconObservation = urls.isEmpty || cache == nil ? nil : StateObservation(value: { [weak cache] () -> [String] in
      urls.map { url in
        let image = cache?.image(for: url, offline: false)
        let accent = dark && cache?.accentColor(for: url, offline: true) != nil
        return "\(image.map { ObjectIdentifier($0).hashValue } ?? 0)|\(cache?.foundNothing(for: url) == true)|\(accent)"
      }
    }, changed: { [weak self] _ in self?.rebuild() })
    drawHeader()
    navigable?.update(config())
    superview?.needsLayout = true
    needsLayout = true
  }

  /// The list as Lazy Search lays it out (`LazySearch.snappedMaxHeight`): its rows and 8 pt under them while they all fit,
  /// else as many whole rows as fit in `maxContentHeight` less those 8 pt and in the window's room (`offeredHeight`, at
  /// least one row), the 8 pt under the list (`capped`). The quiet line's row comes first while it shows (`emptyHeight`).
  /// No rows: nothing, or the quiet line's row.
  private var listLayout: (height: CGFloat, capped: Bool) {
    let count = rows.count
    let lead = emptyHeight
    guard count > 0 else { return (lead == 0 ? 0 : lead + 8, false) }
    var room = maxContentHeight
    if let offeredHeight {
      room = min(room, offeredHeight - hintHeight - LazySearch.headerHeight - settingsHeight - Self.windowMargin)
    }
    let all = CGFloat(count) * Self.rowHeight
    guard lead + all > room - 8 else { return (lead + all + 8, false) }
    let fits = max(1, Int(((room - lead - 8) / Self.rowHeight).rounded(.down)))
    return (lead + CGFloat(fits) * Self.rowHeight, true)
  }

  private var hintHeight: CGFloat { hintView.map { $0.fittingSize.height + 6 } ?? 0 }

  /// The card under the hint pill, in its own space: what `glassPanelShadow` shadows (the largest glass, so not the pill;
  /// round both, the pill had the shadow over it and the gap between them none, edit-pinned-url).
  var cardFrame: CGRect {
    let top = hintView.map { $0.fittingSize.height + 6 } ?? 0
    return CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
  }

  /// The options under the field and their hairline, while shown.
  private var settingsHeight: CGFloat {
    guard showSettings, let settingsView else { return 0 }
    return settingsView.fittingSize.height + 1
  }

  override var fittingSize: NSSize {
    let list = listLayout
    return NSSize(width: Self.width, height: hintHeight + LazySearch.headerHeight + settingsHeight + list.height + (list.capped ? 8 : 0))
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    var top: CGFloat = 0
    if let hintView {
      let size = hintView.fittingSize
      hintView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: size.height)
      top = size.height + 6
    }
    let card = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    glass.frame = card
    outline.frame = bounds
    outline.path = Shapes.continuous(card.insetBy(dx: 0.5, dy: 0.5), radius: 13.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    // Lazy Search's header, in the card (Lazy Search lays it out 1 pt in, inside its rim): the icon in its 20 pt box,
    // centered on the 60 pt band, on a pixel; the field 12 pt after the icon's 29 pt, 5 pt back.
    let header = LazySearch.headerHeight
    let rowMid = card.minY + header / 2
    headerIcon.isHidden = headerDrawn == nil
    if let drawn = headerDrawn {
      let box = CGRect(x: card.minX + 1 + LazySearch.headerIconX(inset: style == .compact ? 4 : 0), y: rowMid - 10, width: 20, height: 20)
      headerIcon.contents = drawn.image
      headerIcon.contentsScale = drawn.scale
      headerIcon.frame = drawn.frame.offsetBy(dx: Pixel.round(box.minX, scale: scale), dy: Pixel.round(box.minY, scale: scale))
    }
    var x = card.minX + 1 + LazySearch.headerFieldX(inset: 0) - LazySearch.fieldPullback
    // To the card's trailing edge: the field fills the row.
    let fieldEnd = card.maxX
    if let fixedPlaceholder {
      fixed.isHidden = false
      fixed.stringValue = fixedPlaceholder + (fixedPlaceholder.last == "#" ? "" : " ")
      fixed.textColor = text.isEmpty ? NSColor.secondaryLabelColor.opacity(0.5) : .labelColor
      let fs = fixed.intrinsicContentSize
      fixed.frame = Pixel.origin(CGRect(x: x - 2, y: rowMid - fs.height / 2, width: fs.width, height: fs.height), scale: scale)
      x += fs.width - 4
    } else {
      fixed.isHidden = true
    }
    let field = navigable.field
    let fh = ceil(field.intrinsicContentSize.height)
    // By its alignment rect (its cell's own inset falls outside it), its origin on the pixel grid as Lazy Search's.
    let fieldRect = CGRect(x: x, y: rowMid - fh / 2, width: max(0, fieldEnd - x), height: fh)
    field.frame = Pixel.origin(field.frame(forAlignmentRect: fieldRect), scale: scale)
    // The options under the field, and a hairline (`Divider`) under them.
    if let settingsView {
      settingsView.isHidden = !showSettings
      settingsDivider.isHidden = !showSettings
      if showSettings {
        let h = settingsView.fittingSize.height
        settingsView.frame = CGRect(x: card.minX, y: card.minY + header, width: card.width, height: h)
        settingsDivider.backgroundColor = NSColor.separatorColor.cgColor(in: appearance)
        settingsDivider.frame = CGRect(x: card.minX, y: card.minY + header + h, width: card.width, height: 1)
      }
    }
    let listTop = card.minY + header + settingsHeight
    let height = listLayout.height
    scroll.isHidden = rows.isEmpty
    let lead = emptyHeight
    if lead > 0 { emptyRow?.frame = CGRect(x: card.minX, y: listTop, width: card.width, height: lead) }
    scroll.frame = CGRect(x: card.minX, y: listTop + lead, width: card.width, height: rows.isEmpty ? 0 : height - lead)
    list.frame = CGRect(x: 0, y: 0, width: card.width, height: CGFloat(rows.count) * Self.rowHeight + 8)
    for (k, row) in rows.enumerated() { row.frame = rowFrame(k, width: card.width) }
    // Rows made, gone or moved under a still pointer: its row is read again once this pass is done.
    hover.syncSoon()
  }

  final class FlippedList: NSView { override var isFlipped: Bool { true } }

  /// A list modal's row, Lazy Search's (`LazySearchRow`'s recipe, design rule K24): 45 pt, its glyph 16 pt in its 20 pt
  /// box (a near-black favicon on the light plate in dark mode), the 13 pt title, the subtitle 5 pt after it in
  /// secondary ink, and on the right, 16 apart: the right text, the number keys (`BarKeys`, quieter unless
  /// highlighted). The highlight is the raised glass key (`LazySearchRaisedRow`), 8 pt in.
  final class Row: NSView {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    /// The pointer came onto (`entered`) or left the row, at that point in the window: its list reads the row under the
    /// pointer (`ScrollHover`).
    var pointerCrossed: ((_ windowPoint: NSPoint, _ entered: Bool) -> Void)?
    /// A move on the row (its list's held-back hover, `RestingPointer`); nil for a list that doesn't need it.
    var onMove: (() -> Void)?
    var onClick: (() -> Void)?
    private let app: AppState
    /// The highlight (`LazySearchHighlight`), made the first time the row is highlighted.
    private var raised: LazySearchRaisedRow?
    private let plate = StillLayer()
    private let icon = StillLayer()
    private let title = Label(labelWithString: "")
    private let subtitle = Label(labelWithString: "")
    private let right = Label(labelWithString: "")
    private let keys = BarKeys()
    private var option: ModalOption?
    private var highlighted = false
    /// The list's quiet line (`emptyRow`): its title in secondary ink.
    var quiet = false
    /// ⌥ held (the list's): the highlighted row shows its `optionRightText`.
    var optionHeld = false { didSet { if optionHeld != oldValue, highlighted { needsLayout = true } } }
    private var tracking: NSTrackingArea?
    /// The option's glyph and whether it sits on the plate, as `show` last drew them (layout reads only these).
    private var iconDrawn: (drawn: IconGlyph.Drawn, scale: CGFloat, iconLike: Bool)?
    private var showsPlate = false
    private var appearanceShown: NSAppearance?
    private var scaleShown: CGFloat = 2

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      LazySearchRow.stylePlate(plate)
      plate.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
      layer?.addSublayer(plate)
      icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
      layer?.addSublayer(icon)
      layer?.addSublayer(keys.layer)
      for label in [title, subtitle, right] {
        DewType.track(label, 13)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
      }
      subtitle.textColor = .secondaryLabelColor
      right.textColor = .labelColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ option: ModalOption, highlighted: Bool, cache: CommandImageCache?, appearance: NSAppearance, scale: CGFloat) {
      self.option = option
      self.highlighted = highlighted
      appearanceShown = appearance
      scaleShown = scale
      let iconLike = option.icon.isIconLike
      iconDrawn = IconGlyph.draw(option.icon, LazySearchRow.iconStyle(iconLike: iconLike, color: option.iconColor),
                                 cache: cache, offline: false, appearance: appearance, scale: scale)
        .map { ($0, scale, iconLike) }
      showsPlate = LazySearchRow.wantsPlate(option.icon, cache: cache, appearance: appearance)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel(option.title)
      setAccessibilitySelected(highlighted)
      needsLayout = true
    }

    func setHighlighted(_ on: Bool) {
      guard on != highlighted else { return }
      highlighted = on
      setAccessibilitySelected(on)
      needsLayout = true
    }

    override func layout() {
      super.layout()
      guard let option else { return }
      let width = bounds.width, height = bounds.height
      let appearance = appearanceShown ?? effectiveAppearance, scale = scaleShown
      LazySearchRaisedRow.place(&raised, in: self, app: app, frame: LazySearchRow.keyFrame(width: width, height: height), on: highlighted)
      var x = LazySearchRow.iconX
      let box = LazySearchRow.iconBox
      if let shown = iconDrawn {
        let boxHeight = LazySearchRow.iconBoxHeight(iconLike: shown.iconLike)
        let iconBox = CGRect(x: x, y: (height - boxHeight) / 2, width: box, height: boxHeight)
        icon.isHidden = false
        shown.drawn.apply(to: icon)
        icon.contentsScale = shown.scale
        icon.frame = shown.drawn.frame.offsetBy(dx: iconBox.minX, dy: iconBox.minY)
        plate.isHidden = !showsPlate
        plate.frame = CGRect(x: iconBox.midX - box / 2, y: iconBox.midY - box / 2, width: box, height: box)
      } else {
        icon.isHidden = true
        plate.isHidden = true
      }
      x += box + LazySearchRow.textGap
      // On the right, 16 apart, from the end: the number keys, then the right text.
      var end = width - LazySearchRow.trailingInset
      var placed = false
      func slot(_ w: CGFloat) -> CGFloat {
        if placed { end -= LazySearchRow.hintSpacing }
        placed = true
        end -= w
        return end
      }
      if let labels = option.shortcutLabels, !labels.isEmpty {
        keys.layer.isHidden = false
        keys.update(ShortcutModifiers.menuOrdered(labels), emphasized: highlighted, appearance: appearance, scale: scale)
        keys.place(at: CGPoint(x: slot(keys.size.width), y: (height - keys.size.height) / 2))
      } else {
        keys.layer.isHidden = true
      }
      if let rightText = highlighted && optionHeld ? (option.optionRightText ?? option.rightText) : option.rightText {
        right.isHidden = false
        right.stringValue = rightText
        let s = right.intrinsicContentSize
        right.frame = CGRect(x: slot(s.width - 4) - 2, y: (height - s.height) / 2, width: s.width, height: s.height)
      } else {
        right.isHidden = true
      }
      if placed { end -= LazySearchRow.textGap }
      // The title, then the subtitle in what's left (labels carry 2 pt of their own each side): the subtitle gives way.
      title.stringValue = option.title
      title.textColor = option.disabled ? NSColor.secondaryLabelColor.opacity(0.4) : quiet ? .secondaryLabelColor : .labelColor
      let ts = title.intrinsicContentSize
      let available = max(0, end - x)
      title.frame = CGRect(x: x - 2, y: (height - ts.height) / 2, width: min(ts.width, available + 4), height: ts.height)
      if let sub = option.subtitle, !sub.isEmpty {
        subtitle.isHidden = false
        subtitle.stringValue = sub
        subtitle.textColor = option.disabled ? NSColor.secondaryLabelColor.opacity(0.4) : .secondaryLabelColor
        let ss = subtitle.intrinsicContentSize
        let sx = title.frame.maxX - 2 + LazySearchRow.subtitleGap - 2
        subtitle.frame = CGRect(x: sx, y: (height - ss.height) / 2, width: max(0, min(ss.width, end - sx + 2)), height: ss.height)
        subtitle.isHidden = subtitle.frame.width < 8
      } else {
        subtitle.isHidden = true
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the row
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // The highlight follows the pointer onto a row (`pointerCrossed`'s enter), once the pointer has moved since the rows last
    // changed under it (`RestingPointer`). The list reads the row under the pointer: an enter or exit can come late or
    // out of order as it scrolls.
    // Pointer action: none — highlights the row
    override func mouseEntered(with event: NSEvent) { pointerCrossed?(event.locationInWindow, true) }
    // Pointer action: none — highlights the row
    override func mouseExited(with event: NSEvent) { pointerCrossed?(event.locationInWindow, false) }
    // A move on the row counts only while its list holds a hover back: the first move highlights the row the pointer
    // rested on; after that, nudging the pointer on a row leaves the highlight where it is.
    // Pointer action: none — highlights the row the pointer rested on, at its first move
    override func mouseMoved(with event: NSEvent) { if let onMove { onMove() } else { super.mouseMoved(with: event) } }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
  }

  /// `ModalHintPill`: its icon (24 pt in 30) and title (14 pt), 10 pt in and 5 above and below, on the panel glass (r14),
  /// coming up 50 pt and fading in after `showAfter`.
  final class HintPill: NSView {
    private let glass: PanelGlass
    /// `panelOverlay`'s outline, 0.5 pt in (label color at 5 %), as the dialog card's.
    private let outline = StillShapeLayer()
    private let icon = StillLayer()
    private let label = Label(labelWithString: "")
    private let hint: Hint

    init(app: AppState, hint: Hint) {
      self.hint = hint
      glass = PanelGlass(app: app)
      super.init(frame: .zero)
      wantsLayer = true
      // The panel's look at r14: the glass clipped 1 pt in (r13) and the outline on the edge 0.5 pt in; the pill's
      // glass ran to its frame, 1 px wider each side, with no outline.
      glass.cornerRadius = 13
      glass.rimInset = 0
      addSubview(glass)
      outline.fillColor = nil
      outline.lineWidth = 1
      outline.zPosition = 2
      layer?.addSublayer(outline)
      // Over the glass (a sublayer of its own can end up under the subviews' layers: the 🔒 was hidden).
      icon.zPosition = 1
      layer?.addSublayer(icon)
      // Its runs carry their own fonts, made again at a new Text size.
      label.attributedStringValue = Self.title(hint.title)
      addSubview(label)
      DewType.observe(self) { [weak self] in
        guard let self else { return }
        self.label.attributedStringValue = Self.title(self.hint.title)
        self.superview?.needsLayout = true
        self.needsLayout = true
      }
      layer?.opacity = 0
      DispatchQueue.main.asyncAfter(deadline: .now() + hint.showAfter) { [weak self] in
        guard let self, let layer = self.layer else { return }
        let motion = AnimationPolicy.app(.easeInOut(duration: hint.fadeInDuration))
        LayerMotion.set(layer, "opacity", to: 1, animation: motion)
        LayerMotion.replace(layer, "transform.translation.y", to: 0, animation: motion)
      }
      layer?.setValue(50, forKeyPath: "transform.translation.y")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `Text(LocalizedStringKey(title)).font(.system(size: 14)).foregroundColor(.primary)`: the markdown at 14 pt in the
    /// primary color, leading (the prompts' markdown is 13 pt, secondary and centered, and a `textColor` set after an
    /// attributed string doesn't reach its runs: the hint was drawn small and gray).
    static func title(_ text: String) -> NSAttributedString {
      let out = NSMutableAttributedString(attributedString: PromptCard.markdown(text))
      let all = NSRange(location: 0, length: out.length)
      out.enumerateAttribute(.font, in: all) { value, range, _ in
        guard let font = value as? NSFont else { return }
        out.addAttribute(.font, value: NSFont(descriptor: font.fontDescriptor, size: DewType.size(14)) ?? DewType.font(14), range: range)
      }
      out.enumerateAttribute(.link, in: all) { value, range, _ in
        if value == nil { out.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range) }
      }
      let paragraph = NSMutableParagraphStyle()
      paragraph.alignment = .left
      paragraph.lineBreakMode = .byTruncatingTail
      out.addAttribute(.paragraphStyle, value: paragraph, range: all)
      return out
    }

    /// Takes the pointer (a list's own pill); the tour's line over Lazy Search's bar doesn't (`.allowsHitTesting(false)`).
    var takesClicks = true

    override func hitTest(_ point: NSPoint) -> NSView? { takesClicks ? super.hitTest(point) : nil }

    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { NSSize(width: ModalSearchList.width, height: 30 + 10) }

    override func layout() {
      super.layout()
      glass.frame = bounds.insetBy(dx: 1, dy: 1)
      let appearance = effectiveAppearance
      outline.frame = bounds
      outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 13.5)
      outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
      if let drawn = IconGlyph.draw(.symbol(hint.icon), .init(color: nil, fontSize: 24, size: 30, height: 30), cache: nil, offline: true,
                                        appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
        drawn.apply(to: icon)
        icon.contentsScale = window?.backingScaleFactor ?? 2
        icon.frame = drawn.frame.offsetBy(dx: 10, dy: 5)
      }
      let ls = label.intrinsicContentSize
      label.frame = CGRect(x: 10 + 30 + 10 - 2, y: (bounds.height - ls.height) / 2, width: min(ls.width, bounds.width - 50 - 10), height: ls.height)
    }
  }
}

/// The list modals (the command modals that are a `ModalSearchList`) and their options.
@MainActor
enum ListModals {
  static func view(for modal: Modal, env: CommandEnvironment, app: AppState) -> NSView? {
    let list = { (fixed: String?, placeholder: String, icon: String?, primary: Bool, max: CGFloat, initial: String?,
                  style: ModalSearchList.Style, options: [ModalOption], search: ((String) -> [ModalOption])?,
                  hint: ModalSearchList.Hint?) in
      ModalSearchList(env: env, app: app, fixedPlaceholder: fixed, placeholder: placeholder, initialText: initial, style: style, iconName: icon,
                          primary: primary, maxContentHeight: max, options: options,
                          searchOptionsOverride: search, hint: hint)
    }
    switch modal {
    case .renameTab(let tabID):
      return RenameTabModal(env: env, app: app, tabID: tabID)
    case .favoritePicker:
      return FavoritePickerView(env: env, app: app)
    case .spinner(let reason):
      return Spinner(app: app, reason: reason)
    case .accountPreferences(let category):
      return PreferencesView(env: env, app: app, selected: category)
    case .clearTabs:
      // "Free pages": unload the web content of every loaded page in a set of workspaces, keeping the pages.
      let all = env.context.visibleWorkspaces.map(\.id)
      let current = env.context.currentWorkspaceID.map { [$0] } ?? []
      let others = all.filter { $0 != env.context.currentWorkspaceID }
      let icon = IconSpec.symbol("arrow.triangle.2.circlepath")
      return list("Free pages in", "", "bolt.fill", true, 250, nil, .standard, [
        ModalOption(title: "this workspace", icon: icon, shortcutLabels: ["1"]) { env.context.freeTabs(inWorkspaces: current) },
        ModalOption(title: "all other workspaces", icon: icon, shortcutLabels: ["2"]) { env.context.freeTabs(inWorkspaces: others) },
        ModalOption(title: "all workspaces", icon: icon, shortcutLabels: ["3"]) { env.context.freeTabs(inWorkspaces: all) },
      ], nil, nil)
    case .editPinnedUrl(let tabID):
      let tab = env.context.tab(tabID)
      let pinned = tab?.pinnedURL?.absoluteString ?? ""
      return list(nil, "", "dew.pin", tab.map { !$0.isInSideView } ?? true, 250, tab?.pinnedURL?.absoluteString, .compact, [], { text in
        guard text != pinned else { return [] }
        return [ModalOption(title: "Save pinned URL", icon: .symbol("")) { env.context.editPinnedURL(tabID, urlString: text) }]
      }, ModalSearchList.Hint(title: "Reset this pinned page to the link below", icon: "📌", showAfter: 0.5, fadeInDuration: 0.5))
    case .changeSearchEngine:
      let current = env.settings.settings.preferredSearchEngine
      let options = SearchEngine.allCases.filter(\.usableAsDefault).enumerated().map { index, engine -> ModalOption in
        if case .custom = engine, case .custom = current {
          return ModalOption(title: "Edit custom search engine", icon: .symbol("magnifyingglass")) { env.modals.present(.editCustomSearchEngine) }
        }
        return ModalOption(title: engine.displayTitle, subtitle: engine.displaySubtitle.isEmpty ? nil : engine.displaySubtitle, icon: engine.icon,
                               shortcutLabels: ["\(index + 1)"]) {
          if case .custom = engine { env.modals.present(.editCustomSearchEngine) } else { env.settings.settings.preferredSearchEngine = engine }
        }
      }
      return list(nil, "Choose a search engine", "magnifyingglass", true, 250, nil, .standard, options, nil, nil)
    case .editCustomSearchEngine:
      // `EditCustomSearchEngineModalView`: the custom engine's address, "%s" where the words go ("[searchTerms]" is read
      // as it); shown as Chrome writes it.
      var initial = ""
      if case .custom = env.settings.settings.preferredSearchEngine { initial = env.settings.settings.preferredSearchEngine.displaySubtitle }
      let placeholder = SearchEngine.google.searchURLTemplate.replacingOccurrences(of: SearchEngine.legacyPlaceholder, with: SearchEngine.placeholder)
      return list(nil, placeholder, "magnifyingglass", true, 250, initial, .standard, [], { query in
        guard !query.isEmpty else {
          return [ModalOption(title: "Go back", icon: .symbol("arrowshape.turn.up.backward.fill")) { env.modals.present(.changeSearchEngine) }]
        }
        // A web address: "kagi.com/search?q=" gets https://; "hello" isn't one (`SearchEngine.customTemplate`).
        guard let custom = SearchEngine.customTemplate(typed: query) else { return [] }
        let query = custom.template, url = custom.url
        // Without a place for the words every search would open the same page.
        guard query.contains(SearchEngine.placeholder) else {
          return [ModalOption(title: "Put %s where the words go", subtitle: query, icon: .favicon(page: url, fallback: "globe"),
                                  disabled: true) {}]
        }
        return [ModalOption(title: url.websiteName?.capitalizingFirstLetter() ?? "Custom Engine", subtitle: query,
                                icon: .favicon(page: url, fallback: "globe")) {
          env.settings.settings.preferredSearchEngine = SearchEngine(rawValue: query)
        }]
      }, nil)
    case .changePreferredColorScheme:
      let options = ColorSchemeSetting.allCases.enumerated().map { index, setting in
        ModalOption(title: setting.title, subtitle: setting.subtitle.isEmpty ? nil : setting.subtitle, icon: .symbol(setting.icon),
                        shortcutLabels: ["\(index + 1)"]) {
          env.context.colorScheme = setting
          if setting == .custom { env.context.showThemePicker() }
        }
      }
      return list("Change color scheme to", "", "arrow.up.arrow.down", true, 250, nil, .standard, options, nil, nil)
    case .changeNotificationSetting:
      let options = WebNotificationSetting.allCases.enumerated().map { index, setting in
        ModalOption(title: setting.title, subtitle: setting.text, icon: .symbol(setting.icon), shortcutLabels: ["\(index + 1)"]) {
          env.context.notificationSetting = setting
        }
      }
      return list(nil, "Choose your notification settings", "bell.circle.fill", true, 250, nil, .standard, options, nil, nil)
    case .workspaceMoveView(let target):
      return workspaceMove(target, env: env, list: list)
    case .pageProfileView(let target):
      // Settings › Advanced › Experimental "Per-page profiles": the profiles as the page menu's Profile lists them, the
      // workspace's own marked, the one the pages load in now saying so.
      let ids = target.tabIDs
      let options = env.context.pageProfileChoices(ids).enumerated().map { index, choice in
        ModalOption(title: choice.isWorkspaces ? "\(choice.name) (default)" : choice.name, rightText: choice.isCurrent ? "Current" : nil,
                    icon: .symbol("person.crop.circle"), shortcutLabels: index < 9 ? ["\(index + 1)"] : nil) {
          env.context.setPageProfile(choice.id, tabIDs: ids)
          env.context.selectedTabIDs = []
        }
      }
      return list("Change page profile to", "", "person.crop.circle", true, 250, nil, .standard, options, nil, nil)
    case .help:
      // "Your reports" says how many have news, following answers that come while Help is open.
      let view = list(nil, "What are you looking for?", "questionmark.circle.fill", true, 500, nil, .standard, helpOptions(env: env), nil, nil)
      let observation = StateObservation(value: { [weak env] in env?.backend?.reports.unread ?? 0 }, changed: { [weak view, weak env] _ in
        guard let env else { return }
        view?.replaceOptions(helpOptions(env: env))
      })
      objc_setAssociatedObject(view, &helpObservationKey, observation, .OBJC_ASSOCIATION_RETAIN)
      return view
    default:
      return nil
    }
  }

  private nonisolated(unsafe) static var helpObservationKey: UInt8 = 0

  /// `HelpModalView`'s options. Without Dew Agent (`AppExtras.appChat` nil) no Ask how; without a server
  /// (`env.backend` nil) none of the reports, which go to the Dew team. Their number keys count what's left.
  private static func helpOptions(env: CommandEnvironment) -> [ModalOption] {
    let unread = env.backend?.reports.unread ?? 0
    let reports = unread == 0 ? "See what you've sent and the Dew team's answers."
      : unread == 1 ? "1 report has news. Open it to read." : "\(unread) reports have news. Open them to read."
    let reporting = env.backend != nil
    var rows: [(title: String, subtitle: String?, icon: String, run: @MainActor () -> Void)] = []
    if AppExtras.appChat != nil {
      rows.append(("Ask how to do anything", "Dew Agent answers, and can change settings.",
                   "questionmark.bubble.fill", { env.run(.askHowTo) }))
    }
    if reporting {
      rows.append(("Report a problem", "Tell the Dew team what went wrong.", "exclamationmark.bubble.fill", { env.run(.openFeedbackForm) }))
      rows.append(("Dew is slow right now", "Send a report of what Dew is doing.", "tortoise.fill", { env.run(.reportSlow) }))
      rows.append(("Suggest an idea", "Tell the Dew team what you'd like Dew to do.", "lightbulb.fill", { env.run(.suggestIdea) }))
      rows.append(("Your reports", reports, "tray.full.fill", { env.run(.showReports) }))
    }
    rows.append(("Shortcuts cheat sheet", nil, "keyboard", { env.run(.toggleCheatSheet) }))
    rows.append(("Restart walkthrough", nil, "checklist", { env.run(.restartWalkthrough) }))
    var options = rows.enumerated().map { index, row in
      ModalOption(title: row.title, subtitle: row.subtitle, icon: .symbol(row.icon), shortcutLabels: ["\(index + 1)"], action: row.run)
    }
    options.append(ModalOption(title: "Search all Dew functions", icon: .symbol("square.2.stack.3d"),
                               shortcutLabels: env.shortcuts.keycaps(for: .lazySearchCommands)) { env.run(.lazySearchCommands) })
    return options
  }

  /// `WorkspaceMoveModalView`: the workspaces the pages can move to (private pages only to private workspaces), then
  /// "Create new workspace" (named after what's typed, its icon its first letter's circle or a favorite emoji; with
  /// nothing typed, named for its pages).
  private static func workspaceMove(_ target: ModalTarget, env: CommandEnvironment,
                                    list: (String?, String, String?, Bool, CGFloat, String?, ModalSearchList.Style, [ModalOption],
                                           ((String) -> [ModalOption])?, ModalSearchList.Hint?) -> ModalSearchList) -> NSView {
    let primary: Bool = {
      switch target {
      case .selection: return true
      case .tab(let id): return env.context.tab(id).map { !$0.isInSideView } ?? true
      }
    }()
    let movesPrivate = target.tabIDs.first.flatMap { env.context.tab($0)?.isPrivate } ?? (env.context.currentWorkspace?.isPrivate ?? false)
    let move = { (workspaceID: UUID) in
      let ids = target.tabIDs
      // The pages that open again there (other cookies) with unsaved changes ask first.
      env.context.askBeforeMoving(ids, toWorkspace: workspaceID) {
        // The batch starts at its first step that registers an Undo (a pinned page spared first doesn't).
        let before = env.context.undoChangeCount
        for tabID in ids {
          if let parentID = env.context.tab(tabID)?.parentID, ids.contains(parentID) { continue }
          env.context.moveTab(tabID, toWorkspace: workspaceID, stackUndo: env.context.undoChangeCount > before)
        }
        env.context.selectedTabIDs = []
      }
    }
    // One of the tour's practice pages is among them: those stay in the Playground, so there's nowhere to offer. Not
    // Agents (`Workspace.isMoveTarget`), nor the one every page is already in (a mixed selection can go to any of theirs).
    let movesPractice = target.tabIDs.contains { PlaygroundPages.isPractice(env.context.tab($0)?.url) }
    let homes = Set(target.tabIDs.map { env.context.tab($0)?.workspaceID })
    let workspaces = movesPractice ? [] : env.context.visibleWorkspaces.filter {
      $0.isPrivate == movesPrivate && $0.isMoveTarget && homes != [$0.id]
    }
    let options = workspaces.enumerated().map { index, workspace in
      ModalOption(title: workspace.title, icon: workspace.iconSpec, shortcutLabels: ["\(index + 1)"]) { move(workspace.id) }
    }
    let createID = UUID()
    let favorites = ["🐵", "💼", "📖", "💻", "💬", "📆", "🧬", "❤️", "✉️", "🧭", "🦄", "🎲", "📈", "✅", "📝", "👀", "🥑", "🧠", "🚀", "😇"]
    return list("Move page to", "", "arrow.up.arrow.down", primary, 250, nil, .standard, options, { text in
      if movesPractice { return [] }
      return [ModalOption(id: createID, title: "Create new workspace", icon: .symbol("plus"), shortcutLabels: ["+"]) {
        let newID: UUID?
        if text.isEmpty, movesPrivate {
          newID = env.context.createPrivateWorkspace()
        } else if text.isEmpty, let app = env.context as? AppState {
          // Named for its pages, then by Dew Agent (never a throwaway quick workspace). The pages whose
          // parent isn't moving too (they go with it).
          let ids = target.tabIDs
          let rootIDs = ids.filter { id in env.context.tab(id)?.parentID.map { !ids.contains($0) } ?? true }
          let pages = rootIDs.compactMap { id in app.library.allTabs.first { $0.id == id } }
          app.actions.createWorkspace(movingIn: pages)
          env.context.selectedTabIDs = []
          return
        } else if text.isEmpty {
          return
        } else {
          let icon: String
          if let first = text.first, first.isLetter || first.isNumber { icon = "\(first.lowercased()).circle.fill" } else { icon = favorites.randomElement() ?? "🫥" }
          newID = env.context.createWorkspace(title: text, icon: icon, isPrivate: movesPrivate, switchTo: true)
        }
        guard let newID else { return }
        move(newID)
        if !text.isEmpty, let app = env.context as? AppState, let workspace = app.library.workspaces.first(where: { $0.id == newID }) {
          AppExtras.modals?.magicRename(workspace, app: app)
        }
      }]
    }, nil)
  }
}

/// Rename a page (Modals/Views/RenameTabModalView.swift's `RenameTabModalView`, in AppKit): one field row on the panel
/// glass, as the list modals' and Lazy Search's (design rule K24): r14, its rim 1 pt in, the panel outline, Lazy Search's
/// 60 pt header with the page's icon where Lazy Search puts a site's (`LazySearch.headerIconX`, its
/// `headerPageIconStyle`, no well; secondary while the field is empty) and the 18 pt field after it (the page's title as
/// placeholder). ⏎ renames it (trimmed) and the modal closes at once; ⎋ closes it.
@MainActor
final class RenameTabModal: NSView {
  private let env: CommandEnvironment
  private let app: AppState
  private let tabID: UUID
  private var text: String
  private var renamed = false
  private let glass: PanelGlass
  private let icon = StillLayer()
  private let outline = StillShapeLayer()
  private var navigable: NavigableField!
  /// The palette's colors and the page's icon as last read (`layout()` reads only these).
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?
  private var iconObservation: StateObservation?
  private var iconDrawn: (drawn: IconGlyph.Drawn, scale: CGFloat, safari: Bool)?

  init(env: CommandEnvironment, app: AppState, tabID: UUID) {
    self.env = env
    self.app = app
    self.tabID = tabID
    text = env.context.tab(tabID)?.overriddenTitle ?? ""
    colors = PaletteColors(app.palette)
    glass = PanelGlass(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    glass.cornerRadius = 14
    glass.rimInset = 1
    addSubview(glass)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    layer?.addSublayer(outline)
    icon.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "transform": NSNull()]
    layer?.addSublayer(icon)
    // Over the glass subview's layer (a sublayer of the view's own layer is drawn under its subviews').
    icon.zPosition = 10
    navigable = NavigableField(config())
    addSubview(navigable.field)
    setAccessibilityIdentifier("modal.renameTab")
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      guard let self else { return }
      self.colors = colors
      // The caret in the new accent.
      self.navigable.update(self.config())
      self.needsLayout = true
    }
    // The page's icon as it loads or changes (its favicon, the cache's image of it).
    iconObservation = StateObservation(value: { [weak self] () -> Reads in
      var r = Reads()
      guard let self else { return r }
      let tab = self.env.context.tab(self.tabID)
      r.add(tab?.faviconURL)
      r.add(tab?.isPrivate)
      if let url = tab?.faviconURL { r.add(self.app.commandSystem?.imageCache.image(for: url, offline: tab?.isPrivate == true)) }
      return r
    }, changed: { [weak self] _ in self?.drawIcon() })
    drawIcon()
  }

  /// The page's icon as Lazy Search draws a site's (`LazySearch.headerPageIconStyle`; Safari's compass turned as there),
  /// secondary while the field is empty, drawn as it or the field's emptiness changes; placed by `layout()`.
  private func drawIcon() {
    let tab = env.context.tab(tabID)
    let spec: IconSpec = tab?.faviconURL.map { .image($0, fallback: "safari") } ?? .symbol("safari")
    let scale = window?.backingScaleFactor ?? 2
    iconDrawn = IconGlyph.draw(spec, LazySearch.headerPageIconStyle(color: text.isEmpty ? .secondaryLabelColor : .labelColor),
                               cache: app.commandSystem?.imageCache, offline: tab?.isPrivate == true, appearance: effectiveAppearance,
                               scale: scale)
      .map { ($0, scale, spec == .symbol("safari")) }
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    drawIcon()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    drawIcon()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { NSSize(width: ModalSearchList.width, height: LazySearch.headerHeight) }

  private func config() -> NavigableField.Config {
    NavigableField.Config(placeholder: env.context.tab(tabID)?.title ?? "", text: { [weak self] in self?.text ?? "" }, setText: { [weak self] value in
      guard let self, value != self.text else { return }
      let wasEmpty = self.text.isEmpty
      self.text = value
      if wasEmpty != value.isEmpty { self.drawIcon() }
    }, fontSize: 18, insertionColor: colors.accent, numberOfOptions: 1, wrapAround: false,
    highlightedIndex: { 0 }, setHighlightedIndex: { _ in }, allowComplete: false, choose: { [weak self] _ in self?.commit() },
    cancel: { [weak self] in self?.env.modals.dismiss() }, disabled: renamed)
  }

  /// As a list modal's pick: the page is renamed and the modal closes at once.
  private func commit() {
    guard !renamed else { return }
    renamed = true
    let title = text.trimmingCharacters(in: .whitespaces)
    env.modals.dismiss()
    env.context.renameTab(tabID, title: title)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    glass.frame = bounds
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 13.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    // Lazy Search's header, 1 pt in as it lays it out inside its rim: the icon in its 20 pt box centered on the 60 pt
    // band, on a pixel; the field 12 pt after the icon's 29 pt, 5 pt back, to the trailing edge.
    let mid = bounds.height / 2
    if let shown = iconDrawn {
      let box = CGRect(x: 1 + LazySearch.headerIconX(inset: 0), y: mid - 10, width: 20, height: 20)
      icon.setAffineTransform(.identity)
      shown.drawn.apply(to: icon)
      icon.contentsScale = shown.scale
      icon.frame = shown.drawn.frame.offsetBy(dx: Pixel.round(box.minX, scale: scale), dy: Pixel.round(box.minY, scale: scale))
      if shown.safari { icon.setAffineTransform(CGAffineTransform(rotationAngle: -.pi / 2)) }
    }
    let x = 1 + LazySearch.headerFieldX(inset: 0) - LazySearch.fieldPullback
    let field = navigable.field
    let fh = ceil(field.intrinsicContentSize.height)
    // By its alignment rect (its cell's own inset falls outside it), its origin on the pixel grid as Lazy Search's.
    field.frame = Pixel.origin(field.frame(forAlignmentRect: CGRect(x: x, y: mid - fh / 2, width: max(0, bounds.width - x), height: fh)),
                               scale: scale)
  }
}

/// A long job's overlay (Modals/Views/SpinnerModalView.swift's `SpinnerModalView`, in AppKit): the whole window frosted
/// (the frame's glass), fading in over 0.3 s, with the reason's emoji (50 pt bold), its
/// words (28 pt bold) and a dot more each second, and, after 3 s, "This could take up to a few minutes." (title 3 light,
/// secondary) springing up from nothing.
@MainActor
final class Spinner: NSView {
  private let app: AppState
  private let reason: SpinnerReason
  private let fill = GlassFillView()
  private var glass: NSView?
  private let emoji = StillLayer()
  private let label = Label(labelWithString: "")
  private let note = WrapLabel(wrappingLabelWithString: "This could take up to a few minutes.")
  /// The first dot comes as the overlay appears, then one a second.
  private var dots = 1
  /// The note has sprung up (3 s on); until then it's held at 1 % on its center.
  private var noteGrown = false
  private var timer: Timer?
  private let started = Date()
  /// The palette's colors as last read.
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?
  private var fadedIn = false

  init(app: AppState, reason: SpinnerReason) {
    self.app = app
    self.reason = reason
    colors = PaletteColors(app.palette)
    super.init(frame: .zero)
    wantsLayer = true
    fill.wantsLayer = true
    let view = GlassView()
    view.contentView = fill
    addSubview(view)
    glass = view
    layer?.addSublayer(emoji)
    emoji.zPosition = 10
    DewType.track(label, 28, weight: .bold)
    label.alignment = .center
    DewType.track(note, 15, weight: .light)
    note.textColor = .secondaryLabelColor
    note.alignment = .center
    note.alphaValue = 1
    addSubview(label)
    addSubview(note)
    note.wantsLayer = true
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      self?.colors = colors
      self?.needsLayout = true
    }
    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    setAccessibilityIdentifier("modal.spinner")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { timer?.invalidate(); timer = nil }
    if window != nil, !fadedIn { fadeIn() }
  }

  /// The frost fades in over 0.3 s (easeInOut) as the overlay first shows; at once with Allow Animations off. In Core
  /// Animation, on the frost's own layer: the view's alpha stays 1, the motion runs from 0 on the render server.
  private func fadeIn() {
    fadedIn = true
    let background = glass ?? fill
    background.wantsLayer = true
    guard AnimationPolicy.app.enabled, let layer = background.layer else { return }
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0
    fade.toValue = 1
    fade.duration = Motion.duration(0.3)  // at the app's length
    fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.42, 0, 0.58, 1)
    fade.fillMode = .backwards
    layer.add(fade, forKey: "dew.spinner.fadeIn")
  }

  private func tick() {
    dots = (dots + 1) % 4
    if !noteGrown, Date().timeIntervalSince(started) >= 3, let layer = note.layer {
      noteGrown = true
      let spring = AnimationPolicy.app(.spring(response: 0.5, dampingFraction: 0.825))
      for key in ["transform.scale", "transform.translation.x", "transform.translation.y"] {
        LayerMotion.replace(layer, key, to: key == "transform.scale" ? 1 : 0, animation: spring)
      }
    }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    glass?.frame = bounds
    fill.frame = glass?.bounds ?? bounds
    if glass != nil {
      // The opacity in the color, not on the view.
      fill.layer?.backgroundColor = colors.background.opacity(colors.frameGlassFillOpacity(dark: ColorMath.isDark(appearance))).cgColor(in: appearance)
      fill.alphaValue = 1
    } else {
      fill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.2).cgColor
    }
    label.stringValue = reason.text + String(repeating: ".", count: dots)
    let ls = label.intrinsicContentSize
    let ns = note.sizeThatFits(NSSize(width: min(600, bounds.width - 20), height: .greatestFiniteMagnitude))
    var emojiSize = CGSize(width: 55, height: 55)
    if let drawn = IconGlyph.draw(.symbol(reason.emoji), .init(color: nil, fontSize: 50, weight: .bold, size: 55, height: 55), cache: nil, offline: true,
                                      appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      drawn.apply(to: emoji)
      emoji.contentsScale = window?.backingScaleFactor ?? 2
      emojiSize = drawn.frame.size
    }
    let stack = 55 + 25 + ls.height + 10 + ns.height
    var y = (bounds.height - stack) / 2
    emoji.frame = CGRect(x: (bounds.width - emojiSize.width) / 2, y: y + (55 - emojiSize.height) / 2, width: emojiSize.width, height: emojiSize.height)
    y += 55 + 25
    label.frame = CGRect(x: (bounds.width - ls.width) / 2, y: y, width: ls.width, height: ls.height)
    y += ls.height + 10
    note.frame = CGRect(x: (bounds.width - ns.width) / 2, y: y, width: ns.width, height: ns.height)
    // `.scaleEffect(longAppear ? 1 : 0.01)` on its center. Set again on each pass: the note's layer is AppKit's, and the
    // scale set once in `init` was gone by the first capture (the note showed at once); the layer's
    // anchor is its corner, so a translation keeps the 1 % note on its center.
    if !noteGrown, let layer = note.layer {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.setValue(0.01, forKeyPath: "transform.scale")
      layer.setValue(ns.width / 2 * 0.99, forKeyPath: "transform.translation.x")
      layer.setValue(ns.height / 2 * 0.99, forKeyPath: "transform.translation.y")
      CATransaction.commit()
    }
  }
}
