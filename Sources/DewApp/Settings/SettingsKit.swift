import AppKit
import DewCore

/// A raised glass card on Settings' panel (design rule G2): recipe 1 (the emboss) on our glass, one
/// level up from the floating panel it lies on (design rule G13): live over the panel's glass, never clear over the
/// desktop, filled with the theme's tint as Lazy Search's raised row is (`LazySearchRaisedRow.face`: in light at 0.92,
/// in dark lifted 10 levels). Nothing raised goes inside it (design rule G12): its parts are split by hairlines, its
/// fields flat (`SettingsFieldFill`). A background: under its superview's layers (`zPosition` -1), the pointer goes
/// through it, and its shadow reaches past its bounds.
@MainActor
final class SettingsRaisedCard: NSView {
  var cornerRadius: CGFloat = Metrics.tabRowCornerRadius { didSet { if cornerRadius != oldValue { needsLayout = true } } }
  private let app: AppState
  private let fill = GlassFillView()
  private let glass = GlassView()
  private let emboss = Emboss()
  private var shown: (background: NSColor, incognito: Bool)
  private var observation: StateObservation?

  init(app: AppState) {
    self.app = app
    shown = (app.palette.background, app.palette.incognito)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.zPosition = -1
    layer?.addSublayer(emboss.shadow)
    emboss.light.zPosition = 2
    layer?.addSublayer(emboss.light)
    fill.wantsLayer = true
    // Live over the panel's glass, never clear over the desktop (glass on glass, as `LazySearchRaisedRow`).
    glass.overDesktop = false
    glass.contentView = fill
    addSubview(glass)
    observation = StateObservation(value: { [weak app] in [app?.palette.background ?? .clear, app?.palette.incognito == true ? NSColor.black : .white] },
                                   changed: { [weak self] _ in
      guard let self else { return }
      self.shown = (self.app.palette.background, self.app.palette.incognito)
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func accessibilityChildren() -> [Any]? { [] }
  override func isAccessibilityElement() -> Bool { false }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  // The emboss is baked at the window's scale: again on a move to a screen of another scale.
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  /// The card's face in `appearance`: the theme's tint as Lazy Search's raised row.
  static func face(background: NSColor, incognito: Bool, in appearance: NSAppearance) -> CGColor {
    let face = LazySearchRaisedRow.face(background: background, incognito: incognito, dark: ColorMath.isDark(appearance))
    return face.color.opacity(face.opacity).cgColor(in: appearance)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let radius = min(cornerRadius, bounds.height / 2)
    glass.frame = bounds
    glass.cornerRadius = radius
    fill.frame = glass.bounds
    fill.layer?.backgroundColor = Self.face(background: shown.background, incognito: shown.incognito, in: appearance)
    emboss.update(rect: bounds, cornerRadius: radius, dark: dark, isOn: true, scale: window?.backingScaleFactor ?? 2)
  }
}

/// A small button's emboss on Settings' panel (recipe 1, "stays on what it lies on", design rules G2 and G13): the
/// light and the shadow only, its face the panel's own glass. Behind its button (a sibling), so the button's hover fill
/// shows.
@MainActor
final class SettingsEmbossFace: NSView {
  var cornerRadius: CGFloat = 5 { didSet { if cornerRadius != oldValue { needsLayout = true } } }
  private let emboss = Emboss()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.zPosition = -1
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(emboss.light)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func accessibilityChildren() -> [Any]? { [] }
  override func isAccessibilityElement() -> Bool { false }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  // The emboss is baked at the window's scale: again on a move to a screen of another scale.
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    emboss.update(rect: bounds, cornerRadius: min(cornerRadius, bounds.height / 2), dark: ColorMath.isDark(effectiveAppearance),
                  isOn: true, scale: window?.backingScaleFactor ?? 2)
  }
}

/// A chosen or hovered row in one of Settings' lists, as the sidebar's page row (`TabRow`, design rules K13, G14): the
/// raised key, r10, its face the accent at 25 % when chosen and two thirds of that while hovered, the emboss's light and
/// shadow and the key's side under it; pressed, it goes flat. Nothing at rest. A background: under its row's own layers
/// (`zPosition` -1), the pointer goes through it, and its shadow and side reach past its bounds.
@MainActor
final class SettingsRowKey: NSView {
  enum State: Equatable { case rest, hovered, chosen }
  var state = State.rest { didSet { if state != oldValue { needsLayout = true } } }
  var pressed = false { didSet { if pressed != oldValue { needsLayout = true } } }
  /// The accent the face is tinted with (the theme's, read by the row's palette observation).
  var accent = NSColor.controlAccentColor { didSet { if accent != oldValue { needsLayout = true } } }
  static let cornerRadius: CGFloat = 10
  private let face = StillShapeLayer()
  private let emboss = Emboss()
  private let keyEdge = KeyEdge()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.zPosition = -1
    face.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    // Under the face: the emboss's shadow, then the key's side; over it: the pressed foot, then the emboss's light.
    for sub in [emboss.shadow, keyEdge.side, face, keyEdge.foot, emboss.light] as [CALayer] { layer?.addSublayer(sub) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var clipsToBounds: Bool { get { false } set {} }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func accessibilityChildren() -> [Any]? { [] }
  override func isAccessibilityElement() -> Bool { false }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    layer?.masksToBounds = false
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let scale = window?.backingScaleFactor ?? layer?.contentsScale ?? 2
    let radius = min(Self.cornerRadius, bounds.height / 2)
    let raised = state != .rest && !pressed
    face.frame = bounds
    face.path = Shapes.continuous(bounds, radius: radius)
    let tint: Double = state == .chosen ? 0.25 : state == .hovered ? 0.25 * 2 / 3 : 0
    face.fillColor = accent.opacity(tint).cgColor(in: appearance)
    keyEdge.update(rect: bounds, cornerRadius: radius, dark: dark, isOn: raised, scale: scale, darkFoot: true)
    emboss.update(rect: bounds, cornerRadius: radius, dark: dark, isOn: raised, scale: scale)
  }
}

/// A field's fill on a Settings card: flat, the primary at 7 % as the Settings search field (`PrefSearchField`), r7. Not
/// carved in and not raised. A background: under its superview's layers (`zPosition` -1), the pointer goes through it.
@MainActor
final class SettingsFieldFill: NSView {
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.zPosition = -1
    layer?.cornerRadius = 7
    layer?.cornerCurve = .continuous
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func accessibilityChildren() -> [Any]? { [] }
  override func isAccessibilityElement() -> Bool { false }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    layer?.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: effectiveAppearance)
  }
}

/// A detail's contents rebuilt by `change` on `animation` (`LayerMotion.crossfadeContents`): a still of the old ones
/// fades out over the new. The detail has no fill of its own (it lies on the raised card), so the still carries the
/// card's face behind it, or the new contents would show in full under the old ones.
@MainActor
enum SettingsCrossfade {
  static func contents(_ view: NSView, colors: PaletteColors, animation: Animation?, _ change: () -> Void) {
    let backing = SettingsRaisedCard.face(background: colors.background, incognito: colors.incognito, in: view.effectiveAppearance)
    LayerMotion.crossfadeContents(view, animation: animation, backing: backing, change)
  }
}

/// A hairline between a card's parts (design rules G7, G12: primary 7 %, 1 pt), resolved in its view's appearance.
@MainActor
enum SettingsHairline {
  static func color(in appearance: NSAppearance) -> CGColor { NSColor.labelColor.opacity(0.07).cgColor(in: appearance) }
}

