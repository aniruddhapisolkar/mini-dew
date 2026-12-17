import AppKit
import DewCore

/// A card's button as its card lays it out: `PromptCard.ActionButton`, or `SplitButton` for one with more answers.
@MainActor
protocol PromptCardButtonView: NSView {
  /// Its width at its ideal size (the row is picked only when every button's fits).
  var idealWidth: CGFloat { get }
  /// The narrowest it draws its title and keys whole: its words `PromptCard.minimumInset` from its sides (a row at one
  /// width short of room gives up this padding before it stacks: design rule K3).
  var minimumWidth: CGFloat { get }
  /// Its key caps (off where there's no room).
  var showsKeys: Bool { get set }
  /// Its width in a card's row of buttons (`ModalButtonRow`).
  var naturalWidth: CGFloat { get }
  /// Laid out in a card's row (its title 15 pt in), not full width.
  var inRow: Bool { get set }
}

extension PromptCard.ActionButton: PromptCardButtonView {}

extension PromptCard {
  /// The button for `spec` (`ContentModalActionButton`): a split one when it has more answers. `splitPadding`: the split
  /// one's answer's inset (`ContentModalActionButton.splitPadding`; the chat's setup card's Open keeps 10 pt each side).
  /// `raised`: a modal's button, the raised key (`ModalKeyFace`).
  static func makeButton(app: AppState, spec: Button, splitPadding: CGFloat = 15, raised: Bool = false) -> any PromptCardButtonView {
    spec.more.isEmpty ? ActionButton(app: app, raised: raised, spec: spec)
      : SplitButton(app: app, spec: spec, splitPadding: splitPadding, raised: raised)
  }

  /// `ContentModalActionButton`'s split button: the answer and an arrow with the others in Dew's list,
  /// one rounded shape (r8) with no gap, two buttons. The answer takes the width (15 pt in), the arrow 32 pt
  /// (chevron.down 11 pt bold), the title in the answer's middle (`stacked`: on the button's). A thin white line between
  /// them (45 %, 8 pt short of each end); each part darkens
  /// alone under the pointer (7 %) and while pressed (14 %), the arrow too while its list is open; no press scale, which
  /// would pull the parts apart. The arrow opens its list (`DewMenuList`) under it, or closes it when it's open; a
  /// click outside closes it too. Only the person opens a person-only list: another agent's click is refused, saying why.
  /// Raised (a modal's): the two parts on one raised key (`ModalKeyFace`) in the role's fill, each part darkening over
  /// it alone; the whole key goes flat while either is pressed or its list is open.
  final class SplitButton: NSView, PromptCardButtonView {
    private let app: AppState
    private let spec: Button
    private let answer: Part
    private let arrow: Part
    private let line = StillLayer()
    /// The raised key under both parts (a modal's split button), else nil: each part fills itself.
    private var face: ModalKeyFace?
    private var palette: PaletteColors
    private var paletteObservation: StateObservation?
    private var list: DewMenuList?
    /// When the list last closed, so the click on the arrow that closed it from outside doesn't open it again.
    private var closedAt: Date?
    var showsKeys = true
    /// The answer and the arrow lay out the same in a card's row.
    var inRow = false
    var naturalWidth: CGFloat { idealWidth }
    /// One of a card's buttons one above another, as wide as its column (Dew Agent's ask card, Set Up's card, a prompt
    /// card that stacks them): its title on the button's center line, as the others' are, moved back toward the answer's
    /// middle only as far as it must to keep 32 pt (the arrow's width) before the arrow. Off (a row, or as wide as its
    /// words): the title in the answer's middle.
    var stacked = false { didSet { if stacked != oldValue { needsLayout = true } } }

    private var id: String { spec.testID ?? "promptModal.button.\(spec.title)" }

    var idealWidth: CGFloat { answer.idealWidth + 32 }
    var minimumWidth: CGFloat { answer.minimumWidth + 32 }
    /// Its ideal size: its parts' words 12 pt above and below, as `ActionButton`'s (`ContentModalSplitPartStyle`).
    override var fittingSize: NSSize { NSSize(width: ceil(idealWidth), height: ActionButton.height) }

