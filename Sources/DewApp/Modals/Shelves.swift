import AppKit
import DewCore

/// The Shelves sheet's statics that shared code names (UIScenarios' `shelfrename*`, `shelfnameedit` and `newshelfedit`,
/// UIShelfNameTests): a UI scenario's hovered page row and the row being renamed with its typed name, or the shelf
/// whose name is being edited, or New shelf's name being typed (`draft`). The sheet (`Shelves`) reads them as its cards
/// come in.
enum ShelvesModalView {
  struct ScenarioRows {
    var hovered: String?; var renaming: String?; var draft = ""
    var renamingShelf: String?; var newShelf = false
  }
  @MainActor static var scenarioRows = ScenarioRows()
}

/// `savesOnClickAway` (ShelvesModalView.swift): while a name field is open, a click anywhere but a text field saves it,
/// as Return does (clicking empty space takes no focus, so focus loss alone never saw it). The save comes a beat later
/// (0.15 s), so a button's own action goes first (another row's pencil, which saves the edit itself); it runs even once
/// the sheet has closed (a click on the backdrop), unless the edit ended first (`Edit.open`: Return, Esc, focus loss).
/// The monitor is there only while editing.
@MainActor
final class ClickAway {
  /// One open edit.
  @MainActor
  final class Edit {
    var open = true
  }
  private var monitor: Any?

  /// Watches clicks for `edit`, running `save` after a click away while it's open; nil stops watching.
  func watch(_ edit: Edit?, save: @escaping @MainActor () -> Void = {}) {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    guard let edit else { return }
    // Pointer action: none — a click outside keeps the name being typed
    monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
      nonisolated(unsafe) let e = event
      MainActor.assumeIsolated {
        // From the frame view, which holds the modal layers beside the content view. A label is a text field too in
        // AppKit: only an editable one (or its field editor) takes the click for itself.
        let root = e.window?.contentView?.superview ?? e.window?.contentView
        let hit = root?.hitTest(e.locationInWindow)
        if !(hit is NSTextView || (hit as? NSTextField)?.isEditable == true) {
          Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            if edit.open { save() }
          }
        }
      }
      return event
    }
  }
}

/// The Shelves sheet's view for the app's modal layer.
@MainActor
enum ShelvesModals {
  /// `Shelves` for `.shelves`, nil for any other modal.
  static func view(for modal: Modal, env: CommandEnvironment, app: AppState) -> NSView? {
    switch modal {
    case .shelves: return Shelves(env: env, app: app)
    default: return nil
    }
  }
}

/// Shelves (Modals/Screens/ShelvesModalView.swift's `ShelvesModalView`, its cards, New shelf and placeholder, in AppKit),
/// built on the Archived Workspaces sheet (`ArchivedWorkspaces`), 840 pt wide: the header (books.vertical.fill in the
/// accent and "Shelves", title bold, centered), "Pages you kept, on shelves." in secondary (`ShortcutSentences.shelvesEmpty`,
/// "Press ⌘S on a page to keep it here.", while Unsorted and the shelves are all empty), then a horizontal strip of 300 × 500 cards, 20 apart, 45 pt in:
/// Unsorted's, one per shelf, "New shelf", and one placeholder while there are no shelves; the cards fade out at the
/// sides (a mask). On the panel glass (r18, rim 1 pt in) with the panel outline.
///
/// The cards stay as they are while Shelves changes (each updated in place, a new one for a new shelf), so a title being
/// renamed or a new shelf being named keeps its typing, and a card keeps its hover.
@MainActor
final class Shelves: NSView {
  static let cardWidth = ArchivedWorkspaces.cardWidth
  static let cardHeight = ArchivedWorkspaces.cardHeight
  static let buttonHeight = ArchivedWorkspaces.buttonHeight
  static let width = ArchivedWorkspaces.width
  /// What ages are read against (a UI scenario would set it).
  static var clock: () -> Date = { Date() }
  /// The caption line's font (`.caption.weight(.medium)`).
  static var captionFont: NSFont { DewType.font(10, weight: .medium) }
  /// The caption line over a card ("3 pages", or a blank one on New shelf's and the placeholder): a line of the caption
  /// font (its ascender, descender and leading); its baseline the ascender down.
  static var captionLineHeight: CGFloat { ceil(captionFont.ascender - captionFont.descender + captionFont.leading) }
  /// The caption line and the 5 pt under it.
  static var headHeight: CGFloat { captionLineHeight + 5 }
  static var totalCardHeight: CGFloat { headHeight + cardHeight }

  /// The field has the keyboard again by the time its end of editing is handled. A focused field that is resized
  /// (`NSTextField.setFrameSize`, as the sheet's first layout gives a field focused before it its frame) ends its
  /// editing and starts it again at once, posting "did end editing" though the keyboard never left. Read on the next
  /// turn, so a real focus loss (a click elsewhere, Tab, the sheet closing) still finds the field without its editor.
  static func stillEditing(_ field: NSTextField?) -> Bool {
    guard let field, let editor = field.currentEditor() else { return false }
    return field.window?.firstResponder === editor
  }

  private let env: CommandEnvironment
  private let app: AppState
  private let glass: PanelGlass
  private let outline = StillShapeLayer()
  private let booksIcon = StillLayer()
  private let title = Label(labelWithString: "Shelves")
  private let subtitle = Label(labelWithString: "")
  /// Export (every shelf, as a bookmarks file other browsers import): findable, not pointed to. A row icon (`.tabIcon`:
  /// the share symbol, faint, no plate until hovered) at the top right on the title's line, where Archived Workspaces
  /// has Delete all; "Export bookmarks" in its tooltip and to VoiceOver. Hidden while nothing is on Shelves.
  private let export = TabActionIconButton(symbol: "square.and.arrow.up")
  private var exportTip: ToolTip?
  /// The strip of cards: a sideways scroll over a card's pages comes to it from the card (`StripListScroll`).
  private let scroll = CardStripScroll()
  private let stripClip = NSClipView()
  private let strip = Flipped()
  private let stripHost = Flipped()
  private let fadeMask = StillGradientLayer()
  private let unsortedCard: ShelfCard
  private var shelfCards: [String: ShelfCard] = [:]
  private let newShelf: NewShelfCard
  private var placeholder: ShelfPlaceholder?
  private var cards: [NSView] = []
  /// The card under the pointer (its shelf's id, `newShelfKey` for New shelf), read again as the strip scrolls sideways
  /// under a still pointer (momentum too) and on a card's enter or exit (`ScrollHover`): it lifts or lights as its own
  /// enter and exit had it (`setHovered`). A scroll first marks the cards coming near (`markNearCards`).
  private lazy var cardHover: ScrollHover<String> = ScrollHover(scroll, scrolled: { [weak self] sync in
    self?.markNearCards()
    sync()
  }, row: { [weak self] sample in
    self?.cardKey(at: sample.windowPoint)
  }, changed: { [weak self] old, new in
    guard let self else { return }
    for key in [old, new].compactMap({ $0 }) { self.setCardHovered(key, key == new) }
  })
  /// New shelf's key in `cardHover` (no shelf's id).
  private static let newShelfKey = "shelves.newShelf"
  private var observation: StateObservation?
  /// The palette's colors as last read (`layout()` reads this copy).
  private var colors: PaletteColors