/// The Settings window's visual system (UI/Preferences/SettingsComponents.swift, in AppKit): a page is a scrolling
/// column of named groups (24 pt apart) that fades over its last 24 pt; a group is a small gray label (12 pt semibold,
/// primary 62 %, on the rows' text edge) 8 pt over a rounded card (primary 4.5 % with a primary 8 % edge, r10); a card's
/// rows are a title (13 pt) and an optional gray subtitle (12 pt) with one control on the right edge, 14 pt in and 10
/// above and below (at least 40 pt), split by hairlines (primary 7 %, from the text edge).
@MainActor
enum Settings {
  /// At the chosen text size (`DewType`): 13 pt at Default. The kit's own labels follow a change live (`DewType.track`).
  static var titleFont: NSFont { DewType.font(13) }
  /// A row's gray line and a group's footer: 12 pt (11 read as tiny).
  static var subtitleFont: NSFont { DewType.font(12) }
  static var groupLabelFont: NSFont { DewType.font(12, weight: .semibold) }
  static var secondaryText: NSColor { NSColor.labelColor.opacity(0.62) }
  /// A group's label over its card: a step above the rows' gray lines (62 %), so the eye lands on it before the rows.
  static var groupLabelText: NSColor { NSColor.labelColor.opacity(0.8) }
  /// Between groups (`SettingsMetrics.groupSpacing`).
  static let groupSpacing: CGFloat = 24
  /// A neutral button's fill, the pop-ups' (primary 8 %, 12 % hovered): one fill for every control that ends a row.
  static var buttonFill: NSColor { NSColor.labelColor.opacity(0.08) }
  static var buttonHoverFill: NSColor { NSColor.labelColor.opacity(0.12) }

  /// A row's control.
  enum Control {
    case none
    case toggle(id: String?, disabled: Bool, disabledValue: Bool, get: () -> Bool, set: (Bool) -> Void)
    /// A menu at the picker width: its choices' titles, the chosen one's index, and what a pick does.
    case picker(id: String?, titles: [String], selected: () -> Int, pick: (Int) -> Void)
    case button(title: String, prominent: Bool, id: String?, action: () -> Void)
    /// The whole row leads somewhere: its value and a chevron.
    case link(value: String?, id: String?, action: () -> Void)
    /// A small spinner (`ProgressView().controlSize(.small)`).
    case spinner
    /// A number typed or stepped (`SettingsStepper`): its value, range and step, how it reads, the words before it for a
    /// value (kept live as it's stepped or typed), and what a new value does.
    case stepper(id: String, value: () -> Int, range: ClosedRange<Int>, step: Int, format: (Int) -> String, detail: (Int) -> String,
                 set: (Int) -> Void)
    /// A choice on a slider that snaps to its stops (`SettingsSlider`: Text size): the stops' names, the chosen one's
    /// index, and what a new stop does (once per stop while it's dragged).
    case slider(id: String, titles: [String], selected: () -> Int, pick: (Int) -> Void)
  }

  struct Row {
    var title: String
    var subtitle: String?
    var control: Control = .none
    /// A row made by hand (the theme's tiles), its height at a width.
    var custom: ((CGFloat) -> (view: NSView, height: CGFloat))?
    /// The hand-made row is made once and keeps itself up to date (it observes what it shows: Theme's and App icon's
    /// cards), its `custom` handing back that same view each time: a change elsewhere on the page refreshes the other rows
    /// in place (a clicked switch slides) instead of building every group again.
    var customIsLive = false
    /// A row that belongs to the one above it, 20 pt further in (`SettingsMetrics.nestedIndent`).
    var indent: CGFloat = 0
    /// The button is grayed (`.disabled`, `StandardButtonStyle.disabledOpacity`) and does nothing.
    var controlDisabled = false
    /// A picker's width other than `SettingsMetrics.pickerWidth` (180).
    var controlWidth: CGFloat?
    /// Can't be used right now (`settingsUnavailable`: Dew isn't the default browser): the row at 45 %, its controls
    /// disabled, taking no clicks.
    var unavailable = false
    /// The row's frame for E2E, when it has one.
    var frameID: String?
    /// The row's own accessibility id (Sync's `preferences.sync.status`): the row is then one AX element named by its
    /// title, its control inside it.
    var accessibilityID: String?
    /// A second E2E frame on the row's control, beside the kit's own `preferences.button.<id>` (`account.signIn`,
    /// `preferences.sync.syncNow`).
    var controlFrameID: String?
    /// The control's accessibility id in place of the kit's (`preferences.picker.<id>`, …), for hand-made controls that
    /// name themselves (`preferences.advanced.downloadLocation`).
    var controlAccessibilityID: String?
    /// A picker's dividers: a divider above each of these choices (`DewChoice.dividerBefore`).
    var pickerDividersBefore: Set<Int> = []
    /// A picker's SF Symbols, by choice (`DewChoice.systemImage`).
    var pickerSymbols: [Int: String] = [:]
    /// A picker's second lines in its open menu, by choice, read each time it opens (`LazyPopUp.subtitles`).
    var pickerSubtitles: (() -> [Int: String])?
    /// A button row's value, in gray before its button (Waypoints' "3 waypoints · 1 paused", `LinkRulesRow`), and its
    /// accessibility id.
    var buttonValue: String?
    var buttonValueID: String?
    /// A default's extension that didn't install (`SettingsDefaultPicker`): the subtitle in Dew's orange with ⚠︎, and
    /// the strip under the row (`installProblem`) with what happens meanwhile and Try again.
    var warning = false
    var installProblem: InstallProblem?
    /// A button before the control, 12 pt from it (`SettingsToggle`'s `button`: Auto mode's Configure).
    var sideButton: SideButton?
    /// The side button after the control instead, 8 pt from it, at the row's end: the action a menu's pick feeds (Plan &
    /// usage's Buy after its amount).
    var sideButtonAfter = false
    /// The subtitle on one line, cut at its end (`.lineLimit(1)`: How Tidy sorts' text), and its accessibility id.
    var subtitleOneLine = false
    /// Keep short descriptions beside the title when both fit at the current text size.
    var subtitleBesideTitle = false
    var subtitleID: String?
    /// Leading icons are made when the row is created. Shared entries stack their icons.
    var leadingIcons: [() -> NSView] = []
    /// Stable search label for a row whose title changes with its state.
    var searchTitle: String?
    /// A switch's ⓘ before it (`SettingsInfoButton`): what it opens.
    var info: (() -> Void)?
  }

  /// `SettingsToggle.SideButton`: its title, its id (`preferences.button.<id>`) and what it does.
  struct SideButton {
    var title: String
    var id: String
    var action: () -> Void
  }

  /// `SettingsInstallProblem`'s inputs: what happens meanwhile, whether a retry runs (a spinner and "Installing…" in
  /// place of Try again), its E2E id's word, and the retry.
  struct InstallProblem {
    var meanwhile: String
    var isRetrying: Bool
    var id: String
    var retry: () -> Void
  }

  struct Group {
    var title: String?
    var footer: String?
    var rows: [Row]
    /// Space under the group (`.padding(.bottom, …)`: Settings › AI's Agents).
    var bottom: CGFloat = 0
  }

  /// What a page shows apart from its values: its groups, rows, their kinds and words. The same shape after a change
  /// keeps the rows and refreshes their values (a clicked switch keeps its view and slides); another rebuilds.
  static func shape(_ groups: [Group]) -> String {
    groups.map { g in header(g) + g.rows.map(rowShape).joined(separator: ";") }.joined(separator: "\n")
  }

  /// A group's own words and spacing, apart from its rows.
  static func header(_ g: Group) -> String { "\(g.title ?? "")#\(g.footer ?? "")#\(g.bottom)#" }

  /// One row's kind and words, apart from its values: a row of the same shape keeps its view (`refresh`).
  static func rowShape(_ r: Row) -> String {
    let kind: String
    switch r.control {
    case .none: kind = "none"
    case let .toggle(id, disabled, disabledValue, _, _): kind = "toggle:\(id ?? ""):\(disabled):\(disabledValue)"
    case let .picker(id, titles, _, _): kind = "picker:\(id ?? ""):\(titles.joined(separator: ","))"
    case let .button(title, prominent, id, _): kind = "button:\(title):\(prominent):\(id ?? "")"
    case let .link(value, id, _): kind = "link:\(value ?? ""):\(id ?? "")"
    case .spinner: kind = "spinner"
    case let .stepper(id, _, range, step, _, _, _): kind = "stepper:\(id):\(range):\(step)"
    // Not its value: a new stop keeps the slider's view, so a drag goes on.
    case let .slider(id, titles, _, _): kind = "slider:\(id):\(titles.joined(separator: ","))"
    }
    let menu = "\(r.pickerDividersBefore.sorted())\(r.pickerSymbols.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })"
    return "\(r.title)|\(r.subtitle ?? "")|\(kind)|\(r.custom == nil ? "" : r.customIsLive ? "live" : "custom")|\(r.indent)|\(r.leadingIcons.count)|\(r.controlDisabled)|\(r.controlWidth ?? -1)|\(r.unavailable)|\(r.frameID ?? "")|\(r.accessibilityID ?? "")|\(r.controlFrameID ?? "")|\(r.controlAccessibilityID ?? "")|\(menu)|\(r.buttonValueID ?? "")|\(r.warning)|\(r.info != nil)|\(r.installProblem.map { "\($0.id):\($0.isRetrying):\($0.meanwhile)" } ?? "")|\(r.sideButton.map { "\($0.title):\($0.id)" } ?? "")|\(r.subtitleOneLine)|\(r.subtitleBesideTitle)|\(r.subtitleID ?? "")"
  }
}

