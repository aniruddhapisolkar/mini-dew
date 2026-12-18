import AppKit
import DewCore
import QuartzCore
import UniformTypeIdentifiers

// Settings › General › Look's two rows of picture cards (UI/Preferences/GeneralPreferencesView.swift's `ThemePickerRow`,
// and UI/Preferences/AppIconPickerRow.swift's `AppIconPickerRow`, in AppKit): the theme's five looks and the app's icons,
// each a card to pick, 5 across, 135 pt wide and 10 pt apart, under the row's title and subtitle. Both rows are
// `ListRow`s for the Settings kit's hand-made rows (`Settings.Row.made(_:_:)`).

/// The theme as the setup's Look cards, bigger, 5 across (GeneralPreferencesView.swift's `ThemePickerRow`, in AppKit):
/// "Theme" (the Settings row's text; in incognito, why it can't change), 12 pt over the cards; Magic, Light,
/// Dark, System and Custom, each a picture of the app in that look (`thumbnail`, the setup's `SetupLookThumbnail`;
/// without one, a flat swatch of the look), its name (13 pt semibold) with the check on the right when it's the theme,
/// and a line on what it does (11 pt gray). A click picks it; Custom's card, picked or not, also opens the theme picker
/// (`editCustom`). The cards are `preferences.theme.<look>` (accessibility identifier and E2E frame), selected when
/// picked.
@MainActor
final class ThemePickerRow: NSView, ListRow {
  /// The look as the app has it, and what a pick sets.
  struct Selection {
    let get: () -> ColorSchemeSetting
    let set: (ColorSchemeSetting) -> Void

    init(get: @escaping () -> ColorSchemeSetting, set: @escaping (ColorSchemeSetting) -> Void) {
      self.get = get
      self.set = set
    }
  }

  /// The setup's order (Magic first), then Custom.
  static let looks: [ColorSchemeSetting] = [.magic, .light, .dark, .system, .custom]
  /// 5 across the card's 643 pt (Appearance's 671 pt page less the row's insets), 10 pt apart.
  static let tileWidth: CGFloat = 120
  /// Between tiles: at least 10 pt, spread so the last tile ends on the row's right inset (14 pt), as every control does.
  static func gap(width: CGFloat, count: Int) -> CGFloat {
    guard count > 1 else { return 10 }
    return max(10, ((width - 28 - CGFloat(count) * tileWidth) / CGFloat(count - 1) * 2).rounded() / 2)
  }
  static let tilePadding: CGFloat = 9
  static var pictureWidth: CGFloat { tileWidth - 2 * tilePadding }
  /// The setup's thumbnails' shape (130 × 69), at the picture's width.
  static var pictureHeight: CGFloat { pictureWidth * 69 / 130 }

  private let app: AppState
  private let selection: Selection
  /// The app's picture of a look, `width` wide.
  private let thumbnail: ((ColorSchemeSetting, CGFloat) -> NSView)?
  /// Opens the theme picker (Custom's card, picked or not); nil: Custom is only picked.
  private let editCustom: (() -> Void)?
  private let text: SettingsRowText
  /// An incognito workspace is current: the looks can't be picked, and the row says why (`ThemePickerRow.locked`).
  private let locked: Bool
  private var tiles: [(look: ColorSchemeSetting, tile: SettingsChoiceTile)] = []
  private var fallbacks: [LookSwatch] = []
  /// The theme as last read (nil until the row is in a window).
  private var current: ColorSchemeSetting?
  /// The selection and the palette the cards are drawn in (`CommandTheme(palette)`), while in a window.
  private var observation: StateObservation?

  init(app: AppState, selection: Selection, thumbnail: ((ColorSchemeSetting, CGFloat) -> NSView)?, editCustom: (() -> Void)?,
       locked: Bool = false) {
    self.app = app
    self.selection = selection
    self.thumbnail = thumbnail
    self.editCustom = editCustom
    self.locked = locked
    text = SettingsRowText(title: "Theme", subtitle: locked ? ThemePickerView.incognitoMessage : nil)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(text)
    for look in Self.looks {
      let picture: NSView
      if let thumbnail {
        picture = thumbnail(look, Self.pictureWidth)
      } else {
        let swatch = LookSwatch(app: app, look: look)
        fallbacks.append(swatch)
        picture = swatch
      }
      let tile = SettingsChoiceTile(app: app, picture: picture, pictureHeight: Self.pictureHeight, title: look.title,
                                        detail: Self.detail(look), enabled: !locked) { [weak self] in self?.pick(look) }
      tile.setAccessibilityLabel("\(look.title) theme")
      tile.setAccessibilityIdentifier("preferences.theme.\(look.rawValue)")
      ViewAnchors.tag(tile, "preferences.theme.\(look.rawValue)")
      addSubview(tile)
      tiles.append((look, tile))
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Read by the page each time it sizes the live rows, including when another window resets the colors.
  func showWorkspaceTheme(_ own: Bool) {
    if !locked { text.setSubtitle(own ? ThemePickerView.ownWorkspaceThemeMessage : nil) }
  }

  /// The setup's lines.
  static func detail(_ scheme: ColorSchemeSetting) -> String {
    switch scheme {
    case .magic: return "Site colors"
    case .light: return "Always light"
    case .dark: return "Always dark"
    case .system: return "Follows your Mac"
    case .custom: return "Your own colors"
    }
  }

  private func pick(_ look: ColorSchemeSetting) {
    // `.disabled(locked)`.
    guard !locked else { return }
    selection.set(look)
    if look == .custom { editCustom?() }
    // The row reads the theme again at once.
    current = selection.get()
    apply()
  }

  /// `settingsRowPadding()` (14 × 10, at least 40 pt) round the text, 12 pt, then the cards.
  func height(width: CGFloat) -> CGFloat {
    let tileHeight = tiles.first?.tile.height ?? 0
    return max(40, 10 + text.height(width: width - 28) + 12 + tileHeight + 10)
  }

  override func layout() {
    super.layout()
    let th = text.height(width: bounds.width - 28)
    text.frame = CGRect(x: 14, y: 10, width: max(0, bounds.width - 28), height: th)
    let y = 10 + th + 12
    let gap = Self.gap(width: bounds.width, count: tiles.count)
    for (k, entry) in tiles.enumerated() {
      entry.tile.frame = CGRect(x: 14 + CGFloat(k) * (Self.tileWidth + gap), y: y, width: Self.tileWidth, height: entry.tile.height)
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      observation?.cancel()
      observation = nil
      return
    }
    // Started here, not in `init`, so a page building its rows doesn't take these reads as its own.
    guard observation == nil else { return }
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown(look: nil, colors: .init(), custom: .default) },
                                  changed: { [weak self] _ in self?.apply() })
    apply()
  }

  /// What the cards show: the theme picked, the palette they're drawn in, and Custom's colors for its swatch.
  private struct Shown: Equatable {
    var look: ColorSchemeSetting?
    var colors: SettingsChoiceColors
    var custom: CustomTheme
  }

  private func read() -> Shown {
    Shown(look: selection.get(), colors: SettingsChoiceColors(app: app), custom: thumbnail == nil ? app.preferences.customTheme : .default)
  }

  private func apply() {
    let shown = read()
    current = shown.look
    for entry in tiles {
      entry.tile.on = entry.look == current
      entry.tile.colors = shown.colors
    }
    for swatch in fallbacks { swatch.show(accent: shown.colors.accent, custom: shown.custom) }
  }
}

/// The App icon row: Theme's cards, 5 across, under Theme. "App icon" and "Dew's icon in the Dock while it's open,
/// light or dark with your Mac.", then a card per icon: the icon's Light look (56 pt) over a light half and its Dark
/// look over a dark half, as the Dock shows it with the Mac in Light or Dark mode, its name with the check when it's
/// the one, and its line. A click picks it (`choices.select`). The cards are `preferences.appIcon.<id>`, selected when
/// picked. The pick is read when the row first shows (`choices.selected()`), then follows the clicks, and a pick made
/// elsewhere while it shows (Dew Agent's card, `dew settings app-icon`).
@MainActor
final class AppIconPickerRow: NSView, ListRow {
  /// 5 across Theme's 716 pt, 10 pt apart.
  static let tileWidth: CGFloat = 120  // as the Theme row's, 5 across Appearance's 643 pt card
  static let tilePadding: CGFloat = ThemePickerRow.tilePadding
  static var pictureWidth: CGFloat { tileWidth - 2 * tilePadding }
  /// Theme's pictures' height, so both rows' cards are as tall.
  static var pictureHeight: CGFloat { ThemePickerRow.pictureWidth * 69 / 130 }
  /// The icon's canvas in each half: the art is Apple's 824 / 1024 of it.
  static let iconSize: CGFloat = 56

  private let app: AppState
  private let choices: AppIconChoices
  private let text = SettingsRowText(title: "App icon", subtitle: "Shown in the Dock while Dew is open.")
  private var tiles: [(id: String, tile: SettingsChoiceTile)] = []
  /// The pick, from `choices.selected()` the first time it's needed (at the first layout, not while a page builds its
  /// rows).
  private lazy var selection: String = choices.selected()
  /// The palette the cards are drawn in (`CommandTheme(palette)`), while in a window.
  private var observation: StateObservation?
  /// The pick made elsewhere (`AppIconController` is observable), while in a window.
  private var pickObservation: StateObservation?

