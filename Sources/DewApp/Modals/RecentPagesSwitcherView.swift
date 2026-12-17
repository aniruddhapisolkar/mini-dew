import AppKit
import CoreText
import DewCore

/// Ctrl-Tab's recent pages, in AppKit: over the window while `recentPages.isVisible`, in the main window only. A click
/// outside the card cancels. The card: min(620, window − 32) wide, centered, its top max(16, (window − min(pages × 45 +
/// 44, window − 32)) / 2) down; 8 pt in; "Recent pages" (12 pt medium, secondary, 12 × 8 pt in), then the pages, 45 pt
/// each, scrolling past the window (the highlighted one kept in view): the page's icon (20 pt, a light plate behind a
/// near-black favicon in dark mode), 12 pt, its title (13 pt, one line), "– <workspace icon> <workspace>" (secondary)
/// when it's in another workspace, then the camera and microphone glyphs while it uses them; 12 pt in; the highlighted
/// one on Lazy Search's raised glass key (`LazySearchRaisedRow`). On the command bar's glass (r14, rim 1 pt in; no
/// solid fill under it in light), the panel's outline and the glass panel's shadow. It comes and goes at once (no
/// transition).
@MainActor
final class RecentPagesSwitcherView: NSView {
  /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only brings
  /// the window forward); a background test run's posted press is no such click (`ActivatingPress`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
  private let app: AppState
  private let env: CommandEnvironment
  private let cardShadow = CardShadow(style: .glassPanel)
  private let card = Card()
  private let clip = Flipped()
  private let glass: PanelGlass
  private let outline = StillShapeLayer()
  private let header = Label(labelWithString: "Recent pages")
  private let scroll = NSScrollView()
  private let list = Flipped()
  private var rows: [Row] = []
  private var shownHighlight: Int?
  private var observation: StateObservation?
  /// What `layout()` shows, as `sync()` last read it: the pages (as they are now) with the workspace each
  /// names, and the highlighted one.
  private var shownPages: [(page: TabSummary, workspace: WorkspaceSummary?)] = []
  private var highlighted = 0

  /// Lazy Search's row, grown with Text size (`DewType.height`).
  static var rowHeight: CGFloat { DewType.height(45) }