/// A tab's page (`SettingsPage`): the groups in a column that scrolls inside the fixed page height.
@MainActor
final class SettingsPage: NSView {
  private let app: AppState
  private let scroll = NSScrollView()
  private let column = Flipped()
  private let fade = StillGradientLayer()
  private let build: () -> [Settings.Group]
  private var groups: [SettingsGroupView] = []
  /// What the groups were built from: a change to it builds them again.
  private var observation: StateObservation?
  private var built: [Settings.Group] = []
  /// The group (by title) the page opens scrolled to, at the top, on its first layout with a width; then `done` (the
  /// theme alert's Change Theme opens General at Look, the Theme row first).
  var opensScrolledTo: (group: String, done: () -> Void)?

  init(app: AppState, id: String?, build: @escaping () -> [Settings.Group]) {
    self.app = app
    self.build = build
    super.init(frame: .zero)
    wantsLayer = true
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.documentView = column
    addSubview(scroll)
    // The last 24 pt fade to clear.
    fade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
    scroll.wantsLayer = true
    scroll.layer?.mask = fade
    ViewAnchors.tag(scroll, id.map { "preferences.\($0).list" } ?? "preferences.page")
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      self.built = self.build()
      _ = self.app.palette.accent // the switches' color
      _ = HintInk.onAccentFill(self.app.palette) // the main buttons' words: Magic on or off with the same accent
    }, changed: { [weak self] _ in self?.show() })
    show()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Built again from the settings (a value changed).
  func reload() {
    built = build()
    show()
  }

  /// Built again each time Dew comes to the front (`.onReceive(didBecomeActiveNotification)`: General's default-browser
  /// row, after System Settings).
  func reloadsOnActivation() {
    NotificationCenter.default.addObserver(self, selector: #selector(reloadIfShown), name: NSApplication.didBecomeActiveNotification, object: nil)
  }

  @objc private func reloadIfShown() {
    guard window != nil else { return }
    reload()
  }

  /// Built again when `name` is posted: a value changed outside the page (Nightly updates moved by the server).
  func reloads(on name: Notification.Name) {
    NotificationCenter.default.addObserver(self, selector: #selector(reloadIfShown), name: name, object: nil)
  }

  /// Each group's shape as last shown.
  private var shownShapes: [String] = []

  /// The groups shown from `built`. A field typed in keeps the keys: a kept row (`KeptSettingsRow`) moved into a
  /// group made again leaves the window for a moment, which ended its field's editing (Pages & Links' rule field, clicked
  /// as the page's accent changed: the rule typed next went nowhere).
  private func show() {
    KeptSettingsRow.keepingKeys(in: column) { showGroups() }
    sizeChanged?()
  }

  /// Runs after each build: a sheet as tall as its page (`contentHeight`) lays itself out again.
  var sizeChanged: (() -> Void)?

  /// Where the column's content starts: a first card with no label over it starts where a label's words would (6 pt
  /// lower), so every page's content starts the same distance under its title.
  private var contentTop: CGFloat { 4 + (built.first.map { $0.title == nil } == true ? 6 : 0) }

  /// The content's height at `width`, from its top to its last group's end: a sheet as tall as its page
  /// (`SettingsSheet.contentHeight`: Settings › AI's Page features, Hindsight, Connected agents).
  func contentHeight(width: CGFloat) -> CGFloat {
    var y = contentTop
    for (k, g) in groups.enumerated() { y += g.height(width: width) + built[k].bottom + (k + 1 < groups.count ? 24 : 0) }
    return ceil(y)
  }

  /// Group by group, in order: a group shown under the same header keeps its view. Same rows: they refresh in place
  /// (values, actions, and the accent: a new accent recolours each switch and button where it is, keeping the control).
  /// Rows came or went (a switch adding its nested rows: Use your files → Folders): it keeps the rows it still has,
  /// that switch included, so it slides. Only a group whose header is new is made, and only a row whose shape changed.
  /// An accent change (Magic following the page in front) never replaces a control: a switch it replaced between the
  /// press and the release lost the click.
  private func showGroups() {
    let shapes = built.map { Settings.shape([$0]) }
    let old = zip(groups, shownShapes).map { (view: $0, shape: $1) }
    var next = 0
    var shown: [SettingsGroupView] = []
    for (k, group) in built.enumerated() {
      // The same group as shown first (untitled groups share a header: Account's), else one under the same header.
      let header = Settings.header(group)
      if let found = old[next...].firstIndex(where: { $0.shape == shapes[k] }) ?? old[next...].firstIndex(where: { $0.view.header == header }) {
        for gone in old[next..<found] { gone.view.removeFromSuperview() }
        let view = old[found].view
        if shapes[k] == old[found].shape {
          view.refresh(group)
        } else {
          _ = view.update(group)
        }
        shown.append(view)
        next = found + 1
      } else {
        let view = makeGroup(group)
        column.addSubview(view)
        shown.append(view)
      }
    }
    for gone in old[next...] { gone.view.removeFromSuperview() }
    groups = shown
    shownShapes = shapes
    linkKeyViews()
    needsLayout = true
  }

  /// Interactive controls linked by `linkKeyViews()`, in reading order.
  private var keyViewStops: [NSView] = []

  /// Focusable controls on this page in reading order (excluding hidden, disabled, or horizontally clipped views).
  var keyStops: [NSView] { keyViewStops.filter(\.canBecomeKeyView) }

  /// First focusable control inside `view` (used when Settings search jumps directly to a row).
  static func firstKeyStop(in view: NSView) -> NSView? {
    guard !view.isHidden else { return nil }
    if view.canBecomeKeyView { return view }
    for child in view.subviews {
      if let hit = firstKeyStop(in: child) { return hit }
    }
    return nil
  }

  /// Links the page's interactive controls in reading order so Tab and ⇧Tab move across them inside Settings' modal
  /// layer (`LayerTabLinks` links only text fields; AppKit's automatic key-view loop covers the content view only).
  func linkKeyViews() {
    var stops: [NSView] = []
    func collect(_ view: NSView) {
      guard !view.isHidden else { return }
      if view is SettingsChoiceTile {
        stops.append(view)
        return
      }
      if let field = view as? NSTextField {
        if field.isEditable { stops.append(field) }
        return
      }
      if view is NSControl {
        stops.append(view)
        return
      }
      for child in view.subviews { collect(child) }
    }
    for group in groups where !group.isHidden {
      for row in group.rows { collect(row) }
    }
    keyViewStops = stops
    if stops.count > 1 {
      for (i, stop) in stops.enumerated() {
        stop.nextKeyView = stops[(i + 1) % stops.count]
      }
    } else if let only = stops.first {
      only.nextKeyView = nil
    }
  }

  private func makeGroup(_ group: Settings.Group) -> SettingsGroupView {
    SettingsGroupView(app: app, group: group) { [weak self] in self?.reload() }
  }

  override func layout() {
    super.layout()
    scroll.frame = bounds
    fade.frame = scroll.bounds
    var y = contentTop
    for (k, g) in groups.enumerated() {
      let gh = g.height(width: bounds.width)
      g.frame = CGRect(x: 0, y: y, width: bounds.width, height: gh)
      y += gh + built[k].bottom + (k + 1 < groups.count ? 24 : 0)
    }
    // The last 24 pt fade only while the page scrolls (a page that fits ends on its card's edge, nothing faded).
    let h = max(1, bounds.height)
    fade.locations = y > h + 0.5 ? [0, NSNumber(value: Double((h - 24) / h)), 1] : [0, 1, 1]
    // 24 pt of room under the last card only while it scrolls (so the fade clears it): a page or sheet that fits doesn't
    // scroll at all (a sheet sized to its rows moved 24 pt into nothing).
    column.frame = CGRect(x: 0, y: 0, width: bounds.width, height: y > h + 0.5 ? y + 24 : bounds.height)
    if bounds.width > 0, let mark = opensScrolledTo,
       let index = built.firstIndex(where: { $0.title == mark.group }), index < groups.count {
      opensScrolledTo = nil
      let top = min(groups[index].frame.minY, max(0, column.frame.height - bounds.height))
      scroll.contentView.scroll(to: NSPoint(x: 0, y: top))
      scroll.reflectScrolledClipView(scroll.contentView)
      mark.done()
    }
  }

  final class Flipped: NSView { override var isFlipped: Bool { true } }
}

/// Settings' segmented choices (Dew Agent sign-in's Ask, Always or Never; Change plan's Monthly or Yearly): the chosen
/// segment in the theme's accent (a gray or system-blue one reads as disabled or foreign, design rule C2: selected),
/// its lightness moved the least for the segment's white label to read on it (4.5:1): a pale accent (dark mode's, a
/// pastel Magic page's) put white words on pale pink. Resolved in the control's appearance; call again when it or the
/// accent changes.
@MainActor
enum SettingsSegments {
  static func tint(_ control: NSSegmentedControl, accent: NSColor) {
    let rgba = accent.srgbRGBA(for: control.effectiveAppearance)
    let readable = rgba.adjustedForContrast(over: [RGBA(r: 1, g: 1, b: 1)], minimum: Contrast.text) ?? rgba
    control.selectedSegmentBezelColor = readable.nsColor
  }
}

/// A Settings card's look (`.settingsCard()`): the fill (r10), its edge and the hairlines between rows, 14 pt in. One
/// source for every card drawn by hand: `SettingsGroupView` and Settings › Shortcuts' `ShortcutCard`.
@MainActor
enum SettingsCardLook {
  /// The layers' fixed parts, once.
  static func setUp(card: CALayer, edge: CAShapeLayer) {
    card.cornerRadius = 10
    card.cornerCurve = .continuous
    card.masksToBounds = true
    edge.fillColor = nil
    edge.lineWidth = 1
  }

  /// The card filling `cardRect`, its edge on a layer as big as the view (`bounds`).
  static func layout(card: CALayer, edge: CAShapeLayer, cardRect: CGRect, bounds: CGRect, appearance: NSAppearance) {
    card.frame = cardRect
    card.backgroundColor = NSColor.labelColor.opacity(0.045).cgColor(in: appearance)
    edge.frame = bounds
    edge.path = Shapes.continuous(cardRect.insetBy(dx: 0.5, dy: 0.5), radius: 9.5)
    edge.strokeColor = NSColor.labelColor.opacity(0.08).cgColor(in: appearance)
  }

  /// A hairline at `y` across a card `width` wide.
  static func layout(hairline: CALayer, y: CGFloat, width: CGFloat, appearance: NSAppearance) {
    hairline.frame = CGRect(x: 14, y: y, width: width - 14, height: 1)
    hairline.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
  }
}

/// A named group (`SettingsGroup`).
@MainActor
final class SettingsGroupView: NSView {
  private let app: AppState
  private var group: Settings.Group
  private let changed: () -> Void
  private let label = Label(labelWithString: "")
  private let footer = WrapLabel(wrappingLabelWithString: "")
  private let card = StillLayer()
  private let edge = StillShapeLayer()
  private(set) var rows: [SettingsRowView] = []
  private var hairlines: [CALayer] = []

  /// The group's title, footer and spacing as shown (`Settings.header`): the page keeps the view for a group of the
  /// same header.
  var header: String { Settings.header(group) }

  /// The same rows with new values (`Settings.shape` unchanged).
  func refresh(_ group: Settings.Group) {
    self.group = group
    for (view, row) in zip(rows, group.rows) { view.refresh(row) }
  }

  /// Rows came, went or changed kind under the same title and footer: each row of the same shape as one shown keeps its
  /// view (in order) with new values, the others are made, the gone ones leave. False: the title, footer or spacing
  /// changed (the group is made again).
  func update(_ new: Settings.Group) -> Bool {
    guard Settings.header(new) == Settings.header(group) else { return false }
    let old = zip(rows, group.rows.map(Settings.rowShape)).map { (view: $0, shape: $1) }
    var next = 0
    var kept: [SettingsRowView] = []
    for row in new.rows {
      let shape = Settings.rowShape(row)
      // A hand-made row keeps its row view too: `refresh` puts in the view its `custom` hands back when that's another
      // one (the sync tiles, made per build), and leaves a kept one in the window (a site-search row, a look card).
      if let found = old[next...].firstIndex(where: { $0.shape == shape }) {
        for gone in old[next..<found] { gone.view.removeFromSuperview() }
        old[found].view.refresh(row)
        kept.append(old[found].view)
        next = found + 1
      } else {
        let view = SettingsRowView(app: app, row: row, changed: changed)
        addSubview(view)
        kept.append(view)
      }
    }
    for gone in old[next...] { gone.view.removeFromSuperview() }
    rows = kept
    group = new
    while hairlines.count < max(0, rows.count - 1) {
      let line = StillLayer()
      layer?.addSublayer(line)
      hairlines.append(line)
    }
    while hairlines.count > max(0, rows.count - 1) { hairlines.removeLast().removeFromSuperlayer() }
    needsLayout = true
    return true
  }

  init(app: AppState, group: Settings.Group, changed: @escaping () -> Void) {
    self.app = app
    self.group = group
    self.changed = changed
    super.init(frame: .zero)
    wantsLayer = true
    DewType.track(label, 12, weight: .semibold)
    label.stringValue = group.title ?? ""
    label.isHidden = group.title == nil
    // `.accessibilityAddTraits(.isHeader)`: VoiceOver reads it as the group's heading.
    label.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
    // The heading is named by its words (`AXHeading label="Basics"`).
    label.setAccessibilityLabel(group.title)
    addSubview(label)
    SettingsCardLook.setUp(card: card, edge: edge)
    layer?.addSublayer(card)
    layer?.addSublayer(edge)
    DewType.track(footer, 12)
    footer.isSelectable = false  // as the rows' subtitles: not selectable
    footer.stringValue = group.footer ?? ""
    footer.isHidden = group.footer == nil
    addSubview(footer)
    rows = group.rows.map { SettingsRowView(app: app, row: $0, changed: changed) }
    for row in rows { addSubview(row) }
    for _ in rows.dropFirst() {
      let line = StillLayer()
      layer?.addSublayer(line)
      hairlines.append(line)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    var h: CGFloat = 0
    if !label.isHidden { h += ceil(label.intrinsicContentSize.height) + 8 }
    h += rows.reduce(0) { $0 + $1.height(width: width) } + CGFloat(max(0, rows.count - 1))
    if !footer.isHidden { h += 8 + ceil(footer.sizeThatFits(NSSize(width: width - 28 + 4, height: .greatestFiniteMagnitude)).height) }
    return h
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    var y: CGFloat = 0
    if !label.isHidden {
      label.textColor = Settings.groupLabelText
      let ls = label.intrinsicContentSize
      label.frame = CGRect(x: 14 - 2, y: 0, width: ls.width, height: ls.height)
      y += ceil(ls.height) + 8
    }
    let top = y
    for (k, row) in rows.enumerated() {
      if k > 0 {
        SettingsCardLook.layout(hairline: hairlines[k - 1], y: y, width: bounds.width, appearance: appearance)
        y += 1
      }
      let h = row.height(width: bounds.width)
      row.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
      y += h
    }
    let cardRect = CGRect(x: 0, y: top, width: bounds.width, height: y - top)
    card.isHidden = rows.isEmpty
    edge.isHidden = rows.isEmpty
    SettingsCardLook.layout(card: card, edge: edge, cardRect: cardRect, bounds: bounds, appearance: appearance)
    if !footer.isHidden {
      footer.textColor = Settings.secondaryText
      let fs = footer.sizeThatFits(NSSize(width: bounds.width - 28 + 4, height: .greatestFiniteMagnitude))
      footer.frame = CGRect(x: 14 - 2, y: y + 8, width: bounds.width - 28 + 4, height: fs.height)
    }
  }
}

/// One row (`SettingsRow`, `SettingsToggle`, `SettingsPicker`, `SettingsButton`, `SettingsLinkRow`).
@MainActor
final class SettingsRowView: NSView {
  private let app: AppState
  private var row: Settings.Row
  private let changed: () -> Void

  /// The row's new values in place: a switch keeps its view (it slides on a click), a menu its pick; the actions are
  /// the new row's.
  func refresh(_ newRow: Settings.Row) {
    row = newRow
    switch newRow.control {
    case let .toggle(_, disabled, disabledValue, get, set):
      guard let toggle = control as? NSSwitch else { return }
      SettingsSwitch.tint(disabled || newRow.unavailable ? .secondaryLabelColor : app.palette.accent, toggle)
      let on: NSControl.StateValue = (disabled ? disabledValue : get()) ? .on : .off
      if toggle.state != on { toggle.state = on }
      // A row that can't be used keeps its switch grayed (`disable` at its making), now that an accent change refreshes it
      // in place instead of making it again.
      let enabled = !disabled && !newRow.unavailable
      if toggle.isEnabled != enabled { toggle.isEnabled = enabled }
      let changed = self.changed
      let target = ActionTarget { [weak toggle] in
        guard let toggle else { return }
        set(toggle.state == .on)
        changed()
      }
      toggle.target = target
      toggle.action = #selector(ActionTarget.run)
      objc_setAssociatedObject(toggle, "dew.action", target, .OBJC_ASSOCIATION_RETAIN)
    case let .picker(_, titles, selected, pick):
      guard let popup = control as? LazyPopUp else { return }
      popup.set(Self.choices(titles, dividersBefore: newRow.pickerDividersBefore, symbols: newRow.pickerSymbols), selected: selected())
      popup.subtitles = newRow.pickerSubtitles
      let changed = self.changed
      popup.picked = { pick($0); changed() }
      popup.selected = selected
    case let .button(_, prominent, _, action):
      guard let button = control as? StandardButton else { return }
      tintButton(button, prominent: prominent)
      if let text = newRow.buttonValue, value.stringValue != text { value.stringValue = text }
      if !newRow.controlDisabled {
        let changed = self.changed
        button.action = { action(); changed() }
      }
    case let .stepper(_, value, range, step, format, detail, set):
      guard let stepper = control as? SettingsStepper else { return }
      let changed = self.changed
      stepper.set = { set($0); changed() }
      stepper.show(value(), range: range, step: step, format: format, detail: detail)
    case let .slider(_, _, selected, pick):
      guard let slider = control as? SettingsSlider else { return }
      let changed = self.changed
      slider.picked = { pick($0); changed() }
      slider.show(selected(), accent: app.palette.accent)
    case .none, .link, .spinner:
      break
    }
    if let side, let button = newRow.sideButton {
      let changed = self.changed
      side.action = { button.action(); changed() }
    }
    // A live hand-made row hands back the view it made; one that made another takes its place.
    if let make = newRow.custom {
      let made = make(max(1, bounds.width - newRow.indent)).view
      if made !== custom {
        custom?.removeFromSuperview()
        custom = made
        addSubview(made)
      }
    }
    needsLayout = true
  }

  /// The color the button was last given, before `opacity` (which makes a new dynamic color each time, never equal), so
  /// the button is recoloured (and laid out) only when its color really changed.
  private var buttonTint: NSColor?
  /// Its words' color as last given (`HintInk.onAccentFill`): Magic on or off with the same accent recolours them too.
  private var buttonInk: NSColor?

  /// `.simple(…, slim: true)`: the pop-ups' fill, a step lighter hovered; a prominent button is the main action
  /// (`SettingsMainButton`) in the accent, so a new accent recolours it in place (`refresh`).
  private func tintButton(_ button: StandardButton, prominent: Bool) {
    let color = prominent ? app.palette.accent : NSColor.secondaryLabelColor
    let ink = HintInk.onAccentFill(app.palette)
    guard buttonTint.map({ $0 === color || $0 == color }) != true || buttonInk.map({ $0 === ink || $0 == ink }) != true else { return }
    buttonTint = color
    buttonInk = ink
    if let main = button as? SettingsMainButton {
      main.tint(accent: color, background: app.palette.background, onAccent: ink)
      return
    }
    button.color = Settings.buttonFill
    button.hoveredColor = Settings.buttonHoverFill
  }

  private let leadingIcons: [NSView]
  private var textStart: CGFloat {
    14 + row.indent + (leadingIcons.isEmpty ? 0 : 30 + CGFloat(leadingIcons.count - 1) * 14)
  }
  private let title = Label(labelWithString: "")
  private let subtitle = WrapLabel(wrappingLabelWithString: "")
  /// A default's extension that didn't install: its strip under the row's text and control (`SettingsDefaultPicker`).
  private var strip: SettingsInstallStrip?
  private var control: NSView?
  /// `sideButton`'s button, before the control.
  private var side: StandardButton?
  /// The switch's ⓘ (`row.info`), 10 pt before it.
  private var infoButton: SettingsInfoButton?
  private var custom: NSView?
  private let chevron = StillLayer()
  private let value = Label(labelWithString: "")
  private var hovering = false
  private var tracking: NSTrackingArea?

  init(app: AppState, row: Settings.Row, changed: @escaping () -> Void) {
    self.app = app
    self.row = row
    self.changed = changed
    leadingIcons = row.leadingIcons.map { $0() }
    super.init(frame: .zero)
    wantsLayer = true
    for icon in leadingIcons { addSubview(icon) }
    DewType.track(title, 13)
    title.stringValue = row.title
    addSubview(title)
    DewType.track(subtitle, 12)
    // A wrapping label is selectable by default; this one isn't (no selection, no "show menu" for VoiceOver).
    subtitle.isSelectable = false
    subtitle.stringValue = row.subtitle ?? ""
    subtitle.isHidden = (row.subtitle ?? "").isEmpty
    if row.subtitleOneLine {
      subtitle.maximumNumberOfLines = 1
      subtitle.lineBreakMode = .byTruncatingTail
      subtitle.cell?.truncatesLastVisibleLine = true
    }
    if let id = row.subtitleID { AccessibilityFixes.setIdentifier(id, on: subtitle) }
    addSubview(subtitle)
    if row.warning, let text = row.subtitle { subtitle.attributedStringValue = SettingsInstallStrip.warning(text) }
    if let problem = row.installProblem {
      let strip = SettingsInstallStrip(problem)
      addSubview(strip)
      self.strip = strip
    }
    switch row.control {
    case .none:
      break
    case let .toggle(id, disabled, disabledValue, get, set):
      let toggle = SettingsSwitch()
      toggle.controlSize = .small
      // `SettingsToggle`'s `.tint(disabled || !isEnabled ? .secondary : CommandTheme(palette).accent)`: a row that can't
      // be used (`settingsUnavailable`'s `.disabled`) is `!isEnabled` too.
      SettingsSwitch.tint(disabled || row.unavailable ? .secondaryLabelColor : app.palette.accent, toggle)
      toggle.state = (disabled ? disabledValue : get()) ? .on : .off
      toggle.isEnabled = !disabled
      let target = ActionTarget { [weak toggle] in
        guard let toggle else { return }
        set(toggle.state == .on)
        changed()
      }
      toggle.target = target
      toggle.action = #selector(ActionTarget.run)
      objc_setAssociatedObject(toggle, "dew.action", target, .OBJC_ASSOCIATION_RETAIN)
      toggle.setAccessibilityLabel(row.title)
      AccessibilityFixes.setIdentifier("preferences.toggle.\(id ?? row.title)", on: toggle)
      ViewAnchors.tag(toggle, "preferences.toggle.\(id ?? row.title)")
      control = toggle
    case let .picker(id, titles, selected, pick):
      // `DewPopUpPicker`: its menu holds the chosen item until it opens.
      let popup = LazyPopUp()
      popup.isBordered = true
      popup.controlSize = .regular
      popup.set(Self.choices(titles, dividersBefore: row.pickerDividersBefore, symbols: row.pickerSymbols), selected: selected())
      popup.subtitles = row.pickerSubtitles
      popup.picked = { pick($0); changed() }
      popup.selected = selected
      // On its cell too: VoiceOver reads a popup through its cell.
      AccessibilityFixes.setLabel(row.title, on: popup)
      AccessibilityFixes.setIdentifier("preferences.picker.\(id ?? row.title)", on: popup)
      ViewAnchors.tag(popup, "preferences.picker.\(id ?? row.title)")
      control = popup
    case let .stepper(id, value, range, step, format, detail, set):
      control = SettingsStepper(id: id, label: row.title, value: value(), range: range, step: step, format: format, detail: detail) { set($0); changed() }
    case let .slider(id, titles, selected, pick):
      let slider = SettingsSlider(id: id, label: row.title, titles: titles, selected: selected(), accent: app.palette.accent)
      slider.picked = { pick($0); changed() }
      control = slider
    case .spinner:
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.isIndeterminate = true
      spinner.startAnimation(nil)
      control = spinner
    case let .button(buttonTitle, prominent, id, action):
      let button = prominent ? SettingsMainButton() : StandardButton()
      button.radius = 6
      let label = Label(labelWithString: buttonTitle)
      DewType.track(label, 13)
      button.content.addSubview(label)
      tintButton(button, prominent: prominent)
      if row.controlDisabled {
        button.alphaValue = 0.5
        button.scaleAmount = nil
        button.animatesHover = false
        button.setAccessibilityEnabled(false)
      } else {
        button.action = { action(); changed() }
      }
      button.setAccessibilityLabel(buttonTitle)
      button.setAccessibilityIdentifier("preferences.button.\(id ?? buttonTitle)")
      ViewAnchors.tag(button, "preferences.button.\(id ?? buttonTitle)")
      control = button
      if let text = row.buttonValue {
        value.stringValue = text
        DewType.track(value, 13)
        value.textColor = .secondaryLabelColor
        if let id = row.buttonValueID { AccessibilityFixes.setIdentifier(id, on: value) }
        addSubview(value)
      }
    case let .link(linkValue, id, _):
      value.stringValue = linkValue ?? ""
      DewType.track(value, 13)
      value.textColor = .secondaryLabelColor
      value.isHidden = linkValue == nil
      addSubview(value)
      layer?.addSublayer(chevron)
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      // `SettingsLinkRow`'s `Button` reads its texts as its name: "Site Search, Type a keyword…", then the value.
      setAccessibilityLabel([row.title, row.subtitle ?? "", linkValue ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
      for text in [title, subtitle, value] { text.setAccessibilityElement(false) }
      setAccessibilityIdentifier("preferences.link.\(id ?? row.title)")
      ViewAnchors.tag(self, "preferences.link.\(id ?? row.title)")
      Pointer.button(self) { [weak self] in self.map { !$0.row.unavailable } ?? false }
    }
    if case let .toggle(id, _, _, _, _) = row.control, row.info != nil {
      let button = SettingsInfoButton(app: app, title: row.title, id: id ?? row.title) { [weak self] in self?.row.info?() }
      addSubview(button)
      infoButton = button
    }
    if let control {
      addSubview(control)
      if let id = row.controlAccessibilityID { AccessibilityFixes.setIdentifier(id, on: control) }
      if let id = row.controlFrameID { ViewAnchors.tag(control, id) }
    }
    if let button = row.sideButton {
      let side = SettingsButton.make(app: app, title: button.title, id: button.id) { button.action(); changed() }
      addSubview(side)
      self.side = side
    }
    if let frameID = row.frameID { ViewAnchors.tag(self, frameID) }
    if let anchor = ViewAnchors.settingAnchor(forRowTitle: row.searchTitle ?? row.title) { ViewAnchors.anchor(self, anchor) }
    if let id = row.accessibilityID {
      setAccessibilityElement(true)
      setAccessibilityRole(.group)
      setAccessibilityLabel(row.title)
      setAccessibilityIdentifier(id)
    }
    if let make = row.custom {
      let made = make(600)
      custom = made.view
      addSubview(made.view)
      title.isHidden = true
      subtitle.isHidden = true
    }
    if row.unavailable {
      alphaValue = 0.45
      Self.disable(self)
      (control as? StandardButton)?.isEnabled = false
    }
  }

  /// A picker's menu, as `DewPicker` draws its choices: each title tagged with its index (what `selected` and `pick`
  /// count), a divider above the ones `dividersBefore` names, an SF Symbol before the ones `symbols` names. A real pop-up
  /// button, so `dew ui click` lists its choices (dividers left out, the chosen one checked) and `dew ui pick` chooses
  /// one with Dew in the background, on macOS 27 too.
  /// A picker row's choices (`DewChoice`s: titles, dividers, symbols) for its pop-up.
  static func choices(_ titles: [String], dividersBefore: Set<Int>, symbols: [Int: String]) -> [LazyPopUp.Choice] {
    titles.enumerated().map { index, title in
      LazyPopUp.Choice(title, symbol: symbols[index], dividerBefore: dividersBefore.contains(index))
    }
  }

  /// A menu item's SF Symbol (`DewChoice.systemImage`) from `SymbolImages`' cache: a template, so the menu draws it in
  /// its own colors (highlighted too), at the menu font's size.
  static func menuImage(_ symbol: String) -> NSImage? {
    // text-size: an NSMenu's item, at the menu's own size (macOS draws native menus; they never scale).
    guard let drawn = SymbolImages.image(symbol, pointSize: NSFont.menuFont(ofSize: 0).pointSize, color: .black,
                                        appearance: NSAppearance(named: .aqua) ?? NSAppearance.currentDrawing(),
                                        scale: NSScreen.main?.backingScaleFactor ?? 2) else { return nil }
    let image = NSImage(cgImage: drawn.image, size: drawn.size)
    image.isTemplate = true
    return image
  }

  /// `.disabled(true)`: every control in the row grayed.
  private static func disable(_ view: NSView) {
    for sub in view.subviews {
      (sub as? NSControl)?.isEnabled = false
      disable(sub)
    }
  }

  override func hitTest(_ point: NSPoint) -> NSView? { row.unavailable ? nil : super.hitTest(point) }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var controlSize: CGSize {
    guard let control else { return .zero }
    // A button: `SettingsButton`'s size, 24 pt tall as the pop-ups.
    if let button = control as? StandardButton { return SettingsButton.size(button) }
    // In a 180 pt slot, on its right: the picker's ideal size, as wide as its widest choice.
    // At least 136 pt, so a short value ("Left") starts near the others down the page.
    if let popup = control as? LazyPopUp { return CGSize(width: max(136, popup.idealSize.width), height: popup.idealSize.height) }
    if control is NSProgressIndicator { return CGSize(width: 16, height: 16) }
    return control.intrinsicContentSize
  }

  /// What the spacer between the words and the control keeps besides the gap `layout()` leaves: its 8 pt and the
  /// stack's spacing on its far side. A row (12 pt spacing): 12 + 8 + 12 = 32 pt from the words to the control, 20 pt
  /// from the row's edge with none (no control takes no spacing); a link row (8 pt spacing): 8 + 8 + 8 = 24 pt to its
  /// value or chevron. With 12 kept (8 for a link), a long subtitle wrapped a word or two later than the reference
  /// (Account's Delete account had "with it" on its first line).
  private var spacerGap: CGFloat {
    if case .link = row.control { return 16 }
    return 20
  }

  /// The control's slot: a picker keeps its 180 pt (`SettingsPicker`'s frame) whatever its title's width.
  private var slotWidth: CGFloat {
    if control is NSPopUpButton { return row.controlWidth ?? 180 }
    return controlSize.width
  }

  /// A centered child's top on the pixel grid: half a pixel goes up (a 20 pt switch in a 53 pt row is 16 pt down, not
  /// 16.5; frames read 19 Nov).
  private func snapCenter(_ v: CGFloat) -> CGFloat {
    let scale = window?.backingScaleFactor ?? 2
    return ((v * scale) - 0.5).rounded(.up) / scale
  }

  func height(width: CGFloat) -> CGFloat {
    if let make = row.custom { return make(width - row.indent).height }
    let top = topHeight(width: width)
    // The strip: 14 pt in at the sides, 2 pt into the row above it, 10 pt under it.
    guard let strip else { return top }
    return top - 2 + strip.height(width: width - 28 - row.indent) + 10
  }

  /// Where the words' room ends in a row `width` wide, before `spacerGap`: what `layout()` leaves of the row once its
  /// chevron and value (a link), its control and a button's value are placed, so the height is measured at the width the
  /// words are laid out at.
  private func textEnd(width: CGFloat) -> CGFloat {
    var end = width - 14
    if case .link = row.control {
      if let image = SymbolImages.image("chevron.right", pointSize: 11, weight: .semibold, color: .secondaryLabelColor,
                                       appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        end -= image.size.width + 8
      }
      if !value.isHidden { end -= value.intrinsicContentSize.width - 4 + 8 }
    }
    if let control {
      end = (control is NSPopUpButton ? end - slotWidth : end - controlSize.width) - 12
      if case .button = row.control, value.superview === self { end -= value.intrinsicContentSize.width - 4 + 12 }
      if infoButton != nil { end -= SettingsInfoButton.side + SettingsInfoButton.gap }
    }
    if let side { end -= SettingsButton.size(side).width + (row.sideButtonAfter ? 8 : 12) }
    return end
  }

  /// The subtitle's size at a text width: one line for `subtitleOneLine` (as wide as the text has room for).
  private func subtitleSize(_ textWidth: CGFloat) -> CGSize {
    guard row.subtitleOneLine else { return subtitle.sizeThatFits(NSSize(width: textWidth + 4, height: .greatestFiniteMagnitude)) }
    let font = subtitle.font ?? Settings.subtitleFont
    return CGSize(width: textWidth + 4, height: ceil(font.ascender - font.descender + font.leading))
  }

  private func fitsBesideTitle(_ width: CGFloat) -> Bool {
    guard row.subtitleBesideTitle, !subtitle.isHidden else { return false }
    return title.intrinsicContentSize.width + 8 + ceil(subtitle.attributedStringValue.size().width) <= width
  }

  /// The row's own part (its text and control), above a strip.
  private func topHeight(width: CGFloat) -> CGFloat {
    let textWidth = max(0, textEnd(width: width) - textStart - spacerGap)
    var h = ceil(title.intrinsicContentSize.height)
    if !subtitle.isHidden, !fitsBesideTitle(textWidth) { h += 3 + ceil(subtitleSize(textWidth).height) }
    // A picker taller than the text sets the row's height (`settingsRowPadding`: 10 pt above and below the HStack).
    if control is NSPopUpButton || control is SettingsSlider { h = max(h, controlSize.height) }
    return max(40, h + 20)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    if let custom, let make = row.custom {
      custom.frame = CGRect(x: row.indent, y: 0, width: bounds.width - row.indent, height: make(bounds.width - row.indent).height)
      return
    }
    let rowHeight = strip == nil ? bounds.height : topHeight(width: bounds.width)
    var end = bounds.width - 14
    if case .link = row.control {
      layer?.backgroundColor = NSColor.labelColor.opacity(hovering ? 0.04 : 0).cgColor(in: appearance)
      if let image = SymbolImages.image("chevron.right", pointSize: 11, weight: .semibold, color: .secondaryLabelColor, appearance: appearance,
                                       scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: chevron)
        end -= image.size.width
        chevron.frame = CGRect(x: end, y: (rowHeight - image.size.height) / 2, width: image.size.width, height: image.size.height)
        end -= 8
      }
      if !value.isHidden {
        let vs = value.intrinsicContentSize
        end -= vs.width - 4
        value.frame = CGRect(x: end - 2, y: (rowHeight - vs.height) / 2, width: vs.width, height: vs.height)
        end -= 8
      }
    }
    if row.sideButtonAfter, let side {
      let s = SettingsButton.size(side)
      SettingsButton.place(side, at: CGPoint(x: end - s.width, y: snapCenter((rowHeight - s.height) / 2)))
      end = side.frame.minX - 8
    }
    if let control {
      let s = controlSize
      let placed = CGRect(x: end - s.width, y: snapCenter((rowHeight - s.height) / 2), width: s.width, height: s.height)
      LazyPopUp.place(control, alignment: placed)
      if let button = control as? StandardButton, let label = button.content.subviews.first as? NSTextField {
        let ls = label.intrinsicContentSize
        label.frame = CGRect(x: (s.width - ls.width) / 2, y: (s.height - ls.height) / 2, width: ls.width, height: ls.height)
      }
      end = (control is NSPopUpButton ? placed.maxX - slotWidth : placed.minX) - 12
      if let infoButton {
        // 10 pt before the switch, centered on it.
        let side = SettingsInfoButton.side
        infoButton.frame = CGRect(x: placed.minX - SettingsInfoButton.gap - side, y: snapCenter((rowHeight - side) / 2), width: side, height: side)
        end = infoButton.frame.minX - 12
      }
      if case .button = row.control, value.superview === self {
        let vs = value.intrinsicContentSize
        end -= vs.width - 4
        value.frame = CGRect(x: end - 2, y: (rowHeight - vs.height) / 2, width: vs.width, height: vs.height)
        end -= 12
      }
    }
    if let side, !row.sideButtonAfter {
      let s = SettingsButton.size(side)
      SettingsButton.place(side, at: CGPoint(x: end - s.width, y: snapCenter((rowHeight - s.height) / 2)))
      end = side.frame.minX - 12
    }
    title.textColor = .labelColor
    if !row.warning { subtitle.textColor = Settings.secondaryText }
    let ts = title.intrinsicContentSize
    for (index, icon) in leadingIcons.enumerated() {
      icon.frame = CGRect(x: 14 + row.indent + CGFloat(index) * 14, y: snapCenter((rowHeight - 20) / 2), width: 20, height: 20)
    }
    let lead = textStart
    let textWidth = max(0, end - lead - spacerGap)
    let beside = fitsBesideTitle(textWidth)
    let offset = beside ? ts.width + 6 : 0
    let ss = subtitle.isHidden ? .zero : subtitleSize(textWidth - offset)
    let block = ts.height + (subtitle.isHidden || beside ? 0 : 3 + ss.height)
    let top = snapCenter((rowHeight - block) / 2)
    title.frame = CGRect(x: lead - 2, y: top, width: min(ts.width, textWidth + 4), height: ts.height)
    let detailY = beside ? snapCenter((rowHeight - ss.height) / 2) : top + ts.height + 3
    subtitle.frame = CGRect(x: lead + offset - 2, y: detailY, width: textWidth + 4 - offset, height: ss.height)
    if let strip {
      let sw = bounds.width - 28 - row.indent
      strip.frame = CGRect(x: 14 + row.indent, y: rowHeight - 2, width: sw, height: strip.height(width: sw))
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    guard case .link = row.control else { return }
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) {
    ScrollHoverRows.pointerCrossed(self, entered: true) { setHover($0) }
  }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) {
    ScrollHoverRows.pointerCrossed(self, entered: false) { setHover($0) }
  }

  /// A link row in the page's scroll takes its hover from where the pointer is (`ScrollHoverRows`): a scroll moves rows
  /// under a still pointer, and AppKit's entry and exit for them come late, out of order or not at all.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard case .link = row.control else { return }
    ScrollHoverRows.attach(self) { [weak self] on in self?.setHover(on) }
  }

  private func setHover(_ on: Bool) {
    guard hovering != on else { return }
    hovering = on
    needsLayout = true
  }
  /// A link row is a button: it takes its own mouse-down (not passed on up the chain), acts on a release inside it
  /// after that press, and takes the first click in an inactive window.
  private var linkPressed = false
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    if case .link = row.control { return true }
    return super.acceptsFirstMouse(for: event)
  }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {
    guard case .link = row.control else { return super.mouseDown(with: event) }
    linkPressed = true
  }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard case let .link(_, _, action) = row.control else { return }
    defer { linkPressed = false }
    guard linkPressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    action()
  }

  /// VoiceOver's press on a link row, as a click.
  override func accessibilityPerformPress() -> Bool {
    guard case let .link(_, _, action) = row.control, !row.unavailable else { return false }
    action()
    return true
  }

  /// A control's action as a closure.
  final class ActionTarget: NSObject {
    let perform: () -> Void
    init(_ perform: @escaping () -> Void) { self.perform = perform }
    @objc func run() { perform() }
  }
}