  init(app: AppState, choices: AppIconChoices) {
    self.app = app
    self.choices = choices
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(text)
    for option in choices.options {
      let picture = AppIconPicture(light: option.light, dark: option.dark)
      let id = option.id
      let tile = SettingsChoiceTile(app: app, picture: picture, pictureHeight: Self.pictureHeight, title: option.title,
                                        detail: option.detail) { [weak self] in self?.pick(id) }
      tile.setAccessibilityLabel("\(option.title) app icon")
      tile.setAccessibilityIdentifier("preferences.appIcon.\(option.id)")
      ViewAnchors.tag(tile, "preferences.appIcon.\(option.id)")
      addSubview(tile)
      tiles.append((id, tile))
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func pick(_ id: String) {
    selection = id
    choices.select(id)
    needsLayout = true
  }

  func height(width: CGFloat) -> CGFloat {
    let tileHeight = tiles.first?.tile.height ?? 0
    return max(40, 10 + text.height(width: width - 28) + 12 + tileHeight + 10)
  }

  override func layout() {
    super.layout()
    let th = text.height(width: bounds.width - 28)
    text.frame = CGRect(x: 14, y: 10, width: max(0, bounds.width - 28), height: th)
    let y = 10 + th + 12
    let picked = selection
    let gap = ThemePickerRow.gap(width: bounds.width, count: tiles.count)
    for (k, entry) in tiles.enumerated() {
      entry.tile.on = entry.id == picked
      entry.tile.frame = CGRect(x: 14 + CGFloat(k) * (Self.tileWidth + gap), y: y, width: Self.tileWidth, height: entry.tile.height)
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      observation?.cancel()
      observation = nil
      pickObservation?.cancel()
      pickObservation = nil
      return
    }
    guard observation == nil else { return }
    let colors: @MainActor @Sendable () -> SettingsChoiceColors = { [weak self] in SettingsChoiceColors(app: self?.app) }
    observation = StateObservation(value: colors, changed: { [weak self] _ in
      let now = colors()
      for entry in self?.tiles ?? [] { entry.tile.colors = now }
    })
    for entry in tiles { entry.tile.colors = colors() }
    let picked: @MainActor @Sendable () -> String = { [weak self] in self?.choices.selected() ?? "" }
    pickObservation = StateObservation(value: picked, changed: { [weak self] _ in
      guard let self, picked() != selection else { return }
      selection = picked()
      needsLayout = true
    })
  }
}

/// Appearance's Sidebar position: Theme's cards for the four places (Left, Right, and the strip at the Top or Bottom),
/// wider, so the four span Theme's and App icon's five with their gap (2026-12-08). Each card's picture is the whole Dew
/// window in the theme picked (`SettingsLookPicture` with `sidebar`), the sidebar there, following the theme as it
/// changes; its name with the check when it's the side, and its line. A click sets `sidebarPlacement` (every window, this
/// Mac's only). The cards are `preferences.sidebarPosition.<side>`, selected when picked; the pick made elsewhere
/// (`dew settings sidebar-position`, the command bar) shows while it's open.
@MainActor
final class SidebarPlacementPickerRow: NSView, ListRow {
  private let app: AppState
  private let context: any CommandContext
  private let text = SettingsRowText(title: "Sidebar position", subtitle: nil)
  private var tiles: [(side: SidebarPlacement, tile: SettingsChoiceTile, picture: SettingsLookPicture)] = []
  /// The pictures' width the cards were made at (a picture draws at its own width: a new width makes new cards).
  private var pictureWidth: CGFloat = 0
  /// The palette, the theme the pictures show and the side picked, while in a window.
  private var observation: StateObservation?

  private struct Shown: Equatable {
    var colors: SettingsChoiceColors
    var look: ColorSchemeSetting
    var side: SidebarPlacement
  }

  init(app: AppState, context: any CommandContext) {
    self.app = app
    self.context = context
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(text)
    // Made for Appearance's usual card (671 pt); a row laid out wider or narrower makes them again (`layout`).
    makeTiles(pictureWidth: Self.pictureWidth(rowWidth: 671))
  }

  /// Where Theme's five cards end, from the row's left inset, in a row `rowWidth` wide, capped to the row's content
  /// width (`rowWidth - 28`) so 4-column layouts never overflow or clip at intermediate widths (e.g. 538–668 pt).
  static func span(rowWidth: CGFloat) -> CGFloat {
    let count = CGFloat(ThemePickerRow.looks.count)
    let themeSpan = count * ThemePickerRow.tileWidth + (count - 1) * ThemePickerRow.gap(width: rowWidth, count: ThemePickerRow.looks.count)
    return rowWidth > 0 ? min(themeSpan, max(0, rowWidth - 28)) : themeSpan
  }

  /// Columns for the four placement cards: 4 across at normal widths, 2×2 at narrow widths, and 1×4 if narrower still,
  /// so cards never clip off the right edge or drop out of the keyboard Tab loop.
  static func columns(rowWidth: CGFloat) -> Int {
    guard rowWidth > 0 else { return SidebarPlacement.allCases.count }
    let minFour = 28 + CGFloat(SidebarPlacement.allCases.count) * ThemePickerRow.tileWidth
      + CGFloat(SidebarPlacement.allCases.count - 1) * 10
    if rowWidth >= minFour { return SidebarPlacement.allCases.count }
    let minTwo: CGFloat = 28 + 2 * 80 + 10
    return rowWidth >= minTwo ? 2 : 1
  }

  /// A card's width in a row `rowWidth` wide: the four with Theme's gap end where Theme's five do (capped to the row's
  /// content width); in narrow 2×2 or 1×4 windows, fits cleanly inside `rowWidth - 28` without clipping.
  static func tileWidth(rowWidth: CGFloat) -> CGFloat {
    let cols = columns(rowWidth: rowWidth)
    if cols == 1 {
      return min(ThemePickerRow.tileWidth, max(0, (rowWidth - 28).rounded(.down)))
    }
    if cols < SidebarPlacement.allCases.count {
      let available = max(0, rowWidth - 28 - CGFloat(cols - 1) * 10)
      return min(ThemePickerRow.tileWidth, (available / CGFloat(cols)).rounded(.down))
    }
    let gap = ThemePickerRow.gap(width: rowWidth, count: ThemePickerRow.looks.count)
    let sides = CGFloat(SidebarPlacement.allCases.count)
    return max(ThemePickerRow.tileWidth, ((span(rowWidth: rowWidth) - (sides - 1) * gap) / sides).rounded(.down))
  }

  static func pictureWidth(rowWidth: CGFloat) -> CGFloat {
    max(1, tileWidth(rowWidth: rowWidth) - 2 * ThemePickerRow.tilePadding)
  }

  /// The setup's thumbnails' shape (130 × 69), as Theme's.
  static func pictureHeight(_ pictureWidth: CGFloat) -> CGFloat { pictureWidth * 69 / 130 }

  @discardableResult
  private func makeTiles(pictureWidth width: CGFloat) -> (replaced: Bool, focusedSide: SidebarPlacement?) {
    let focusedSide = (window?.firstResponder as? NSView).flatMap { responder in
      tiles.first { $0.tile === responder || responder.isDescendant(of: $0.tile) }?.side
    }
    let replaced = !tiles.isEmpty
    for entry in tiles { entry.tile.removeFromSuperview() }
    tiles = []
    pictureWidth = width
    for side in SidebarPlacement.allCases {
      let picture = SettingsLookPicture(app: app, look: context.colorScheme, width: width, sidebar: side)
      let tile = SettingsChoiceTile(app: app, picture: picture, pictureHeight: Self.pictureHeight(width), title: side.title,
                                    detail: Self.detail(side)) { [weak self] in self?.pick(side) }
      tile.setAccessibilityLabel("Sidebar on the \(side.title.lowercased())")
      tile.setAccessibilityIdentifier("preferences.sidebarPosition.\(side.rawValue)")
      ViewAnchors.tag(tile, "preferences.sidebarPosition.\(side.rawValue)")
      addSubview(tile)
      tiles.append((side, tile, picture))
    }
    if window != nil { apply() }
    return (replaced, focusedSide)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Each card's line: the names chosen for the four layouts (2026-12-04; Right's and Bottom's renamed 2026-12-08).
  static func detail(_ side: SidebarPlacement) -> String {
    switch side {
    case .left: return "New gen"
    case .right: return "The streamer"
    case .top: return "Old school"
    case .bottom: return "But, why?"
    }
  }

  private func pick(_ side: SidebarPlacement) {
    context.sidebarPlacement = side
    apply()
  }

  func height(width: CGFloat) -> CGFloat {
    // The cards as tall as they'll be at this width (their pictures' height changes with it).
    let made = tiles.first?.tile.height ?? 0
    let tileHeight = made - Self.pictureHeight(pictureWidth) + Self.pictureHeight(Self.pictureWidth(rowWidth: width))
    let cols = Self.columns(rowWidth: width)
    let rowCount = max(1, (tiles.count + cols - 1) / cols)
    let gridHeight = CGFloat(rowCount) * tileHeight + CGFloat(max(0, rowCount - 1)) * 10
    return max(40, 10 + text.height(width: width - 28) + 12 + gridHeight + 10)
  }

  override func layout() {
    super.layout()
    let wanted = Self.pictureWidth(rowWidth: bounds.width)
    let rebuilt = bounds.width > 0 && wanted != pictureWidth ? makeTiles(pictureWidth: wanted) : (replaced: false, focusedSide: nil)
    let th = text.height(width: bounds.width - 28)
    text.frame = CGRect(x: 14, y: 10, width: max(0, bounds.width - 28), height: th)
    let y = 10 + th + 12
    // Theme's gap (and the part point the whole-point cards leave), the cards wider: the last ends under Theme's and App
    // icon's last (2026-12-08). Wraps to 2×2 at narrow widths so cards stay visible and focusable.
    let tileWidth = Self.tileWidth(rowWidth: bounds.width)
    let cols = Self.columns(rowWidth: bounds.width)
    let gap: CGFloat = cols == SidebarPlacement.allCases.count && cols > 1
      ? (Self.span(rowWidth: bounds.width) - CGFloat(cols) * tileWidth) / CGFloat(cols - 1)
      : 10
    let tileH = tiles.first?.tile.height ?? 0
    for (k, entry) in tiles.enumerated() {
      let col = k % cols
      let rowIndex = k / cols
      entry.tile.frame = CGRect(x: (14 + CGFloat(col) * (tileWidth + gap)).rounded(.down),
                                y: y + CGFloat(rowIndex) * (tileH + 10),
                                width: tileWidth, height: entry.tile.height)
    }
    var page: SettingsPage?
    var ancestor = superview
    while let view = ancestor {
      if let p = view as? SettingsPage { page = p; break }
      ancestor = view.superview
    }
    if rebuilt.replaced {
      page?.linkKeyViews()
      if let focusedSide = rebuilt.focusedSide, let window {
        let replacement = tiles.first(where: { $0.side == focusedSide })?.tile
        let target: NSView? = replacement?.canBecomeKeyView == true
          ? replacement
          : tiles.last(where: { $0.tile.canBecomeKeyView })?.tile ?? page?.keyStops.first
        if let target { window.makeFirstResponder(target) }
      }
    } else if let window, let responder = window.firstResponder as? SettingsChoiceTile,
              tiles.contains(where: { $0.tile === responder }), !responder.canBecomeKeyView {
      if let target = tiles.last(where: { $0.tile.canBecomeKeyView })?.tile ?? page?.keyStops.first {
        window.makeFirstResponder(target)
      }
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      observation?.cancel()
      observation = nil
      return
    }
    guard observation == nil else { return }
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown(colors: .init(), look: .system, side: .left) },
                                  changed: { [weak self] _ in self?.apply() })
    apply()
  }

  private func read() -> Shown {
    Shown(colors: SettingsChoiceColors(app: app), look: context.colorScheme, side: context.sidebarPlacement)
  }

  private func apply() {
    let shown = read()
    for entry in tiles {
      entry.tile.on = entry.side == shown.side
      entry.tile.colors = shown.colors
      entry.picture.look = shown.look
    }
  }
}

/// Appearance's Sidebar spacing: Theme's cards for Default and Spacious, aligned under Theme's first two columns.
/// Each card's picture (`SidebarSpacingPicture`) is a close-up of the sidebar next to the page card in the active look,
/// contrasting four compact rows against three roomier ones; its name with the check when picked, and its line. A click
/// sets `sidebarSpacing` (every window, this Mac's only). The cards are `preferences.sidebarSpacing.<spacing>`, selected
/// when picked; a pick made elsewhere (`dew settings sidebar-spacing`, Dew Agent) shows while it's open.
@MainActor
final class SidebarChoiceRow: NSView, ListRow {
  enum Kind { case spacing, address }
  private let app: AppState
  private let context: any CommandContext
  private let text: SettingsRowText
  private var tiles: [(tile: SettingsChoiceTile, update: (Shown) -> Void)] = []
  private var observation: StateObservation?