    init(app: AppState, spec: Button, splitPadding: CGFloat = 15, raised: Bool = false) {
      self.app = app
      self.spec = spec
      palette = PaletteColors(app.palette)
      answer = Part(app: app, role: spec.role, title: spec.title, symbol: nil, horizontalPadding: splitPadding, raised: raised)
      arrow = Part(app: app, role: spec.role, title: nil, symbol: "chevron.down", horizontalPadding: 0, raised: raised)
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 8
      layer?.cornerCurve = .continuous
      layer?.masksToBounds = !raised
      if raised {
        let face = ModalKeyFace()
        addSubview(face, positioned: .below, relativeTo: nil)
        self.face = face
        // Each part's darkening keeps the key's outer corners.
        answer.layer?.cornerRadius = 8
        answer.layer?.cornerCurve = .continuous
        answer.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        arrow.layer?.cornerRadius = 8
        arrow.layer?.cornerCurve = .continuous
        arrow.layer?.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        for part in [answer, arrow] { part.changed = { [weak self] in self?.needsLayout = true } }
        paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
          self?.palette = colors
          self?.needsLayout = true
        }
      }
      addSubview(answer)
      addSubview(arrow)
      line.zPosition = 5
      layer?.addSublayer(line)
      let id = self.id
      answer.action = spec.action
      answer.setAccessibilityLabel(spec.title)
      answer.setAccessibilityIdentifier(id)
      if let help = spec.hint ?? spec.toolTip { answer.setAccessibilityHelp(help) }
      ViewAnchors.tag(answer, id)
      arrow.action = { [weak self] in self?.openMore() }
      arrow.setAccessibilityLabel(spec.moreLabel)
      arrow.setAccessibilityIdentifier("\(id).more")
      ViewAnchors.tag(arrow, "\(id).more")
      // Dew's list, not AppKit's menu: with Dew in the background, `dew ui click` here is refused, not listed.
      arrow.opensMenu()
      ViewAnchors.tag(self, "\(id).split")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// Raised, unclipped, so the key's shadow and bottom show under it (`ModalKeyFace`).
    override var clipsToBounds: Bool {
      get { face == nil ? super.clipsToBounds : false }
      set { super.clipsToBounds = face == nil ? newValue : false }
    }

    /// The answer part, for its tooltip.
    var answerView: NSView { answer }

    override func layout() {
      super.layout()
      let w = bounds.width
      answer.frame = CGRect(x: 0, y: 0, width: max(0, w - 32), height: bounds.height)
      arrow.frame = CGRect(x: w - 32, y: 0, width: 32, height: bounds.height)
      answer.titleCenter = stacked ? max((w - 32) / 2, min(w / 2, w - 32 - 32 - answer.titleWidth / 2)) : nil
      line.frame = CGRect(x: w - 32, y: 8, width: 1, height: max(0, bounds.height - 16))
      // White on the main button's fill; the label's color, faint, on a quiet one, where white vanishes.
      line.backgroundColor = spec.role == .mainAction ? NSColor.white.withAlphaComponent(0.45).cgColor
        : NSColor.labelColor.opacity(0.16).cgColor(in: effectiveAppearance)
      guard let face else { return }
      layer?.masksToBounds = false
      if face.frame != bounds { face.frame = bounds }
      face.fill = ActionColors.colors(for: spec.role, background: palette.background, accent: palette.accent).fill
      face.neutral = ModalKeyFace.isNeutral(spec.role, hovered: false)
      face.pressed = answer.isDown || arrow.isDown
    }

    /// The arrow: opens its list, or closes it when it's open.
    private func openMore() {
      if let list, list.isShown {
        list.close()
        return
      }
      // The press on the arrow closed the open list (a click outside it): it stays closed.
      if let closedAt, Date().timeIntervalSince(closedAt) < 0.3 { return }
      if let refusal = spec.morePersonOnly, AgentInput.refuse(refusal) { return }
      DewToolTipCenter.shared.dismissAll()
      let list = DewMenuList(app: app, items: spec.moreList, id: "\(id).list", label: spec.moreLabel,
                                 hiddenFromAgents: spec.morePersonOnly != nil, wholeRows: true)
      self.list = list
      arrow.held = true
      list.present(from: arrow) { [weak self, weak list] in
        guard let self, self.list === list else { return }
        self.closedAt = Date()
        self.arrow.held = false
        self.list = nil
      }
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window == nil { list?.close() }
    }

    /// One part (`ContentModalSplitPartStyle`): the role's fill and type as a plain rectangle, darker hovered and darker
    /// still pressed or held, in both appearances.
    private final class Part: NSView {
      private let role: ActionButtonRole
      private let symbol: String?
      private let horizontalPadding: CGFloat
      /// On its split button's raised key: only its darkening drawn, over the key's fill.
      private let raised: Bool
      private let label = Label(labelWithString: "")
      private let glyph = StillLayer()
      private var hovering = false
      private var pressed = false
      var held = false { didSet { if held != oldValue { needsLayout = true; changed?() } } }
      /// Where its title's middle goes, from its leading edge (nil: its own middle).
      var titleCenter: CGFloat? { didSet { if titleCenter != oldValue { needsLayout = true } } }
      /// Pressed or held open: its raised key goes flat.
      var isDown: Bool { pressed || held }
      /// Its press or hold changed (the raised key follows).
      var changed: (() -> Void)?
      private var shownHovering: Bool?
      private var tracking: NSTrackingArea?
      private var palette: PaletteColors
      private var paletteObservation: StateObservation?
      var action: (() -> Void)?

