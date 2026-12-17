import AppKit
import DewCore

/// "Add a favorite" (Modals/Screens/FavoritePickerModalView.swift's `FavoritePickerModalView`, in AppKit), 740 pt on the panel
/// glass (r18, the outline): the title ("Add a favorite", title bold, the grid glyph in the accent), how many places are
/// left, the search field (38 pt, r10, primary 3.5 % / 5 % with a 0.5 pt edge), then the user's most-visited sites and
/// the web apps by category as tiles (six across, 84 pt, 10 apart; the favicon 28 pt over the name, 12 pt), or "Pin
/// <address>" for a typed address. Typing filters; ↑/↓ move by row, ⇥ by tile, ⏎ or a click adds it, ⎋ closes. A favorite app
/// is dimmed with a check and can't be picked; the highlight is the accent at 25 %.
@MainActor
final class FavoritePickerView: NSView {
  private let env: CommandEnvironment
  private let app: AppState
  private var text = ""
  private var highlight = 0
  private var highlightByMouse = false
  /// Where the pointer was when the tiles last changed under it (open, typing, keyboard scrolling): a hover only counts
  /// once it has moved from there, so a resting pointer doesn't take the highlight from the first result
  /// (`RestingPointer`, as the command bar's and the list modals' rows).
  private var restingPointer = RestingPointer()
  /// The tile under the pointer, by index, read again as the grid scrolls under a still pointer (momentum too) and on a
  /// tile's enter, move or exit (`ScrollHover`): it takes the highlight as a tile's enter did (`hover`). A scroll under
  /// a pointer resting since the keys (or the tiles) last moved under it reads nothing: the keys' highlight stays until
  /// the pointer really moves (`RestingPointer`, the rule a tile's enter follows too). From then on the highlight
  /// follows the tiles under the pointer as they scroll.
  private lazy var tileHover: ScrollHover<Int> = ScrollHover(scroll, scrolled: { [weak self] sync in
    guard let self else { return }
    guard self.restingPointer.pointerMoved() else { return }
    sync()
  }, row: { [weak self] sample in
    guard let self, let tile = sample.row(in: self.tiles) else { return nil }
    return self.tiles.firstIndex { $0 === tile }
  }, changed: { [weak self] _, index in
    if let index { self?.hover(index) }
  })
  private let visited: [FavoriteChoice]
  private let glass: PanelGlass
  private let outline = StillShapeLayer()
  private let titleIcon = StillLayer()
  private let title = Label(labelWithString: "Add a favorite")
  private let subtitle = Label(labelWithString: "")
  private let fieldBox = StillShapeLayer()
  private let glassGlyph = StillLayer()
  private var navigable: NavigableField!
  private let scroll = NSScrollView()
  private let content = FlippedContent()
  private var tiles: [Tile] = []
  private var headers: [NSTextField] = []
  private let empty = Label(labelWithString: "")
  private var observation: StateObservation?
  /// The accent, apart from what builds the tiles (`recolour`).
  private var accentObservation: StateObservation?
  /// What `layout()` shows, as `rebuild()` last read it: the sections, the places left, the accent.
  private var shownSections: [FavoritePickerSection] = []
  private var accent: NSColor = .accentMain

  static let width: CGFloat = 740
  static let columns = 6
  static let tileHeight: CGFloat = 84
  static let gridSpacing: CGFloat = 10
  static let bodyHeight: CGFloat = FavoritePicker.modalHeight - 170