  private struct Shown: Equatable {
    var colors: SettingsChoiceColors
    var look: ColorSchemeSetting
    var custom: CustomTheme
    var spacing: SidebarSpacing
    var address = false
    var right = false
  }

  init(app: AppState, context: any CommandContext, kind: Kind) {
    self.app = app
    self.context = context
    text = SettingsRowText(title: kind == .address ? "Address bar" : "Sidebar spacing", subtitle: nil)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(text)
    switch kind {
    case .spacing:
      for spacing in SidebarSpacing.allCases {
        let picture = SidebarSpacingPicture(spacing: spacing)
        let tile = SettingsChoiceTile(app: app, picture: picture, pictureHeight: ThemePickerRow.pictureHeight,
                                      title: spacing.title, detail: Self.detail(spacing)) { [weak self] in self?.context.sidebarSpacing = spacing }
        tile.setAccessibilityLabel("\(spacing.title) sidebar spacing")
        add(tile, id: "preferences.sidebarSpacing.\(spacing.rawValue)") { shown in
          tile.on = spacing == shown.spacing
          picture.show(look: shown.look, custom: shown.custom, accent: shown.colors.accent)
        }
      }
    case .address:
      for sidebar in [false, true] {
        let picture = AddressBarPicture(frame: .zero)
        let title = sidebar ? "Sidebar" : "Top bar"
        let tile = SettingsChoiceTile(app: app, picture: picture, pictureHeight: ThemePickerRow.pictureHeight,
                                      title: title, detail: sidebar ? "Above tabs" : "Above page") { [weak self] in
          self?.context.setBoolPreference(.addressBarInSidebar, sidebar)
        }
        tile.setAccessibilityLabel("Address in the \(title.lowercased())")
        add(tile, id: sidebar ? "preferences.addressBar.sidebar" : "preferences.addressBar.top") { shown in
          tile.on = sidebar == shown.address
          picture.sidebar = sidebar
          picture.right = shown.right
          picture.accent = shown.colors.accent
          picture.needsDisplay = true
        }
      }
    }
  }

  private func add(_ tile: SettingsChoiceTile, id: String, update: @escaping (Shown) -> Void) {
    tile.setAccessibilityIdentifier(id)
    ViewAnchors.tag(tile, id)
    addSubview(tile)
    tiles.append((tile, update))
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  static func detail(_ spacing: SidebarSpacing) -> String {
    switch spacing {
    case .default: return "More rows"
    case .spacious: return "Extra room"
    }
  }

  private func cardLayout(for width: CGFloat) -> (columns: Int, tileWidth: CGFloat, gap: CGFloat) {
    let count = max(1, tiles.count)
    let available = max(0, width - 28)
    let minTile = tiles.map(\.tile.minimumWidth).max() ?? ThemePickerRow.tileWidth
    let preferred = max(ThemePickerRow.tileWidth, minTile)
    let normalGap = ThemePickerRow.gap(width: width, count: ThemePickerRow.looks.count)
    if CGFloat(count) * preferred + CGFloat(count - 1) * normalGap <= available {
      return (count, preferred, normalGap)
    }
    let gap: CGFloat = 10
    if count > 1 {
      let shrunk = floor((available - CGFloat(count - 1) * gap) / CGFloat(count))
      if shrunk >= minTile {
        return (count, shrunk, gap)
      }
      return (1, min(available, preferred), gap)
    }
    return (1, min(available, preferred), gap)
  }

  func height(width: CGFloat) -> CGFloat {
    let tileHeight = tiles.first?.tile.height ?? 0
    let layout = cardLayout(for: width)
    let rows = layout.columns > 0 ? Int(ceil(Double(tiles.count) / Double(layout.columns))) : 1
    let cardsHeight = CGFloat(rows) * tileHeight + CGFloat(max(0, rows - 1)) * layout.gap
    return max(40, 10 + text.height(width: width - 28) + 12 + cardsHeight + 10)
  }

  override func layout() {
    super.layout()
    let th = text.height(width: bounds.width - 28)
    text.frame = CGRect(x: 14, y: 10, width: max(0, bounds.width - 28), height: th)
    let y = 10 + th + 12
    // Theme's columns when they fit without truncating labels; shrinks down to each tile's minimum width or wraps cleanly
    // in narrow windows (e.g. Largest text size in the smallest window) so neither card nor label clips.
    let layout = cardLayout(for: bounds.width)
    let cols = max(1, layout.columns)
    let tileHeight = tiles.first?.tile.height ?? 0
    for (k, entry) in tiles.enumerated() {
      let row = k / cols
      let col = k % cols
      entry.tile.frame = CGRect(x: 14 + CGFloat(col) * (layout.tileWidth + layout.gap),
                                y: y + CGFloat(row) * (tileHeight + layout.gap),
                                width: layout.tileWidth,
                                height: entry.tile.height)
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      observation?.cancel()
      observation = nil
      return
    }
    guard observation == nil else { return }
    observation = StateObservation(
      value: { [weak self] in self?.read() ?? Shown(colors: .init(), look: .system, custom: .default, spacing: .default) },
      first: { [weak self] in self?.apply($0) },
      onChange: { [weak self] shown, _ in self?.apply(shown) }
    )
  }

  private func read() -> Shown {
    Shown(colors: SettingsChoiceColors(app: app),
          look: context.themeLockedByIncognito ? .dark : context.colorScheme,
          custom: app.preferences.customTheme,
          spacing: context.sidebarSpacing, address: context.boolPreference(.addressBarInSidebar), right: context.sidebarPlacement == .right)
  }

  private func apply(_ shown: Shown) {
    for entry in tiles {
      entry.tile.colors = shown.colors
      entry.update(shown)
    }
  }
}

/// Draw both placements at the same scale, with the address highlighted on the chosen side.
@MainActor
private final class AddressBarPicture: NSView {
  var sidebar = false
  var right = false
  var accent = NSColor.controlAccentColor
  override var isFlipped: Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    guard let cg = NSGraphicsContext.current?.cgContext else { return }
    func fill(_ rect: CGRect, _ color: NSColor, _ radius: CGFloat) {
      cg.setFillColor(color.cgColor)
      cg.addPath(Shapes.continuous(rect, radius: radius))
      cg.fillPath()
    }
    let column = floor(bounds.width * 0.39)
    let x = right ? bounds.width - column : 0
    let page = CGRect(x: right ? 4 : column, y: 4, width: max(0, bounds.width - column - 4), height: bounds.height - 8)
    fill(bounds, .quaternaryLabelColor, 6)
    fill(page, .textBackgroundColor, 4)
    let address = CGRect(x: sidebar ? x + 4 : page.minX + 4, y: 8, width: (sidebar ? column : page.width) - 8, height: 8)
    fill(address, accent, 3)
    for i in 0..<3 {
      let y = CGFloat(i) * 9 + (sidebar ? 22 : 10)
      fill(CGRect(x: x + 5, y: y, width: 4, height: 4), .tertiaryLabelColor, 2)
      fill(CGRect(x: x + 12, y: y + 1, width: max(3, column - (i == 1 ? 21 : 17)), height: 2), .tertiaryLabelColor, 1)
    }
  }
}

extension Settings.Row {
  /// A row made by hand (the look's cards): the same view at every width, at its height there.
  @MainActor static func made<Made: ListRow>(_ title: String, _ view: Made) -> Settings.Row {
    Settings.Row(title: title, custom: { width in (view, view.height(width: width)) })
  }
}

// MARK: - The kit's pieces

/// A row's title and gray subtitle (SettingsComponents.swift's `SettingsRowText`): the title (13 pt, primary), 3 pt over
/// the subtitle (11 pt, primary 62 %, wrapping), in the Settings kit's fonts and colors.
@MainActor
final class SettingsRowText: NSView {
  private let title = Label(labelWithString: "")
  /// As the kit's rows' subtitle (SettingsKit): wrapped by word, and not selectable (the plain wrapping field was:
  /// VoiceOver had "show menu" on Theme's and App icon's subtitles, axdump with the grant).
  private let subtitle = WrapLabel(wrappingLabelWithString: "")

