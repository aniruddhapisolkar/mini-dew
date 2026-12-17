import AppKit
import DewCore

/// The update card (Updates/WhatsNewModalView.swift's `WhatsNewModalView`, in AppKit): "Dew 0.0.96 is here!", the version
/// it came from, and what changed, on a solid card, white in a light theme and dark in a dark one, with Dew's logo tile.
/// Got it (⏎) closes it; Earlier updates shows the releases before it in the same card, with Done (⏎) and Back (esc).
/// Its buttons sit as every modal's do (`ModalButtonRow`): Earlier updates  Got it, Back  Done, against the right.
/// What it holds is `WhatsNewCard` (`WhatsNewHistory.card(afterUpdateFrom:…)`, `menuCard`). It opens with what the person
/// reported that the update fixed ("Fixed what you reported", "Added what you suggested": `DewFixedReports`), from their
/// reports (looked at again as it shows). Notes are inline markdown (`code`, **bold**, *italic*). The notes area is one
/// fixed height in both views, the update and Earlier updates (`notesHeight`: a heading over three two-line notes), so the
/// card never changes size; each scrolls when longer and fades at the top (16 pt) and bottom (32 pt) while there is more
/// to scroll (0.15 s ease out).
@MainActor
enum WhatsNew {
  /// On Earlier updates as it opens (the `whatsnewearlier` UI scenario).
  static var opensOnEarlier = false

  static let width: CGFloat = 500
  static let inset: CGFloat = 36
  /// A note's font size, the space between its wrapped lines, between notes, and under a release's heading.
  static let noteSize: CGFloat = 13.5
  static let noteLineSpacing: CGFloat = 2
  static let noteSpacing: CGFloat = 8
  static let headingSpacing: CGFloat = 6
  /// The notes area's height in both views, always the same: a release's heading over three notes of two lines each,
  /// from the fonts' line heights.
  static var notesHeight: CGFloat {
    func line(_ font: NSFont) -> CGFloat { (font.ascender - font.descender + font.leading).rounded(.up) }
    let heading = line(DewType.font(noteSize, weight: .semibold))
    let note = 2 * line(DewType.font(noteSize)) + noteLineSpacing
    return (heading + headingSpacing + 3 * note + 2 * noteSpacing).rounded(.up)
  }
  static let cornerRadius: CGFloat = 18
  static let iconSize: CGFloat = 44

  static func view(app: AppState, card: WhatsNewCard, reports: ReportsStore?, dismiss: @escaping () -> Void) -> NSView {
    let view = Card(app: app, card: card, reports: reports, dismiss: dismiss)
    Task { await reports?.refresh() }
    return view
  }