  init(env: CommandEnvironment, app: AppState) {
    self.env = env
    self.app = app
    visited = FavoritePickerSites.ranked(history: env.context.favoritePickerHistory, favoriteURLs: env.context.favoriteURLs)
    glass = PanelGlass(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    glass.cornerRadius = 18
    glass.rimInset = 1
    addSubview(glass)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    layer?.addSublayer(outline)
    for l in [titleIcon, glassGlyph] { l.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()] }
    layer?.addSublayer(titleIcon)
    titleIcon.zPosition = 10
    DewType.track(title, 22, weight: .bold)
    DewType.track(subtitle, 13)
    subtitle.textColor = .secondaryLabelColor
    addSubview(title)
    addSubview(subtitle)
    fieldBox.lineWidth = 0.5
    fieldBox.actions = ["path": NSNull(), "backgroundColor": NSNull(), "strokeColor": NSNull()]
    fieldBox.fillColor = nil
    layer?.addSublayer(fieldBox)
    fieldBox.zPosition = 10
    layer?.addSublayer(glassGlyph)
    glassGlyph.zPosition = 10
    navigable = NavigableField(config())
    addSubview(navigable.field)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.documentView = content
    addSubview(scroll)
    // A scroll reads the tile under the pointer (`tileHover`).
    _ = tileHover
    empty.textColor = .secondaryLabelColor
    content.addSubview(empty)
    setAccessibilityIdentifier("appletPicker")
    restingPointer.rest()
    highlight = firstPickable(sections.flatMap(\.choices))
    observation = StateObservation(value: { [weak self] () -> Reads in
      var r = Reads()
      guard let self else { return r }
      r.add(self.env.context.favoritePlacesLeft)
      r.add(self.env.context.favoriteURLs)
      return r
    }, changed: { [weak self] _ in self?.rebuild() })
    accentObservation = StateObservation(value: { [weak app] in app?.palette.accent }, changed: { [weak self] _ in self?.recolour() })
    rebuild()
    // A Text size change: the choices made again at the new size.
    DewType.observe(self) { [weak self] in self?.rebuild() }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    drawTitle()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    drawTitle()
  }

  /// A new accent (Magic following the page in front): the glyph, the caret and each tile take it where they are. It made
  /// every tile again, so a tile pressed as the accent changed was gone before the release and the pick was lost.
  private func recolour() {
    accent = app.palette.accent
    drawTitle()
    for tile in tiles { tile.accent = accent }
    navigable?.update(config())
  }