  init(title: String, subtitle: String?) {
    super.init(frame: .zero)
    DewType.track(self.title, 13)
    self.title.stringValue = title
    addSubview(self.title)
    DewType.track(self.subtitle, 12)
    self.subtitle.isSelectable = false
    setSubtitle(subtitle)
    addSubview(self.subtitle)
  }

  func setSubtitle(_ value: String?) {
    let line = value ?? ""
    guard subtitle.stringValue != line || subtitle.isHidden != line.isEmpty else { return }
    subtitle.stringValue = line
    subtitle.isHidden = line.isEmpty
    needsLayout = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Its height with the subtitle wrapped at `width` (the text's own width; labels are laid out 4 pt wider: their cell pads the
  /// text 2 pt either side).
  func height(width: CGFloat) -> CGFloat {
    var h = ceil(title.intrinsicContentSize.height)
    if !subtitle.isHidden {
      h += 3 + ceil(subtitle.sizeThatFits(NSSize(width: max(0, width) + 4, height: .greatestFiniteMagnitude)).height)
    }
    return h
  }

  override func layout() {
    super.layout()
    title.textColor = .labelColor
    subtitle.textColor = Settings.secondaryText
    let ts = title.intrinsicContentSize
    let pad: CGFloat = 4
    title.frame = CGRect(x: -2, y: 0, width: min(ts.width, bounds.width + pad), height: ts.height)
    let ss = subtitle.isHidden ? .zero : subtitle.sizeThatFits(NSSize(width: bounds.width + pad, height: .greatestFiniteMagnitude))
    subtitle.frame = CGRect(x: -2, y: ceil(ts.height) + 3, width: bounds.width + pad, height: ss.height)
  }
}

/// The palette a choice card is drawn in (`CommandTheme(palette)`): its row reads it through a value observation and
/// hands it down, so the cards' layout reads only what they were given.
struct SettingsChoiceColors: Equatable {
  var accent: NSColor
  var background: NSColor

  /// Before its row has read the palette.
  init() {
    accent = .controlAccentColor
    background = .windowBackgroundColor
  }

  @MainActor init(app: AppState?) {
    accent = app?.palette.accent ?? .controlAccentColor
    background = app?.palette.background ?? .windowBackgroundColor
  }
}

/// The palette's colors for a view's layout while it's in a window (no `@Observable` read in layout): a
/// value observation keeps `colors` and marks the view for layout when they change. Call `follow` from the view's
/// `viewDidMoveToWindow`.
@MainActor
final class PaletteFeed {
  private(set) var colors = SettingsChoiceColors()
  private var observation: StateObservation?

  func follow(_ view: NSView, app: AppState?) {
    observation?.cancel()
    observation = nil
    guard view.window != nil else { return }
    let read: @MainActor @Sendable () -> SettingsChoiceColors = { [weak app] in SettingsChoiceColors(app: app) }
    colors = read()
    view.needsLayout = true
    observation = StateObservation(value: read, changed: { [weak self, weak view] _ in
      self?.colors = read()
      view?.needsLayout = true
    })
  }
}

/// One card to pick in a row of them (ThemePickerRow's and AppIconPickerRow's `Button { … } label: { tile(…) }`,
/// `.buttonStyle(.plain)`, with `settingsChoiceTile(on:hovered:)`): 9 pt in, the picture (117 pt wide) at the top, 2 pt
/// under it an 18 pt line 5 pt down with the name (13 pt semibold, one line) and, when picked, the check on the right,
/// then 2 pt under that the line on what it is (11 pt, primary 62 %, one line); 135 pt wide. Hover (`cmdHover`) brightens
/// an unpicked card; a click runs `action`.
@MainActor
final class SettingsChoiceTile: NSView {
  var on = false {
    didSet {
      guard on != oldValue else { return }
      check.isHidden = !on
      setAccessibilitySelected(on)
      needsLayout = true
    }
  }

  private let app: AppState
  private let picture: NSView
  private let pictureHeight: CGFloat
  private let background = SettingsChoiceTileBackground()
  private let titleLabel: NSTextField
  private let detailLabel: NSTextField
  private let check: SettingsChoiceCheck
  private let action: () -> Void
  private let enabled: Bool
  private var hovered = false { didSet { if hovered != oldValue { needsLayout = true } } }
  private var tracking: NSTrackingArea?
  /// The palette it's drawn in, as its row last read it.
  var colors = SettingsChoiceColors() {
    didSet {
      guard colors != oldValue else { return }
      check.colors = colors
      needsLayout = true
    }
  }

  init(app: AppState, picture: NSView, pictureHeight: CGFloat, title: String, detail: String,
       enabled: Bool = true, action: @escaping () -> Void) {
    self.app = app
    self.picture = picture
    self.pictureHeight = pictureHeight
    self.enabled = enabled
    self.action = action
    // Medium, a step under a page's semibold labels: the card's name, not a heading (few text styles).
    titleLabel = SetupText.line(title, font: DewType.font(13, weight: .medium))
    detailLabel = SetupText.line(detail, font: Settings.subtitleFont, color: Settings.secondaryText)
    // At the chosen text size, live (the name's line grows with it: `nameLine`).
    DewType.track(titleLabel, 13, weight: .medium)
    DewType.track(detailLabel, 12)
    check = SettingsChoiceCheck(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    background.install(in: layer)
    addSubview(picture)
    addSubview(titleLabel)
    addSubview(detailLabel)
    addSubview(check)
    check.isHidden = true
    for label in [titleLabel, detailLabel] { label.setAccessibilityElement(false) }
    picture.setAccessibilityElement(false)
    focusRingType = .exterior
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityEnabled(enabled)
    if enabled { Pointer.button(self) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func setDetail(_ detail: String) {
    detailLabel.stringValue = detail
    needsLayout = true
  }

  /// 9 + the picture + 2 + (5 + the name's line) + 2 + the detail's line + 9.
  var height: CGFloat {
    let pad = ThemePickerRow.tilePadding
    return pad + pictureHeight + 2 + 5 + nameLine + 2 + ceil(SetupText.size(detailLabel).height) + pad
  }

  /// Narrowest card width where the title (with its checkmark) and detail line both fit without truncation.
  var minimumWidth: CGFloat {
    let pad = ThemePickerRow.tilePadding
    let titleNeeded = ceil(SetupText.size(titleLabel).width) + 4 + 16
    let detailNeeded = ceil(SetupText.size(detailLabel).width)
    return 2 * pad + max(titleNeeded, detailNeeded)
  }

  /// The name's line: 18 pt, or the name's own height at a bigger text size (17 pt words are about 21 tall).
  private var nameLine: CGFloat { max(18, ceil(SetupText.size(titleLabel).height)) }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    background.update(bounds: bounds, on: on, hovered: hovered, dark: dark, accent: colors.accent, appearance: appearance)
    let pad = ThemePickerRow.tilePadding
    let inner = max(0, bounds.width - 2 * pad)
    picture.frame = CGRect(x: pad, y: pad, width: inner, height: pictureHeight)
    // The name's line (`nameLine`), 5 pt under the picture's 2 pt gap; the name and the check centered in it.
    let line = CGRect(x: pad, y: pad + pictureHeight + 2 + 5, width: inner, height: nameLine)
    titleLabel.textColor = .labelColor
    let ts = SetupText.size(titleLabel)
    SetupText.place(titleLabel, x: line.minX, y: line.minY + (line.height - ts.height) / 2,
                        width: min(ts.width, inner - (on ? 16 : 0)))
    check.frame = CGRect(x: line.maxX - 16, y: line.midY - 8, width: 16, height: 16)
    // The check takes the palette's colors in its own layout, which an unchanged frame or unhiding doesn't rerun: a
    // new accent or a fresh pick (both lay the tile out) draws it in the current ones.
    check.needsLayout = true
    detailLabel.textColor = Settings.secondaryText
    let ds = SetupText.size(detailLabel)
    SetupText.place(detailLabel, x: pad, y: line.maxY + 2, width: min(ds.width, inner))
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // `.cmdHover`'s `.onDisappear { action(false) }`.
    if window == nil, hovered { hovered = false }
    // In the page's scroll its hover is read from where the pointer is (`ScrollHoverRows`): a scroll moves cards under
    // a still pointer, and AppKit's entry and exit for them come late, out of order or not at all.
    ScrollHoverRows.attach(self) { [weak self] on in self?.hovered = on }
  }

  /// `.contentShape(shape)`: the card's rounded shape takes the click.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let superview else { return nil }
    let local = convert(point, from: superview)
    guard Shapes.continuous(bounds, radius: 12).contains(local) else { return nil }
    return self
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
  override func mouseEntered(with event: NSEvent) { ScrollHoverRows.pointerCrossed(self, entered: true) { hovered = $0 } }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { ScrollHoverRows.pointerCrossed(self, entered: false) { hovered = $0 } }
  /// The first click into a window that isn't key picks the card (`StandardButton`'s note): without it, with Dew
  /// behind another app, a click on a theme or an app icon only brought the window forward.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    if enabled, bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
  }

  // As a button (`WorkspaceSettings` / `ButtonOverflowList`): with Full Keyboard Access, an enabled choice card joins
  // the Tab loop, wears AppKit's focus ring round its 12 pt corners, scrolls into view on focus, and activates on Space.
  override var acceptsFirstResponder: Bool { enabled && FullKeyboardAccess.shared.isOn }
  override var canBecomeKeyView: Bool {
    guard super.canBecomeKeyView, acceptsFirstResponder, let superview else { return false }
    return frame.maxX <= superview.bounds.maxX + 0.5 && frame.minX >= superview.bounds.minX - 0.5
  }
  override var focusRingMaskBounds: NSRect { bounds }

  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill()
  }

  override func becomeFirstResponder() -> Bool {
    guard super.becomeFirstResponder() else { return false }
    scrollToVisible(bounds.insetBy(dx: -4, dy: -4))
    noteFocusRingMaskChanged()
    return true
  }

  override func resignFirstResponder() -> Bool {
    guard super.resignFirstResponder() else { return false }
    noteFocusRingMaskChanged()
    return true
  }

  override func keyDown(with event: NSEvent) {
    guard enabled, event.modifierFlags.intersection([.command, .option, .control]).isEmpty, event.isSpaceKey else {
      return super.keyDown(with: event)
    }
    if !event.isARepeat { action() }
  }

  override func accessibilityPerformPress() -> Bool {
    guard enabled else { return false }
    action()
    return true
  }
}

/// A picked-from card's background, as the setup's cards, r12 continuous: unpicked, faint (white 6 %, 10 % hovered,
/// dark; white 55 %, 75 % hovered, light) with a 0.5 pt edge (white 10 % / black 7 %); picked, raised (white 13 % /
/// 85 % with a black 25 % / 8 % shadow, r4, 1 down) with the accent's 1.5 pt ring. Changes show at once.
@MainActor
final class SettingsChoiceTileBackground {
  private let fill = SetupLayers.quiet(StillLayer())
  private let edge = SetupLayers.quiet(StillShapeLayer())

  init() {
    fill.shadowColor = NSColor.black.cgColor
    fill.shadowRadius = 4
    edge.fillColor = nil
    // Under the card's subviews.
    fill.zPosition = -2
    edge.zPosition = -1
  }

  func install(in layer: CALayer?) {
    layer?.addSublayer(fill)
    fill.shadowOffset = Shadow.offset(down: 1, for: fill)
    layer?.addSublayer(edge)
  }

  func update(bounds: CGRect, on: Bool, hovered: Bool, dark: Bool, accent: NSColor, appearance: NSAppearance) {
    let radius: CGFloat = 12
    let shape = Shapes.continuous(bounds, radius: radius)
    // The fill: the layer's own background in Core Animation's continuous corner (Shapes.fill).
    Shapes.fill(fill, bounds, radius: radius)
    edge.frame = bounds
    if on {
      fill.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.13 : 0.85).cgColor
      fill.shadowPath = shape
      fill.shadowOpacity = dark ? 0.25 : 0.08
      edge.lineWidth = 1.5
      edge.path = SetupLayers.border(bounds, radius: radius, lineWidth: 1.5)
      edge.strokeColor = accent.cgColor(in: appearance)
    } else {
      fill.backgroundColor = NSColor.white.withAlphaComponent(dark ? (hovered ? 0.1 : 0.06) : (hovered ? 0.75 : 0.55)).cgColor
      fill.shadowPath = nil
      fill.shadowOpacity = 0
      edge.lineWidth = 0.5
      edge.path = SetupLayers.border(bounds, radius: radius, lineWidth: 0.5)
      edge.strokeColor = (dark ? NSColor.white.withAlphaComponent(0.1) : NSColor.black.withAlphaComponent(0.07)).cgColor
    }
  }
}

/// The picked card's mark (GeneralPreferencesView.swift's `SettingsChoiceCheck`): the accent's 16 pt disc with a check
/// (8 pt heavy) in the window's background.
@MainActor
final class SettingsChoiceCheck: NSView {
  private let app: AppState
  private let disc = SetupLayers.quiet(StillShapeLayer())
  private let glyph = SetupLayers.quiet(StillLayer())
  /// The accent disc and the background-colored tick, as the card last had them.
  var colors = SettingsChoiceColors() { didSet { if colors != oldValue { needsLayout = true } } }

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(disc)
    layer?.addSublayer(glyph)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    disc.frame = bounds
    disc.path = CGPath(ellipseIn: bounds, transform: nil)
    disc.fillColor = colors.accent.cgColor(in: appearance)
    if let image = SymbolImages.image("checkmark", pointSize: 8, weight: .heavy, color: colors.background, appearance: appearance, scale: scale) {
      image.apply(to: glyph)
      glyph.frame = CGRect(x: (bounds.width - image.size.width) / 2, y: (bounds.height - image.size.height) / 2,
                           width: image.size.width, height: image.size.height)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }
}

// MARK: - Pictures

/// A look as a flat swatch, when the row has no app pictures (ThemePickerRow's `picture(_:)` without `thumbnail`: tests,
/// previews): Light's light gray (0.95, 0.95, 0.94), Dark's near black (0.13, 0.14, 0.15), System half each, Magic the
/// accent at 35 %, Custom its frame (`CustomThemeSwatch`); r7 continuous with a primary 10 % edge (1 pt, inside).
@MainActor
final class LookSwatch: NSView {
  private let app: AppState
  private let look: ColorSchemeSetting
  private let clip = SetupLayers.quiet(StillLayer())
  private let left = SetupLayers.quiet(StillLayer())
  private let right = SetupLayers.quiet(StillLayer())
  private let gradient = SetupLayers.quiet(StillGradientLayer())
  private let grain = SetupLayers.quiet(StillLayer())
  private let edge = SetupLayers.quiet(StillShapeLayer())
  private var grainSize: CGSize = .zero
  /// Magic's accent and Custom's colors, as its row last read them.
  private var accent: NSColor = .controlAccentColor
  private var custom: CustomTheme = .default