/// Settings' switch to VoiceOver: a checkbox of subrole AXToggle. NSSwitch answers AXButton / AXSwitch from its own
/// getters, which a role or subrole set on it doesn't change (an axdump md walk: `AXButton/AXSwitch`).
final class SettingsSwitch: NSSwitch {
  override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
  override func accessibilitySubrole() -> NSAccessibility.Subrole? { .toggle }

  /// The tint while its window is key. In an inactive window, as while Settings › Shortcuts' recording popover has the
  /// keys, the switches draw the Mac's gray track (measured 19 Nov: tinted there, ~430k px over 2/255 on that
  /// still).
  var activeTint: NSColor? { didSet { applyTint() } }
  private var keyObservers: [NSObjectProtocol] = []

  static func tint(_ color: NSColor?, _ toggle: NSSwitch) {
    if let toggle = toggle as? SettingsSwitch { toggle.activeTint = color } else { Accent.apply(color, to: toggle) }
  }

  /// Only in a window: a switch tinted before it has one would build its hosting view twice (`SwitchTrackP3` lays it out
  /// to find the fills, then the window lays it out again), about 8 ms more to open Settings. `viewDidMoveToWindow`
  /// applies the tint once it's in.
  private func applyTint() {
    guard let window else { return }
    Accent.apply(window.isKeyWindow ? activeTint : nil, to: self)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    for o in keyObservers { NotificationCenter.default.removeObserver(o) }
    keyObservers = []
    guard let window else { return }
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      keyObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.applyTint() }
      })
    }
    applyTint()
  }
}