  init(env: CommandEnvironment, app: AppState) {
    self.env = env
    self.app = app
    glass = PanelGlass(app: app)
    unsortedCard = ShelfCard(env: env, app: app, shelfID: ShelfItem.unsortedID)
    newShelf = NewShelfCard(env: env, app: app)
    colors = PaletteColors(app.palette)
    super.init(frame: .zero)
    wantsLayer = true
    glass.cornerRadius = 18
    glass.rimInset = 1
    addSubview(glass)
    booksIcon.actions = ["contents": NSNull(), "frame": NSNull()]
    layer?.addSublayer(booksIcon)
    // Over the glass view (AppKit orders subviews' layers above layers added to the view itself).
    booksIcon.zPosition = 10
    DewType.track(title, 22, weight: .bold)
    DewType.track(subtitle, 13)
    subtitle.textColor = .secondaryLabelColor
    for label in [title, subtitle] { label.isSelectable = false; addSubview(label) }
    export.action = { [weak self] in self?.env.run(.exportShelves) }
    export.setAccessibilityLabel("Export bookmarks")
    export.setAccessibilityIdentifier("shelves.export")
    addSubview(export)
    exportTip = ToolTip(on: export, app: app, text: { "Export bookmarks" })
    scroll.drawsBackground = false
    scroll.hasHorizontalScroller = false
    scroll.hasVerticalScroller = false
    scroll.horizontalScrollElasticity = .allowed
    scroll.verticalScrollElasticity = .none
    scroll.contentView = stripClip
    // (After the clip is in: a scroll view passes `drawsBackground` to the clip it has then, and a new clip paints.)
    scroll.drawsBackground = false
    stripClip.drawsBackground = false
    scroll.documentView = strip
    // `LazyHStack`: a card's pages are made as it comes near the strip's visible part; the card under the pointer is
    // read again (`cardHover`).
    _ = cardHover
    unsortedCard.onPointer = { [weak self] point, entered in self?.cardPointerCrossed(at: point, entered: entered) }
    newShelf.onPointer = { [weak self] point, entered in self?.cardPointerCrossed(at: point, entered: entered) }
    stripHost.wantsLayer = true
    stripHost.addSubview(scroll)
    addSubview(stripHost)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    outline.actions = ["path": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(outline)
    setAccessibilityIdentifier("shelves.modal")
    // Value-compared: a write of the same shelves (an import re-saving them) rebuilds nothing.
    observation = StateObservation(value: { [weak self] () -> Reads in
      var r = Reads()
      guard let self else { return r }
      let library = self.env.context.shelfLibrary
      let shelves = library?.shelves ?? []
      r.add(shelves)
      r.add(library?.unsortedPages)
      for id in [ShelfItem.unsortedID] + shelves.map(\.id) {
        r.add(library?.shelfItem(id))
        r.add(library?.shelfSections(id))
      }
      r.add(self.saveKeys)
      r.add(PaletteColors(self.app.palette))
      return r
    }, changed: { [weak self] _ in
      guard let self else { return }
      self.colors = PaletteColors(self.app.palette)
      self.rebuild()
    })
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The header's books (a layer) to VoiceOver, made once: the `books.vertical.fill` symbol, "Bookshelf".
  private var booksElement: NSAccessibilityElement?

  /// The sheet's id (`shelves.modal`) is set on a container that isn't an element: each element in it carries the id
  /// (`AccessibilityFixes.identified`), the header's books first.
  override func accessibilityChildren() -> [Any]? {
    var children = AccessibilityFixes.unignored(super.accessibilityChildren() ?? [])
    if !booksIcon.frame.isEmpty,
       let element = AccessibilityFixes.iconElement(.symbol("books.vertical.fill"), parent: self, frame: booksIcon.frame, reuse: booksElement,
                                                   namesUnnamed: true) {
      booksElement = element
      children.insert(element, at: 0)
    }
    return AccessibilityFixes.identified(accessibilityIdentifier(), children)
  }

  override var isFlipped: Bool { true }

  /// Save page's keys as shown ("⌘S"); nil when it has none, and the lines don't name a key (`ShelvesModalView.saveKeys`).
  private var saveKeys: String? { env.shortcuts.saveGlyphs }

  /// The strip as Shelves has it now: Unsorted's card, a card per shelf (kept from before when it was there), New shelf,
  /// and a placeholder while there are no shelves (`max(0, 1 - shelves.count)`).
  private func rebuild() {
    let library = env.context.shelfLibrary
    let shelves = library?.shelves ?? []
    let now = Self.clock()
    let keys = saveKeys
    var next: [NSView] = []
    unsortedCard.update(now: now, saveKeys: keys)
    next.append(unsortedCard)
    var kept: [String: ShelfCard] = [:]
    for shelf in shelves where kept[shelf.id] == nil {
      let card = shelfCards[shelf.id] ?? {
        let card = ShelfCard(env: env, app: app, shelfID: shelf.id)
        card.onPointer = { [weak self] point, entered in self?.cardPointerCrossed(at: point, entered: entered) }
        // Made again under the pointer: it keeps the hover.
        if cardHover.current == shelf.id { card.setHovered(true) }
        return card
      }()
      card.update(now: now, saveKeys: keys)
      kept[shelf.id] = card
      next.append(card)
    }
    shelfCards = kept
    // The hovered shelf is gone (its card unhovered as it left the window).
    if let hovered = cardHover.current, hovered != Self.newShelfKey, hovered != ShelfItem.unsortedID, kept[hovered] == nil {
      cardHover.forget()
    }
    newShelf.needsLayout = true
    next.append(newShelf)
    if shelves.isEmpty {
      let card = placeholder ?? ShelfPlaceholder(app: app)
      card.needsLayout = true
      placeholder = card
      next.append(card)
    } else {
      placeholder = nil
    }
    // In the strip's order (VoiceOver follows it): kept cards reordered, new ones in, gone ones out.
    if strip.subviews != next { strip.subviews = next }
    cards = next
    // Cards in or out move the rest under a still pointer: its card is read again once they're laid out.
    cardHover.syncSoon()
    let empty = (library?.unsortedPages.isEmpty ?? true) && shelves.isEmpty
    subtitle.stringValue = empty ? ShortcutSentences.shelvesEmpty(keys: keys) : "Pages you kept, on shelves."
    // As the command decides (`exportShelves`): no page anywhere on Shelves, nothing to export.
    export.isHidden = !(library?.hasShelvedPages ?? false)
    needsLayout = true
  }

  /// The books symbol as drawn in the header (title bold, the accent).
  private func booksSymbol(appearance: NSAppearance, scale: CGFloat) -> SymbolImages.Rendered? {
    SymbolImages.image("books.vertical.fill", pointSize: 22, weight: .bold, color: colors.accent, appearance: appearance, scale: scale)
  }

  /// The header row's height: the taller of the symbol and "Shelves" (`HStack(alignment: .center)`).
  private func headerHeight(appearance: NSAppearance, scale: CGFloat) -> CGFloat {
    max(title.intrinsicContentSize.height, booksSymbol(appearance: appearance, scale: scale)?.size.height ?? 0)
  }

  override var fittingSize: NSSize {
    // 35 + the header + 5 + the subtitle and its 10 + 5 + the strip (540) + 35.
    let header = headerHeight(appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2)
    return NSSize(width: Self.width, height: 35 + header + 5 + subtitle.intrinsicContentSize.height + 10 + 5 + 540 + 35)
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
    // The header: the books and the title together (8 pt apart), centered, as tall as the taller of them.
    let ts = title.intrinsicContentSize
    let header = headerHeight(appearance: appearance, scale: scale)
    var iconWidth: CGFloat = 0
    if let image = booksSymbol(appearance: appearance, scale: scale) {
      image.apply(to: booksIcon)
      iconWidth = image.size.width
      let x = (bounds.width - (iconWidth + 8 + ts.width - 4)) / 2
      booksIcon.frame = CGRect(x: x, y: y + (header - image.size.height) / 2, width: image.size.width, height: image.size.height)
    }
    let titleX = (bounds.width - (iconWidth + 8 + ts.width - 4)) / 2 + iconWidth + 8 - 2
    title.frame = CGRect(x: titleX, y: y + (header - ts.height) / 2, width: ts.width, height: ts.height)
    // Export: 35 pt in from the right, centered on the title's line (where Archived has Delete all).
    let es = export.fittingSize
    export.frame = CGRect(x: bounds.width - 35 - es.width, y: y + (header - es.height) / 2, width: es.width, height: es.height)
    y += header + 5
    let ss = subtitle.intrinsicContentSize
    subtitle.frame = CGRect(x: (bounds.width - ss.width) / 2, y: y, width: ss.width, height: ss.height)
    y += ss.height + 10 + 5
    // The strip.
    let stripFrame = CGRect(x: 0, y: y, width: bounds.width, height: 540)
    stripHost.frame = stripFrame
    scroll.frame = stripHost.bounds
    let contentWidth = 45 * 2 + CGFloat(cards.count) * Self.cardWidth + CGFloat(max(0, cards.count - 1)) * 20
    strip.frame = CGRect(x: 0, y: 0, width: max(contentWidth, stripFrame.width), height: stripFrame.height)
    let h = Self.totalCardHeight
    for (index, card) in cards.enumerated() {
      card.frame = CGRect(x: 45 + CGFloat(index) * (Self.cardWidth + 20), y: (stripFrame.height - h) / 2, width: Self.cardWidth, height: h)
    }
    markNearCards()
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
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// The key of the card whose face (under its caption, as its tracking area) is at `windowPoint`, nil for none.
  private func cardKey(at windowPoint: NSPoint) -> String? {
    let point = strip.convert(windowPoint, from: nil)
    for card in cards where !card.isHidden {
      let face = CGRect(x: card.frame.minX, y: card.frame.minY + Self.headHeight, width: card.frame.width, height: Self.cardHeight)
      guard face.contains(point) else { continue }
      if let card = card as? ShelfCard { return card.shelfID }
      return card === newShelf ? Self.newShelfKey : nil
    }
    return nil
  }

  /// The card of `key` lifts or lights (`on`), or settles.
  private func setCardHovered(_ key: String, _ on: Bool) {
    if key == Self.newShelfKey { return newShelf.setHovered(on) }
    let card = key == ShelfItem.unsortedID ? unsortedCard : shelfCards[key]
    card?.setHovered(on)
  }

  /// A card's enter or exit at `windowPoint`: the hover is read from there (`cardHover`); an exit lights no card.
  private func cardPointerCrossed(at windowPoint: NSPoint, entered: Bool) {
    if entered { cardHover.sync(at: windowPoint) } else { cardHover.left(at: windowPoint) }
  }

  /// Cards within a card's width of the strip's visible part make their pages (and keep them).
  private func markNearCards() {
    // The visible part from the scroll's offset and the panel's width (the clip may not be sized yet on the first pass).
    let visible = CGRect(x: stripClip.bounds.minX, y: 0, width: max(1, bounds.width), height: max(1, strip.bounds.height))
    let near = visible.insetBy(dx: -Self.cardWidth, dy: 0)
    for case let card as ShelfCard in cards where !card.isNear && card.frame.intersects(near) { card.isNear = true }
  }

  final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }
}

/// A shelf's card (`ShelfCardView`, Unsorted's too): "3 pages" over it (caption medium, secondary at 50 %, after the doc.on.doc
/// symbol; Unsorted's "3 pages · fades after a week" after the clock), then the card, 20 pt in, on the background color
/// (r15, a 0.5 pt outline in secondary at 20 %): its title (title 2 medium, primary at 80 %; renamed in place, a plain
/// field at title 2 medium) and its icon on a 28 pt chip (the accent's complement at 15 %, r10) that opens the folder icon
/// picker (Unsorted's doesn't); its pages, the shelf's loose ones then each folder's under a divider (14 pt medium in the
/// accent, a deep one's path cut at its head), 36 pt rows 5 apart of the icon and the title (secondary at 80 %) with ✓
/// (Unsorted) or ✕ while hovered, Unsorted's fading by age (`ShelfAging`), under a 40 pt fade of the card's color; with
/// none, the empty state (tray or books.vertical at 22 pt over the hint, callout, centered). Then Open (the accent
/// desaturated, the accent hovered, its word coming in after a second on the card; at a quarter while there's nothing to
/// open) and ⋯ (44 pt, Open's quiet partner, r10): Clear faded and Clear all for Unsorted, else Rename, Change icon and
/// Delete shelf. Hovered it lifts 2 pt with a soft shadow (spring).
@MainActor
final class ShelfCard: NSView, NSTextFieldDelegate, NSPopoverDelegate {
  let shelfID: String
  private let env: CommandEnvironment
  private let app: AppState
  private var isUnsorted: Bool { shelfID == ShelfItem.unsortedID }
  private let captionIcon = StillLayer()
  private let caption = Label(labelWithString: "")
  private let shadowLayer = StillLayer()
  /// Top-down, as its layout is.
  private let card = Flipped()
  private let title = Label(labelWithString: "")
  private var renameField: NSTextField?
  private var renaming = false
  private let chip = IconChip()
  /// Its pages, scrolled up and down; a sideways scroll over them moves the strip (`StripListScroll`).
  private let list = StripListScroll()
  private let clip = NSClipView()
  private let rows = RowList()
  /// What the list shows, in order: a folder's divider (its id and name), a page.
  private enum Item {
    case divider(id: String, title: String)
    case page(ShelfItem)
  }
  private var items: [Item] = []
  /// Each item's place in the list (rows 36 pt, dividers their line, 5 apart), as of the last layout.
  private var itemFrames: [CGRect] = []
  /// The made views in the list's order: made lazily (`LazyVStack`), near the visible part of the list, then kept by
  /// page id and folder id across updates.
  private var rowViews: [NSView] = []
  private var rowByID: [String: Row] = [:]
  private var dividerByID: [String: Divider] = [:]
  /// The page row under the pointer (`cmdHover` on each row), by page id: read again as the pointer moves over the list
  /// and as the rows move under it (scrolled, resized, a row taken out), as `ScrollHover` does.
  private lazy var hover: ScrollHover<String> = ScrollHover(list, scrolled: { [weak self] sync in
    guard let self else { return }
    self.makeNearRows()
    if !self.heldHover { sync() }
  }, row: { [weak self] sample in
    sample.row(in: self?.rowViews.compactMap { $0 as? Row } ?? [])?.page.id
  }, changed: { [weak self] old, new in
    for case let row as Row in self?.rowViews ?? [] where row.page.id == old || row.page.id == new { row.hovered = row.page.id == new }
  })
  private var hoveredRow: String? { hover.current }
  /// Near the strip's visible part (`LazyHStack`): its pages are made from then on.
  var isNear = false { didSet { if isNear != oldValue { needsLayout = true } } }
  private let emptyIcon = StillLayer()
  private let emptyText = WrapLabel(wrappingLabelWithString: "")
  private let fade = StillGradientLayer()
  private let border = StillShapeLayer()
  private let openButton = OpenButton()
  private let more = MoreButton()
  private var hovering = false
  private var tracking: NSTrackingArea?
  /// The card's enter or exit (`entered`) at that point in the window, for the strip that holds its hover
  /// (`Shelves.cardHover`); without one the card takes its own.
  var onPointer: ((_ windowPoint: NSPoint, _ entered: Bool) -> Void)?
  private var picker: DewPopover?
  // What the card shows, as of the last update.
  private var shelf: ShelfItem?
  private var sections: [ShelfSection] = []
  private var count = 0
  private var shownTitle = ""
  private var now = Date()
  private var saveKeys: String?
  /// The title's open rename (`renaming`), for its click away.
  private var titleEdit: ClickAway.Edit?
  private let titleClickAway = ClickAway()
  /// The page row being renamed (its pencil), and its open edit, for its click away.
  private var renamingRow: String?
  private var rowEdit: ClickAway.Edit?
  private let rowClickAway = ClickAway()
  /// The hovered row was set by a UI scenario (no pointer there): kept until the pointer moves over the list.
  private var heldHover = false
  /// The palette's colors as last read (layout and the rows made in it read this copy).
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?

  init(env: CommandEnvironment, app: AppState, shelfID: String) {
    self.env = env
    self.app = app
    self.shelfID = shelfID
    colors = PaletteColors(app.palette)
    super.init(frame: .zero)
    wantsLayer = true
    captionIcon.actions = ["contents": NSNull(), "frame": NSNull()]
    layer?.addSublayer(captionIcon)
    caption.font = Shelves.captionFont
    caption.textColor = NSColor.secondaryLabelColor.opacity(0.5)
    caption.isSelectable = false
    addSubview(caption)
    // The card's shadow: its own shape only (not the caption's), lifted with it.
    shadowLayer.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "shadowPath": NSNull()]
    shadowLayer.zPosition = -1
    shadowLayer.shadowOpacity = 0
    layer?.addSublayer(shadowLayer)
    card.wantsLayer = true
    card.layer?.cornerRadius = 15
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    addSubview(card)
    DewType.track(title, 17, weight: .medium)
    title.textColor = NSColor.labelColor.opacity(0.8)
    title.lineBreakMode = .byTruncatingTail
    title.isSelectable = false
    card.addSubview(title)
    chip.app = app
    chip.isEnabled = !isUnsorted
    chip.action = { [weak self] in self?.showPicker() }
    chip.setAccessibilityLabel(isUnsorted ? "Unsorted" : "Change icon")
    card.addSubview(chip)
    list.drawsBackground = false
    list.hasVerticalScroller = true
    list.autohidesScrollers = true
    list.scrollerStyle = .overlay
    list.contentView = clip
    // (After the clip is in, as the strip's.)
    list.drawsBackground = false
    clip.drawsBackground = false
    list.documentView = rows
    _ = hover
    rows.onPointer = { [weak self] point in
      self?.heldHover = false
      self?.hover.sync(at: point)
    }
    card.addSubview(list)
    emptyIcon.actions = ["contents": NSNull(), "frame": NSNull()]
    card.layer?.addSublayer(emptyIcon)
    DewType.track(emptyText, 12)
    emptyText.textColor = .secondaryLabelColor
    emptyText.alignment = .center
    emptyText.isSelectable = false
    card.addSubview(emptyText)
    fade.actions = ["frame": NSNull(), "colors": NSNull()]
    // Over the pages (the ZStack's gradient), under nothing else.
    fade.zPosition = 10
    card.layer?.addSublayer(fade)
    openButton.app = app
    openButton.action = { [weak self] in
      guard let self else { return }
      ShelfOpening.open(self.shelfID, env: self.env)
    }
    openButton.setAccessibilityIdentifier("shelves.open.\(shelfID)")
    card.addSubview(openButton)
    more.colors = colors
    more.action = { [weak self] in self?.showMenu() }
    more.opensMenu { [weak self] in self?.menuItems ?? [] }
    card.addSubview(more)
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      guard let self else { return }
      self.colors = colors
      self.more.colors = colors
      self.refreshMade()
      self.needsLayout = true
    }
    border.fillColor = nil
    border.lineWidth = 0.5
    border.zPosition = 5
    border.actions = ["path": NSNull(), "strokeColor": NSNull(), "frame": NSNull()]
    layer?.addSublayer(border)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("shelves.card.\(shelfID)")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Reads the shelf again (`ShelfCardView.body`): its title and icon, its pages by section and their count; a title being
  /// renamed keeps its field and its typing.
  func update(now: Date, saveKeys: String?) {
    self.now = now
    self.saveKeys = saveKeys
    let library = env.context.shelfLibrary
    shelf = library?.shelfItem(shelfID)
    let previous = sections
    sections = library?.shelfSections(shelfID) ?? []
    count = sections.reduce(0) { $0 + $1.pages.count }
    shownTitle = isUnsorted ? ShelfItem.unsortedTitle : (shelf?.displayTitle ?? "")
    title.stringValue = shownTitle
    let pages = "\(count) \("page".pluralize(count: count))"
    caption.stringValue = isUnsorted ? "\(pages) · fades after a week" : pages
    chip.icon = shelf?.iconSpec ?? .symbol(ShelfItem.unsortedIcon)
    emptyText.stringValue = isUnsorted ? ShortcutSentences.shelvesEmpty(keys: saveKeys) : ShortcutSentences.shelfEmpty(keys: saveKeys)
    openButton.isEnabled = count > 0
    openButton.setAccessibilityEnabled(count > 0)
    // `.disabled(count == 0)` (the style's own 50 %) and `.opacity(count == 0 ? 0.5 : 1)`; under the pointer it changes on
    // the style's interactive spring (its `hovered` changes with it).
    if let l = openButton.layer {
      LayerMotion.set(l, "opacity", to: count == 0 ? 0.25 : 1,
                          animation: openButton.hovering ? AnimationPolicy.app(.interactiveSpring()) : nil)
    }
    openButton.setAccessibilityLabel("Open \(shownTitle)")
    more.setAccessibilityLabel("More for \(shownTitle)")
    if sections != previous {
      var seen = Set<String>()
      items = sections.flatMap { section -> [Item] in
        // (Dividers through `seen` too, apart from pages: a view appears once in `rows.subviews`.)
        let head: [Item] = section.title.flatMap { seen.insert("divider:" + section.id).inserted ? [Item.divider(id: section.id, title: $0)] : nil } ?? []
        return head + section.pages.filter { seen.insert($0.id).inserted }.map { Item.page($0) }
      }
    }
    refreshMade()
    needsLayout = true
    chip.needsLayout = true
    openButton.needsLayout = true
    more.needsLayout = true
  }

  private func opacity(of page: ShelfItem) -> Double {
    isUnsorted ? ShelfAging(addedAt: page.addedAt, now: now).opacity : 1
  }

  /// The made views brought up to the items (`ForEach` by id): a kept row takes its page as it is now and its age, a kept
  /// divider its name and the accent; one whose page or folder is gone is let go (out of the list at the next layout).
  private func refreshMade() {
    let accent = colors.accent
    var pages: [String: ShelfItem] = [:]
    var dividers: [String: String] = [:]
    for item in items {
      switch item {
      case .page(let page): pages[page.id] = page
      case .divider(let id, let title): dividers[id] = title
      }
    }
    for (id, row) in Array(rowByID) {
      if let page = pages[id] { row.update(page: page, opacity: opacity(of: page)) } else { rowByID[id] = nil }
    }
    for (id, divider) in Array(dividerByID) {
      if let title = dividers[id] { divider.update(title: title, color: accent) } else { dividerByID[id] = nil }
    }
    if let hovered = hoveredRow, pages[hovered] == nil { hover.forget() }
    if let renaming = renamingRow, pages[renaming] == nil { cancelRowRename(renaming) }
  }

  /// Makes the views of the items within a screen of the list's visible part (once the card's near), places every made
  /// one, and puts them in the list in the items' order (VoiceOver follows it).
  private func makeNearRows() {
    var ordered: [NSView] = []
    if isNear, !list.isHidden {
      // From the scroll's offset and the list's height (the clip may not be sized yet on the first pass).
      let margin = max(list.frame.height, DewType.height(36) * 10)
      let near = CGRect(x: 0, y: clip.bounds.minY - margin, width: max(1, list.frame.width), height: list.frame.height + 2 * margin)
      let accent = colors.accent
      for (item, frame) in zip(items, itemFrames) {
        let wanted = frame.intersects(near)
        switch item {
        case .divider(let id, let title):
          var divider = dividerByID[id]
          if divider == nil, wanted {
            divider = Divider(title: title, color: accent)
            dividerByID[id] = divider
          }
          if let divider {
            divider.frame = frame
            ordered.append(divider)
          }
        case .page(let page):
          var row = rowByID[page.id]
          if row == nil, wanted {
            let made = Row(app: app, page: page, unsorted: isUnsorted, opacity: opacity(of: page))
            made.onOpen = { [weak self] page in self?.openPage(page) }
            made.onRemove = { [weak self] page in self?.remove(page) }
            made.onRename = { [weak self] page in self?.beginRowRename(page) }
            made.onEditEnd = { [weak self] id, text in
              if let text { self?.commitRowRename(id, text: text) } else { self?.cancelRowRename(id) }
            }
            made.hovered = page.id == hoveredRow
            if page.id == renamingRow { made.beginEditing(draft: pendingRowDraft ?? page.title) }
            rowByID[page.id] = made
            row = made
          }
          if let row {
            row.frame = frame
            ordered.append(row)
          }
        }
      }
    }
    if rows.subviews != ordered { rows.subviews = ordered }
    rowViews = ordered
  }

  private func openPage(_ page: ShelfItem) {
    guard let url = page.url else { return }
    env.modals.dismiss()
    env.context.createTab(url: url, options: TabOpenOptions(switchToTab: true))
  }

  // MARK: A page's name

  /// The draft a row made later takes (a UI scenario's typed name, for a row not made yet).
  private var pendingRowDraft: String?

  /// The pencil (or a UI scenario): the row's title becomes a field, its typed name `draft` (the page's own title by
  /// default). Another row's edit is kept first.
  private func beginRowRename(_ page: ShelfItem, draft: String? = nil) {
    if let editing = renamingRow, editing != page.id { commitRowRename(editing, text: rowByID[editing]?.editedText ?? pendingRowDraft) }
    let text = draft ?? page.title
    renamingRow = page.id
    pendingRowDraft = text
    rowByID[page.id]?.beginEditing(draft: text)
    let edit = ClickAway.Edit()
    rowEdit = edit
    let id = page.id
    let env = self.env
    let row = rowByID[page.id]
    rowClickAway.watch(edit) { [weak self] in
      if let self {
        self.commitRowRename(id, text: self.rowByID[id]?.editedText ?? row?.editedText ?? text)
      } else if let typed = row?.editedText {
        // The sheet closed under it: the name typed is kept all the same.
        Self.renamePage(id, to: typed, env: env)
      }
    }
  }

  /// Renames every copy of the page (`renameShelfPage`); unchanged, nothing (a plain row isn't marked by just looking).
  /// Only while `id` is the row being edited: a field's late focus loss doesn't end another row's edit.
  private func commitRowRename(_ id: String, text: String?) {
    guard renamingRow == id else { return }
    endRowEdit(id)
    guard let text else { return }
    Self.renamePage(id, to: text, env: env)
  }

  private static func renamePage(_ id: String, to text: String, env: CommandEnvironment) {
    guard let page = env.context.shelfLibrary?.shelfItem(id), text.trimmingCharacters(in: .whitespacesAndNewlines) != page.title else { return }
    env.context.renameShelfPage(id, to: text)
  }

  /// Esc: the row as it was.
  private func cancelRowRename(_ id: String) {
    guard renamingRow == id else { return }
    endRowEdit(id)
  }

  private func endRowEdit(_ id: String) {
    renamingRow = nil
    pendingRowDraft = nil
    rowEdit?.open = false
    rowEdit = nil
    rowClickAway.watch(nil)
    rowByID[id]?.endEditing()
  }

  private func remove(_ page: ShelfItem) {
    if isUnsorted {
      env.context.removeFromShelves([page.id], toastTitle: "Cleared from Unsorted", menuName: "Clear from Unsorted", subtitle: page.displayTitle)
    } else {
      env.context.removeFromShelves([page.id], toastTitle: "Removed from \(shownTitle)", menuName: "Remove from Shelf", subtitle: page.displayTitle)
    }
  }

  // MARK: Layout

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let background = colors.background
    // The caption line (`HStack(alignment: .firstTextBaseline, spacing: 4)`): the text's baseline the caption font's
    // ascender down; the symbol on it as a symbol sits on a baseline (centered on its font's cap height).
    let baseline = Shelves.captionFont.ascender
    var x: CGFloat = 0
    let captionColor = NSColor.secondaryLabelColor.opacity(0.5)
    if let image = SymbolImages.image(isUnsorted ? "clock" : "doc.on.doc", pointSize: 10, weight: .semibold, color: captionColor,
                                     appearance: appearance, scale: scale) {
      image.apply(to: captionIcon)
      let capMid = baseline - DewType.font(10, weight: .semibold).capHeight / 2
      captionIcon.frame = CGRect(x: 0, y: capMid - image.size.height / 2, width: image.size.width, height: image.size.height)
      x = image.size.width + 4
    }
    let cs = caption.intrinsicContentSize
    caption.frame = CGRect(x: x - 2, y: baseline - caption.firstBaselineOffsetFromTop, width: min(cs.width, bounds.width - x + 2), height: cs.height)
    // The card.
    let cardFrame = CGRect(x: 0, y: Shelves.headHeight, width: bounds.width, height: Shelves.cardHeight)
    card.frame = cardFrame
    card.layer?.backgroundColor = background.cgColor(in: appearance)
    border.frame = bounds
    border.path = Shapes.continuous(cardFrame, radius: 15)
    border.strokeColor = NSColor.secondaryLabelColor.opacity(0.2).cgColor(in: appearance)
    shadowLayer.frame = cardFrame
    shadowLayer.shadowPath = Shapes.continuous(CGRect(origin: .zero, size: cardFrame.size), radius: 15)
    shadowLayer.shadowColor = NSColor(white: 0.1, alpha: 1).cgColor(in: appearance)
    shadowLayer.shadowRadius = 3
    shadowLayer.shadowOffset = Shadow.offset(down: 2, for: shadowLayer)
    let inner = card.bounds.insetBy(dx: 20, dy: 20)
    // Title (or its field) and the icon chip.
    let chipFrame = CGRect(x: inner.maxX - 28, y: inner.minY, width: 28, height: 28)
    chip.frame = chipFrame
    let titleRoom = chipFrame.minX - 2 - inner.minX
    let ts = title.intrinsicContentSize
    title.frame = CGRect(x: inner.minX - 2, y: chipFrame.midY - ts.height / 2, width: max(0, min(ts.width, titleRoom + 4)), height: ts.height)
    title.isHidden = renaming
    if let field = renameField {
      // The cell draws its text 2 pt in: the field starts 2 pt left of the text and is 4 pt wider.
      let fh = ceil(field.intrinsicContentSize.height)
      field.frame = CGRect(x: inner.minX - 2, y: chipFrame.midY - fh / 2, width: max(0, titleRoom + 4), height: fh)
    }
    // The pages (or the empty state), under the header's 5 + 10 pt, above the buttons' 10.
    let buttonsTop = inner.maxY - Shelves.buttonHeight
    let area = CGRect(x: inner.minX, y: chipFrame.maxY + 5 + 10, width: inner.width, height: max(0, buttonsTop - 10 - (chipFrame.maxY + 15)))
    let empty = sections.isEmpty
    list.isHidden = empty
    emptyText.isHidden = !empty
    emptyIcon.isHidden = !empty
    if empty {
      // `VStack(spacing: 6)`: the symbol over the hint, 10 pt in, centered in the room.
      let textWidth = area.width - 20
      emptyText.preferredMaxLayoutWidth = textWidth + 4
      let es = emptyText.intrinsicContentSize
      let symbol = SymbolImages.image(isUnsorted ? "tray" : "books.vertical", pointSize: 22, color: NSColor.secondaryLabelColor.opacity(0.5),
                                     appearance: appearance, scale: scale)
      let iconHeight = symbol?.size.height ?? 0
      let block = iconHeight + 6 + es.height
      let top = area.minY + (area.height - block) / 2
      if let symbol {
        symbol.apply(to: emptyIcon)
        emptyIcon.frame = CGRect(x: area.midX - symbol.size.width / 2, y: top, width: symbol.size.width, height: symbol.size.height)
      }
      emptyText.frame = CGRect(x: area.minX + 10 - 2, y: top + iconHeight + 6, width: textWidth + 4, height: es.height)
    } else {
      let listFrame = area.insetBy(dx: 2, dy: 0)
      // The items' frames first: resizing the list can scroll its clip, and its scroll makes rows from these.
      var y: CGFloat = 0
      itemFrames = items.map { item -> CGRect in
        let h: CGFloat
        if case .divider = item { h = Divider.height } else { h = DewType.height(36) }
        defer { y += h + 5 }
        return CGRect(x: 0, y: y, width: listFrame.width, height: h)
      }
      list.frame = listFrame
      rows.frame = CGRect(x: 0, y: 0, width: listFrame.width, height: max(listFrame.height, y - 5))
    }
    makeNearRows()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fade.frame = CGRect(x: inner.minX, y: area.maxY - 40, width: inner.width, height: 40)
    fade.colors = [background.opacity(0).cgColor(in: appearance), background.cgColor(in: appearance)]
    CATransaction.commit()
    // The buttons: Open takes the room ⋯ (44 pt, 8 pt after it) leaves.
    more.frame = CGRect(x: inner.maxX - 44, y: buttonsTop, width: 44, height: Shelves.buttonHeight)
    openButton.frame = CGRect(x: inner.minX, y: buttonsTop, width: more.frame.minX - 8 - inner.minX, height: Shelves.buttonHeight)
    openButton.cardHovered = hovering
    if !heldHover { hover.sync() }
  }