  func show(accent: NSColor, custom: CustomTheme) {
    guard accent != self.accent || custom != self.custom else { return }
    self.accent = accent
    self.custom = custom
    needsLayout = true
  }

  static let light = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.94, alpha: 1)
  static let dark = NSColor(srgbRed: 0.13, green: 0.14, blue: 0.15, alpha: 1)

  init(app: AppState, look: ColorSchemeSetting) {
    self.app = app
    self.look = look
    super.init(frame: .zero)
    wantsLayer = true
    clip.masksToBounds = true
    clip.cornerCurve = .continuous
    clip.cornerRadius = 7
    layer?.addSublayer(clip)
    clip.addSublayer(left)
    clip.addSublayer(right)
    gradient.startPoint = CGPoint(x: 0, y: 0)
    gradient.endPoint = CGPoint(x: 1, y: 1)
    clip.addSublayer(gradient)
    grain.magnificationFilter = .nearest
    clip.addSublayer(grain)
    edge.fillColor = nil
    edge.lineWidth = 1
    layer?.addSublayer(edge)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let windowDark = ColorMath.isDark(appearance)
    clip.frame = bounds
    left.isHidden = look == .custom
    right.isHidden = look != .system
    gradient.isHidden = look != .custom
    grain.isHidden = true
    left.frame = look == .system ? CGRect(x: 0, y: 0, width: bounds.width / 2, height: bounds.height) : bounds
    right.frame = CGRect(x: bounds.width / 2, y: 0, width: bounds.width / 2, height: bounds.height)
    switch look {
    case .light, .system:
      left.backgroundColor = Self.light.cgColor
      right.backgroundColor = Self.dark.cgColor
    case .dark:
      left.backgroundColor = Self.dark.cgColor
    case .magic:
      left.backgroundColor = accent.opacity(0.35).cgColor(in: appearance)
    case .custom:
      // `CustomThemeSwatch`: the frame's gradient (or color), top-leading to bottom-trailing, with its grain, in the
      // theme's appearance (the window's when it's auto).
      let theme = custom
      let dark = theme.appearance == .auto ? windowDark : theme.appearance == .dark
      let colors = (theme.frameGradient(dark: dark) ?? [theme.frameColor(dark: dark)]).map { NSColor.theme($0).cgColor }
      gradient.frame = bounds
      gradient.colors = colors.count > 1 ? colors : colors + colors
      if theme.grain > 0 {
        let scale = window?.backingScaleFactor ?? 2
        grain.isHidden = false
        grain.frame = bounds
        if grainSize != bounds.size || grain.contentsScale != scale {
          grainSize = bounds.size
          grain.contents = Self.tiledGrain(size: bounds.size, scale: scale)
          grain.contentsScale = scale
        }
        grain.opacity = Float(theme.grainOpacity)
      }
    }
    edge.frame = bounds
    edge.path = SetupLayers.border(bounds, radius: 7, lineWidth: 1)
    edge.strokeColor = NSColor.labelColor.opacity(0.1).cgColor(in: appearance)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// `ThemeGrain`'s tile repeated over `size` at `scale`, one tile pixel to one screen pixel at 2×, nearest-neighbor.
  private static func tiledGrain(size: CGSize, scale: CGFloat) -> CGImage? {
    guard let tile = ThemeGrain.tile, size.width > 0, size.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = .none
    let side = CGFloat(tile.width) / 2 * scale
    context.draw(tile, in: CGRect(x: 0, y: 0, width: side, height: side), byTiling: true)
    return context.makeImage()
  }
}

/// An app icon's card picture (AppIconPickerRow's `picture(_:)`): Light | Dark, as Theme's "Follows your Mac" swatch,
/// the icon's Light look (56 pt, high-quality scaling) centered on the light half (0.95, 0.95, 0.94) and its Dark look on
/// the dark half (0.13, 0.14, 0.15); r7 continuous with a primary 10 % edge (1 pt, inside).
@MainActor
final class AppIconPicture: NSView {
  private let light: NSImage?
  private let dark: NSImage?
  private let clip = SetupLayers.quiet(StillLayer())
  private let lightHalf = SetupLayers.quiet(StillLayer())
  private let darkHalf = SetupLayers.quiet(StillLayer())
  private let lightIcon = SetupLayers.quiet(StillLayer())
  private let darkIcon = SetupLayers.quiet(StillLayer())
  private let edge = SetupLayers.quiet(StillShapeLayer())