  init(app: AppState, env: CommandEnvironment) {
    self.app = app
    self.env = env
    glass = PanelGlass(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    isHidden = true
    addSubview(cardShadow)
    card.wantsLayer = true
    addSubview(card)
    clip.wantsLayer = true
    clip.layer?.masksToBounds = true
    clip.layer?.cornerCurve = .continuous
    card.addSubview(clip)
    glass.cornerRadius = 14
    glass.rimInset = 1
    clip.addSubview(glass)
    DewType.track(header, 12, weight: .medium)
    header.textColor = .secondaryLabelColor
    clip.addSubview(header)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.documentView = list
    clip.addSubview(scroll)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    card.layer?.addSublayer(outline)
    // Value-compared: a write of the same page fields (a page re-measuring its title) redraws nothing.
    observation = StateObservation(value: { [weak self] () -> Reads in
      var r = Reads()
      guard let self else { return r }
      let recent = self.env.recentPages
      r.add(recent.isVisible)
      r.add(recent.highlightedIndex)
      for page in recent.pages {
        let shown = self.env.context.tab(page.id) ?? page
        r.add(shown.id)
        r.add(shown.rowTitle)
        r.add(shown.rowIcon)
        r.add(shown.workspaceID)
        r.add(shown.isPrivate)
        r.add(shown.isCapturingCamera)
        r.add(shown.isCapturingMicrophone)
        // The icons as they load (`CommandImageCache` entries are observable), and in dark mode the accent that decides the
        // plate (`DarkFaviconPlate` asks for it only then: asking starts its extraction).
        guard recent.isVisible, let cache = self.app.commandSystem?.imageCache else { continue }
        if let url = shown.rowIcon.imageURL {
          r.add(cache.image(for: url, offline: shown.isPrivate))
          if self.app.palette.resolvedColorScheme == .dark { r.add(cache.accentColor(for: url, offline: true)) }
        }
        // The workspace icon of a row that shows one, offline as its page is.
        if shown.workspaceID != self.env.context.currentWorkspaceID,
           let url = self.env.context.workspaces.first(where: { $0.id == shown.workspaceID })?.iconSpec.imageURL {
          r.add(cache.image(for: url, offline: shown.isPrivate))
        }
      }
      r.add(self.env.context.currentWorkspaceID)
      r.add(self.env.context.workspaces.map(\.title))
      r.add(self.env.context.workspaces.map(\.iconSpec))
      r.add(self.app.palette.resolvedColorScheme)
      return r
    }, changed: { [weak self] _ in self?.sync() })
    sync()
    // A Text size change: the rows' glyphs drawn again and the card laid out at the new size.
    DewType.observe(self) { [weak self] in self?.sync() }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Clicks only while it shows: on the card, a page; elsewhere, cancel.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, env.recentPages.isVisible else { return nil }
    return super.hitTest(point) ?? self
  }

  // Pointer action: none — a click beside the card cancels the switcher
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a click beside the card cancels the switcher
  override func mouseUp(with event: NSEvent) { env.recentPages.cancel() }

  private func sync() {
    let recent = env.recentPages
    isHidden = !recent.isVisible
    guard recent.isVisible else { shownPages = []; return }
    let context = env.context
    shownPages = recent.pages.map { snapshot in
      let page = context.tab(snapshot.id) ?? snapshot
      let workspace = page.workspaceID != context.currentWorkspaceID ? context.workspaces.first { $0.id == page.workspaceID } : nil
      return (page, workspace)
    }
    highlighted = recent.highlightedIndex
    while rows.count < shownPages.count {
      let index = rows.count
      let row = Row(app: app)
      row.tap = { [weak self] in self?.env.commitRecentPage(index: index) }
      list.addSubview(row)
      rows.append(row)
    }
    while rows.count > shownPages.count { rows.removeLast().removeFromSuperview() }
    // Each row's glyphs drawn now, from the page as it is (layout only places them).
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    for (row, shown) in zip(rows, shownPages) {
      row.take(shown.page, workspace: shown.workspace, cache: app.commandSystem?.imageCache, appearance: appearance, scale: scale)
    }
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    sync()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    sync()
  }

  override func layout() {
    super.layout()
    guard !isHidden else { return }
    let appearance = effectiveAppearance
    let size = bounds.size
    let count = CGFloat(shownPages.count)
    // `RecentPagesSwitcherView(maxHeight: window − 32)` framed min(620, window − 32) wide.
    let width = min(620, size.width - 32)
    let h = ceil(header.intrinsicContentSize.height)
    let headerHeight = h + 16
    let listHeight = min(count * Self.rowHeight, max(Self.rowHeight, size.height - 32 - 44))
    let cardHeight = 8 + headerHeight + listHeight + 8
    // Half the gap above it, on a whole pixel (a half going down). Left on the half, the card's rows and words drew a
    // pixel high and blurred over two (an odd window height: recent-pages/held).
    let top = Pixel.round(max(16, (size.height - min(count * Self.rowHeight + 44, size.height - 32)) / 2),
                              scale: window?.backingScaleFactor ?? 2)
    let frame = CGRect(x: ((size.width - width) / 2).rounded(), y: top, width: width, height: cardHeight)
    card.frame = frame
    // `.clipShape(r14)` then `panelOverlay(cornerRadius: 14)`: clipped 1 pt in (r13), its 1 pt outline 0.5 pt in.
    clip.frame = card.bounds.insetBy(dx: 1, dy: 1)
    clip.layer?.cornerRadius = 13
    glass.frame = CGRect(x: -1, y: -1, width: frame.width, height: frame.height)
    outline.frame = card.bounds
    outline.path = Shapes.continuous(card.bounds.insetBy(dx: 0.5, dy: 0.5), radius: 13.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    // `glassPanelShadow()`.
    cardShadow.frame = bounds
    cardShadow.isHidden = false
    cardShadow.show([CardShadow.Card(rect: frame.insetBy(dx: 1, dy: 1), cornerRadius: 13, coverRadius: 13)], animation: nil)
    // In the clip's coordinates (1 pt in).
    let s = header.intrinsicContentSize
    header.frame = CGRect(x: 8 + 12 - 2 - 1, y: 8 + 8 - 1, width: min(s.width, width - 40), height: h)
    scroll.frame = CGRect(x: 8 - 1, y: 8 + headerHeight - 1, width: width - 16, height: listHeight)
    list.frame = CGRect(x: 0, y: 0, width: width - 16, height: count * Self.rowHeight)
    for (index, shown) in shownPages.enumerated() where index < rows.count {
      rows[index].frame = CGRect(x: 0, y: CGFloat(index) * Self.rowHeight, width: width - 16, height: Self.rowHeight)
      rows[index].show(shown.page, workspace: shown.workspace, highlighted: highlighted == index, appearance: appearance)
    }
    // `.onAppear` / `.onChange(of: highlightedIndex) { proxy.scrollTo(index) }`: the highlighted page into view.
    if shownHighlight != highlighted, highlighted < rows.count {
      shownHighlight = highlighted
      list.scrollToVisible(rows[highlighted].frame)
    }
  }

  override func viewDidHide() {
    super.viewDidHide()
    shownHighlight = nil
    // It opens at the top each time.
    scroll.contentView.scroll(to: .zero)
    scroll.reflectScrolledClipView(scroll.contentView)
  }

  /// The card takes its own clicks (the click outside it cancels): only a page does something.
  final class Card: NSView {
    override var isFlipped: Bool { true }
    // Pointer action: none — the card takes its clicks
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — the card takes its clicks
    override func mouseUp(with event: NSEvent) {}
  }

  final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }

  /// One page.
  final class Row: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private let app: AppState
    var tap: (() -> Void)?
    /// The highlight (`LazySearchHighlight(tint: nil)`), made the first time the row is highlighted.
    private var raised: LazySearchRaisedRow?
    private let plate = StillLayer()
    private let icon = StillLayer()
    private let title = Label(labelWithString: "")
    private let dash = Label(labelWithString: "–")
    private let workspaceIcon = StillLayer()
    private let workspaceTitle = Label(labelWithString: "")
    private let camera = StillLayer()
    private let microphone = StillLayer()
    /// The glyphs as `take` drew them (`show` only places them).
    private typealias Drawn = IconGlyph.Drawn
    private var iconDrawn: Drawn?
    private var workspaceIconDrawn: Drawn?
    private var showsPlate = false
    private var captureGlyphs: [String: SymbolImages.Rendered] = [:]

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(plate)
      for l in [icon, workspaceIcon, camera, microphone] { layer?.addSublayer(l) }
      for label in [title, dash, workspaceTitle] {
        DewType.track(label, 13)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
      }
      dash.textColor = .secondaryLabelColor
      workspaceTitle.textColor = .secondaryLabelColor
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      // `.buttonStyle(.dewPlain)`: the pointing hand.
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// `DarkFaviconPlate`: in dark mode, a near-black favicon (its accent's luminance under 0.08) on a light 20 pt plate.
    static func wantsPlate(_ icon: IconSpec, cache: CommandImageCache?, appearance: NSAppearance) -> Bool {
      guard ColorMath.isDark(appearance), let url = icon.imageURL, let accent = cache?.accentColor(for: url, offline: true),
            let rgb = accent.usingColorSpace(.sRGB) else { return false }
      func linear(_ c: CGFloat) -> Double { let c = Double(c); return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
      return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent) < 0.08
    }

    /// Draws the row's glyphs from the page as it is now (outside layout), and says its name for
    /// VoiceOver as a button's label: the title, the workspace part, then "Using camera" / "Using microphone".
    func take(_ page: TabSummary, workspace: WorkspaceSummary?, cache: CommandImageCache?, appearance: NSAppearance, scale: CGFloat) {
      let rowIcon = page.rowIcon
      let boxHeight = DewType.icon(rowIcon.isIconLike ? 17 : 20)
      iconDrawn = IconGlyph.draw(rowIcon, .init(color: nil, fontSize: DewType.icon(16), size: DewType.icon(20), height: boxHeight, imageCornerRadius: 3,
                                                templateRendering: true),
                                     cache: cache, offline: page.isPrivate, appearance: appearance, scale: scale)
      showsPlate = Self.wantsPlate(rowIcon, cache: cache, appearance: appearance)
      workspaceIconDrawn = workspace.flatMap {
        IconGlyph.draw($0.iconSpec, .init(color: .secondaryLabelColor, fontSize: DewType.icon(12), size: DewType.icon(16), height: DewType.icon(16)),
                       cache: cache, offline: page.isPrivate,
                           appearance: appearance, scale: scale)
      }
      captureGlyphs = [:]
      for (symbol, on) in [("mic.fill", page.isCapturingMicrophone), ("video.fill", page.isCapturingCamera)] where on {
        captureGlyphs[symbol] = SymbolImages.image(symbol, pointSize: 13, color: .labelColor, appearance: appearance, scale: scale)
      }
      var spoken = [page.rowTitle]
      if let workspace { spoken += ["–", workspace.title] }
      if page.isCapturingCamera { spoken.append("Using camera") }
      if page.isCapturingMicrophone { spoken.append("Using microphone") }
      setAccessibilityLabel(spoken.joined(separator: ", "))
      needsLayout = true
    }

    func show(_ page: TabSummary, workspace: WorkspaceSummary?, highlighted: Bool, appearance: NSAppearance) {
      let height = bounds.height, width = bounds.width
      setAccessibilitySelected(highlighted)
      // `LazySearchHighlight(tint: nil)` behind the whole row.
      LazySearchRaisedRow.place(&raised, in: self, app: app, frame: bounds, on: highlighted)
      var x: CGFloat = 12
      // `CommandRowIcon`: 16 pt in a 20 pt box (17 pt high for a glyph), turned for the `safari` compass symbol.
      let rowIcon = page.rowIcon
      let side = DewType.icon(20), boxHeight = DewType.icon(rowIcon.isIconLike ? 17 : 20)
      let box = CGRect(x: x, y: (height - boxHeight) / 2, width: side, height: boxHeight)
      if let drawn = iconDrawn {
        icon.isHidden = false
        drawn.apply(to: icon)
        icon.setAffineTransform(.identity)
        // A glyph on whole pixels.
        let placed = drawn.frame.offsetBy(dx: box.minX, dy: box.minY)
        icon.frame = rowIcon.isIconLike ? Pixel.origin(placed, scale: drawn.scale) : placed
        if rowIcon == .symbol("safari") { icon.setAffineTransform(CGAffineTransform(rotationAngle: -.pi / 2)) }
      } else {
        icon.isHidden = true
      }
      let plateRect = CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side)
      plate.isHidden = !showsPlate
      Shapes.fill(plate, plateRect, radius: 5)
      plate.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
      x += side + 12
      // The trailing glyphs, from the end.
      var end = width - 12
      for (layer, symbol, on) in [(microphone, "mic.fill", page.isCapturingMicrophone), (camera, "video.fill", page.isCapturingCamera)] {
        layer.isHidden = !on
        guard on, let g = captureGlyphs[symbol] else { continue }
        layer.contents = g.image
        layer.contentsScale = g.scale
        end -= g.size.width
        layer.frame = CGRect(x: end, y: (height - g.size.height) / 2, width: g.size.width, height: g.size.height)
        end -= 12
      }
      // `Spacer(minLength: 0)` keeps the stack's 12 pt on its leading side too.
      end -= 12
      // The title, then "– <icon> <workspace>" 12 pt after it, 4 pt apart.
      title.stringValue = page.rowTitle
      let t = title.intrinsicContentSize
      dash.isHidden = workspace == nil
      workspaceTitle.isHidden = workspace == nil
      workspaceIcon.isHidden = workspace == nil
      let titleIdeal = ceil(t.width) - 4
      var titleWidth = max(0, min(titleIdeal, end - x))
      var workspaceWidth: CGFloat = 0
      var workspaceIdeal: CGFloat = 0
      var titleFirst = true
      var suffix: CGFloat = 0
      var fixed: CGFloat = 0
      if let workspace {
        workspaceTitle.stringValue = workspace.title
        fixed = (ceil(dash.intrinsicContentSize.width) - 4) + 4 + DewType.icon(16) + 4
        workspaceIdeal = ceil(workspaceTitle.intrinsicContentSize.width) - 4
        let suffixIdeal = fixed + workspaceIdeal
        let room = max(0, end - x - 12)
        suffix = suffixIdeal
        if titleIdeal + suffixIdeal > room {
          // The HStack's share: the less flexible of the two is offered half first and takes what it needs of it; the
          // other gets the rest. Both truncate once both overflow.
          let half = room / 2
          if titleIdeal <= workspaceIdeal {
            titleWidth = min(titleIdeal, half)
            suffix = room - titleWidth
          } else {
            titleFirst = false
            suffix = min(suffixIdeal, max(fixed, half))
            titleWidth = max(0, room - suffix)
          }
        }
        workspaceWidth = max(0, min(workspaceIdeal, suffix - fixed))
      }
      title.frame = CGRect(x: x - 2, y: (height - t.height) / 2, width: titleWidth + 4, height: t.height)
      if let workspace {
        // A truncated Text is as wide as its cut line ("Long ti…"), which can be less than it was offered: the suffix
        // follows that line, and when the title was sized first it has the room that frees (sized first itself, it keeps
        // its width and the Spacer takes it).
        let shownTitle = titleWidth < titleIdeal ? Self.truncatedWidth(page.rowTitle, font: title.font ?? DewType.font(13), in: titleWidth) : titleWidth
        if titleFirst { workspaceWidth = max(0, min(workspaceIdeal, suffix + titleWidth - shownTitle - fixed)) }
        var sx = x + shownTitle + 12
        let d = dash.intrinsicContentSize
        dash.frame = CGRect(x: sx - 2, y: (height - d.height) / 2, width: d.width, height: d.height)
        sx += d.width - 4 + 4
        if let drawn = workspaceIconDrawn {
          drawn.apply(to: workspaceIcon)
          workspaceIcon.frame = drawn.frame.offsetBy(dx: sx, dy: (height - DewType.icon(16)) / 2)
        } else {
          // Nothing to draw (not loaded yet, an empty symbol): its 16 pt slot stays empty.
          workspaceIcon.contents = nil
        }
        sx += DewType.icon(16) + 4
        let ws = workspaceTitle.intrinsicContentSize
        workspaceTitle.frame = CGRect(x: sx - 2, y: (height - ws.height) / 2, width: workspaceWidth + 4, height: ws.height)
      }
    }

    /// The width of `text` cut with "…" to fit `width`, as a one-line truncated Text draws it.
    static func truncatedWidth(_ text: String, font: NSFont, in width: CGFloat) -> CGFloat {
      guard width > 0 else { return 0 }
      let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
      let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [.font: font]))
      guard let cut = CTLineCreateTruncatedLine(line, Double(width), .end, ellipsis) else { return 0 }
      return min(width, ceil(CGFloat(CTLineGetTypographicBounds(cut, nil, nil, nil))))
    }

    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { tap?() }
    }
    override func accessibilityPerformPress() -> Bool { tap?(); return true }
  }
}
