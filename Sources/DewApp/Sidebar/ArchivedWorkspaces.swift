import AppKit
import CoreImage
import DewCore

/// "Archived Workspaces" (Modals/Screens/ArchivedWorkspacesModalView.swift's `ArchivedWorkspacesModalView`, its cards and
/// placeholders, in AppKit), 840 pt wide: the header (the tray in the accent and "Archived Workspaces", title bold, centered;
/// "‹ All workspaces" at its left, back to the Workspaces sheet; "Delete all" at its right while there are any: both the
/// canonical button on the raised key, design rules K1, K7 and G14), "Nice place you got, …" in secondary, then a horizontal strip of
/// 300 × 500 cards, 20 apart, 45 pt in, newest first, padded with placeholders to three; the cards fade out at the sides
/// (a mask). No archived ones: the strip blurred (2 pt) and "Looks like you have no archived workspaces!" over it. On the
/// panel glass (r18, rim 1 pt in) with the panel outline.
@MainActor
final class ArchivedWorkspaces: NSView {
  static let cardWidth: CGFloat = 300
  static let cardHeight: CGFloat = 500
  static var buttonHeight: CGFloat { DewType.height(36) }
  static let archiveButtonWidth: CGFloat = 170
  static let width: CGFloat = 840

  private let env: CommandEnvironment
  private let app: AppState
  private let glass: PanelGlass
  private let outline = StillShapeLayer()
  private let trayIcon = StillLayer()
  private let title = Label(labelWithString: "Archived Workspaces")
  private let subtitle = Label(labelWithString: "Nice place you got, want to revive an old workspace?")
  /// "Delete all": the quiet delete (design rule K7's `.surpriseDanger`: the cancel role's gray and quiet ink at rest, the
  /// destructive color under the pointer), the trash before its words, on the raised key (design rule G14).
  private lazy var deleteAll = PromptCard.ActionButton(app: app, raised: true, spec: PromptCard.Button(
    title: "Delete all", role: .surpriseDanger, testID: "archivedWorkspaces.deleteAll", shortcutEnabled: false, symbol: "trash",
    action: { [weak self] in
      guard let self else { return }
      self.env.modals.present(.deleteWorkspace(.multiple(workspacesCount: self.archived.count)))
    }))
  /// "‹ All workspaces", back to the Workspaces sheet (`WorkspaceOverviewModalView`), which has the way here: the quiet
  /// partner (design rule K7's `.cancelAction`, no esc on it: Esc isn't its key here), the chevron before its words, on
  /// the raised key (design rule G14).
  private lazy var allWorkspaces = PromptCard.ActionButton(app: app, raised: true, spec: PromptCard.Button(
    title: "All workspaces", role: .cancelAction, testID: "archivedWorkspaces.allWorkspaces", shortcutEnabled: false,
    symbol: "chevron.left", action: { [weak self] in self?.env.modals.present(.workspaceOverview) }))
  private let scroll = NSScrollView()
  private let strip = Flipped()
  private let stripHost = Flipped()
  private let fadeMask = StillGradientLayer()
  private let empty = Label(labelWithString: "Looks like you have no archived workspaces!")
  private let emptyHint = Label(labelWithString: "Right-click > Archive")
  private var cards: [NSView] = []
  /// The card under the pointer, by its workspace: read again on each scroll sideways, on a card's enter or exit and
  /// once the cards are made again (`ScrollHover`). A card lifts and crossfades as it gets or loses it
  /// (`ArchivedWorkspaceCard.setHovered`).
  private lazy var hover: ScrollHover<UUID> = ScrollHover(scroll, row: { [weak self] sample in
    sample.row(in: self?.cards.compactMap { $0 as? ArchivedWorkspaceCard } ?? [])?.workspaceID
  }, changed: { [weak self] old, new in
    for case let card as ArchivedWorkspaceCard in self?.cards ?? [] where card.workspaceID == old || card.workspaceID == new {
      card.setHovered(card.workspaceID == new)
    }
  })
  private var observation: StateObservation?
  /// The archived workspaces (newest first) and the theme as `observation` last read them: layout and the cards draw
  /// these, never the context or the palette.
  private var archived: [WorkspaceSummary] = []
  private var colors = PaletteColors()

  private struct Read: Equatable {
    var archived: [WorkspaceSummary]
    var colors: PaletteColors

    @MainActor init(env: CommandEnvironment, app: AppState) {
      archived = env.context.archivedWorkspaces.sorted { ($0.archivedAt ?? .distantPast) > ($1.archivedAt ?? .distantPast) }
      colors = PaletteColors(app.palette)
    }
  }