  init(light: NSImage?, dark: NSImage?) {
    self.light = light
    self.dark = dark
    super.init(frame: .zero)
    wantsLayer = true
    clip.masksToBounds = true
    clip.cornerCurve = .continuous
    clip.cornerRadius = 7
    layer?.addSublayer(clip)
    lightHalf.backgroundColor = LookSwatch.light.cgColor
    darkHalf.backgroundColor = LookSwatch.dark.cgColor
    for half in [lightHalf, darkHalf] { clip.addSublayer(half) }
    for icon in [lightIcon, darkIcon] {
      // `.resizable().interpolation(.high)`.
      icon.contentsGravity = .resize
      icon.minificationFilter = .trilinear
      icon.magnificationFilter = .linear
      clip.addSublayer(icon)
    }
    edge.fillColor = nil
    edge.lineWidth = 1
    layer?.addSublayer(edge)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let size = AppIconPickerRow.iconSize
    clip.frame = bounds
    let half = bounds.width / 2
    lightHalf.frame = CGRect(x: 0, y: 0, width: half, height: bounds.height)
    darkHalf.frame = CGRect(x: half, y: 0, width: half, height: bounds.height)
    for (icon, image, box) in [(lightIcon, light, lightHalf.frame), (darkIcon, dark, darkHalf.frame)] {
      icon.isHidden = image == nil
      guard let image else { continue }
      let key = "\(scale)|\(appearance.name.rawValue)"
      if drawnKeys[ObjectIdentifier(icon)] != key {
        drawnKeys[ObjectIdentifier(icon)] = key
        icon.contents = Self.picture(image, size: size, scale: scale, appearance: appearance)
      }
      icon.contentsScale = scale
      icon.frame = CGRect(x: box.midX - size / 2, y: box.midY - size / 2, width: size, height: size)
    }
    edge.frame = bounds
    edge.path = SetupLayers.border(bounds, radius: 7, lineWidth: 1)
    edge.strokeColor = NSColor.labelColor.opacity(0.1).cgColor(in: appearance)
  }

  /// The scale and appearance each icon's picture was drawn for.
  private var drawnKeys: [ObjectIdentifier: String] = [:]

  /// The icon drawn from the image's own best representation for `size` points at `scale`, scaled down with high
  /// interpolation. (Asking Core Animation for the contents at the scale the 56 pt icon needs of a 1024 pt image
  /// picked a small representation, whose simplified art drew the dark icons with a darker plate and a halo.)
  static func picture(_ image: NSImage, size: CGFloat, scale: CGFloat, appearance: NSAppearance) -> CGImage? {
    let px = max(1, Int((size * scale).rounded()))
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = .high
    appearance.performAsCurrentDrawingAppearance {
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
      image.draw(in: NSRect(x: 0, y: 0, width: px, height: px), from: .zero, operation: .copy, fraction: 1, respectFlipped: false,
                 hints: [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)])
      NSGraphicsContext.restoreGraphicsState()
    }
    return context.makeImage()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }
}

/// A Sidebar spacing card's picture (`SidebarChoiceRow`): a close-up of the Dew sidebar beside the peeking page
/// card in the active theme, with four compact rows for Default and three taller, roomier rows for Spacious. Keeps the
/// same favicon and title-bar size in both so the difference reads immediately as row height and breathing room rather
/// than text size. Matches `SettingsLookPicture`'s window frame (continuous corner, 1 pt edge, soft drop shadow).
@MainActor
final class SidebarSpacingPicture: NSView {
  private struct RowLayers {
    let pill: StillLayer?
    let pillEdge: StillShapeLayer?
    let icon: StillLayer
    let title: StillLayer
  }

  private let spacing: SidebarSpacing
  private var look: ColorSchemeSetting = .system
  private var custom: CustomTheme = .default
  private var accent: NSColor = .controlAccentColor

  private let frameShadow = SetupLayers.quiet(StillLayer())
  private let clip = SetupLayers.quiet(StillLayer())
  private let base = SetupLayers.quiet(StillLayer())
  private let gradient = SetupLayers.quiet(StillGradientLayer())
  private let grain = SetupLayers.quiet(StillLayer())
  private let tint = SetupLayers.quiet(StillLayer())
  private let pageShadow = SetupLayers.quiet(StillLayer())
  private let pageCard = SetupLayers.quiet(StillLayer())
  private let pageEdge = SetupLayers.quiet(StillShapeLayer())
  private let pageBar = SetupLayers.quiet(StillLayer())
  private let pageRule = SetupLayers.quiet(StillLayer())
  private let edge = SetupLayers.quiet(StillShapeLayer())
  private var rows: [RowLayers] = []
  private var grainKey = ""

  private static let activeIndex = 1
  private static let titleWidths: [CGFloat] = [34, 42, 26, 38]