  // Its symbols and colors are drawn for the appearance: again when it changes.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  // MARK: Hover

  // The card's own hover (its 500 pt, not the caption): lifted 2 pt with a soft shadow, on `.spring()`.
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: CGRect(x: 0, y: Shelves.headHeight, width: bounds.width, height: Shelves.cardHeight),
                              options: [.mouseEnteredAndExited, .activeAlways], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // The strip reads the card under the pointer (`onPointer`): an enter or exit can come late or out of order as it scrolls.
  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { if let onPointer { onPointer(event.locationInWindow, true) } else { setHovered(true) } }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { if let onPointer { onPointer(event.locationInWindow, false) } else { setHovered(false) } }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // `cmdHover`'s `onDisappear { action(false) }`.
    if window == nil, hovering { setHovered(false) }
    // The click-away monitors go with the card (`onDisappear { watch(nil) }`); a save already on its way still runs.
    if window == nil {
      titleClickAway.watch(nil)
      rowClickAway.watch(nil)
    } else {
      takeScenarioRows()
    }
  }

  /// A UI scenario's rows (`ShelvesModalView.scenarioRows`, taken as the sheet comes in): the hovered page row, the row
  /// being renamed with its typed name, the title being renamed.
  private func takeScenarioRows() {
    let rows = ShelvesModalView.scenarioRows
    let here = Set(sections.flatMap { $0.pages.map(\.id) })
    if let id = rows.hovered, here.contains(id) {
      heldHover = true
      hover.set(id)
    }
    if let id = rows.renaming, here.contains(id), let page = env.context.shelfLibrary?.shelfItem(id) {
      beginRowRename(page, draft: rows.draft)
    }
    if rows.renamingShelf == shelfID { beginRename(draft: rows.draft) }
  }

  /// The card lifts 2 pt with its shadow, and Open shows after a second (`on`), or settles.
  func setHovered(_ on: Bool) {
    guard on != hovering else { return }
    hovering = on
    // `.spring()`: response 0.5, damping 0.825.
    let spring = AnimationPolicy.app(.spring(response: 0.5, dampingFraction: 0.825))
    // The offset alone, additively: a lift cut short blends into the drop (and back) with its speed.
    LayerMotion.set(layer!, "sublayerTransform.translation.y", to: on ? -2 : 0, animation: spring)
    LayerMotion.set(shadowLayer, "shadowOpacity", to: on ? 0.1 : 0, animation: spring)
    openButton.cardHovered = on
    needsLayout = true
  }

  // MARK: Rename

  /// Rename: the title becomes a plain field (title 2 medium, "Shelf name"), focused; Return or a click away renames, Esc
  /// leaves it as it was.
  private func beginRename(draft: String? = nil) {
    guard !isUnsorted else { return }
    // Already renaming: the draft back to the title (`draft = title`), the field kept.
    if renaming, let field = renameField {
      let text = draft ?? shownTitle
      if let editor = field.currentEditor() { editor.string = text } else { field.stringValue = text }
      return
    }
    renaming = true
    let field = NSTextField()
    field.isBordered = false
    field.isBezeled = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    DewType.track(field, 17, weight: .medium)
    field.textColor = .labelColor
    field.placeholderString = "Shelf name"
    field.stringValue = draft ?? shownTitle
    field.delegate = self
    card.addSubview(field)
    renameField = field
    needsLayout = true
    // A click away keeps the name (`savesOnClickAway(editing: renaming)`), the sheet closed by then too.
    let edit = ClickAway.Edit()
    titleEdit = edit
    let env = self.env
    let shelfID = self.shelfID
    titleClickAway.watch(edit) { [weak self] in
      if let self { self.endRename(commit: true) } else { env.context.shelfLibrary?.renameShelfItem(shelfID, to: field.stringValue) }
    }
    // `.task { titleFocused = true }`.
    DispatchQueue.main.async { [weak self, weak field] in
      guard let self, let field, self.renameField === field else { return }
      self.window?.makeFirstResponder(field)
    }
  }

  private func endRename(commit: Bool) {
    guard renaming, let field = renameField else { return }
    renaming = false
    renameField = nil
    titleEdit?.open = false
    titleEdit = nil
    titleClickAway.watch(nil)
    let draft = field.stringValue
    field.delegate = nil
    if let editor = field.currentEditor(), window?.firstResponder === editor { window?.makeFirstResponder(nil) }
    field.removeFromSuperview()
    needsLayout = true
    if commit { env.context.shelfLibrary?.renameShelfItem(shelfID, to: draft) }
  }

  /// A click away renames (`onChange(of: titleFocused)`): the focus gone, not an editing session AppKit ends and starts
  /// again itself (`Shelves.stillEditing`).
  func controlTextDidEndEditing(_ notification: Notification) {
    guard renaming, (notification.object as? NSTextField) === renameField else { return }
    let field = renameField
    // Out of the field editor's own notification first.
    DispatchQueue.main.async { [weak self, weak field] in
      guard let self, self.renameField === field, !Shelves.stillEditing(field) else { return }
      self.endRename(commit: true)
    }
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    switch selector {
    // Out of the field editor's key handling first (`onSubmit`, `onExitCommand`).
    case #selector(NSResponder.insertNewline(_:)):
      DispatchQueue.main.async { [weak self] in self?.endRename(commit: true) }
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      DispatchQueue.main.async { [weak self] in self?.endRename(commit: false) }
      return true
    default:
      return false
    }
  }

  // MARK: Icon and menu

  /// The folder icon picker in a popover under the chip (`FolderIconPicker`, arrow edge bottom): a pick sets the shelf's
  /// icon (Default its 📚) and closes it.
  private func showPicker() {
    guard !isUnsorted, picker == nil, chip.window != nil else { return }
    let env = self.env
    let shelfID = self.shelfID
    let current = shelf?.icon
    let view = IconPicker(app: app, sections: false, hasDefault: true, width: 270, selected: { current }, onPick: { [weak self] icon in
      env.context.shelfLibrary?.setShelfIcon(shelfID, to: icon ?? ShelfItem.defaultShelfIcon)
      self?.closePicker()
    })
    view.frame = CGRect(x: 0, y: 0, width: 270, height: view.popoverHeight)
    // On the frame's frost (`DewPopoverFallbackFill`), for content with no fill of its own.
    let controller = DewPopoverFallbackFill.controller(view, app: app)
    let popover = DewPopover()
    popover.contentViewController = controller
    popover.contentSize = view.frame.size
    popover.behavior = .transient
    popover.animates = app.preferences.enableAnimations
    popover.delegate = self
    popover.appearance = NSAppearance(named: app.palette.resolvedColorScheme == .dark ? .darkAqua : .aqua)
    picker = popover
    // The chip is flipped: its max Y edge is its bottom.
    popover.show(relativeTo: chip.bounds, of: chip, preferredEdge: .maxY)
  }

  private func closePicker() {
    guard let popover = picker else { return }
    picker = nil
    popover.delegate = nil
    popover.performClose(nil)
  }

  func popoverDidClose(_ notification: Notification) {
    picker = nil
  }

  /// ⋯ (a menu): Unsorted's Clear faded (n) and Clear all; a shelf's Rename, Change icon and Delete shelf (Undo in its
  /// toast puts it back). Exporting every shelf is the sheet's own Export, not a card's.
  private func showMenu() {
    Menus.menu(menuItems).popUp(positioning: nil, at: CGPoint(x: 0, y: more.bounds.maxY + 2), in: more)
  }

  private var menuItems: [DewMenuItem] {
    let env = self.env
    let title = shownTitle
    var items: [DewMenuItem] = []
    if isUnsorted {
      let now = self.now
      let faded = (env.context.shelfLibrary?.unsortedPages ?? []).filter { ShelfAging(addedAt: $0.addedAt, now: now) == .faded }
      items.append(.button("Clear faded (\(faded.count))", enabled: !faded.isEmpty) {
        env.context.removeFromShelves(faded.map(\.id), toastTitle: "Cleared \(faded.count) faded \("page".pluralize(count: faded.count))",
                                      menuName: "Clear Faded Pages", subtitle: nil)
      })
      items.append(.button("Clear all", enabled: count != 0) {
        let ids = env.context.shelfLibrary?.unsortedPages.map(\.id) ?? []
        env.context.removeFromShelves(ids, toastTitle: "Cleared Unsorted", menuName: "Clear Unsorted", subtitle: nil)
      })
    } else {
      let shelfID = self.shelfID
      items.append(.button("Rename") { [weak self] in self?.beginRename() })
      items.append(.button("Change icon") { [weak self] in self?.showPicker() })
      items.append(.divider)
      items.append(.button("Delete shelf") {
        env.context.removeFromShelves([shelfID], toastTitle: "Deleted shelf", menuName: "Delete Shelf", subtitle: title)
      })
    }
    return items
  }

  // MARK: Parts

  final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }

  /// The rows' document view: follows the pointer over them (in window coordinates; nil once it leaves).
  final class RowList: NSView {
    var onPointer: ((NSPoint?) -> Void)?
    private var tracking: NSTrackingArea?
    override var isFlipped: Bool { true }
    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the row
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }
    // Pointer action: none — highlights the row
    override func mouseEntered(with event: NSEvent) { onPointer?(event.locationInWindow) }
    // Pointer action: none — highlights the row
    override func mouseMoved(with event: NSEvent) { onPointer?(event.locationInWindow) }
    // Pointer action: none — highlights the row
    override func mouseExited(with event: NSEvent) { onPointer?(nil) }
  }

  /// A folder's divider (14 pt medium in the accent, 2 pt down; a deep folder's path cut at its head).
  final class Divider: NSView {
    private let label: Label
    func update(title: String, color: NSColor) {
      if label.stringValue != title { label.stringValue = title; needsLayout = true }
      if label.textColor?.isEqual(color) != true { label.textColor = color }
    }
    init(title: String, color: NSColor) {
      label = Label(labelWithString: title)
      super.init(frame: .zero)
      DewType.track(label, 14, weight: .medium)
      label.textColor = color
      label.lineBreakMode = .byTruncatingHead
      label.isSelectable = false
      addSubview(label)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    /// 2 pt over a line of its font (its ascender, descender and leading).
    static var height: CGFloat {
      let font = DewType.font(14, weight: .medium)
      return 2 + ceil(font.ascender - font.descender + font.leading)
    }
    override func layout() {
      super.layout()
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: -2, y: 2, width: min(s.width, bounds.width + 4), height: s.height)
    }
  }

  /// A page (36 pt): its icon (15 pt, r3.2), 10 pt, its title (secondary at 80 %), and while hovered the pencil (renames
  /// it) and ✓ (Unsorted: clears it) or ✕ (removes it), 11 pt semibold secondary in 22 pt plain buttons 10 apart; a click
  /// opens the page in a new tab and closes the sheet. Unsorted's at its age's opacity. Renaming, the title is a plain
  /// field ("The page's own title", empty gives the page its own title back): Return or focus going elsewhere keeps the
  /// name, Esc leaves it, and a click on the row opens nothing.
  final class Row: NSView, NSTextFieldDelegate {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    private(set) var page: ShelfItem
    private let app: AppState
    private let icon = StillLayer()
    private let title = Label(labelWithString: "")
    private let pencil = GlyphButton()
    private let remove = GlyphButton()
    private var field: NSTextField?
    private var observation: StateObservation?
    var onOpen: ((ShelfItem) -> Void)?
    var onRemove: ((ShelfItem) -> Void)?
    /// The pencil.
    var onRename: ((ShelfItem) -> Void)?
    /// The field closed: the page's id and the name typed (Return, focus elsewhere), or nil (Esc).
    var onEditEnd: ((String, String?) -> Void)?
    var hovered = false { didSet { if hovered != oldValue { showButtons() } } }
    /// The name being typed, while the field is open.
    var editedText: String? { field.map { $0.currentEditor()?.string ?? $0.stringValue } }

    init(app: AppState, page: ShelfItem, unsorted: Bool, opacity: Double) {
      self.app = app
      self.page = page
      super.init(frame: .zero)
      wantsLayer = true
      layer?.opacity = Float(opacity)
      icon.actions = ["contents": NSNull(), "frame": NSNull()]
      layer?.addSublayer(icon)
      DewType.track(title, 13)
      title.textColor = NSColor.secondaryLabelColor.opacity(0.8)
      title.lineBreakMode = .byTruncatingTail
      title.isSelectable = false
      addSubview(title)
      remove.symbol = unsorted ? "checkmark" : "xmark"
      remove.isHidden = true
      remove.action = { [weak self] in
        guard let self else { return }
        self.onRemove?(self.page)
      }
      pencil.symbol = "pencil"
      pencil.isHidden = true
      pencil.action = { [weak self] in
        guard let self else { return }
        self.onRename?(self.page)
      }
      addSubview(pencil)
      addSubview(remove)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityIdentifier("shelves.row.\(page.id)")
      show()
      observeIcon()
      drawIcon()
    }

    /// The page as it is now (renamed, its address changed) at its age's opacity; nothing redone when it's the same.
    func update(page: ShelfItem, opacity: Double) {
      if layer?.opacity != Float(opacity) { layer?.opacity = Float(opacity) }
      guard page != self.page else { return }
      let iconChanged = page.rowIcon != self.page.rowIcon
      self.page = page
      show()
      if iconChanged { observeIcon() }
      drawIcon()
    }

    /// The icon drawn (its page's, as the cache has it now) for `layout()` to place.
    private var iconDrawn: IconGlyph.Drawn?
    private func drawIcon() {
      let scale = window?.backingScaleFactor ?? 2
      iconDrawn = IconGlyph.draw(page.rowIcon, .init(color: nil, fontSize: 13, size: 15, height: 15, imageCornerRadius: 3.2),
                                     cache: app.commandSystem?.imageCache, offline: false, appearance: effectiveAppearance, scale: scale)
      needsLayout = true
    }

    override func viewDidChangeBackingProperties() {
      super.viewDidChangeBackingProperties()
      drawIcon()
    }

    private func show() {
      title.stringValue = page.displayTitle
      remove.setAccessibilityLabel(remove.symbol == "checkmark" ? "Clear \(page.displayTitle)" : "Remove \(page.displayTitle)")
      pencil.setAccessibilityLabel("Rename \(page.displayTitle)")
      setAccessibilityLabel(page.displayTitle)
    }

    /// The pencil and ✓ / ✕ while hovered, not while renaming.
    private func showButtons() {
      let shown = hovered && field == nil
      pencil.isHidden = !shown
      remove.isHidden = !shown
      needsLayout = true
    }

    /// The title becomes a field holding `draft`, focused (`.task { focusedRow = page.id }`).
    func beginEditing(draft: String) {
      if let field {
        if let editor = field.currentEditor() { editor.string = draft } else { field.stringValue = draft }
        return
      }
      let field = NSTextField()
      field.isBordered = false
      field.isBezeled = false
      field.drawsBackground = false
      field.focusRingType = .none
      field.usesSingleLineMode = true
      field.cell?.isScrollable = true
      field.cell?.wraps = false
      DewType.track(field, 13)
      field.textColor = .labelColor
      field.placeholderString = "The page's own title"
      field.stringValue = draft
      field.delegate = self
      AccessibilityFixes.setIdentifier("shelves.rowName.\(page.id)", on: field)
      addSubview(field)
      self.field = field
      title.isHidden = true
      showButtons()
      DispatchQueue.main.async { [weak self, weak field] in
        guard let self, let field, self.field === field else { return }
        self.window?.makeFirstResponder(field)
      }
    }

    /// The field closes; the title shows again.
    func endEditing() {
      guard let field else { return }
      self.field = nil
      field.delegate = nil
      if let editor = field.currentEditor(), window?.firstResponder === editor { window?.makeFirstResponder(nil) }
      field.removeFromSuperview()
      title.isHidden = false
      showButtons()
    }

    /// Focus gone elsewhere keeps the name (`onChange(of: focusedRow)`); an editing session AppKit ends and starts again
    /// itself isn't focus gone (`Shelves.stillEditing`).
    func controlTextDidEndEditing(_ notification: Notification) {
      guard let field, (notification.object as? NSTextField) === field else { return }
      let id = page.id
      DispatchQueue.main.async { [weak self, weak field] in
        guard let self, let field, self.field === field, !Shelves.stillEditing(field) else { return }
        self.onEditEnd?(id, field.stringValue)
      }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
      let id = page.id
      switch selector {
      // Out of the field editor's key handling first (`onSubmit`, `onExitCommand`).
      case #selector(NSResponder.insertNewline(_:)):
        let text = textView.string
        DispatchQueue.main.async { [weak self] in self?.onEditEnd?(id, text) }
        return true
      case #selector(NSResponder.cancelOperation(_:)):
        DispatchQueue.main.async { [weak self] in self?.onEditEnd?(id, nil) }
        return true
      default:
        return false
      }
    }

    /// The icon as the cache loads it (its entries are observable).
    private func observeIcon() {
      observation?.cancel()
      observation = nil
      if let url = page.rowIcon.imageURL, let cache = app.commandSystem?.imageCache {
        observation = StateObservation(value: { [weak cache] in cache?.image(for: url) }, changed: { [weak self] _ in self?.drawIcon() })
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      drawIcon()
    }

    override func layout() {
      super.layout()
      if let drawn = iconDrawn {
        drawn.apply(to: icon)
        icon.frame = drawn.frame.offsetBy(dx: 0, dy: (bounds.height - 15) / 2)
      }
      var right = bounds.width
      if hovered && field == nil {
        remove.frame = CGRect(x: right - 22, y: (bounds.height - 22) / 2, width: 22, height: 22)
        right -= 22 + 10
        pencil.frame = CGRect(x: right - 22, y: (bounds.height - 22) / 2, width: 22, height: 22)
        right -= 22 + 10
      }
      let s = title.intrinsicContentSize
      let x: CGFloat = 15 + 10
      title.frame = CGRect(x: x - 2, y: (bounds.height - s.height) / 2, width: max(0, min(s.width, right - x + 4)), height: s.height)
      if let field {
        // The row's room after the icon; the cell draws its text 2 pt in, so the field starts 2 pt left of it and is
        // 4 pt wider.
        let fh = ceil(field.intrinsicContentSize.height)
        field.frame = CGRect(x: x - 2, y: (bounds.height - fh) / 2, width: max(0, right - x + 4), height: fh)
      }
    }

    // `onTapGesture`: a click (down and up on the row) opens it; no pointing hand.
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if field == nil, bounds.contains(convert(event.locationInWindow, from: nil)) { onOpen?(page) }
    }
    override func accessibilityPerformPress() -> Bool {
      guard field == nil else { return false }
      onOpen?(page)
      return true
    }
  }

  /// A row's ✓ / ✕ (a 22 pt `.dewPlain` button: the pointing hand over it, no look of its own).
  final class GlyphButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var symbol = "xmark" { didSet { needsLayout = true } }
    var action: (() -> Void)?
    private let glyph = StillLayer()
    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      glyph.actions = ["contents": NSNull(), "frame": NSNull()]
      layer?.addSublayer(glyph)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      Pointer.button(self)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      guard let image = SymbolImages.image(symbol, pointSize: 11, weight: .semibold, color: .secondaryLabelColor, appearance: effectiveAppearance,
                                          scale: window?.backingScaleFactor ?? 2) else { return }
      image.apply(to: glyph)
      glyph.frame = CGRect(x: (bounds.width - image.size.width) / 2, y: (bounds.height - image.size.height) / 2, width: image.size.width,
                           height: image.size.height)
    }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
    override func accessibilityPerformPress() -> Bool { action?(); return true }
  }

  /// The icon on its 28 pt chip (the accent's complement at 15 %, r10; the icon 15 pt medium in an 18 pt box), a plain
  /// button (the pointing hand over it; the arrow on Unsorted's): it opens the icon picker, and does nothing on
  /// Unsorted's (disabled). Disabled, the whole label (the chip and its icon) is drawn at half opacity: Unsorted's
  /// emoji and chip come out faded (measured: the chip's fill and the emoji both exactly halfway to the
  /// card).
  final class IconChip: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    weak var app: AppState? { didSet { if app !== oldValue { observeImage() } } }
    var icon: IconSpec = .symbol(ShelfItem.unsortedIcon) { didSet { if icon != oldValue { observeImage() } } }
    var isEnabled = true {
      didSet {
        setAccessibilityEnabled(isEnabled)
        guard isEnabled != oldValue else { return }
        layer?.opacity = isEnabled ? 1 : 0.5
        Pointer.refresh(self)
      }
    }
    var action: (() -> Void)?
    private let glyph = StillLayer()
    /// The glyph as last drawn (drawn as the icon, its image in the cache, the appearance or the scale
    /// change; `layout()` only places it), and the image cache's entry for it followed by value.
    private var drawn: IconGlyph.Drawn?
    private var imageObservation: StateObservation?
    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      layer?.cornerRadius = 10
      layer?.cornerCurve = .continuous
      glyph.actions = ["contents": NSNull(), "frame": NSNull()]
      layer?.addSublayer(glyph)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      Pointer.button(self) { [weak self] in self?.isEnabled ?? false }
      redraw()
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      redraw()
    }
    override func viewDidChangeBackingProperties() {
      super.viewDidChangeBackingProperties()
      redraw()
    }

    /// A loaded icon (a page's favicon) is drawn again once the cache has it.
    private func observeImage() {
      imageObservation?.cancel()
      imageObservation = nil
      let cache = app?.commandSystem?.imageCache
      if let cache, let url = icon.imageURL {
        imageObservation = StateObservation(value: { [weak cache] in cache?.image(for: url, offline: false) },
                                           changed: { [weak self] _ in self?.redraw() })
      }
      redraw()
    }

    private func redraw() {
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      drawn = IconGlyph.draw(icon, .init(color: nil, fontSize: 15, weight: .medium, size: 18, height: 18),
                                 cache: app?.commandSystem?.imageCache, offline: false, appearance: appearance, scale: scale)
      if let drawn {
        drawn.apply(to: glyph)
        glyph.contentsScale = scale
      }
      layer?.backgroundColor = NSColor.accentComplement.opacity(0.15).cgColor(in: appearance)
      needsLayout = true
    }

    override func layout() {
      super.layout()
      if let drawn { glyph.frame = drawn.frame.offsetBy(dx: bounds.midX - 9, dy: bounds.midY - 9) }
    }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
    override func accessibilityPerformPress() -> Bool {
      guard isEnabled else { return false }
      action?()
      return true
    }
  }

  /// ⋯: Open's quiet partner, in the cancel role's colors on the card (design rule K7: `ActionColors`' fill a step up from
  /// the card, a step more hovered, a step more again pressed, and the quiet ink that reads on them in every theme), the
  /// ellipsis 16 pt semibold; 44 pt wide, r10, the flat button's press. Its menu drops under it as it's pressed, and it shows
  /// pressed while the menu is open (`actsOnPress`).
  final class MoreButton: StandardButton {
    /// The card's colors (its background under the fill): the fills and inks are made from them once, as they change.
    var colors = PaletteColors() { didSet { if colors != oldValue { recolor() } } }
    /// The ellipsis's ink at rest, and while hovered or pressed.
    private var ink: NSColor = .secondaryLabelColor
    private var hoveredInk: NSColor = .secondaryLabelColor
    private let glyph = StillLayer()
    override init(frame: NSRect) {
      super.init(frame: frame)
      radius = 10
      actsOnPress = true
      glyph.actions = ["contents": NSNull(), "frame": NSNull()]
      content.layer?.addSublayer(glyph)
      setAccessibilityRole(.menuButton)
      recolor()
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func recolor() {
      let role = ActionColors.colors(for: .cancelAction, background: colors.background, accent: colors.accent)
      color = role.fill
      hoveredColor = role.hovered
      // Pressed: the hovered fill a step up (`StandardButton`'s own), which the role's hovered ink reads on too.
      pressedColor = nil
      ink = role.ink
      hoveredInk = role.hoveredInk
      needsLayout = true
    }

    override func hoverChanged() { needsLayout = true }

    override func layout() {
      super.layout()
      let ink = hovering ? hoveredInk : self.ink
      if let image = SymbolImages.image("ellipsis", pointSize: 16, weight: .semibold, color: ink,
                                       appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: glyph)
        glyph.frame = CGRect(x: (bounds.width - image.size.width) / 2, y: (bounds.height - image.size.height) / 2, width: image.size.width,
                             height: image.size.height)
      }
    }
  }

  /// Open (a `StandardButton`: the accent desaturated, the accent hovered, r10, the background's color on it):
  /// folder.badge.plus (folder.fill.badge.plus while hovered) and, once the card's been hovered for a second, "Open"
  /// fading in over half a second (rounded, body), as Archived's Revive. Disabled: no hover fill (`hovered` is the
  /// pointer on it and enabled), no press, the arrow; its folder (and word) drawn faint on the fill (`disabledInk`).
  final class OpenButton: StandardButton {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// A disabled Open's label against its fill: about a quarter of its full contrast, on the (already quartered)
    /// button (measured: 26 %).
    static let disabledInk: Float = 0.25
    /// Its app: the palette's colors are read from it into `colors` as they change (layout reads only that copy).
    weak var app: AppState? {
      didSet {
        colors = app.map { PaletteColors($0.palette) }
        paletteObservation = app.map { app in
          PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
            self?.colors = colors
            self?.needsLayout = true
          }
        }
      }
    }
    private var colors: PaletteColors?
    private var paletteObservation: StateObservation?
    /// Enabled or not under a still pointer: the hover fill comes or goes on the style's interactive spring.
    override var isEnabled: Bool {
      didSet {
        guard isEnabled != oldValue else { return }
        content.layer?.opacity = isEnabled ? 1 : Self.disabledInk
        guard let colors, let layer else { return }
        let rest = colors.accent.saturate(by: -30)
        hoveredColor = isEnabled ? colors.accent : rest
        let fill = hovering && isEnabled ? colors.accent : rest
        LayerMotion.replace(layer, "backgroundColor", to: fill.cgColor(in: effectiveAppearance), animation: AnimationPolicy.app(.interactiveSpring()))
      }
    }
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
          // The word's room grows (or goes) on the same curve: the folder slides over as the word comes in.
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
    /// The pointer's on it (`cmdHover { hoveringOpen = $0 }`, which follows it while disabled too).
    private var pointerInside = false
    private var wordShown = false
    private var pendingWord: DispatchWorkItem?
    /// The curve the next layout's moves run on (the word coming or going), nil otherwise.
    private var layoutMotion: Animation?
    private let glyph = StillLayer()
    private let word = Label(labelWithString: "Open")
    private let wordMask = StillLayer()

    override init(frame: NSRect) {
      super.init(frame: frame)
      radius = 10
      glyph.actions = ["contents": NSNull(), "frame": NSNull()]
      content.layer?.addSublayer(glyph)
      // `.system(.body, design: .rounded)`: the inner font wins over the label's semibold 16.
      DewType.track(word, 13, design: .rounded)
      word.isSelectable = false
      word.wantsLayer = true
      word.layer?.opacity = 0
      // `Text(hoveringCard ? "Open" : "")`: the word's room grows from nothing, its letters revealed as it does.
      wordMask.backgroundColor = NSColor.black.cgColor
      wordMask.anchorPoint = .zero
      wordMask.actions = ["bounds": NSNull(), "position": NSNull()]
      word.layer?.mask = wordMask
      content.addSubview(word)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // The pointer's always followed; while disabled the hover fill is the rest color (`hoveredColor` in `layout`).
    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) {
      pointerInside = true
      super.mouseEntered(with: event)
    }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) {
      pointerInside = false
      super.mouseExited(with: event)
    }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) { if isEnabled { super.mouseDown(with: event) } }
    // Pointer action: none — a button
    override func mouseDragged(with event: NSEvent) { if isEnabled { super.mouseDragged(with: event) } }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) { if isEnabled { super.mouseUp(with: event) } }
    override func accessibilityPerformPress() -> Bool {
      guard isEnabled else { return false }
      action?()
      return true
    }

    override func hoverChanged() { needsLayout = true }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func layout() {
      if let colors {
        let rest = colors.accent.saturate(by: -30)
        color = rest
        hoveredColor = isEnabled ? colors.accent : rest
      }
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let ink = colors?.background ?? .white
      word.textColor = ink
      let ws = word.intrinsicContentSize
      let image = SymbolImages.image(pointerInside ? "folder.fill.badge.plus" : "folder.badge.plus", pointSize: 16, weight: .semibold, color: ink,
                                    appearance: appearance, scale: scale)
      let gw = image?.size.width ?? 16
      // `HStack(spacing: 5)` keeps its gap beside the empty `Text("")` too: the folder sits 2.5 pt left of center at rest.
      let total = gw + 5 + (wordShown ? ws.width - 4 : 0)
      let x = (bounds.width - total) / 2
      if let image {
        image.apply(to: glyph)
        let place = CGRect(x: x, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
        if glyph.frame != place { LayerMotion.set(glyph, frame: place, animation: layoutMotion) }
      }
      let place = CGRect(x: x + gw + 5 - 2, y: (bounds.height - ws.height) / 2, width: ws.width, height: ws.height)
      if word.frame != place { LayerMotion.set(word, frame: place, animation: layoutMotion) }
      let shown = CGRect(x: 0, y: 0, width: wordShown ? ws.width : 0, height: ws.height)
      if wordMask.frame != shown { LayerMotion.set(wordMask, frame: shown, animation: layoutMotion) }
    }
  }
}