  init(env: CommandEnvironment, app: AppState) {
    self.env = env
    self.app = app
    glass = PanelGlass(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    glass.cornerRadius = 18
    glass.rimInset = 1
    addSubview(glass)
    trayIcon.actions = ["contents": NSNull(), "frame": NSNull()]
    layer?.addSublayer(trayIcon)
    // Over the glass view (AppKit orders subviews' layers above layers added to the view itself).
    trayIcon.zPosition = 10
    DewType.track(title, 22, weight: .bold)
    DewType.track(subtitle, 13)
    subtitle.textColor = .secondaryLabelColor
    for label in [title, subtitle] { label.isSelectable = false; addSubview(label) }
    addSubview(deleteAll)
    addSubview(allWorkspaces)
    scroll.drawsBackground = false
    scroll.hasHorizontalScroller = false
    scroll.hasVerticalScroller = false
    scroll.horizontalScrollElasticity = .allowed
    scroll.verticalScrollElasticity = .none
    scroll.documentView = strip
    stripHost.wantsLayer = true
    stripHost.addSubview(scroll)
    addSubview(stripHost)
    DewType.track(empty, 13, weight: .bold)
    DewType.track(emptyHint, 13)
    emptyHint.textColor = .secondaryLabelColor
    for label in [empty, emptyHint] { label.isSelectable = false; addSubview(label) }
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    outline.actions = ["path": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(outline)
    setAccessibilityIdentifier("modal.archivedWorkspaces")
    _ = hover
    take(Read(env: env, app: app))
    observation = StateObservation(value: { [weak self] in self.map { Read(env: $0.env, app: $0.app) } }, changed: { [weak self] _ in
      guard let self else { return }
      self.take(Read(env: self.env, app: self.app))
    })
  }

  private func take(_ read: Read) {
    archived = read.archived
    colors = read.colors
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func rebuild() {
    for card in cards { card.removeFromSuperview() }
    // The new cards are at rest: the hover is read again once they're laid out.
    hover.forget()
    cards = archived.map { summary in
      let card = ArchivedWorkspaceCard(env: env, app: app, workspace: summary, colors: colors)
      card.pointerCrossed = { [weak self] in self?.hover.sync() }
      return card as NSView
    }
    // None archived: the placeholders blurred (2 pt), each its own picture drawn once (no filter on the strip).
    let blurred = archived.isEmpty
    cards += (0..<max(0, 3 - cards.count)).map { _ in ArchivedWorkspacePlaceholder(background: colors.background, blurred: blurred) as NSView }
    cards.forEach(strip.addSubview)
    deleteAll.isHidden = archived.isEmpty
    needsLayout = true
    hover.syncSoon()
  }

  override var fittingSize: NSSize {
    // 35 + the header (title, 28) + 5 + the subtitle and its 10 + 5 + the strip (540) + 35.
    NSSize(width: Self.width, height: 35 + max(28, ceil(allWorkspaces.fittingSize.height)) + 5 + 16 + 10 + 5 + 540 + 35)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    glass.frame = bounds
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 17.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    var y: CGFloat = 35
    // The header: the tray and the title together, centered; Delete all at the right, 35 pt in. The row is as tall as
    // its tallest piece: All workspaces' button when it's taller than the title's 28 pt (the content sat 4 px high and
    // the title 2).
    let backSize = allWorkspaces.fittingSize
    let row = max(28, ceil(backSize.height))
    let ts = title.intrinsicContentSize
    var iconWidth: CGFloat = 0
    if let image = SymbolImages.image("tray.full.fill", pointSize: 22, weight: .bold, color: colors.accent, appearance: appearance, scale: scale) {
      image.apply(to: trayIcon)
      iconWidth = image.size.width
      let x = (bounds.width - (iconWidth + 8 + ts.width - 4)) / 2
      trayIcon.frame = CGRect(x: x, y: y + (row - image.size.height) / 2, width: image.size.width, height: image.size.height)
    }
    let titleX = (bounds.width - (iconWidth + 8 + ts.width - 4)) / 2 + iconWidth + 8 - 2
    title.frame = CGRect(x: titleX, y: y + (row - ts.height) / 2, width: ts.width, height: ts.height)
    let ds = deleteAll.fittingSize
    deleteAll.frame = CGRect(x: bounds.width - 35 - ds.width, y: y + (row - ds.height) / 2, width: ds.width, height: ds.height)
    allWorkspaces.frame = CGRect(x: 35, y: y + (row - backSize.height) / 2, width: backSize.width, height: backSize.height)
    y += row + 5
    let ss = subtitle.intrinsicContentSize
    subtitle.frame = CGRect(x: (bounds.width - ss.width) / 2, y: y, width: ss.width, height: ss.height)
    y += ss.height + 10 + 5
    // The strip.
    let stripFrame = CGRect(x: 0, y: y, width: bounds.width, height: 540)
    stripHost.frame = stripFrame
    scroll.frame = stripHost.bounds
    let contentWidth = 45 * 2 + CGFloat(cards.count) * Self.cardWidth + CGFloat(max(0, cards.count - 1)) * 20
    strip.frame = CGRect(x: 0, y: 0, width: max(contentWidth, stripFrame.width), height: stripFrame.height)
    for (index, card) in cards.enumerated() {
      let h = (card as? ArchivedWorkspaceCard)?.totalHeight ?? ArchivedWorkspacePlaceholder.totalHeight
      card.frame = CGRect(x: 45 + CGFloat(index) * (Self.cardWidth + 20), y: (stripFrame.height - h) / 2, width: Self.cardWidth, height: h)
    }
    // Faded at the sides: a mask on the glass.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fadeMask.frame = stripHost.bounds
    fadeMask.startPoint = CGPoint(x: 0, y: 0.5)
    fadeMask.endPoint = CGPoint(x: 1, y: 0.5)
    let edge = Double(45 / max(1, stripFrame.width))
    fadeMask.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
    fadeMask.locations = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
    stripHost.layer?.mask = fadeMask
    CATransaction.commit()
    // None archived: the placeholders blurred (their own pictures, `ArchivedWorkspacePlaceholder`) and the note over them.
    let none = archived.isEmpty
    empty.isHidden = !none
    emptyHint.isHidden = !none
    if none {
      let es = empty.intrinsicContentSize, hs = emptyHint.intrinsicContentSize
      let block = es.height + 5 + hs.height
      let top = stripFrame.midY - block / 2
      empty.frame = CGRect(x: (bounds.width - es.width) / 2, y: top, width: es.width, height: es.height)
      emptyHint.frame = CGRect(x: (bounds.width - hs.width) / 2, y: top + es.height + 5, width: hs.width, height: hs.height)
    }
  }

  final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }
}

/// An archived workspace's card: "archived 3 days ago" over it (caption medium, secondary at 50 %; none for an
/// incognito one), then the card, 20 pt in: its title (title 2 medium, primary at 80 %, struck through while the trash
/// is hovered) and its icon on a 28 pt chip (the accent's complement at 15 %, r10); its pages (Main, then Side, each
/// with its label when both are there), 36 pt rows of the icon and the title (secondary at 80 %), a sub-page 14 pt in,
/// a pin for a pinned one, under a 40 pt fade of the card's color; Revive (the accent desaturated, the accent
/// hovered, its word coming in after a second on the card) and the trash (the quiet delete, `TrashButton`). At
/// rest what's on the card is at 70 % and nearly gray (saturation 0.2) over the card's color, all of it 2 % darker;
/// hovered it lifts 2 pt with a soft shadow, at full color and opacity, the 2 % back while Revive is hovered. No Core
/// Image filter on a layer: at rest a picture of what's on the card, grayed and darkened once per look (`bakeRest`),
/// shows instead of it; hovered the live card shows, the two crossfading on the hover's spring (the crossfade stands in
/// for the saturation and opacity in between), and the card's color takes the 2 %.
@MainActor
final class ArchivedWorkspaceCard: NSView {
  private let env: CommandEnvironment
  private let app: AppState
  private let workspace: WorkspaceSummary
  private let when = Label(labelWithString: "")
  private let clock = StillLayer()
  /// Top-down, as its layout is: the card's color (2 % darker but while Revive is hovered), clipped r15.
  private let card = Flipped()
  /// What's on the card, live: shown while hovered (opacity 1), hidden at rest (0) where `rest` shows it.
  private let content = Flipped()
  /// `content` as the card shows it at rest (saturation 0.2, brightness −0.02), drawn once per look, at 70 %.
  private let rest = StillLayer()
  /// The rest picture's next drawing (after a layout, or once a hover's gone and its motions have settled).
  private var restDue: DispatchWorkItem?
  private var reviveHovered = false
  /// The live card shows (from a hover until the rest picture is drawn again): its fade then takes the card's 2 %
  /// itself, as no picture darkens it.
  private var liveShown = false
  private let title = Label(labelWithString: "")
  private var titleStruck = false
  private let iconChip = StillLayer()
  private let icon = StillLayer()
  private let list = NSScrollView()
  private let rows = Flipped()
  private var rowViews: [NSView] = []
  private let fade = StillGradientLayer()
  private let border = StillShapeLayer()
  private let revive = ReviveButton()
  private let trash = TrashButton()
  private var hovering = false
  private var tracking: NSTrackingArea?
  /// The pointer came onto or off the card: the sheet reads the hover again from where it is (`ArchivedWorkspaces.hover`),
  /// which sets it here. With none the card sets its own.
  var pointerCrossed: (() -> Void)?
  /// The archived workspace it shows: its key in the sheet's hover.
  var workspaceID: UUID { workspace.id }
  /// The theme as the sheet read it, and the command bar's image cache: layout draws these.
  private let colors: PaletteColors
  private let cache: CommandImageCache?

  /// The "archived …" line above the card and its 5 pt.
  private var headHeight: CGFloat { workspace.archivedAt != nil && !workspace.isPrivate ? 16 + 5 : 0 }
  var totalHeight: CGFloat { headHeight + ArchivedWorkspaces.cardHeight }

  init(env: CommandEnvironment, app: AppState, workspace: WorkspaceSummary, colors: PaletteColors) {
    self.env = env
    self.app = app
    self.workspace = workspace
    self.colors = colors
    cache = app.commandSystem?.imageCache
    super.init(frame: .zero)
    wantsLayer = true
    clock.actions = ["contents": NSNull(), "frame": NSNull()]
    layer?.addSublayer(clock)
    DewType.track(when, 10, weight: .medium)
    when.textColor = NSColor.secondaryLabelColor.opacity(0.5)
    addSubview(when)
    // An incognito workspace keeps no times (`SessionStore.record(for:)`): no "archived …" for it.
    if let archivedAt = workspace.archivedAt, !workspace.isPrivate {
      when.stringValue = "archived " + RelativeTime.full(archivedAt)
    } else {
      when.isHidden = true
      clock.isHidden = true
    }
    card.wantsLayer = true
    card.layer?.cornerRadius = 15
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    card.layer?.actions = ["backgroundColor": NSNull()]
    addSubview(card)
    content.wantsLayer = true
    // Until the first rest picture is drawn, the live card at 70 %.
    content.layer?.opacity = 0.7
    card.addSubview(content)
    rest.opacity = 0
    rest.contentsGravity = .resize
    rest.actions = ["contents": NSNull(), "frame": NSNull(), "opacity": NSNull()]
    // Over `content` (AppKit orders subviews' layers above layers added to the view itself).
    rest.zPosition = 10
    card.layer?.addSublayer(rest)
    title.lineBreakMode = .byTruncatingTail
    title.wantsLayer = true
    setTitle(struck: false)
    content.addSubview(title)
    iconChip.cornerRadius = 10
    iconChip.cornerCurve = .continuous
    for l in [iconChip, icon] { l.actions = ["contents": NSNull(), "frame": NSNull(), "backgroundColor": NSNull()]; content.layer?.addSublayer(l) }
    list.drawsBackground = false
    list.hasVerticalScroller = true
    list.autohidesScrollers = true
    list.scrollerStyle = .overlay
    list.documentView = rows
    content.addSubview(list)
    fade.actions = ["frame": NSNull(), "colors": NSNull()]
    content.layer?.addSublayer(fade)
    revive.setColors(accent: colors.accent, ink: colors.background)
    revive.action = { [weak self] in
      guard let self else { return }
      self.env.context.unarchiveWorkspace(self.workspace.id)
    }
    revive.onHoverChange = { [weak self] on in
      self?.reviveHoverChanged(on)
      self?.needsLayout = true
    }
    revive.setAccessibilityLabel("Revive \(workspace.title)")
    trash.colors = colors
    trash.action = { [weak self] in
      guard let self else { return }
      self.env.modals.present(.deleteWorkspace(.single(workspaceID: self.workspace.id)))
    }
    trash.onHoverChange = { [weak self] _ in self?.trashHoverChanged() }
    trash.setAccessibilityLabel("Delete \(workspace.title)")
    content.addSubview(revive)
    content.addSubview(trash)
    border.fillColor = nil
    border.lineWidth = 0.5
    border.actions = ["path": NSNull(), "strokeColor": NSNull(), "frame": NSNull()]
    layer?.addSublayer(border)
    buildRows()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func buildRows() {
    let tabs = env.context.tabs(inWorkspace: workspace.id)
    let side = tabs.filter(\.isInSideView)
    let main = tabs.filter { !$0.isInSideView }
    var views: [NSView] = []
    if !side.isEmpty && !main.isEmpty { views.append(SectionLabel(title: "Main", icon: nil, color: colors.accent)) }
    views += main.map { PageRow(tab: $0, cache: cache) }
    if !side.isEmpty {
      views.append(SectionLabel(title: "Side", icon: "rectangle.righthalf.inset.fill", color: colors.accentAlt))
      views += side.map { PageRow(tab: $0, cache: cache) }
    }
    rowViews = views
    views.forEach(rows.addSubview)
  }

  /// The title: title 2 medium, primary at 80 %, struck through in secondary at 70 % while the trash is hovered.
  private func setTitle(struck: Bool) {
    titleStruck = struck
    Self.setStruck(title, workspace.title, font: DewType.font(17, weight: .medium), color: NSColor.labelColor.opacity(0.8),
                   struck: struck, strikeColor: NSColor.secondaryLabelColor.opacity(0.7))
  }

  /// Struck through in `strikeColor`: the line is the words' own, drawn with them at once, and the words keep their
  /// opacity (no line growing in after a wait, no fade).
  static func setStruck(_ label: Label, _ text: String, font: NSFont, color: NSColor, struck: Bool, strikeColor: NSColor) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = .byTruncatingTail
    var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    if struck {
      attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
      attributes[.strikethroughColor] = strikeColor
    }
    label.attributedStringValue = NSAttributedString(string: text, attributes: attributes)
  }

  private func trashHoverChanged() {
    let struck = trash.hovering
    for row in rowViews { (row as? PageRow)?.struck = struck }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let background = colors.background
    // The head.
    if !when.isHidden {
      var x: CGFloat = 0
      if let image = SymbolImages.image("clock", pointSize: 10, weight: .semibold, color: NSColor.secondaryLabelColor.opacity(0.5), appearance: appearance, scale: scale) {
        image.apply(to: clock)
        clock.frame = CGRect(x: 0, y: (16 - image.size.height) / 2, width: image.size.width, height: image.size.height)
        x = image.size.width + 4
      }
      let s = when.intrinsicContentSize
      when.frame = CGRect(x: x - 2, y: (16 - s.height) / 2, width: s.width, height: s.height)
    }
    // The card.
    let cardFrame = CGRect(x: 0, y: headHeight, width: bounds.width, height: ArchivedWorkspaces.cardHeight)
    card.frame = cardFrame
    content.frame = card.bounds
    // The card's color isn't grayed, only 2 % darker but while Revive is hovered; unchanged, a Revive fade under way
    // goes on.
    if let l = card.layer {
      LayerMotion.replace(l, "backgroundColor", to: Self.look(background.cgColor(in: appearance), brightness: reviveHovered ? 0 : -0.02),
                              animation: nil)
    }
    rest.frame = card.bounds
    border.frame = bounds
    border.path = Shapes.continuous(cardFrame, radius: 15)
    border.strokeColor = NSColor.secondaryLabelColor.opacity(0.2).cgColor(in: appearance)
    let inner = card.bounds.insetBy(dx: 20, dy: 20)
    // Title and icon.
    let chip = CGRect(x: inner.maxX - 28, y: inner.minY, width: 28, height: 28)
    iconChip.frame = chip
    iconChip.backgroundColor = NSColor.accentComplement.opacity(0.15).cgColor(in: appearance)
    if let drawn = IconGlyph.draw(workspace.iconSpec, .init(color: nil, fontSize: 15, weight: .medium, size: 18, height: 18),
                                      cache: cache, offline: workspace.isPrivate, appearance: appearance, scale: scale) {
      drawn.apply(to: icon)
      icon.contentsScale = scale
      icon.frame = drawn.frame.offsetBy(dx: chip.midX - 9, dy: chip.midY - 9)
    }
    let ts = title.intrinsicContentSize
    title.frame = CGRect(x: inner.minX - 2, y: chip.midY - ts.height / 2, width: min(ts.width, chip.minX - 2 - inner.minX + 4), height: ts.height)
    if titleStruck != trash.hovering { setTitle(struck: trash.hovering) }
    // The pages, under the header's 10 + 5 pt, above the buttons' 10.
    let buttonsTop = inner.maxY - ArchivedWorkspaces.buttonHeight
    let listFrame = CGRect(x: inner.minX + 2, y: chip.maxY + 5 + 10, width: inner.width - 4, height: max(0, buttonsTop - 10 - (chip.maxY + 15)))
    list.frame = listFrame
    var y: CGFloat = 0
    for row in rowViews {
      let h: CGFloat = DewType.height(row is SectionLabel ? 22 : 36)
      row.frame = CGRect(x: 0, y: y, width: listFrame.width, height: h)
      y += h + 5
    }
    rows.frame = CGRect(x: 0, y: 0, width: listFrame.width, height: max(listFrame.height, y))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fade.frame = CGRect(x: listFrame.minX - 2, y: listFrame.maxY - 40, width: listFrame.width + 4, height: 40)
    CATransaction.commit()
    LayerMotion.replace(fade, "colors", to: fadeColors(appearance), animation: nil)
    // The buttons: Revive takes the room the trash leaves.
    let trashWidth: CGFloat = 16 + 20
    trash.frame = CGRect(x: inner.maxX - trashWidth, y: buttonsTop, width: trashWidth, height: ArchivedWorkspaces.buttonHeight)
    revive.frame = CGRect(x: inner.minX, y: buttonsTop, width: trash.frame.minX - 8 - inner.minX, height: ArchivedWorkspaces.buttonHeight)
    revive.cardHovered = hovering
    // At rest, the rest picture drawn again for what's laid out now (a hover's own drawing waits for its motions).
    if !hovering, restDue == nil { bakeRestLater(0) }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { needsLayout = true }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  /// The fade's colors: the card's color as the live card shows it (2 % darker but while Revive is hovered), or plain for
  /// the rest picture, which darkens it.
  private func fadeColors(_ appearance: NSAppearance) -> [CGColor] {
    let plain = colors.background.cgColor(in: appearance)
    let end = liveShown ? Self.look(plain, brightness: reviveHovered ? 0 : -0.02) : plain
    return [end.copy(alpha: 0) ?? end, end]
  }

  private func bakeRestLater(_ delay: TimeInterval) {
    restDue?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.restDue = nil
      self?.bakeRest()
    }
    restDue = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  /// Draws `content` as it is now into the rest picture, grayed and darkened as the card is at rest (saturation 0.2,
  /// brightness −0.02: Core Image once, off screen), and shows it instead of the live card while not hovered.
  private func bakeRest() {
    guard window != nil, !hovering, let layer = content.layer, content.bounds.width > 0, content.bounds.height > 0 else { return }
    // Laid out and drawn first, so `render(in:)` draws what the screen would.
    content.layoutSubtreeIfNeeded()
    content.displayIfNeeded()
    let scale = window?.backingScaleFactor ?? 2
    liveShown = false
    LayerMotion.replace(fade, "colors", to: fadeColors(effectiveAppearance), animation: nil)
    // The model tree at full opacity (its 0 at rest is the picture's place), put back before the transaction commits.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let opacity = layer.opacity
    layer.opacity = 1
    let picture = Self.restPicture(layer, size: content.bounds.size, scale: scale)
    layer.opacity = opacity
    CATransaction.commit()
    guard let picture else { return }
    rest.contents = picture
    rest.contentsScale = scale
    LayerMotion.set(layer, "opacity", to: 0, animation: nil)
    LayerMotion.set(rest, "opacity", to: 0.7, animation: nil)
  }

  /// Core Image in sRGB (as the layers composite), for `restPicture`.
  private static let lookContext: CIContext = {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    return CIContext(options: [.workingColorSpace: srgb, .outputColorSpace: srgb])
  }()

  /// `layer` (top-down, `size` points) drawn at `scale`, then saturation 0.2 and brightness −0.02 (the brightness adds
  /// to every channel, so the order doesn't change it).
  static func restPicture(_ layer: CALayer, size: CGSize, scale: CGFloat) -> CGImage? {
    let width = Int((size.width * scale).rounded()), height = Int((size.height * scale).rounded())
    let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard width > 0, height > 0,
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.scaleBy(x: scale, y: scale)
    // The card is flipped: it draws top-down.
    context.translateBy(x: 0, y: size.height)
    context.scaleBy(x: 1, y: -1)
    layer.render(in: context)
    guard let drawn = context.makeImage() else { return nil }
    let out = CIImage(cgImage: drawn).applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.2, kCIInputBrightnessKey: -0.02])
    return lookContext.createCGImage(out, from: CGRect(x: 0, y: 0, width: width, height: height))
  }

  /// `color` through `.saturation(saturation)` then `.brightness(brightness)`, in sRGB as the layers composite (the
  /// luminance kept, the brightness added to each channel), for a fill drawn with no filter.
  static func look(_ color: CGColor, saturation: CGFloat = 1, brightness: CGFloat) -> CGColor {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let c = color.converted(to: srgb, intent: .defaultIntent, options: nil)?.components, c.count >= 4 else { return color }
    let luminance = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
    func channel(_ v: CGFloat) -> CGFloat { min(1, max(0, luminance + saturation * (v - luminance) + brightness)) }
    return CGColor(srgbRed: channel(c[0]), green: channel(c[1]), blue: channel(c[2]), alpha: c[3])
  }

  // The card's own hover: full opacity and color (the live card over the rest picture), lifted 2 pt with a soft shadow
  // (spring), its brightness back while Revive is hovered (slowSmooth).
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look (the sheet's hover, read from the pointer)
  override func mouseEntered(with event: NSEvent) {
    if let pointerCrossed { pointerCrossed() } else { setHovered(true) }
  }
  // Pointer action: none — the hover look (the sheet's hover, read from the pointer)
  override func mouseExited(with event: NSEvent) {
    if let pointerCrossed { pointerCrossed() } else { setHovered(false) }
  }

  /// Hovered or not: lifted, the live card crossfaded in, Revive told (from the sheet's hover, `ArchivedWorkspaces.hover`).
  fileprivate func setHovered(_ on: Bool) {
    hovering = on
    // `.spring()`: response 0.5, damping 0.825.
    let spring = AnimationPolicy.app(.spring(response: 0.5, dampingFraction: 0.825))
    // The live card and the rest picture crossfade (no picture yet: the live card at 70 % at rest).
    let pictured = rest.contents != nil
    if let l = content.layer { LayerMotion.set(l, "opacity", to: on ? 1 : (pictured ? 0 : 0.7), animation: spring) }
    LayerMotion.set(rest, "opacity", to: on || !pictured ? 0 : 0.7, animation: spring)
    // Hovered, the picture waits; gone, it's drawn again once the card's settled (Revive's word gone after 0.5 s, the
    // strike-throughs off), meanwhile the one from before the hover shows.
    if on {
      restDue?.cancel()
      restDue = nil
      liveShown = true
      LayerMotion.replace(fade, "colors", to: fadeColors(effectiveAppearance), animation: nil)
    } else {
      bakeRestLater(1)
    }
    LayerMotion.replace(layer!, "sublayerTransform", to: NSValue(caTransform3D: CATransform3DMakeTranslation(0, on ? -2 : 0, 0)), animation: spring)
    let appearance = effectiveAppearance
    layer?.shadowColor = NSColor(white: 0.1, alpha: 1).cgColor(in: appearance)
    layer?.shadowRadius = 3
    layer?.shadowOffset = Shadow.offset(down: 2, for: layer)
    LayerMotion.set(layer!, "shadowOpacity", to: on ? 0.1 : 0, animation: spring)
    revive.cardHovered = on
    needsLayout = true
  }

  /// Revive hovered: the card's brightness back (−2 % otherwise), on slowSmooth: the card's color (what's on it shows
  /// live then, at its own colors).
  private func reviveHoverChanged(_ on: Bool) {
    reviveHovered = on
    let motion = AnimationPolicy.app(.slowSmooth)
    LayerMotion.replace(fade, "colors", to: fadeColors(effectiveAppearance), animation: motion)
    guard let l = card.layer else { return }
    LayerMotion.replace(l, "backgroundColor", to: Self.look(colors.background.cgColor(in: effectiveAppearance), brightness: on ? 0 : -0.02),
                            animation: motion)
  }

  final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }

  /// "Main" / "Side" over a section's pages (14 pt medium, in the accent or the side accent, the split screen's symbol after
  /// Side).
  final class SectionLabel: NSView {
    private let label: NSTextField
    private let glyph = StillLayer()
    private let iconName: String?
    private let color: NSColor
    init(title: String, icon: String?, color: NSColor) {
      label = Label(labelWithString: title)
      iconName = icon
      self.color = color
      super.init(frame: .zero)
      wantsLayer = true
      DewType.track(label, 14, weight: .medium)
      label.textColor = color
      addSubview(label)
      layer?.addSublayer(glyph)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func layout() {
      super.layout()
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: -2, y: 2, width: s.width, height: s.height)
      if let iconName, let image = SymbolImages.image(iconName, pointSize: 14, weight: .medium, color: color, appearance: effectiveAppearance,
                                                     scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: glyph)
        glyph.frame = CGRect(x: s.width - 4 + 6, y: 2 + (s.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
      }
    }
  }

  /// A page: its icon (15 pt, r3.2; an incognito workspace's from this Mac only), 10 pt, its title (secondary at 80 %,
  /// struck through while the trash is hovered), a pin for a pinned one; 14 pt in for a sub-page.
  final class PageRow: NSView {
    private let tab: TabSummary
    private let cache: CommandImageCache?
    private let icon = StillLayer()
    private let pin = StillLayer()
    private let title = Label(labelWithString: "")
    var struck = false { didSet { if struck != oldValue { setTitle() } } }
    init(tab: TabSummary, cache: CommandImageCache?) {
      self.tab = tab
      self.cache = cache
      super.init(frame: .zero)
      wantsLayer = true
      for l in [icon, pin] { l.actions = ["contents": NSNull(), "frame": NSNull()]; layer?.addSublayer(l) }
      title.lineBreakMode = .byTruncatingTail
      title.wantsLayer = true
      setTitle()
      addSubview(title)
    }
    /// Secondary at 80 %, struck through in secondary while the trash is hovered.
    private func setTitle() {
      ArchivedWorkspaceCard.setStruck(title, tab.rowTitle, font: DewType.font(13), color: NSColor.secondaryLabelColor.opacity(0.8),
                                          struck: struck, strikeColor: .secondaryLabelColor)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let x0: CGFloat = tab.parentID != nil ? 14 : 0
      if let drawn = IconGlyph.draw(tab.rowIcon, .init(color: nil, fontSize: 13, size: 15, height: 15, imageCornerRadius: 3.2),
                                        cache: cache, offline: tab.isPrivate, appearance: appearance, scale: scale) {
        drawn.apply(to: icon)
        icon.contentsScale = scale
        icon.frame = drawn.frame.offsetBy(dx: x0, dy: (bounds.height - 15) / 2)
      }
      var right = bounds.width
      pin.isHidden = !tab.isPinned
      if tab.isPinned, let image = SymbolImages.image("dew.pin.fill", pointSize: 11, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
        image.apply(to: pin)
        pin.frame = CGRect(x: right - image.size.width, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
        right -= image.size.width + 10
      }
      let s = title.intrinsicContentSize
      let x = x0 + 15 + 10
      title.frame = CGRect(x: x - 2, y: (bounds.height - s.height) / 2, width: max(0, min(s.width, right - x + 4)), height: s.height)
    }
  }

  /// Revive: the tray (its filled one hovered) and, once the card's been hovered for a second, "Revive" fading in over
  /// half a second (rounded semibold 16 pt), on the accent desaturated (the accent hovered), r10, the background's color.
  final class ReviveButton: StandardButton {
    /// The theme's background, its words' and glyphs' color.
    private var ink: NSColor = .white
    var onHoverChange: ((Bool) -> Void)?
    var cardHovered = false {
      didSet {
        guard cardHovered != oldValue else { return }
        let motion = AnimationPolicy.app(.easeInOut(duration: 0.5))
        // The word waits a second at the app's length (`Motion.duration(1)`); with animations off it comes at once.
        let wait: TimeInterval = cardHovered && AnimationPolicy.app.enabled ? Motion.duration(1) : 0
        let target: CGFloat = cardHovered ? 1 : 0
        pendingWord?.cancel()
        let work = DispatchWorkItem { [weak self] in
          guard let self, let l = self.word.layer else { return }
          LayerMotion.set(l, "opacity", to: target, animation: motion)
          // The word's room grows (or goes) on the same curve: the tray slides over as the word comes in.
          self.wordShown = self.cardHovered
          self.layoutMotion = motion
          self.needsLayout = true
          self.layoutSubtreeIfNeeded()
          self.layoutMotion = nil
        }
        pendingWord = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
      }
    }
    private var wordShown = false
    private var pendingWord: DispatchWorkItem?
    /// The curve the next layout's moves run on (the word coming or going), nil otherwise.
    private var layoutMotion: Animation?
    private let empty = StillLayer()
    private let filled = StillLayer()
    private let word = Label(labelWithString: "Revive")
    private let wordMask = StillLayer()

    override init(frame: NSRect) {
      super.init(frame: frame)
      radius = 10
      for l in [empty, filled] { l.actions = ["contents": NSNull(), "frame": NSNull()]; content.layer?.addSublayer(l) }
      filled.opacity = 0
      // `.system(.body, design: .rounded)`: the inner font wins over the label's semibold 16.
      DewType.track(word, 13, design: .rounded)
      word.wantsLayer = true
      word.layer?.opacity = 0
      // `Text(hoveringCard ? "Revive" : "")`: the word's room grows from nothing, its letters revealed as it does (a mask that
      // widens, so the text is never squeezed).
      wordMask.backgroundColor = NSColor.black.cgColor
      wordMask.anchorPoint = .zero
      wordMask.actions = ["bounds": NSNull(), "position": NSNull()]
      word.layer?.mask = wordMask
      content.addSubview(word)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hoverChanged() {
      onHoverChange?(hovering)
      let motion = AnimationPolicy.app(.slowSmooth)
      LayerMotion.set(filled, "opacity", to: hovering ? 1 : 0, animation: motion)
      LayerMotion.set(empty, "opacity", to: hovering ? 0 : 1, animation: motion)
    }

    /// The accent desaturated (the accent hovered) under the background's color.
    func setColors(accent: NSColor, ink: NSColor) {
      color = accent.saturate(by: -30)
      hoveredColor = accent
      self.ink = ink
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      word.textColor = ink
      let ws = word.intrinsicContentSize
      let glyphs = [(empty, "tray.and.arrow.up"), (filled, "tray.and.arrow.up.fill")].compactMap { l, name in
        SymbolImages.image(name, pointSize: 16, weight: .semibold, color: ink, appearance: appearance, scale: scale).map { (l, $0) }
      }
      let gw = glyphs.map(\.1.size.width).max() ?? 16
      // `HStack(spacing: 5)` keeps its gap beside the empty `Text("")` too: the tray sits 2.5 pt left of center at rest.
      let total = gw + 5 + (wordShown ? ws.width - 4 : 0)
      let x = (bounds.width - total) / 2
      for (l, image) in glyphs {
        l.contents = image.image
        l.contentsScale = image.scale
        let place = CGRect(x: x + (gw - image.size.width) / 2, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
        if l.frame != place { LayerMotion.set(l, frame: place, animation: layoutMotion) }
      }
      let place = CGRect(x: x + gw + 5 - 2, y: (bounds.height - ws.height) / 2, width: ws.width, height: ws.height)
      if word.frame != place { LayerMotion.set(word, frame: place, animation: layoutMotion) }
      let shown = CGRect(x: 0, y: 0, width: wordShown ? ws.width : 0, height: ws.height)
      if wordMask.frame != shown { LayerMotion.set(wordMask, frame: shown, animation: layoutMotion) }
    }
  }

  /// The trash (its filled one hovered), 16 pt semibold, r10: Revive's quiet partner, in the quiet delete's colors on the
  /// card (design rule K7's `.surpriseDanger`, from `ActionColors`: the cancel role's fill a step up from the card and the
  /// quiet ink that reads on it at rest; the destructive color under the pointer, the card's own color on it), the flat
  /// button's press.
  final class TrashButton: StandardButton {
    /// The card's colors (its background under the fill): the fills and inks are made from them once, as they change.
    var colors = PaletteColors() { didSet { if colors != oldValue { recolor() } } }
    var onHoverChange: ((Bool) -> Void)?
    /// The glyph's ink at rest, and while hovered or pressed.
    private var ink: NSColor = .secondaryLabelColor
    private var hoveredInk: NSColor = .white
    private let glyph = StillLayer()

    override init(frame: NSRect) {
      super.init(frame: frame)
      radius = 10
      glyph.actions = ["contents": NSNull(), "frame": NSNull()]
      content.layer?.addSublayer(glyph)
      recolor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func recolor() {
      let role = ActionColors.colors(for: .surpriseDanger, background: colors.background, accent: colors.accent, onAccent: colors.onAccent)
      color = role.fill
      hoveredColor = role.hovered
      // Pressed: the hovered fill a step up (`StandardButton`'s own), which the hovered ink reads on too.
      pressedColor = nil
      ink = role.ink
      hoveredInk = role.hoveredInk
      needsLayout = true
    }

    override func hoverChanged() {
      onHoverChange?(hovering)
      needsLayout = true
    }

    override func layout() {
      super.layout()
      if let image = SymbolImages.image(hovering ? "trash.fill" : "trash", pointSize: 16, weight: .semibold, color: hovering ? hoveredInk : ink,
                                       appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: glyph)
        glyph.frame = CGRect(x: (bounds.width - image.size.width) / 2, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
      }
    }
  }
}

/// An empty card's place: bars and chips in secondary at 10 % where a card's title, icon, six pages and buttons go, at
/// 70 % and nearly gray over the card's color, all 2 % darker. None archived, the strip's blurred 2 pt: each
/// placeholder is then one picture of itself blurred, drawn once per look and screen scale (Core Image off screen, no
/// filter on a layer), reaching `blurMargin` past the card as the blur spreads. The placeholders are 20 pt apart, so
/// their blurs don't meet: the same as blurring the strip.
@MainActor
final class ArchivedWorkspacePlaceholder: NSView {
  static let totalHeight: CGFloat = 16 + 5 + ArchivedWorkspaces.cardHeight
  /// How far the blurred picture reaches past the card: three times the blur's 2 pt.
  static let blurMargin: CGFloat = 6
  /// The theme's background as the sheet read it.
  private let background: NSColor
  private let blurred: Bool
  private let card = StillLayer()
  private let bars = StillLayer()
  private let border = StillShapeLayer()
  private let picture = StillLayer()
  /// The look `picture` was drawn for (appearance, scale, size).
  private var pictureKey = ""

  init(background: NSColor, blurred: Bool = false) {
    self.background = background
    self.blurred = blurred
    super.init(frame: .zero)
    wantsLayer = true
    card.cornerRadius = 15
    card.cornerCurve = .continuous
    // The 70 % is on the bars only, not on the card's color.
    bars.opacity = 0.7
    for l in [card, bars, border, picture] as [CALayer] {
      l.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull(), "backgroundColor": NSNull(), "fillColor": NSNull(),
                   "strokeColor": NSNull(), "contents": NSNull()]
    }
    layer?.addSublayer(card)
    card.addSublayer(bars)
    border.fillColor = nil
    border.lineWidth = 0.5
    layer?.addSublayer(border)
    picture.contentsGravity = .resize
    layer?.addSublayer(picture)
    for l in [card, border] as [CALayer] { l.isHidden = blurred }
    picture.isHidden = !blurred
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// The card's frame in the view: under the 16 + 5 pt the head takes on a real card.
  private var cardFrame: CGRect { CGRect(x: 0, y: 16 + 5, width: bounds.width, height: ArchivedWorkspaces.cardHeight) }

  /// The card's fill, bars and border: the card's color 2 % darker (`.brightness(-0.02)`, not grayed); the bars
  /// secondary at 10 % (gray, so saturation 0.2 keeps it) 2 % darker, at 70 % (their layer's or the picture's).
  private func fills(_ appearance: NSAppearance) -> (card: CGColor, bars: CGColor, border: CGColor) {
    (ArchivedWorkspaceCard.look(background.cgColor(in: appearance), brightness: -0.02),
     ArchivedWorkspaceCard.look(NSColor.secondaryLabelColor.opacity(0.1).cgColor(in: appearance), brightness: -0.02),
     NSColor.secondaryLabelColor.opacity(0.2).cgColor(in: appearance))
  }

  /// The bars and chips, in the card's own top-down points.
  private static func barShapes(in bounds: CGRect) -> [(rect: CGRect, radius: CGFloat)] {
    let inner = bounds.insetBy(dx: 20, dy: 20)
    var shapes: [(rect: CGRect, radius: CGFloat)] = []
    var y = inner.minY + 6
    shapes.append((CGRect(x: inner.minX, y: y + 8, width: 70, height: 12), 2))
    shapes.append((CGRect(x: inner.minX + 70 + 15, y: y, width: 28, height: 28), 10))
    y += 28 + 6 + 13
    for _ in 0...5 {
      shapes.append((CGRect(x: inner.minX, y: y + (36 - 15) / 2, width: 15, height: 15), 3.2))
      shapes.append((CGRect(x: inner.minX + 15 + 12, y: y + (36 - 8) / 2, width: 50, height: 8), 2))
      y += 36 + 4
    }
    let buttons = inner.maxY - ArchivedWorkspaces.buttonHeight
    shapes.append((CGRect(x: inner.minX, y: buttons, width: ArchivedWorkspaces.archiveButtonWidth, height: ArchivedWorkspaces.buttonHeight), 10))
    shapes.append((CGRect(x: inner.minX + ArchivedWorkspaces.archiveButtonWidth + 10, y: buttons,
                          width: inner.width - ArchivedWorkspaces.archiveButtonWidth - 10, height: ArchivedWorkspaces.buttonHeight), 10))
    return shapes
  }

  /// The same as one path (the blurred picture's drawing).
  private static func barsPath(in bounds: CGRect) -> CGPath {
    let path = CGMutablePath()
    for shape in barShapes(in: bounds) { path.addPath(Shapes.continuous(shape.rect, radius: shape.radius)) }
    return path
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let frame = cardFrame
    if blurred {
      let scale = window?.backingScaleFactor ?? 2
      picture.frame = frame.insetBy(dx: -Self.blurMargin, dy: -Self.blurMargin)
      let key = "\(appearance.name.rawValue) \(scale) \(frame.width)x\(frame.height)"
      guard key != pictureKey else { return }
      pictureKey = key
      picture.contents = Self.blurredPicture(size: frame.size, scale: scale, fills: fills(appearance))
      picture.contentsScale = scale
      return
    }
    let fills = fills(appearance)
    card.backgroundColor = fills.card
    card.frame = frame
    border.frame = bounds
    border.path = Shapes.continuous(frame, radius: 15)
    border.strokeColor = fills.border
    bars.frame = card.bounds
    // Each bar its own layer, a filled rounded rectangle (Shapes.fills).
    Shapes.fills(bars, Self.barShapes(in: card.bounds), color: fills.bars)
  }

  /// Core Image in sRGB (as the layers composite), for `blurredPicture`.
  private static let blurContext: CIContext = {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    return CIContext(options: [.workingColorSpace: srgb, .outputColorSpace: srgb])
  }()

  /// The placeholder card (`size`, with its border) drawn at `scale` and blurred 2 pt, see-through past and near its
  /// edges (a non-opaque blur); the picture covers the card grown by `blurMargin` on each side.
  static func blurredPicture(size: CGSize, scale: CGFloat, fills: (card: CGColor, bars: CGColor, border: CGColor)) -> CGImage? {
    let full = CGSize(width: size.width + 2 * blurMargin, height: size.height + 2 * blurMargin)
    let width = Int((full.width * scale).rounded()), height = Int((full.height * scale).rounded())
    let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard width > 0, height > 0,
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.scaleBy(x: scale, y: scale)
    // Top-down, as the card lays out, the card `blurMargin` in.
    context.translateBy(x: 0, y: full.height)
    context.scaleBy(x: 1, y: -1)
    context.translateBy(x: blurMargin, y: blurMargin)
    let box = CGRect(origin: .zero, size: size)
    let shape = Shapes.continuous(box, radius: 15)
    context.saveGState()
    context.addPath(shape)
    context.clip()
    context.setFillColor(fills.card)
    context.fill(box)
    context.setAlpha(0.7)
    context.addPath(barsPath(in: box))
    context.setFillColor(fills.bars)
    context.fillPath()
    context.restoreGState()
    // The border as the live one strokes it: on the card's edge.
    context.addPath(shape)
    context.setStrokeColor(fills.border)
    context.setLineWidth(0.5)
    context.strokePath()
    guard let drawn = context.makeImage() else { return nil }
    let extent = CGRect(x: 0, y: 0, width: width, height: height)
    let out = CIImage(cgImage: drawn).applyingGaussianBlur(sigma: Double(2 * scale))
    return blurContext.createCGImage(out.cropped(to: extent), from: extent)
  }
}