      init(app: AppState, role: ActionButtonRole, title: String?, symbol: String?, horizontalPadding: CGFloat, raised: Bool = false) {
        self.role = role
        self.symbol = symbol
        self.horizontalPadding = horizontalPadding
        self.raised = raised
        palette = PaletteColors(app.palette)
        super.init(frame: .zero)
        wantsLayer = true
        DewType.track(label, 13, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.stringValue = title ?? ""
        label.isHidden = title == nil
        addSubview(label)
        layer?.addSublayer(glyph)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        Pointer.button(self)
        paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
          self?.palette = colors
          self?.needsLayout = true
        }
      }

      @available(*, unavailable)
      required init?(coder: NSCoder) { fatalError() }

      override var isFlipped: Bool { true }

      var idealWidth: CGFloat { titleWidth + 2 * horizontalPadding }
      var minimumWidth: CGFloat { titleWidth + 2 * min(horizontalPadding, PromptCard.minimumInset) }
      /// Its words' room from its sides: its padding, down to `PromptCard.minimumInset` where it's narrower than its ideal.
      private var inset: CGFloat {
        min(horizontalPadding, max(min(horizontalPadding, PromptCard.minimumInset), (bounds.width - titleWidth) / 2))
      }
      /// Its title's width, without the field's 2 pt either side.
      var titleWidth: CGFloat { label.isHidden ? 0 : label.intrinsicContentSize.width - 4 }

      override func accessibilityPerformPress() -> Bool {
        action?()
        return true
      }

      override func layout() {
        super.layout()
        let appearance = effectiveAppearance
        let c = ActionColors.colors(for: role, background: palette.background, accent: palette.accent, onAccent: palette.onAccent)
        // The quiet role draws as the agents' way out (`AgentDialogDecline`): its words in the label's color on a
        // light fill, never looking switched off.
        let quiet = role == .cancelAction && !raised
        let dark = ColorMath.isDark(appearance)
        let quietFill = NSColor.labelColor.opacity((dark ? 0.11 : 0.07) + (pressed || held ? 0.08 : hovering ? 0.04 : 0))
        // Raised: the key draws the role's fill; the part only darkens it (7 % hovered, 14 % pressed or held).
        let fill = raised ? NSColor.black.withAlphaComponent(pressed || held ? 0.14 : hovering ? 0.07 : 0)
          : quiet ? quietFill : pressed || held ? c.fill.darken(by: 14, invertInDarkMode: false)
          : hovering ? c.fill.darken(by: 7, invertInDarkMode: false) : c.fill
        // `.animation(.interactiveSpring(), value: hovered)`: only a change of the hover eases; the press and the rest at once.
        let hoverChanged = shownHovering.map { $0 != hovering } ?? false
        shownHovering = hovering
        LayerMotion.replace(layer!, "backgroundColor", to: fill.cgColor(in: appearance),
                                animation: hoverChanged ? AnimationPolicy.app(.interactiveSpring()) : nil)
        let ink = quiet ? NSColor.labelColor : hovering ? c.hoveredInk : c.ink
        label.textColor = ink
        let s = label.intrinsicContentSize
        let room = bounds.width - 2 * inset
        let center = titleCenter ?? bounds.width / 2
        label.frame = CGRect(x: max(inset, center - (s.width - 4) / 2) - 2, y: (bounds.height - s.height) / 2,
                             width: min(s.width, room + 4), height: s.height)
        if let symbol, let g = SymbolImages.image(symbol, pointSize: 11, weight: .bold, color: ink, appearance: appearance,
                                                 scale: window?.backingScaleFactor ?? 2) {
          g.apply(to: glyph)
          glyph.frame = CGRect(x: (bounds.width - g.size.width) / 2, y: (bounds.height - g.size.height) / 2,
                               width: g.size.width, height: g.size.height)
        }
      }

      override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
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
      override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
      // Pointer action: none — the hover look
      override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
      // The first click in a window that isn't key presses it.
      override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
      // Pointer action: none — a button
      override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true; changed?() }
      // Pointer action: none — a button
      override func mouseUp(with event: NSEvent) {
        pressed = false
        needsLayout = true
        changed?()
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
      }
    }
  }
}