  init(spacing: SidebarSpacing) {
    self.spacing = spacing
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityElement(false)

    frameShadow.shadowColor = NSColor.black.cgColor
    frameShadow.shadowOpacity = 0.1
    frameShadow.shadowRadius = 3
    layer?.addSublayer(frameShadow)
    frameShadow.shadowOffset = Shadow.offset(down: 1, for: frameShadow)

    clip.masksToBounds = true
    clip.cornerCurve = .continuous
    layer?.addSublayer(clip)

    gradient.startPoint = CGPoint(x: 0, y: 0)
    gradient.endPoint = CGPoint(x: 1, y: 1)
    grain.magnificationFilter = .nearest
    for part in [base, gradient, grain, tint] { clip.addSublayer(part) }

    pageShadow.shadowColor = NSColor.black.cgColor
    pageShadow.shadowOpacity = 0.08
    pageShadow.shadowRadius = 2.5
    clip.addSublayer(pageShadow)
    pageShadow.shadowOffset = Shadow.offset(down: 0.5, for: pageShadow)

    pageCard.masksToBounds = true
    pageCard.cornerCurve = .continuous
    pageCard.cornerRadius = 4.5
    clip.addSublayer(pageCard)
    pageBar.cornerCurve = .continuous
    pageBar.cornerRadius = 1
    pageCard.addSublayer(pageBar)
    pageCard.addSublayer(pageRule)

    pageEdge.fillColor = nil
    pageEdge.lineWidth = 0.5
    clip.addSublayer(pageEdge)

    let count = spacing == .default ? 4 : 3
    for idx in 0..<count {
      let isActive = idx == Self.activeIndex
      let pill: StillLayer? = isActive ? SetupLayers.quiet(StillLayer()) : nil
      let pillEdge: StillShapeLayer? = isActive ? SetupLayers.quiet(StillShapeLayer()) : nil
      if let pill {
        pill.cornerCurve = .continuous
        clip.addSublayer(pill)
      }
      if let pillEdge {
        pillEdge.fillColor = nil
        pillEdge.lineWidth = 0.5
        clip.addSublayer(pillEdge)
      }
      let icon = SetupLayers.quiet(StillLayer())
      icon.cornerCurve = .continuous
      icon.cornerRadius = 1.5
      clip.addSublayer(icon)
      let title = SetupLayers.quiet(StillLayer())
      title.cornerCurve = .continuous
      title.cornerRadius = 1.25
      clip.addSublayer(title)
      rows.append(RowLayers(pill: pill, pillEdge: pillEdge, icon: icon, title: title))
    }

    edge.fillColor = nil
    edge.lineWidth = 1
    layer?.addSublayer(edge)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  func show(look: ColorSchemeSetting, custom: CustomTheme, accent: NSColor) {
    guard self.look != look || self.custom != custom || self.accent != accent else { return }
    self.look = look
    self.custom = custom
    self.accent = accent
    needsLayout = true
  }

  override func layout() {
    super.layout()
    guard bounds.width > 0, bounds.height > 0 else { return }
    let windowDark = ColorMath.isDark(effectiveAppearance)
    let dark: Bool
    switch look {
    case .light: dark = false
    case .dark: dark = true
    case .system, .magic: dark = windowDark
    case .custom: dark = custom.appearance == .auto ? windowDark : custom.appearance == .dark
    }
    let faceAppearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let radius = 6 * bounds.width / 130
    let shape = Shapes.continuous(bounds, radius: radius)

    frameShadow.frame = bounds
    frameShadow.shadowPath = shape
    clip.frame = bounds
    clip.cornerRadius = radius

    for part in [base, gradient, grain, tint] { part.frame = clip.bounds }
    if look == .custom {
      base.isHidden = true
      gradient.isHidden = false
      let colors = (custom.frameGradient(dark: dark) ?? [custom.frameColor(dark: dark)]).map { NSColor.theme($0).cgColor }
      gradient.colors = colors.count > 1 ? colors : colors + colors
      if custom.grain > 0 {
        grain.isHidden = false
        let key = "\(Int(bounds.width.rounded()))x\(Int(bounds.height.rounded()))@\(scale)"
        if grainKey != key {
          grainKey = key
          grain.contents = SettingsLookPictures.tiledGrain(size: bounds.size, scale: scale)
          grain.contentsScale = scale
        }
        grain.opacity = Float(custom.grainOpacity)
      } else {
        grain.isHidden = true
      }
      tint.isHidden = true
    } else {
      base.isHidden = false
      gradient.isHidden = true
      grain.isHidden = true
      base.backgroundColor = NSColor(white: dark ? 0.15 : 0.95, alpha: 1).cgColor
      if look == .magic {
        tint.isHidden = false
        tint.backgroundColor = SetupLookThumbnail.defaultMagicTint.opacity(dark ? 0.3 : 0.26).cgColor(in: faceAppearance)
      } else {
        tint.isHidden = true
      }
    }

    // Peeking web page card on the right edge so the zoomed-in rows read immediately as Dew's sidebar.
    let pageRect = CGRect(x: bounds.width - 24, y: 4, width: 32, height: max(0, bounds.height - 8))
    pageShadow.frame = pageRect
    pageShadow.shadowPath = Shapes.continuous(CGRect(origin: .zero, size: pageRect.size), radius: 4.5)
    pageShadow.shadowOpacity = dark ? 0.22 : 0.08
    pageCard.frame = pageRect
    pageCard.backgroundColor = NSColor(white: dark ? 0.22 : 1.0, alpha: 1).cgColor
    pageBar.frame = CGRect(x: 5, y: 3.5, width: 12, height: 2)
    pageBar.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.11)).cgColor
    pageRule.frame = CGRect(x: 4, y: 8.5, width: 20, height: 0.5)
    pageRule.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.06)).cgColor
    pageEdge.frame = pageRect
    pageEdge.path = SetupLayers.border(CGRect(origin: .zero, size: pageRect.size), radius: 4.5, lineWidth: 0.5)
    pageEdge.strokeColor = (dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.08)).cgColor

    // Sidebar rows: identical 5 × 5 pt favicon and 2.5 pt title bar in both cards, contrasting 4 compact rows
    // (9 pt pill, 11.5 pt pitch) against 3 spacious rows (13 pt pill, 16.5 pt pitch).
    let rowX: CGFloat = 6
    let rowWidth = max(0, pageRect.minX - rowX - 6)
    let rowHeight: CGFloat = spacing == .default ? 9 : 13
    let gap: CGFloat = spacing == .default ? 2.5 : 3.5
    let pillRadius: CGFloat = spacing == .default ? 3 : 4
    let totalHeight = CGFloat(rows.count) * rowHeight + CGFloat(max(0, rows.count - 1)) * gap
    let startY = ((bounds.height - totalHeight) / 2 * 2).rounded() / 2
    let iconSize: CGFloat = 5
    let barHeight: CGFloat = 2.5

    let activeFill = accent.opacity(dark ? 0.28 : 0.16).cgColor(in: faceAppearance)
    let activeBorder = accent.opacity(dark ? 0.45 : 0.30).cgColor(in: faceAppearance)
    let activeIcon = accent.opacity(dark ? 0.92 : 0.88).cgColor(in: faceAppearance)
    let mutedIcon = (dark ? NSColor.white.withAlphaComponent(0.24) : NSColor.black.withAlphaComponent(0.17)).cgColor
    let activeTitle = (dark ? NSColor.white.withAlphaComponent(0.88) : NSColor.black.withAlphaComponent(0.76)).cgColor
    let mutedTitle = (dark ? NSColor.white.withAlphaComponent(0.36) : NSColor.black.withAlphaComponent(0.28)).cgColor

    for (idx, row) in rows.enumerated() {
      let y = startY + CGFloat(idx) * (rowHeight + gap)
      let rowFrame = CGRect(x: rowX, y: y, width: rowWidth, height: rowHeight)
      let isActive = idx == Self.activeIndex
      if let pill = row.pill {
        pill.frame = rowFrame
        pill.cornerRadius = pillRadius
        pill.backgroundColor = activeFill
      }
      if let pillEdge = row.pillEdge {
        pillEdge.frame = rowFrame
        pillEdge.path = SetupLayers.border(CGRect(origin: .zero, size: rowFrame.size), radius: pillRadius, lineWidth: 0.5)
        pillEdge.strokeColor = activeBorder
      }
      let iconX = rowFrame.minX + 4.5
      let iconY = rowFrame.midY - iconSize / 2
      row.icon.frame = CGRect(x: iconX, y: iconY, width: iconSize, height: iconSize)
      row.icon.backgroundColor = isActive ? activeIcon : mutedIcon
      let titleX = iconX + iconSize + 4
      let maxTitle = max(0, rowFrame.maxX - titleX - 4.5)
      let titleWidth = min(Self.titleWidths[idx % Self.titleWidths.count], maxTitle)
      row.title.frame = CGRect(x: titleX, y: rowFrame.midY - barHeight / 2, width: titleWidth, height: barHeight)
      row.title.backgroundColor = isActive ? activeTitle : mutedTitle
    }

    edge.frame = bounds
    edge.path = SetupLayers.border(bounds, radius: radius, lineWidth: 1)
    edge.strokeColor = (dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.10)).cgColor
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }
}

// MARK: - Homepage Background Row

/// Appearance's Homepage background row: matches Theme, App icon, Sidebar position, and Sidebar spacing using
/// `SettingsChoiceTile` cards (`Default` vs `Custom`) and standard `SettingsButton` controls (`Upload…`/`Change…`, `Remove`).
@MainActor
final class HomepageBackgroundRow: NSView, ListRow {
  private let app: AppState
  private let text = SettingsRowText(title: "Homepage background", subtitle: "Shown on new pages and empty workspaces.")
  private let defaultPicture = HomepageBackgroundPreview(isCustom: false)
  private let customPicture = HomepageBackgroundPreview(isCustom: true)
  private var defaultTile: SettingsChoiceTile!
  private var customTile: SettingsChoiceTile!
  private var uploadButton: StandardButton!
  private var removeButton: StandardButton!
  private var observation: StateObservation?
  private var shown = Shown()

  private struct Shown: Equatable {
    var usesCustom = false
    var filename: String?
    var displayName: String?
    var dark = false
    var colors = SettingsChoiceColors()
  }

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(text)

    defaultTile = SettingsChoiceTile(
      app: app,
      picture: defaultPicture,
      pictureHeight: Self.pictureHeight,
      title: "Default",
      detail: "Changes daily"
    ) { [weak self] in
      self?.app.preferences.usesCustomHomepageBackground = false
    }
    defaultTile.setAccessibilityLabel("Default homepage background")
    defaultTile.setAccessibilityIdentifier("preferences.homepageBackground.default")
    ViewAnchors.tag(defaultTile, "preferences.homepageBackground.default")
    addSubview(defaultTile)