  /// The title's grid glyph in the accent (placed by `layout()`).
  private func drawTitle() {
    if let image = SymbolImages.image("square.grid.3x2.fill", pointSize: 22, weight: .bold, color: accent, appearance: effectiveAppearance,
                                     scale: window?.backingScaleFactor ?? 2) {
      image.apply(to: titleIcon)
      titleIcon.bounds = CGRect(origin: .zero, size: image.size)
    }
    needsLayout = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { NSSize(width: Self.width, height: headerHeight + Self.bodyHeight) }

  private var sections: [FavoritePickerSection] {
    FavoritePicker.sections(query: text, visited: visited, favoriteURLs: env.context.favoriteURLs)
  }

  private func config() -> NavigableField.Config {
    let flatCount = sections.flatMap(\.choices).count
    return NavigableField.Config(placeholder: "Search sites, or type an address", text: { [weak self] in self?.text ?? "" }, setText: { [weak self] value in
      guard let self, value != self.text else { return }
      self.text = value
      self.restingPointer.rest()
      self.highlight = self.firstPickable(self.sections.flatMap(\.choices))
      self.rebuild()
    }, fontSize: 15, insertionColor: accent, numberOfOptions: flatCount, wrapAround: false,
    highlightedIndex: { [weak self] in self?.highlight ?? 0 }, setHighlightedIndex: { [weak self] index in self?.setHighlight(index, byMouse: false) },
    allowComplete: false, choose: { [weak self] index in self?.choose(index) },
    verticalMove: { [weak self] index, down in
      guard let self else { return index }
      return Self.verticalMove(from: index, down: down, sections: self.sections)
    }, cancel: { [weak self] in self?.env.modals.dismiss() })
  }

  private func firstPickable(_ flat: [FavoriteChoice]) -> Int { flat.firstIndex { !$0.isFavorite } ?? 0 }

  private func choose(_ index: Int) {
    let flat = sections.flatMap(\.choices)
    guard flat.indices.contains(index) else { return }
    let choice = flat[index]
    guard !choice.isFavorite, env.context.favoritePlacesLeft > 0 else { return }
    env.modals.dismiss()
    env.context.addFavorite(choice)
  }

  private func hover(_ index: Int) {
    guard restingPointer.pointerMoved(), highlight != index else { return }
    setHighlight(index, byMouse: true)
  }

  /// A tile's enter or move (`on`) or exit at `windowPoint`: the hover is read from there (`tileHover`); an exit lights
  /// no tile. Every move on a tile counts, as before: once the pointer has moved, it takes the highlight back from the keys.
  private func pointerCrossed(at windowPoint: NSPoint, on: Bool) {
    guard on else { return tileHover.left(at: windowPoint) }
    tileHover.sync(at: windowPoint)
    if let index = tileHover.current { hover(index) }
  }

  private func setHighlight(_ index: Int, byMouse: Bool) {
    highlight = index
    for (k, tile) in tiles.enumerated() { tile.setHighlighted(k == index) }
    guard !byMouse, tiles.indices.contains(index) else { return }
    restingPointer.rest()
    // Scrolled to it (0.12 s, easing out).
    let frame = tiles[index].frame
    let visible = scroll.contentView.bounds
    var y = visible.minY
    if frame.minY < visible.minY { y = frame.minY - 20 } else if frame.maxY > visible.maxY { y = frame.maxY - visible.height + 22 }
    guard y != visible.minY else { return }
    Self.scroll(scroll, toY: max(0, y), animation: AnimationPolicy.app(.easeOut(duration: 0.12)))
  }

  /// Scrolls `scroll` to `y` (its clip view's bounds set at once: hit testing and tracking see the end), the content then
  /// moving there on `animation` in Core Animation: an additive motion of the document's layer from where it showed.
  static func scroll(_ scroll: NSScrollView, toY y: CGFloat, animation: Animation?) {
    let clip = scroll.contentView
    let old = clip.bounds.origin.y
    clip.setBoundsOrigin(CGPoint(x: clip.bounds.origin.x, y: y))
    scroll.reflectScrolledClipView(clip)
    guard let animation, let document = scroll.documentView, let layer = document.layer,
          let motion = animation.caAnimation(keyPath: "position", in: layer) as? CABasicAnimation else { return }
    // The content moved up by `y - old` (top-down); it starts that far down, where it showed.
    var dy = y - old
    if let superlayer = layer.superlayer, !superlayer.contentsAreFlipped() { dy = -dy }
    motion.fromValue = NSValue(point: CGPoint(x: 0, y: dy))
    motion.toValue = NSValue(point: .zero)
    motion.isAdditive = true
    LayerMotion.startsShown(motion)
    layer.add(motion, forKey: "dew.scroll")
  }

  /// The tile above / below `index` (same column, clamped to the neighboring section's last row).
  static func verticalMove(from index: Int, down: Bool, sections: [FavoritePickerSection]) -> Int {
    var rows: [[Int]] = []
    var offset = 0
    for section in sections {
      let width = section.kind == .address ? 1 : columns
      var i = 0
      while i < section.choices.count {
        rows.append(Array(offset + i ..< offset + min(i + width, section.choices.count)))
        i += width
      }
      offset += section.choices.count
    }
    guard let row = rows.firstIndex(where: { $0.contains(index) }) else { return index }
    let column = rows[row].firstIndex(of: index) ?? 0
    let target = down ? row + 1 : row - 1
    guard rows.indices.contains(target) else { return index }
    return rows[target][min(column, rows[target].count - 1)]
  }

  private func rebuild() {
    accent = app.palette.accent
    let sections = self.sections
    shownSections = sections
    let left = env.context.favoritePlacesLeft
    subtitle.stringValue = "\(left) \(left == 1 ? "place" : "places") left. Pick a site, or type any address."
    drawTitle()
    let flat = sections.flatMap(\.choices)
    for tile in tiles { tile.removeFromSuperview() }
    tiles = []
    for header in headers { header.removeFromSuperview() }
    headers = []
    var k = 0
    for section in sections {
      let header = Label(labelWithString: section.title)
      DewType.track(header, 12.5, weight: .semibold)
      header.textColor = .secondaryLabelColor
      content.addSubview(header)
      headers.append(header)
      for choice in section.choices {
        let index = k
        let tile = Tile(app: app, choice: choice, address: section.kind == .address, accent: accent)
        tile.onHover = { [weak self] point, on in self?.pointerCrossed(at: point, on: on) }
        tile.onClick = { [weak self] in self?.choose(index) }
        tile.setHighlighted(index == highlight)
        content.addSubview(tile)
        tiles.append(tile)
        k += 1
      }
    }
    empty.isHidden = !flat.isEmpty
    empty.stringValue = "No site matches “\(text)”. Type a web address to add any site."
    navigable?.update(config())
    needsLayout = true
  }

  private var headerHeight: CGFloat {
    24 + ceil(title.intrinsicContentSize.height) + 4 + ceil(subtitle.intrinsicContentSize.height) + 10 + 4 + 38 + 6
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    glass.frame = bounds
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 17.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    // The title row, centered: the glyph 9 pt before the words.
    var y: CGFloat = 24
    let ts = title.intrinsicContentSize
    let iconSize = titleIcon.bounds.size
    if iconSize.width > 0 {
      let x = (bounds.width - (iconSize.width + 9 + ts.width - 4)) / 2
      titleIcon.frame = CGRect(x: x, y: y + (ts.height - iconSize.height) / 2, width: iconSize.width, height: iconSize.height)
      title.frame = CGRect(x: x + iconSize.width + 9 - 2, y: y, width: ts.width, height: ts.height)
    }
    y += ceil(ts.height) + 4
    let ss = subtitle.intrinsicContentSize
    subtitle.frame = CGRect(x: (bounds.width - ss.width) / 2, y: y, width: ss.width, height: ss.height)
    y += ceil(ss.height) + 10 + 4
    // The field.
    let box = CGRect(x: 28, y: y, width: bounds.width - 56, height: 38)
    // The fill is the layer's own background in Core Animation's continuous corner (Shapes.fill); the strokeBorder
    // stays on the path.
    Shapes.fill(fieldBox, box, radius: 10)
    fieldBox.path = Shapes.continuous(CGRect(origin: .zero, size: box.size).insetBy(dx: 0.25, dy: 0.25), radius: 10)
    fieldBox.backgroundColor = NSColor.labelColor.opacity(ColorMath.isDark(appearance) ? 0.05 : 0.035).cgColor(in: appearance)
    fieldBox.strokeColor = NSColor.labelColor.opacity(0.06).cgColor(in: appearance)
    if let image = SymbolImages.image("magnifyingglass", pointSize: 14, weight: .medium, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
      image.apply(to: glassGlyph)
      glassGlyph.frame = CGRect(x: box.minX + 12, y: box.midY - image.size.height / 2, width: image.size.width, height: image.size.height)
    }
    let fx = glassGlyph.frame.maxX + 9
    let fh = navigable.field.intrinsicContentSize.height
    // By its alignment rect: its cell's own inset falls outside it. Its origin on a whole pixel, a half
    // going down (checked 27 Nov: on a half point at 1x, its field editor grew a point each way and drew the
    // words 2 px above the reference capture's).
    navigable.field.frame = navigable.field.frame(forAlignmentRect: CGRect(x: Pixel.round(fx, scale: scale), y: Pixel.round(box.midY - fh / 2, scale: scale),
                                                                           width: box.maxX - 12 - fx, height: fh))
    y = box.maxY + 6
    // The tiles.
    scroll.frame = CGRect(x: 0, y: y, width: bounds.width, height: Self.bodyHeight)
    let inner = bounds.width - 56
    let tileWidth = (inner - CGFloat(Self.columns - 1) * Self.gridSpacing) / CGFloat(Self.columns)
    var cy: CGFloat = 0
    var k = 0
    let sections = shownSections
    if sections.flatMap(\.choices).isEmpty {
      let es = empty.intrinsicContentSize
      empty.frame = CGRect(x: (bounds.width - es.width) / 2, y: 40, width: es.width, height: es.height)
      cy = 40 + es.height
    }
    for (s, section) in sections.enumerated() where s < headers.count {
      let header = headers[s]
      cy += 12
      let hs = header.intrinsicContentSize
      header.frame = CGRect(x: 28 - 2, y: cy, width: hs.width, height: hs.height)
      cy += hs.height + 8
      if section.kind == .address {
        if k < tiles.count { tiles[k].frame = CGRect(x: 28, y: cy, width: inner, height: 52) }
        cy += 52
        k += section.choices.count
      } else {
        for (i, _) in section.choices.enumerated() where k < tiles.count {
          let col = i % Self.columns, row = i / Self.columns
          tiles[k].frame = CGRect(x: 28 + CGFloat(col) * (tileWidth + Self.gridSpacing), y: cy + CGFloat(row) * (Self.tileHeight + Self.gridSpacing),
                                  width: tileWidth, height: Self.tileHeight)
          k += 1
        }
        let rows = (section.choices.count + Self.columns - 1) / Self.columns
        cy += CGFloat(rows) * Self.tileHeight + CGFloat(max(0, rows - 1)) * Self.gridSpacing
      }
    }
    content.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(cy + 22, Self.bodyHeight))
    // Tiles made again or moved under a still pointer: its tile is read again once this pass is done.
    tileHover.syncSoon()
  }