  /// A note as inline markdown: whitespace kept, no blocks, links shown as their text (not clickable), `code` in the
  /// monospaced font a step smaller than the notes (12 pt, so it doesn't stretch the line) on a faint highlight (white
  /// 12 % on the dark card, black 7 % on the white one). A note that doesn't parse shows as written.
  static func rendered(_ note: String, font: NSFont, ink: NSColor, dark: Bool) -> NSAttributedString {
    // Lines broken with the standard strategy, 2 pt apart (`.lineSpacing(2)`).
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakStrategy = .standard
    paragraph.lineSpacing = 2
    let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink, .paragraphStyle: paragraph]
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    guard let parsed = try? AttributedString(markdown: note, options: options) else { return NSAttributedString(string: note, attributes: base) }
    let out = NSMutableAttributedString()
    for run in parsed.runs {
      let text = String(parsed[run.range].characters)
      var attributes = base
      let intent = run.inlinePresentationIntent ?? []
      var traits: NSFontTraitMask = []
      if intent.contains(.stronglyEmphasized) { traits.insert(.boldFontMask) }
      if intent.contains(.emphasized) { traits.insert(.italicFontMask) }
      if intent.contains(.code) {
        attributes[.font] = DewType.font(12, weight: traits.contains(.boldFontMask) ? .bold : .regular, design: .monospaced)
        attributes[.backgroundColor] = dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.07)
      } else if !traits.isEmpty {
        attributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: traits)
      }
      if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
      out.append(NSAttributedString(string: text, attributes: attributes))
    }
    return out
  }

  /// The card's colors, light (a white card) and dark (`UpdateCardInks`). Contrast on each card: secondary text and
  /// hints ≥ 4.5:1, the bullets ≥ 3:1.
  @MainActor
  struct Inks {
    let card: RGBA
    let edge: NSColor
    let ink: NSColor
    let secondary: NSColor
    let bullet: NSColor
    let secondaryFill: NSColor
    let secondaryLabel: NSColor
    let secondaryHint: NSColor

    static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }

    static let light = Inks(card: RGBA(r: 1, g: 1, b: 1), edge: NSColor.black.withAlphaComponent(0.08),
                            ink: rgb(0.11, 0.11, 0.12), secondary: rgb(0.43, 0.43, 0.45), bullet: rgb(0.56, 0.56, 0.58),
                            secondaryFill: rgb(0.94, 0.94, 0.95), secondaryLabel: rgb(0.23, 0.23, 0.24),
                            secondaryHint: rgb(0.39, 0.39, 0.40))
    static let dark = Inks(card: RGBA(r: 0.15, g: 0.15, b: 0.16), edge: NSColor.white.withAlphaComponent(0.10),
                           ink: rgb(0.95, 0.95, 0.96), secondary: rgb(0.63, 0.63, 0.65), bullet: rgb(0.56, 0.56, 0.58),
                           secondaryFill: rgb(0.23, 0.23, 0.24), secondaryLabel: rgb(0.90, 0.90, 0.92),
                           secondaryHint: rgb(0.68, 0.68, 0.70))
  }

  /// The look the card reads from the palette (layout reads this copy): the theme's darkness and accent.
  struct Look: Equatable {
    var dark = false
    var accent = NSColor.systemBlue
  }

  static func color(_ c: RGBA) -> NSColor { NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a) }

  // MARK: - The card

  final class Card: NSView {
    private let app: AppState
    private let card: WhatsNewCard
    private let reports: ReportsStore?
    private let dismiss: () -> Void
    private var look: Look
    private var lookObservation: StateObservation?
    private var reportsObservation: StateObservation?
    private var monitor: Any?
    private(set) var showingEarlier = WhatsNew.opensOnEarlier

    private let background = StillLayer()
    private let edge = StillShapeLayer()
    private let logo = StillLayer()
    private let logoEdge = StillShapeLayer()
    private let title = WrapLabel(wrappingLabelWithString: "")
    private let subtitle = Label(labelWithString: "")
    private let latest = Notes()
    private let earlier = Notes()
    private var buttons: [UpdateButton] = []
    /// Each button's part in the modals' row (`ModalButtonRow`): Got it and Done the main, Back the Cancel (esc).
    private var buttonRoles: [ActionButtonRole] = []

    init(app: AppState, card: WhatsNewCard, reports: ReportsStore?, dismiss: @escaping () -> Void) {
      self.app = app
      self.card = card
      self.reports = reports
      self.dismiss = dismiss
      look = Look(dark: app.palette.resolvedColorScheme == .dark, accent: app.palette.accent)
      super.init(frame: CGRect(x: 0, y: 0, width: WhatsNew.width, height: 1))
      wantsLayer = true
      layer?.masksToBounds = false
      for l in [background, edge, logoEdge] as [CALayer] { l.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "backgroundColor": NSNull()] }
      layer?.addSublayer(background)
      layer?.addSublayer(edge)
      logo.contentsGravity = .resizeAspect
      layer?.addSublayer(logo)
      layer?.addSublayer(logoEdge)
      DewType.track(title, 22, weight: .bold)
      title.isSelectable = false
      addSubview(title)
      ViewAnchors.tag(title, "whatsNew.title")
      DewType.track(subtitle, 13)
      addSubview(subtitle)
      addSubview(latest)
      addSubview(earlier)
      setAccessibilityElement(false)
      setAccessibilityIdentifier("modal.whatsNew")
      lookObservation = StateObservation(value: { [weak app] in
        app.map { Look(dark: $0.palette.resolvedColorScheme == .dark, accent: $0.palette.accent) } ?? Look()
      }, changed: { [weak self] _ in
        guard let self else { return }
        self.look = Look(dark: self.app.palette.resolvedColorScheme == .dark, accent: self.app.palette.accent)
        self.rebuild()
      })
      reportsObservation = StateObservation(read: { [weak self] in _ = self?.reports?.reports }, changed: { [weak self] _ in self?.rebuild() })
      rebuild()
      // A Text size change makes the lists again at the new size (their fonts are made with them).
      DewType.observe(self) { [weak self] in self?.rebuild() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var inks: Inks { look.dark ? .dark : .light }
    private var cardAppearance: NSAppearance? { NSAppearance(named: look.dark ? .darkAqua : .aqua) }

    /// The theme's accent as sRGB over the card, for the contrast maths only: the button and the ✓ draw the accent
    /// itself, never recoloured; only the inks on and beside it change.
    private var accentRGBA: RGBA {
      guard let appearance = cardAppearance else { return RGBA(r: 0.96, g: 0.38, b: 0.36) }
      return look.accent.srgbRGBA(for: appearance).composited(over: inks.card)
    }

    /// The main button's label: white where it reaches 4.5:1 on the accent, else the more readable of near-black and
    /// white; its ⏎ hint in that ink at 80 % where that still reaches 3:1, else at full.
    private var mainInks: (label: NSColor, hint: NSColor) {
      let fill = accentRGBA
      let white = RGBA(r: 1, g: 1, b: 1)
      let label = white.contrastRatio(with: fill) >= Contrast.text ? white : fill.readableInk()
      let hintOpacity: CGFloat = label.minimumContrast(over: [fill], opacity: 0.8) >= Contrast.icon ? 0.8 : 1
      return (WhatsNew.color(label), WhatsNew.color(label).withAlphaComponent(hintOpacity))
    }

    /// The ✓: the accent where it reaches 3:1 on the card, else the card's ink.
    private var checkInk: NSColor { accentRGBA.contrastRatio(with: inks.card) >= Contrast.icon ? look.accent : inks.ink }

    private var titleText: String {
      if showingEarlier { return "Earlier updates" }
      let version = card.version.isEmpty ? (card.releases.first?.version ?? "") : card.version
      return version.isEmpty ? "Dew is up to date!" : "Dew \(version) is here!"
    }

    private var subtitleText: String? {
      showingEarlier ? "Before Dew \(card.earlierBoundary)" : card.fromVersion.map { "Updated from \($0)" }
    }

    /// The lists, labels and buttons again (the look, the reports or the view changed).
    private func rebuild() {
      appearance = cardAppearance
      let inks = self.inks
      title.stringValue = titleText
      title.textColor = inks.ink
      subtitle.stringValue = subtitleText ?? ""
      subtitle.textColor = inks.secondary
      subtitle.isHidden = subtitleText == nil
      // The latest list: fixed reports, then the releases (with the "Also" label when both show).
      let fixed = DewFixedReports.shown(reports?.reports ?? [], after: card.fixesAfter, currentBuild: card.fixesThrough)
      var groups: [NSView] = []
      if !fixed.problems.isEmpty {
        groups.append(Lines(heading: "Fixed what you reported", headingFont: DewType.font(13, weight: .semibold), headingInk: inks.ink,
                            notes: fixed.problems.map(\.fixedLine), marker: .check(checkInk), inks: inks, dark: look.dark, markdown: false,
                            id: "whatsNew.fixed"))
      }
      if !fixed.ideas.isEmpty {
        groups.append(Lines(heading: "Added what you suggested", headingFont: DewType.font(13, weight: .semibold), headingInk: inks.ink,
                            notes: fixed.ideas.map(\.fixedLine), marker: .check(checkInk), inks: inks, dark: look.dark, markdown: false,
                            id: "whatsNew.added"))
      }
      var releaseRows: [NSView] = []
      if !card.releases.isEmpty {
        if !fixed.isEmpty { releaseRows.append(TextBlock(card.alsoLabel, font: DewType.font(13, weight: .semibold), ink: inks.secondary, bottom: 6)) }
        releaseRows += releaseGroups(card.releases, headings: card.releasesNeedHeadings)
      }
      // Sections end 16 pt down (`fixedSection`'s bottom padding); the releases' groups are 16 pt apart.
      latest.set(sections: groups, then: releaseRows)
      earlier.set(sections: [], then: releaseGroups(card.earlier, headings: true))
      latest.isHidden = showingEarlier
      earlier.isHidden = !showingEarlier
      // The shown view's E2E frames: the notes area and its list.
      for notes in [latest, earlier] { notes.tagE2E(notes === (showingEarlier ? earlier : latest)) }
      makeButtons()
      needsLayout = true
      superview?.needsLayout = true
    }

    private func releaseGroups(_ releases: [WhatsNewHistory.Release], headings: Bool) -> [NSView] {
      releases.enumerated().map { index, release in
        Lines(heading: headings ? "Dew \(release.version)" : nil, headingFont: DewType.font(13.5, weight: .semibold), headingInk: inks.ink,
              notes: release.notes, marker: .bullet(inks.bullet), inks: inks, dark: look.dark, markdown: true, id: nil,
              top: index == 0 ? 0 : 16)
      }
    }

    private func makeButtons() {
      buttons.forEach { $0.removeFromSuperview() }
      let main = mainInks, inks = self.inks
      if showingEarlier {
        buttons = [UpdateButton(title: "Done", hint: "return", fill: look.accent, ink: main.label, hintInk: main.hint, action: dismiss),
                   UpdateButton(title: "Back", hint: "esc", fill: inks.secondaryFill, ink: inks.secondaryLabel, hintInk: inks.secondaryHint,
                                neutral: true, action: { [weak self] in self?.show(earlier: false) })]
      } else {
        buttons = [UpdateButton(title: "Got it", hint: "return", fill: look.accent, ink: main.label, hintInk: main.hint, action: dismiss)]
        if !card.earlier.isEmpty {
          buttons.append(UpdateButton(title: "Earlier updates", hint: nil, fill: inks.secondaryFill, ink: inks.secondaryLabel,
                                      hintInk: inks.secondaryHint, neutral: true, action: { [weak self] in self?.show(earlier: true) }))
        }
      }
      buttonRoles = Array((showingEarlier ? [ActionButtonRole.mainAction, .cancelAction] : [.mainAction, .secondaryAction]).prefix(buttons.count))
      buttons.forEach { addSubview($0) }
    }

    private func show(earlier: Bool) {
      showingEarlier = earlier
      // Each list starts at its top.
      (earlier ? self.earlier : latest).scrollToTop()
      rebuild()
    }

    // MARK: Sizes

    private var contentWidth: CGFloat { WhatsNew.width - 2 * WhatsNew.inset }

    private func headerHeight(width: CGFloat) -> CGFloat {
      title.preferredMaxLayoutWidth = width
      var h = WhatsNew.iconSize + 14 + ceil(title.intrinsicContentSize.height)
      if !subtitle.isHidden { h += 4 + ceil(subtitle.intrinsicContentSize.height) }
      return h
    }

    /// The notes area: one fixed height in both views (`notesHeight`).
    private func areaHeight(width: CGFloat) -> CGFloat { WhatsNew.notesHeight }

    override var fittingSize: NSSize {
      let w = contentWidth
      let h = WhatsNew.inset + headerHeight(width: w) + 18 + areaHeight(width: w) + 24 + 40 + WhatsNew.inset
      return NSSize(width: WhatsNew.width, height: ceil(h))
    }

    override func layout() {
      super.layout()
      let inks = self.inks
      let w = contentWidth
      let x = WhatsNew.inset
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      // The card: its fill (the layer's own background in Core Animation's continuous corner, Shapes.fill), its
      // shadow (the shape's alone), its 1 pt edge inside.
      Shapes.fill(background, bounds, radius: WhatsNew.cornerRadius)
      background.backgroundColor = WhatsNew.color(inks.card).cgColor
      background.shadowPath = Shapes.continuous(bounds, radius: WhatsNew.cornerRadius)
      background.shadowColor = NSColor.black.cgColor
      background.shadowOpacity = 0.35
      background.shadowRadius = 30
      // 16 pt down. The card's view is flipped, so its layers' y runs down: -16 drew the shadow 16 pt up (a pixel
      // sweep: 176 against the reference's 202 just over the card's top edge, 189 against 164 under its bottom).
      background.shadowOffset = Shadow.offset(down: 16, for: background)
      edge.frame = bounds
      edge.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: WhatsNew.cornerRadius - 0.5)
      edge.fillColor = nil
      edge.lineWidth = 1
      edge.strokeColor = inks.edge.cgColor
      // The logo tile: the icon picked in Settings › App icon, in the card's look, with the sign-in card's 7 % hairline.
      var y = WhatsNew.inset
      let size = WhatsNew.iconSize
      logo.frame = CGRect(x: x, y: y, width: size, height: size)
      // Drawn at its pixels (`DewMarkImage.tile`): the 512 px picture shrunk by the layer itself came out jagged.
      logo.contents = DewMarkImage.tile(points: size, dark: look.dark, scale: window?.backingScaleFactor ?? 2)
      logoEdge.frame = logo.frame
      logoEdge.path = Shapes.continuous(CGRect(x: 0.25, y: 0.25, width: size - 0.5, height: size - 0.5), radius: size * 0.225)
      logoEdge.fillColor = nil
      logoEdge.lineWidth = 0.5
      logoEdge.strokeColor = (look.dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.07)).cgColor
      CATransaction.commit()
      y += size + 14
      title.preferredMaxLayoutWidth = w
      let th = ceil(title.intrinsicContentSize.height)
      title.frame = CGRect(x: x - 2, y: y, width: w + 4, height: th)
      y += th
      if !subtitle.isHidden {
        let s = subtitle.intrinsicContentSize
        subtitle.frame = CGRect(x: x - 2, y: y + 4, width: min(w + 4, ceil(s.width) + 4), height: ceil(s.height))
        y += 4 + ceil(s.height)
      }
      y += 18
      let area = areaHeight(width: w)
      for notes in [latest, earlier] { notes.frame = CGRect(x: x, y: y, width: w, height: area) }
      y += area + 24
      // The modals' row (`ModalButtonRow`): against the right, the main rightmost (Earlier updates  Got it; Back  Done).
      if let frames = ModalButtonRow.frames(widths: buttons.map(\.width), roles: buttonRoles, x: x, inner: w, y: y, height: 40) {
        for (button, frame) in zip(buttons, frames) { button.frame = frame }
      } else {
        var bx = x
        for button in buttons {
          let bw = button.width
          button.frame = CGRect(x: bx, y: y, width: bw, height: 40)
          bx += bw + 8
        }
      }
    }

    // MARK: Keys

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      guard window != nil else {
        // `.onDisappear { reports?.quietFixes = nil }`.
        reports?.quietFixes = nil
        return
      }
      // ⏎ is the main button; esc goes Back from Earlier updates, else closes (`keyButtons`).
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor else { return event }
        if event.matches(keyCapTokens: ["return"]) {
          self.dismiss()
          return nil
        }
        if event.matches(keyCapTokens: ["esc"]) {
          if self.showingEarlier { self.show(earlier: false) } else { self.dismiss() }
          return nil
        }
        return event
      }
    }

    override func viewDidChangeBackingProperties() {
      super.viewDidChangeBackingProperties()
      rebuild()
    }
  }

  // MARK: - The notes area

  /// A list that scrolls when longer than its frame (the scroller clear of it, 12 pt), fading at the top (16 pt) and
  /// bottom (32 pt) only while more is above or below.
  final class Notes: NSView {
    private let scroll = NSScrollView()
    private let stack = CappedScroll.Stack()
    private let fade = StillGradientLayer()
    /// The rows' laid-out height (at the width the scroller leaves them).
    private var laidHeight: CGFloat = 0
    private var moreAbove = false
    private var moreBelow = false

    /// `whatsNew.notes` (this area) and `whatsNew.list` (its rows) while it's the view shown.
    func tagE2E(_ shown: Bool) {
      ViewAnchors.untag(self)
      ViewAnchors.untag(stack)
      guard shown else { return }
      ViewAnchors.tag(self, "whatsNew.notes")
      ViewAnchors.tag(stack, "whatsNew.list")
    }

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      stack.spacing = 0
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      // The Mac's scroller style: a legacy scroller (no trackpad) sits beside the rows and takes its width from them.
      scroll.documentView = stack
      scroll.wantsLayer = true
      scroll.contentView.postsBoundsChangedNotifications = true
      addSubview(scroll)
      NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The rows' width: clear of the scroll bar.
    private func rowsWidth(_ width: CGFloat) -> CGFloat { max(1, width - 12) }

    func set(sections: [NSView], then rows: [NSView]) {
      stack.rows = sections + rows
      needsLayout = true
    }

    /// The list's height at `width` with no scroller beside it: what sizes the notes area.
    func contentHeight(width: CGFloat) -> CGFloat { stack.height(for: rowsWidth(width)) }

    func scrollToTop() {
      scroll.contentView.scroll(to: .zero)
      scroll.reflectScrolledClipView(scroll.contentView)
    }

    @objc private func scrolled() { updateFade(animated: true) }

    override func layout() {
      super.layout()
      scroll.frame = bounds
      // A legacy scroller shows (and narrows the rows) only while the list is longer than the area.
      var width = bounds.width
      if scroll.scrollerStyle == .legacy, contentHeight(width: width) > bounds.height + 0.5 {
        width -= NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
      }
      laidHeight = stack.height(for: rowsWidth(width))
      stack.frame = CGRect(x: 0, y: 0, width: rowsWidth(width), height: max(laidHeight, bounds.height))
      scroll.tile()
      updateFade(animated: false)
    }

    private func updateFade(animated: Bool) {
      let clip = scroll.contentView.bounds
      let total = laidHeight
      let below = clip.maxY < total - 1
      let above = clip.minY > 1
      let changed = below != moreBelow || above != moreAbove
      moreBelow = below
      moreAbove = above
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      fade.frame = bounds
      fade.startPoint = CGPoint(x: 0.5, y: 0)
      fade.endPoint = CGPoint(x: 0.5, y: 1)
      let h = max(1, bounds.height)
      fade.locations = [0, NSNumber(value: Double(min(0.5, 16 / h))), NSNumber(value: Double(max(0.5, 1 - 32 / h))), 1]
      scroll.layer?.mask = fade
      CATransaction.commit()
      let black = NSColor.black
      // Its start (y 0) is the top: the scroll view's layer is flipped. Pixel sweep, 20 Nov: with the bottom first, the
      // first line faded while more was below, and the last one once scrolled to the end.
      let colors = [black.withAlphaComponent(above ? 0 : 1).cgColor, black.cgColor, black.cgColor, black.withAlphaComponent(below ? 0 : 1).cgColor]
      LayerMotion.replace(fade, "colors", to: colors, animation: animated && changed ? AnimationPolicy.app(.easeOut(duration: 0.15)) : nil)
    }
  }

  /// A line of text with room under it (the "Also in this update" label).
  final class TextBlock: NSView, DialogContent {
    private let label = WrapLabel(wrappingLabelWithString: "")
    private let bottom: CGFloat
    init(_ text: String, font: NSFont, ink: NSColor, bottom: CGFloat) {
      self.bottom = bottom
      super.init(frame: .zero)
      label.stringValue = text
      label.font = font
      label.textColor = ink
      label.isSelectable = false
      addSubview(label)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      label.preferredMaxLayoutWidth = width
      return ceil(label.intrinsicContentSize.height) + bottom
    }
    override func layout() {
      super.layout()
      label.preferredMaxLayoutWidth = bounds.width
      label.frame = CGRect(x: -2, y: 0, width: bounds.width + 4, height: ceil(label.intrinsicContentSize.height))
    }
  }

  /// A heading (optional) over lines, each with its marker in a 10 pt column 9 pt before the text (13.5 pt, 2 pt line
  /// spacing): a release's notes ("•", 8 pt apart, 6 pt under the heading), or a fixed-reports section (✓ in the accent,
  /// 6 pt apart, 16 pt room under it, read as one by VoiceOver).
  final class Lines: NSView, DialogContent {
    enum Marker { case bullet(NSColor), check(NSColor) }
    private let heading: WrapLabel?
    private var labels: [WrapLabel] = []
    private var markers: [NSView] = []
    private var checks: [CALayer] = []
    private let lineGap: CGFloat
    /// Under the heading: 6 pt for both kinds (a release's `VStack(spacing: 6)` holds its heading and its lines' own
    /// 8-apart stack). Pixel sweep, 20 Nov: 8 put Earlier updates' first line 2 pt low.
    private let headingGap: CGFloat = 6
    private let bottom: CGFloat
    private let top: CGFloat
    private let marker: Marker
    private let markerColumn: CGFloat = 10
    private let markerGap: CGFloat = 9

    init(heading: String?, headingFont: NSFont, headingInk: NSColor, notes: [String], marker: Marker, inks: Inks, dark: Bool,
         markdown: Bool, id: String?, top: CGFloat = 0) {
      self.marker = marker
      self.top = top
      if case .check = marker { lineGap = 6; bottom = 16 } else { lineGap = 8; bottom = 0 }
      self.heading = heading.map { text in
        let label = WrapLabel(wrappingLabelWithString: text)
        label.font = headingFont
        label.textColor = headingInk
        label.isSelectable = false
        return label
      }
      super.init(frame: .zero)
      wantsLayer = true
      if let h = self.heading { addSubview(h) }
      let font = DewType.font(13.5)
      for note in notes {
        let label = WrapLabel(wrappingLabelWithString: "")
        label.isSelectable = false
        if markdown {
          label.attributedStringValue = WhatsNew.rendered(note, font: font, ink: inks.ink, dark: dark)
        } else {
          // A fixed report's line, as written (`Text(line)`).
          let paragraph = NSMutableParagraphStyle()
          paragraph.lineBreakStrategy = .standard
          paragraph.lineSpacing = 2
          label.attributedStringValue = NSAttributedString(string: note, attributes: [.font: font, .foregroundColor: inks.ink, .paragraphStyle: paragraph])
        }
        addSubview(label)
        labels.append(label)
        switch marker {
        case .bullet(let color):
          let bullet = Label(labelWithString: "•")
          bullet.font = font
          bullet.textColor = color
          addSubview(bullet)
          markers.append(bullet)
        case .check:
          let layer = StillLayer()
          layer.actions = ["contents": NSNull(), "frame": NSNull()]
          self.layer?.addSublayer(layer)
          checks.append(layer)
        }
      }
      if let id {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(([heading].compactMap { $0 } + notes).joined(separator: ", "))
        setAccessibilityIdentifier(id)
        ViewAnchors.tag(self, id)
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func textWidth(_ width: CGFloat) -> CGFloat { max(1, width - markerColumn - markerGap) }

    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      var h = top
      if let heading {
        heading.preferredMaxLayoutWidth = width
        h += ceil(heading.intrinsicContentSize.height)
      }
      for (index, label) in labels.enumerated() {
        label.preferredMaxLayoutWidth = textWidth(width)
        h += (index > 0 ? lineGap : heading != nil ? headingGap : 0) + ceil(label.intrinsicContentSize.height)
      }
      return h + bottom
    }

    override func layout() {
      super.layout()
      var y = top
      if let heading {
        heading.preferredMaxLayoutWidth = bounds.width
        let hh = ceil(heading.intrinsicContentSize.height)
        heading.frame = CGRect(x: -2, y: y, width: bounds.width + 4, height: hh)
        y += hh
      }
      let tw = textWidth(bounds.width)
      for (index, label) in labels.enumerated() {
        if index > 0 { y += lineGap } else if heading != nil { y += headingGap }
        label.preferredMaxLayoutWidth = tw
        let lh = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(x: markerColumn + markerGap - 2, y: y, width: tw + 4, height: lh)
        switch marker {
        case .bullet:
          let bullet = markers[index]
          let s = bullet.intrinsicContentSize
          bullet.frame = CGRect(x: -2, y: y, width: s.width, height: s.height)
        case .check(let color):
          if let image = SymbolImages.image("checkmark", pointSize: 11, weight: .bold, color: color, appearance: effectiveAppearance,
                                           scale: window?.backingScaleFactor ?? 2) {
            let layer = checks[index]
            image.apply(to: layer)
            // On the first line's baseline (13.5 pt text, 11 pt glyph).
            layer.frame = CGRect(x: 0, y: y + (17 - image.size.height) / 2, width: image.size.width, height: image.size.height)
          }
        }
        y += lh
      }
    }
  }

  // MARK: - The buttons

  /// `UpdateCardButton`: 40 tall, hugging its title with 16 pt each side, a key hint ("⏎", "esc") 18 pt after the
  /// title; a modal's raised key (`ModalKeyFace`, corners 8) on its fill, primary 6 % over it while hovered, flat while
  /// pressed.
  final class UpdateButton: NSView {
    /// Takes the first click into a window that isn't key (`StandardButton`'s note).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private let action: () -> Void
    private let face = ModalKeyFace()
    private let hover = StillLayer()
    /// A gray face (not the accent): the emboss's light goes to full white in light (`ModalKeyFace.neutral`).
    private let neutral: Bool
    private let label = Label(labelWithString: "")
    private let hintLabel: Label?
    private let hintSymbol = StillLayer()
    private let hint: String?
    private let hintInk: NSColor
    /// Resolved in layout with `cgColor(in:)`: a Display P3 accent kept unclamped (the Got it button's
    /// corners).
    private var fillColor = NSColor.clear
    private var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
    private var pressed = false { didSet { if pressed != oldValue { needsLayout = true } } }

    init(title: String, hint: String?, fill: NSColor, ink: NSColor, hintInk: NSColor, neutral: Bool = false,
         action: @escaping () -> Void) {
      self.action = action
      self.hint = hint
      self.hintInk = hintInk
      self.neutral = neutral
      hintLabel = hint.flatMap { $0 == "return" ? nil : Label(labelWithString: $0) }
      super.init(frame: .zero)
      wantsLayer = true
      addSubview(face, positioned: .below, relativeTo: nil)
      hover.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull()]
      layer?.addSublayer(hover)
      fillColor = fill
      label.stringValue = title
      DewType.track(label, 13, weight: .semibold)
      label.textColor = ink
      addSubview(label)
      if let hintLabel {
        DewType.track(hintLabel, 12)
        hintLabel.textColor = hintInk
        addSubview(hintLabel)
      }
      hintSymbol.actions = ["contents": NSNull(), "frame": NSNull()]
      layer?.addSublayer(hintSymbol)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel(title)
      setAccessibilityIdentifier("promptModal.button.\(title)")
      ViewAnchors.tag(self, "promptModal.button.\(title)")
      Pointer.button(self)
      // Pointer action: none — the hover look
      addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// Unclipped, so the key's shadow and bottom show under it (`ModalKeyFace`).
    override var clipsToBounds: Bool { get { false } set {} }

    /// A text's width laid out on one line: its own width up to the next whole point (the field's 2 pt insets aside).
    /// Rounded with the rest, Earlier updates came out 1 pt short.
    private static func textWidth(_ field: Label) -> CGFloat {
      ceil((field.stringValue as NSString).size(withAttributes: [.font: field.font ?? DewType.font(13)]).width)
    }

    /// The key hint's width: its text's, or the return symbol's own (11 pt medium), unrounded.
    private var hintWidth: CGFloat {
      guard let hint else { return 0 }
      if let hintLabel { return Self.textWidth(hintLabel) }
      guard hint == "return" else { return 0 }
      let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium, scale: .medium)
      return NSImage(systemSymbolName: "return", accessibilityDescription: nil)?.withSymbolConfiguration(config)?.size.width ?? 13
    }

    /// `UpdateCardButton`'s width: 16 + title + (18 + hint) + 16, laid out unrounded and snapped to whole points once
    /// (measured: "Got it ⏎" came out 99 pt so, 98 with the title and symbol rounded apart).
    var width: CGFloat {
      (16 + Self.textWidth(label) + (hint == nil ? 0 : 18 + hintWidth) + 16).rounded()
    }

    override func layout() {
      super.layout()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer?.masksToBounds = false
      if face.frame != bounds { face.frame = bounds }
      face.fill = fillColor
      face.neutral = neutral
      face.pressed = pressed
      Shapes.fill(hover, bounds, radius: 8)
      hover.backgroundColor = NSColor.labelColor.opacity(pressed ? 0.1 : hovering ? 0.06 : 0).cgColor(in: effectiveAppearance)
      let ls = label.intrinsicContentSize
      label.frame = CGRect(x: 16 - 2, y: ((bounds.height - ls.height) / 2).rounded(), width: ls.width, height: ls.height)
      var x = (16 + Self.textWidth(label) + 18).rounded()
      if let hintLabel {
        let hs = hintLabel.intrinsicContentSize
        hintLabel.frame = CGRect(x: x - 2, y: ((bounds.height - hs.height) / 2).rounded(), width: hs.width, height: hs.height)
        hintSymbol.isHidden = true
      } else if hint == "return", let image = SymbolImages.image("return", pointSize: 11, weight: .medium, color: hintInk,
                                                                 appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        hintSymbol.isHidden = false
        image.apply(to: hintSymbol)
        hintSymbol.frame = CGRect(x: x, y: ((bounds.height - image.size.height) / 2).rounded(), width: image.size.width, height: image.size.height)
        x += image.size.width
      }
      CATransaction.commit()
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { hovering = true }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { hovering = false }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) { pressed = true }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      pressed = false
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }
    override func accessibilityPerformPress() -> Bool { action(); return true }
  }
}