    customTile = SettingsChoiceTile(
      app: app,
      picture: customPicture,
      pictureHeight: Self.pictureHeight,
      title: "Custom",
      detail: "Upload an image"
    ) { [weak self] in
      guard let self else { return }
      if self.hasActiveCustomImage {
        self.app.preferences.usesCustomHomepageBackground = true
      } else {
        self.chooseImage()
      }
    }
    customTile.setAccessibilityLabel("Custom homepage background")
    customTile.setAccessibilityIdentifier("preferences.homepageBackground.custom")
    ViewAnchors.tag(customTile, "preferences.homepageBackground.custom")
    addSubview(customTile)

    uploadButton = SettingsButton.make(app: app, title: "Upload…", prominent: false, id: "homepageBackground.upload") { [weak self] in
      self?.chooseImage()
    }
    removeButton = SettingsButton.make(app: app, title: "Remove", prominent: false, id: "homepageBackground.remove") { [weak self] in
      self?.removeImage()
    }
    addSubview(uploadButton)
    addSubview(removeButton)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private static let tileWidth: CGFloat = max(ThemePickerRow.tileWidth, 148)
  /// Exact 130 × 69 card picture aspect ratio matching `ThemePickerRow` and `SidebarPlacementPickerRow`.
  private static var pictureHeight: CGFloat { (tileWidth - 2 * ThemePickerRow.tilePadding) * 69 / 130 }

  private var hasActiveCustomImage: Bool {
    guard let filename = app.preferences.customHomepageBackgroundFile else { return false }
    let artName = HomepageBackgroundStore.artName(for: filename)
    return BackdropArt.named(artName) != nil || HomepageBackgroundStore.activate(filename: filename, in: app.dataDirectory) != nil
  }

  private func chooseImage() {
    let panel = NSOpenPanel()
    panel.title = "Choose homepage background"
    panel.prompt = "Choose"
    panel.allowedContentTypes = [.image]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
      MainActor.assumeIsolated {
        guard let self, response == .OK, let url = panel.url else { return }
        self.installImage(from: url)
      }
    }
    if let window {
      panel.beginSheetModal(for: window, completionHandler: handler)
    } else {
      panel.begin(completionHandler: handler)
    }
  }

  private func installImage(from url: URL) {
    do {
      let installed = try HomepageBackgroundStore.install(
        from: url,
        in: app.dataDirectory,
        replacing: app.preferences.customHomepageBackgroundFile
      )
      app.preferences.customHomepageBackgroundFile = installed.filename
      app.preferences.customHomepageBackgroundName = installed.displayName
      app.preferences.usesCustomHomepageBackground = true
      apply()
    } catch {
      app.toasts.post(Toast(
        title: "Couldn't set background",
        text: error.localizedDescription,
        icon: "exclamationmark.triangle.fill"
      ))
    }
  }

  private func removeImage() {
    let old = app.preferences.customHomepageBackgroundFile
    app.preferences.usesCustomHomepageBackground = false
    app.preferences.customHomepageBackgroundFile = nil
    app.preferences.customHomepageBackgroundName = nil
    HomepageBackgroundStore.remove(filename: old, in: app.dataDirectory)
    apply()
  }

  private func updateButtonTitle(_ title: String) {
    guard let label = uploadButton.content.subviews.first as? NSTextField, label.stringValue != title else { return }
    label.stringValue = title
    uploadButton.setAccessibilityLabel(title)
    needsLayout = true
  }

  private func read() -> Shown {
    let dark = switch app.palette.setting {
    case .light: false
    case .dark: true
    case .system, .magic: app.palette.systemIsDark
    case .custom: app.palette.customTheme.appearance.isDark(systemIsDark: app.palette.systemIsDark)
    }
    return Shown(
      usesCustom: app.preferences.usesCustomHomepageBackground,
      filename: app.preferences.customHomepageBackgroundFile,
      displayName: app.preferences.customHomepageBackgroundName,
      dark: dark,
      colors: SettingsChoiceColors(app: app)
    )
  }

  private func apply() {
    let next = read()
    shown = next
    let customArt: BackdropArt? = next.filename.flatMap {
      let name = HomepageBackgroundStore.artName(for: $0)
      return BackdropArt.named(name)
        ?? HomepageBackgroundStore.activate(filename: $0, in: app.dataDirectory).flatMap(BackdropArt.named)
    }
    let hasCustom = customArt != nil
    defaultPicture.art = NewPageBackdrop.pick(on: NewPageLook.pinnedDate ?? Date()).look(dark: next.dark).picture
    defaultPicture.dark = next.dark
    customPicture.art = customArt
    customPicture.dark = next.dark
    customPicture.accent = next.colors.accent

    defaultTile.on = !(next.usesCustom && hasCustom)
    defaultTile.colors = next.colors
    customTile.on = next.usesCustom && hasCustom
    customTile.colors = next.colors
    customTile.setDetail(hasCustom ? (next.displayName ?? "Custom image") : "Upload an image")

    updateButtonTitle(hasCustom ? "Change…" : "Upload…")
    removeButton.isHidden = !hasCustom
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      observation?.cancel()
      observation = nil
      return
    }
    guard observation == nil else { return }
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in
      self?.apply()
    })
    apply()
  }

  func height(width: CGFloat) -> CGFloat {
    let textWidth = max(120, width - 28 - 200)
    let headerHeight = max(text.height(width: textWidth), SettingsButton.size(uploadButton).height)
    return max(40, 10 + headerHeight + 12 + max(defaultTile.height, customTile.height) + 10)
  }

  override func layout() {
    super.layout()
    let uploadSize = SettingsButton.size(uploadButton)
    let removeSize = SettingsButton.size(removeButton)
    let trailingButtonsWidth = uploadSize.width + (removeButton.isHidden ? 0 : 8 + removeSize.width)
    let textWidth = max(0, bounds.width - 28 - trailingButtonsWidth - 12)
    let th = text.height(width: textWidth)
    let headerHeight = max(th, uploadSize.height)
    text.frame = CGRect(x: 14, y: 10 + (headerHeight - th) / 2, width: textWidth, height: th)

    let uploadX = max(14, bounds.width - 14 - uploadSize.width)
    let buttonY = 10 + (headerHeight - uploadSize.height) / 2
    SettingsButton.place(uploadButton, at: CGPoint(x: uploadX, y: buttonY))
    if !removeButton.isHidden {
      SettingsButton.place(removeButton, at: CGPoint(x: uploadX - 8 - removeSize.width, y: buttonY))
    }

    let y = 10 + headerHeight + 12
    let gap = ThemePickerRow.gap(width: bounds.width, count: ThemePickerRow.looks.count)
    let tileW = Self.tileWidth
    defaultTile.frame = CGRect(x: 14, y: y, width: tileW, height: defaultTile.height)
    customTile.frame = CGRect(x: 14 + tileW + gap, y: y, width: tileW, height: customTile.height)
  }
}

/// Thumbnail preview for `HomepageBackgroundRow` matching `SettingsChoiceTile`'s picture slot (rounded continuous rect,
/// crisp nearest-neighbor for dithered built-ins, smooth high-quality aspect-fill for uploaded photos, subtle empty slot).
@MainActor
private final class HomepageBackgroundPreview: NSView {
  let isCustom: Bool
  var art: BackdropArt? { didSet { if art !== oldValue { needsDisplay = true } } }
  var dark = false { didSet { if dark != oldValue { needsDisplay = true } } }
  var accent = NSColor.controlAccentColor { didSet { if accent != oldValue { needsDisplay = true } } }

  init(isCustom: Bool) {
    self.isCustom = isCustom
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    layer?.cornerCurve = .continuous
    layer?.cornerRadius = 6
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    guard let cg = NSGraphicsContext.current?.cgContext, bounds.width > 0, bounds.height > 0 else { return }
    let clipPath = Shapes.continuous(bounds, radius: 6)
    cg.saveGState()
    cg.addPath(clipPath)
    cg.clip()

    if let art {
      let image = art.image
      let fill = max(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
      let drawn = CGSize(width: CGFloat(image.width) * fill, height: CGFloat(image.height) * fill)
      let dest = CGRect(x: (bounds.width - drawn.width) / 2, y: (bounds.height - drawn.height) / 2,
                        width: drawn.width, height: drawn.height)
      cg.interpolationQuality = art.smoothScaling ? .high : .none
      cg.saveGState()
      cg.translateBy(x: 0, y: bounds.height)
      cg.scaleBy(x: 1, y: -1)
      cg.draw(image, in: dest)
      cg.restoreGState()
    } else if isCustom {
      let fillColor = dark ? NSColor.white.withAlphaComponent(0.06) : NSColor.black.withAlphaComponent(0.04)
      cg.setFillColor(fillColor.cgColor)
      cg.fill(bounds)
      if let symbol = SymbolImages.image("photo.badge.plus", pointSize: 18, weight: .medium,
                                         color: .secondaryLabelColor, appearance: effectiveAppearance,
                                         scale: window?.backingScaleFactor ?? 2) {
        let size = symbol.size
        let rect = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                          width: size.width, height: size.height)
        cg.saveGState()
        cg.translateBy(x: 0, y: bounds.height)
        cg.scaleBy(x: 1, y: -1)
        cg.draw(symbol.image, in: rect)
        cg.restoreGState()
      }
    }
    cg.restoreGState()

    cg.saveGState()
    cg.addPath(Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 5.5))
    cg.setLineWidth(1)
    let stroke = (dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.10)).cgColor
    cg.setStrokeColor(stroke)
    cg.strokePath()
    cg.restoreGState()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}