  final class FlippedContent: NSView { override var isFlipped: Bool { true } }

  /// A tile (favicon over the name), or the typed address's row ("Pin <address>", "Pin ↩").
  final class Tile: NSView {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    /// The pointer came onto or moved on (`on`) or left the tile, at that point in the window.
    var onHover: ((_ windowPoint: NSPoint, _ on: Bool) -> Void)?
    var onClick: (() -> Void)?
    private let app: AppState
    let choice: FavoriteChoice
    private let address: Bool
    private let shape = StillShapeLayer()
    private let favicon = StillLayer()
    private let name = Label(labelWithString: "")
    private let pin = Label(labelWithString: "")
    private let favoriteBox = StillShapeLayer()
    private let check = StillLayer()
    private var highlighted = false
    private var tracking: NSTrackingArea?
    private var observation: StateObservation?
    private var tip: ToolTip?
    /// The accent as the picker last read it (`recolour`: a new one recolours the tile where it is), and the favicon as
    /// it loaded (layout reads only these).
    var accent: NSColor { didSet { if accent != oldValue { needsLayout = true } } }
    private var faviconImage: NSImage?

    init(app: AppState, choice: FavoriteChoice, address: Bool, accent: NSColor) {
      self.app = app
      self.choice = choice
      self.address = address
      self.accent = accent
      super.init(frame: .zero)
      wantsLayer = true
      for l in [shape, favoriteBox] as [CAShapeLayer] { l.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "backgroundColor": NSNull()]; layer?.addSublayer(l) }
      shape.fillColor = nil
      for l in [favicon, check] { l.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]; layer?.addSublayer(l) }
      name.lineBreakMode = address ? .byTruncatingMiddle : .byTruncatingTail
      name.maximumNumberOfLines = 1
      addSubview(name)
      DewType.track(pin, address && choice.isFavorite ? 12.5 : 11.5)
      pin.textColor = .secondaryLabelColor
      if address { addSubview(pin) }
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityLabel(choice.name)
      ViewAnchors.tag(self, "appletPicker.\(choice.id)")
      if !address {
        tip = ToolTip(on: self, app: app, text: { [choice] in choice.isFavorite ? "\(choice.name) is already a favorite" : choice.url.host() ?? choice.name })
      }
      // Only its URLs (Sendable) go into the closure.
      let faviconURL = self.choice.faviconURL, pageURL = self.choice.url
      let favicon: @MainActor @Sendable () -> NSImage? = {
        FaviconLoader.shared.rowImage(engineImage: nil, faviconURL: faviconURL, pageURL: pageURL, isPrivate: false)
      }
      faviconImage = favicon()
      observation = StateObservation(value: favicon, changed: { [weak self] _ in
        self?.faviconImage = favicon()
        self?.needsLayout = true
      })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func setHighlighted(_ on: Bool) {
      guard on != highlighted else { return }
      highlighted = on
      needsLayout = true
    }