/// The strip under a default's row whose extension didn't install (`SettingsInstallProblem`): "<meanwhile> Dew tries again
/// next time it opens." (11 pt, the label color at 75 %, wrapping), and at its right Try again (the rows' bordered button,
/// `preferences.button.<id>.retry`), or while that runs a small spinner and "Installing…" (at least 22 pt high); 10 pt in
/// on the left, 6 on the right, 5 above and below, on Dew's orange at 12 % (r7).
@MainActor
final class SettingsInstallStrip: NSView {
  private let text = WrapLabel(wrappingLabelWithString: "")
  private let button: StandardButton?
  private let buttonLabel: Label?
  private let spinner: NSProgressIndicator?
  private let installing: Label?
  private let fill = CALayer()

  /// The row's subtitle as a problem Dew is fixing: ⚠︎ and the words, in Dew's orange (`SettingsRowText`'s `warning`).
  static func warning(_ subtitle: String) -> NSAttributedString {
    let out = NSMutableAttributedString()
    let font = Settings.subtitleFont
    if let image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: font.pointSize, weight: .regular)) {
      let attachment = NSTextAttachment()
      attachment.image = image
      out.append(NSAttributedString(attachment: attachment))
      out.append(NSAttributedString(string: " "))
    }
    out.append(NSAttributedString(string: subtitle))
    out.addAttributes([.font: font, .foregroundColor: Swatch.orange], range: NSRange(location: 0, length: out.length))
    return out
  }

  init(_ problem: Settings.InstallProblem) {
    if problem.isRetrying {
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .mini
      spinner.isIndeterminate = true
      spinner.startAnimation(nil)
      self.spinner = spinner
      let label = Label(labelWithString: "Installing…")
      label.font = Settings.subtitleFont
      label.textColor = Settings.secondaryText
      installing = label
      button = nil
      buttonLabel = nil
    } else {
      let button = StandardButton()
      button.radius = 6
      let label = Label(labelWithString: "Try again")
      label.font = Settings.titleFont
      button.content.addSubview(label)
      button.color = Settings.buttonFill
      button.hoveredColor = Settings.buttonHoverFill
      button.action = problem.retry
      button.setAccessibilityLabel("Try again")
      button.setAccessibilityIdentifier("preferences.button.\(problem.id).retry")
      ViewAnchors.tag(button, "preferences.button.\(problem.id).retry")
      self.button = button
      buttonLabel = label
      spinner = nil
      installing = nil
    }
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(fill)
    text.isSelectable = false
    text.font = Settings.subtitleFont
    text.stringValue = "\(problem.meanwhile) Dew tries again next time it opens."
    addSubview(text)
    for view in [button, spinner, installing] as [NSView?] { if let view { addSubview(view) } }
    ViewAnchors.tag(self, "preferences.\(problem.id).problem")
    if let spinner { ViewAnchors.tag(spinner, "preferences.\(problem.id).installing") }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var trailingSize: CGSize {
    if let buttonLabel {
      let s = buttonLabel.intrinsicContentSize
      return CGSize(width: s.width - 4 + 8 + 20, height: max(24, s.height + 8))
    }
    let s = installing?.intrinsicContentSize ?? .zero
    return CGSize(width: 12 + 6 + s.width - 4, height: max(22, s.height))
  }

  private func textHeight(_ width: CGFloat) -> CGFloat {
    let w = max(0, width - 10 - 6 - trailingSize.width - 8)
    return ceil(text.sizeThatFits(NSSize(width: w + 4, height: .greatestFiniteMagnitude)).height)
  }

  func height(width: CGFloat) -> CGFloat { max(textHeight(width), trailingSize.height) + 10 }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    Shapes.fill(fill, bounds, radius: 7)
    fill.backgroundColor = Swatch.orange.opacity(0.12).cgColor(in: appearance)
    CATransaction.commit()
    text.textColor = NSColor.labelColor.opacity(0.75)
    let t = trailingSize
    let tx = bounds.width - 6 - t.width
    let th = textHeight(bounds.width)
    text.frame = CGRect(x: 10 - 2, y: (bounds.height - th) / 2, width: max(0, tx - 8 - 10) + 4, height: th)
    if let button, let buttonLabel {
      button.frame = CGRect(x: tx, y: (bounds.height - t.height) / 2, width: t.width, height: t.height)
      let ls = buttonLabel.intrinsicContentSize
      buttonLabel.frame = CGRect(x: (t.width - ls.width) / 2, y: (t.height - ls.height) / 2, width: ls.width, height: ls.height)
    }
    if let spinner, let installing {
      spinner.frame = CGRect(x: tx, y: (bounds.height - 12) / 2, width: 12, height: 12)
      let s = installing.intrinsicContentSize
      installing.frame = CGRect(x: tx + 12 + 6 - 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

}

/// A setting's ⓘ: "info.circle" at 14 pt in gray, a plain button with
/// the pointing hand and its tooltip, that opens more about the setting.
@MainActor
final class SettingsInfoButton: NSView {
  static let side: CGFloat = 16
  static let gap: CGFloat = 10
  private let action: () -> Void
  private let glyph = StillLayer()
  private var tip: ToolTip?

  init(app: AppState, title: String, id: String, action: @escaping () -> Void) {
    self.action = action
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(glyph)
    tip = ToolTip(on: self, app: app, text: { "What this shares" })
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("About \(title)")
    AccessibilityFixes.setIdentifier("preferences.info.\(id)", on: self)
    ViewAnchors.tag(self, "preferences.info.\(id)")
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    guard let g = SymbolImages.image("info.circle", pointSize: 14, color: .secondaryLabelColor, appearance: effectiveAppearance,
                                    scale: window?.backingScaleFactor ?? 2) else { return }
    g.apply(to: glyph)
    glyph.frame = CGRect(x: (bounds.width - g.size.width) / 2, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }


  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}

  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    action()
  }

  override func accessibilityPerformPress() -> Bool {
    action()
    return true
  }
}

extension Settings.Row {
  /// This row with its ids: `frame` as the row's E2E frame, `accessibility` as its accessibility id, and `controlFrame`
  /// as its button's E2E frame (`Sync now`'s). The kit's own row carries them, so the row stays the group's: a value
  /// change refreshes it in place (its switch slides) instead of building the page again.
  func tagged(app: AppState, frame: String? = nil, accessibility: String? = nil, controlFrame: String? = nil) -> Settings.Row {
    var row = self
    if let frame { row.frameID = frame }
    if let accessibility { row.accessibilityID = accessibility }
    if let controlFrame { row.controlFrameID = controlFrame }
    return row
  }
}