/// "New shelf" (`NewShelfCard`): a blank caption line, then a card of the background color at 60 % (full while hovered
/// or naming) with a dashed outline (1 pt, dashes 5 and 4, secondary at 30 %, r15) and, centered 12 pt apart, a plus
/// (26 pt medium, the accent at 60 %, full while hovered or naming) over "New shelf" (title 3 medium, secondary). A click
/// names it in place: a centered 200 pt field (title 3 medium, "Shelf name"), focused; Return or a click away makes the
/// shelf (nothing for a blank name: the field just closes), Esc leaves it.
@MainActor
final class NewShelfCard: NSView, NSTextFieldDelegate {
  /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only brings
  /// the window forward); a background test run's posted press is no such click (`ActivatingPress`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
  private let env: CommandEnvironment
  private let app: AppState
  private let card = Face()
  private let dashes = StillShapeLayer()
  private let plus = StillLayer()
  private let label = Label(labelWithString: "New shelf")
  private var field: NSTextField?
  private var naming = false
  private var hovering = false
  private var tracking: NSTrackingArea?
  /// The card's enter or exit (`entered`) at that point in the window, for the strip that holds its hover
  /// (`Shelves.cardHover`); without one the card takes its own.
  var onPointer: ((_ windowPoint: NSPoint, _ entered: Bool) -> Void)?
  /// The open naming, for its click away (`savesOnClickAway(editing: naming)`).
  private var edit: ClickAway.Edit?
  private let clickAway = ClickAway()
  /// The palette's colors as last read.
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?