    private func drawFavicon(size: CGFloat, at origin: CGPoint, appearance: NSAppearance, scale: CGFloat) {
      if let image = faviconImage, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
        favicon.contents = cg
        favicon.contentsGravity = .resizeAspect
        favicon.frame = CGRect(origin: origin, size: CGSize(width: size, height: size))
        favicon.cornerRadius = size * 0.21
        favicon.cornerCurve = .continuous
        favicon.masksToBounds = true
      } else if let globe = SymbolImages.image("globe", pointSize: size * 0.8, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
        favicon.contentsGravity = .resizeAspect
        globe.apply(to: favicon)
        favicon.masksToBounds = false
        favicon.cornerRadius = 0
        favicon.frame = CGRect(x: origin.x + size * 0.1, y: origin.y + size * 0.1, width: size * 0.8, height: size * 0.8)
      }
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let dark = ColorMath.isDark(appearance)
      let lit = highlighted && !choice.isFavorite
      // The tile's fill: the layer's own background in Core Animation's continuous corner (Shapes.fill); its
      // strokeBorder stays on the path.
      Shapes.fill(shape, bounds, radius: 12)
      shape.path = Shapes.continuous(bounds.insetBy(dx: 0.25, dy: 0.25), radius: 12)
      if address {
        shape.backgroundColor = (lit ? accent.opacity(0.25) : .clear).cgColor(in: appearance)
        shape.strokeColor = nil
        drawFavicon(size: 24, at: CGPoint(x: 14, y: (bounds.height - 24) / 2), appearance: appearance, scale: scale)
        let text = NSMutableAttributedString(string: "Add ", attributes: [.font: DewType.font(14), .foregroundColor: NSColor.labelColor])
        text.append(NSAttributedString(string: choice.name, attributes: [.font: DewType.font(14, weight: .semibold), .foregroundColor: NSColor.labelColor]))
        name.attributedStringValue = text
        pin.stringValue = choice.isFavorite ? "Already a favorite" : "Add ↩"
        let ps = pin.intrinsicContentSize
        let favoriteFrame = CGRect(x: bounds.width - 14 - (ps.width - 4) - (choice.isFavorite ? 0 : 12), y: (bounds.height - ps.height - 4) / 2,
                              width: ps.width - 4 + (choice.isFavorite ? 0 : 12), height: ps.height + 4)
        pin.frame = CGRect(x: favoriteFrame.minX + (choice.isFavorite ? 0 : 6) - 2, y: favoriteFrame.minY + 2, width: ps.width, height: ps.height)
        favoriteBox.isHidden = choice.isFavorite
        favoriteBox.frame = bounds
        favoriteBox.path = Shapes.continuous(favoriteFrame.insetBy(dx: 0.25, dy: 0.25), radius: 5)
        favoriteBox.fillColor = nil
        favoriteBox.strokeColor = NSColor.secondaryLabelColor.opacity(0.5).cgColor(in: appearance)
        favoriteBox.lineWidth = 0.5
        let ns = name.intrinsicContentSize
        name.frame = CGRect(x: 14 + 24 + 12 - 2, y: (bounds.height - ns.height) / 2, width: max(0, min(ns.width, favoriteFrame.minX - 8 - 50 + 4)), height: ns.height)
        check.isHidden = true
        return
      }
      shape.backgroundColor = (lit ? accent.opacity(0.25) : NSColor.labelColor.opacity(dark ? 0.05 : 0.04)).cgColor(in: appearance)
      shape.strokeColor = lit ? nil : NSColor.labelColor.opacity(dark ? 0.06 : 0.05).cgColor(in: appearance)
      shape.lineWidth = 0.5
      // The truncation in the string's own paragraph style: an attributed string without one wrapped at a word and cut
      // the line there ("Microsoft" where "Microsoft Tea…" fits).
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineBreakMode = address ? .byTruncatingMiddle : .byTruncatingTail
      name.attributedStringValue = NSAttributedString(string: choice.name, attributes: [
        .font: DewType.font(12), .foregroundColor: NSColor.labelColor.opacity(lit ? 1 : 0.72), .paragraphStyle: paragraph,
      ])
      let ns = name.intrinsicContentSize
      let stack = 28 + 9 + ns.height
      let top = (bounds.height - stack) / 2
      drawFavicon(size: 28, at: CGPoint(x: (bounds.width - 28) / 2, y: top), appearance: appearance, scale: scale)
      let nameWidth = min(ns.width, bounds.width - 12 + 4)
      name.frame = CGRect(x: (bounds.width - nameWidth) / 2, y: top + 28 + 9, width: nameWidth, height: ns.height)
      for view in [name] as [NSView] { view.alphaValue = choice.isFavorite ? 0.45 : 1 }
      favicon.opacity = choice.isFavorite ? 0.45 : 1
      // A favorite app's check: 7.5 pt heavy, readable on the accent circle (14 pt), 7 pt in.
      check.isHidden = !choice.isFavorite
      if choice.isFavorite {
        // The accent circle, the check (through `SymbolImages`) centered on it.
        let size: CGFloat = 14
        check.frame = CGRect(x: bounds.width - 7 - size, y: 7, width: size, height: size)
        check.cornerRadius = size / 2
        check.backgroundColor = accent.cgColor(in: appearance)
        if let mark = SymbolImages.image("checkmark", pointSize: 7.5, weight: .heavy, color: NSColor.white.readable(on: accent, minimum: Contrast.icon),
                                        appearance: appearance, scale: scale) {
          mark.apply(to: check)
          check.contentsGravity = .center
        }
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the favorite
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // The picker reads the tile under the pointer: an enter or exit can come late or out of order as the grid scrolls.
    // Pointer action: none — highlights the favorite
    override func mouseEntered(with event: NSEvent) { onHover?(event.locationInWindow, true) }
    // Pointer action: none — highlights the favorite
    override func mouseMoved(with event: NSEvent) { onHover?(event.locationInWindow, true) }
    // Pointer action: none — highlights the favorite
    override func mouseExited(with event: NSEvent) { onHover?(event.locationInWindow, false) }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
  }
}