  init(env: CommandEnvironment, app: AppState) {
    self.env = env
    self.app = app
    colors = PaletteColors(app.palette)
    super.init(frame: .zero)
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      self?.colors = colors
      self?.needsLayout = true
    }
    wantsLayer = true
    card.wantsLayer = true
    card.layer?.cornerRadius = 15
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    addSubview(card)
    dashes.fillColor = nil
    dashes.lineWidth = 1
    dashes.lineDashPattern = [5, 4]
    dashes.zPosition = 5
    dashes.actions = ["path": NSNull(), "strokeColor": NSNull(), "frame": NSNull()]
    layer?.addSublayer(dashes)
    plus.actions = ["contents": NSNull(), "frame": NSNull()]
    card.layer?.addSublayer(plus)
    DewType.track(label, 15, weight: .medium)
    label.textColor = .secondaryLabelColor
    label.isSelectable = false
    card.addSubview(label)
    card.setAccessibilityElement(true)
    card.setAccessibilityRole(.button)
    card.setAccessibilityLabel("New shelf")
    card.setAccessibilityIdentifier("shelves.newShelf")
    card.onPress = { [weak self] in
      guard let self, !self.naming else { return false }
      self.beginNaming()
      return true
    }
  }

  /// The card itself: VoiceOver's button that starts naming (`.accessibilityAddTraits(.isButton)` with the tap); while
  /// naming, a group holding the field (`children: .contain`).
  final class Face: NSView {
    /// Starts naming; false while it already is (nothing to do).
    var onPress: (() -> Bool)?
    override var isFlipped: Bool { true }
    override func accessibilityPerformPress() -> Bool { onPress?() ?? false }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  // Drawn for the appearance: again when it changes.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let lit = hovering || naming
    let cardFrame = CGRect(x: 0, y: Shelves.headHeight, width: bounds.width, height: Shelves.cardHeight)
    card.frame = cardFrame
    card.layer?.backgroundColor = colors.background.opacity(lit ? 1 : 0.6).cgColor(in: appearance)
    dashes.frame = bounds
    // `strokeBorder`: the line inside the shape, its corners 0.5 pt tighter.
    dashes.path = Shapes.continuous(cardFrame.insetBy(dx: 0.5, dy: 0.5), radius: 14.5)
    dashes.strokeColor = NSColor.secondaryLabelColor.opacity(0.3).cgColor(in: appearance)
    let symbol = SymbolImages.image("plus", pointSize: 26, weight: .medium, color: colors.accent.opacity(lit ? 1 : 0.6),
                                   appearance: appearance, scale: scale)
    let plusHeight = symbol?.size.height ?? 0
    let textHeight: CGFloat
    if let field {
      textHeight = ceil(field.intrinsicContentSize.height)
    } else {
      textHeight = label.intrinsicContentSize.height
    }
    // `VStack(spacing: 12)` centered in the card.
    let top = (cardFrame.height - (plusHeight + 12 + textHeight)) / 2
    if let symbol {
      symbol.apply(to: plus)
      plus.frame = CGRect(x: (cardFrame.width - symbol.size.width) / 2, y: top, width: symbol.size.width, height: symbol.size.height)
    }
    label.isHidden = field != nil
    if let field {
      // 200 pt wide; the cell draws its text 2 pt in, so the field is 4 pt wider.
      field.frame = CGRect(x: (cardFrame.width - 200) / 2 - 2, y: top + plusHeight + 12, width: 204, height: textHeight)
    } else {
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: (cardFrame.width - (s.width - 4)) / 2 - 2, y: top + plusHeight + 12, width: s.width, height: s.height)
    }
  }

  // Hover (`cmdHover`, no animation): the card's 500 pt.
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: CGRect(x: 0, y: Shelves.headHeight, width: bounds.width, height: Shelves.cardHeight),
                              options: [.mouseEnteredAndExited, .activeAlways], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// The card lights (`on`) or not.
  func setHovered(_ on: Bool) {
    guard on != hovering else { return }
    hovering = on
    needsLayout = true
  }

  // The strip reads the card under the pointer (`onPointer`): an enter or exit can come late or out of order as it scrolls.
  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { if let onPointer { onPointer(event.locationInWindow, true) } else { setHovered(true) } }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { if let onPointer { onPointer(event.locationInWindow, false) } else { setHovered(false) } }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil, hovering { hovering = false; needsLayout = true }
    if window == nil {
      clickAway.watch(nil)
    } else if ShelvesModalView.scenarioRows.newShelf {
      // A UI scenario's name being typed (`onAppear`).
      beginNaming(draft: ShelvesModalView.scenarioRows.draft)
    }
  }

  // `onTapGesture { naming = true }` on the card (not its caption line); no pointing hand.
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    if card.frame.contains(convert(event.locationInWindow, from: nil)) { beginNaming() }
  }
  private func beginNaming(draft: String = "") {
    guard !naming else { return }
    naming = true
    let field = NSTextField()
    field.isBordered = false
    field.isBezeled = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    field.alignment = .center
    DewType.track(field, 15, weight: .medium)
    field.textColor = .labelColor
    field.placeholderString = "Shelf name"
    field.stringValue = draft
    field.delegate = self
    card.addSubview(field)
    self.field = field
    card.setAccessibilityRole(.group)
    needsLayout = true
    // A click away makes the shelf, the sheet closed by then too (`create()`).
    let edit = ClickAway.Edit()
    self.edit = edit
    let env = self.env
    clickAway.watch(edit) { [weak self] in
      if let self {
        self.endNaming(create: true)
      } else {
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { _ = env.context.shelfLibrary?.addShelf(title: trimmed) }
      }
    }
    // `.task { focused = true }`.
    DispatchQueue.main.async { [weak self, weak field] in
      guard let self, let field, self.field === field else { return }
      self.window?.makeFirstResponder(field)
    }
  }

  /// Leaves naming (`naming = false; name = ""`), making the shelf when asked and the name isn't blank.
  private func endNaming(create: Bool) {
    guard naming, let field else { return }
    let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    naming = false
    self.field = nil
    edit?.open = false
    edit = nil
    clickAway.watch(nil)
    field.delegate = nil
    if let editor = field.currentEditor(), window?.firstResponder === editor { window?.makeFirstResponder(nil) }
    field.removeFromSuperview()
    card.setAccessibilityRole(.button)
    needsLayout = true
    guard create, !trimmed.isEmpty else { return }
    env.context.shelfLibrary?.addShelf(title: trimmed)
  }

  // Focus loss alone leaves the field as it is; a click away saves it (`clickAway`).
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    switch selector {
    // Out of the field editor's key handling first (`onSubmit`, `onExitCommand`).
    case #selector(NSResponder.insertNewline(_:)):
      DispatchQueue.main.async { [weak self] in self?.endNaming(create: true) }
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      DispatchQueue.main.async { [weak self] in self?.endNaming(create: false) }
      return true
    default:
      return false
    }
  }
}

/// A faint card that keeps the strip from looking empty with no shelves yet (`ShelfPlaceholderCard`): a blank caption
/// line, then bars in secondary at 10 % where a card's title (70 × 12, r2) and icon chip (28, r10, at the right) go, 6 pt
/// above and below them, then six 36 pt rows 13 apart of an icon (15, r3.2) and a title (50 × 8, r2) 12 pt after it, 20 pt
/// in; the bars at 70 %, all on the background color at brightness −0.02, r15, a 0.5 pt outline in secondary at 20 %.
@MainActor
final class ShelfPlaceholder: NSView {
  private let app: AppState
  private let card = ShelfCard.Flipped()
  private let bars = StillLayer()
  private let border = StillShapeLayer()
  /// The palette's colors as last read.
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?

  init(app: AppState) {
    self.app = app
    colors = PaletteColors(app.palette)
    super.init(frame: .zero)
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      self?.colors = colors
      self?.needsLayout = true
    }
    wantsLayer = true
    card.wantsLayer = true
    card.layer?.cornerRadius = 15
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    // `.brightness(-0.02)` is baked into the card's two colors (`dimmed`), not a Core Image filter on it at rest:
    // brightness shifts every channel by the same amount, so shifting each color shifts what they compose.
    addSubview(card)
    bars.opacity = 0.7
    for l in [bars, border] as [CALayer] {
      l.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull()]
    }
    card.layer?.addSublayer(bars)
    border.fillColor = nil
    border.lineWidth = 0.5
    border.zPosition = 5
    layer?.addSublayer(border)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  // Drawn for the appearance: again when it changes.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let frame = CGRect(x: 0, y: Shelves.headHeight, width: bounds.width, height: Shelves.cardHeight)
    card.frame = frame
    card.layer?.backgroundColor = Self.dimmed(colors.background, by: 0.02, in: appearance).cgColor
    border.frame = bounds
    border.path = Shapes.continuous(frame, radius: 15)
    border.strokeColor = NSColor.secondaryLabelColor.opacity(0.2).cgColor(in: appearance)
    bars.frame = card.bounds
    let inner = card.bounds.insetBy(dx: 20, dy: 20)
    // Each bar its own layer, a filled rounded rectangle (Shapes.fills).
    var shapes: [(rect: CGRect, radius: CGFloat)] = []
    // The header row (28 pt, 6 pt above and below): the title's bar centered on it, the chip at the right.
    var y = inner.minY + 6
    shapes.append((CGRect(x: inner.minX, y: y + 8, width: 70, height: 12), 2))
    shapes.append((CGRect(x: inner.maxX - 28, y: y, width: 28, height: 28), 10))
    y += 28 + 6 + 13
    for _ in 0...5 {
      shapes.append((CGRect(x: inner.minX, y: y + (36 - 15) / 2, width: 15, height: 15), 3.2))
      shapes.append((CGRect(x: inner.minX + 15 + 12, y: y + (36 - 8) / 2, width: 50, height: 8), 2))
      y += 36 + 13
    }
    Shapes.fills(bars, shapes, color: Self.dimmed(NSColor.secondaryLabelColor.opacity(0.1), by: 0.02, in: appearance).cgColor)
  }

  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { [] }

  /// `color` with SwiftUI's `.brightness(-amount)` applied (each encoded sRGB channel less `amount`, clamped at 0; it was
  /// worked in linear light, as Core Image's working space), alpha kept, resolved in `appearance`.
  static func dimmed(_ color: NSColor, by amount: CGFloat, in appearance: NSAppearance) -> NSColor {
    var rgb: NSColor?
    appearance.performAsCurrentDrawingAppearance { rgb = color.usingColorSpace(.sRGB) }
    guard let rgb else { return color }
    // In the encoded sRGB values, as the reference captures show: the placeholder is 5 levels under Unsorted's card in
    // light (255 → 250) and dark (29 → 24); in linear light a dark card went to black and a light one moved 2 (pixel
    // sweep).
    func shift(_ c: CGFloat) -> CGFloat { max(0, c - amount) }
    return NSColor(srgbRed: shift(rgb.redComponent), green: shift(rgb.greenComponent), blue: shift(rgb.blueComponent), alpha: rgb.alphaComponent)
  }
}
