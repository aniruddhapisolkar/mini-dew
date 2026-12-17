import AppKit
import DewCore

/// Content a wide dialog lays out at its width: how tall it is there, and at most `available` (it scrolls past that).
@MainActor
protocol DialogContent: NSView {
  func height(for width: CGFloat, available: CGFloat) -> CGFloat
}

/// A command dialog in its wide style (Modals/Design/ModalDialogView.swift's `ModalDialogView` with `.wide`, and its
/// `ModalDialogPageContent`, in AppKit): 590 pt, 40 pt in at the sides and 35 at the top and bottom, leading-aligned; the
/// icon (35 pt bold in a 40 pt box, in `iconColor` or the accent, 10 above, 12 below, 2 pt out to the left), the title
/// (title bold, wrapping), the text (body, secondary, 18 above and below), any content 20 pt after, then the buttons in a
/// row 20 pt after (8 apart, left; a third cancel button pushed right), unless the content draws its own; on the panel
/// glass (r18, rim 1 pt in) with the panel outline. Return and Esc, and any button's own keys, press its button.
///
/// `maxHeight`: the card never grows past it; the content gets what's left (`DialogContent`).
@MainActor
final class WideDialog: NSView {
  static let width: CGFloat = 590
  private let app: AppState
  private let glass: PanelGlass
  private let outline = StillShapeLayer()
  private let icon = StillLayer()
  private let title = WrapLabel(wrappingLabelWithString: "")
  private let text = WrapLabel(wrappingLabelWithString: "")
  private var buttons: [PromptCard.ActionButton] = []
  private var specs: [PromptCard.Button] = []
  let content: NSView?
  private var monitor: Any?
  private let iconSpec: IconSpec?
  private let iconColor: NSColor?
  /// `ModalDialogPageContent(horizontalFlipIcon:)`: the icon mirrored.
  private let iconFlipped: Bool
  /// The text as given (markdown), drawn again in the accent as the palette changes.
  private let rawText: String
  /// The palette's colors as last read, and the icon drawn from them (`layout()` only places it).
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?
  private var drawnIcon: (image: CGImage, scale: CGFloat, frame: CGRect, prime: Bool)?
  var maxHeight: CGFloat? { didSet { if maxHeight != oldValue { needsLayout = true } } }
  /// A link above the title at the top left (a report's "Your reports"): a way back, not one of the card's actions.
  var backLink: NSView? {
    didSet {
      oldValue?.removeFromSuperview()
      if let backLink { addSubview(backLink) }
      needsLayout = true
    }
  }
  /// The card's ✕ (`DewCloseButton`, design rule K25) at the top right, on the title's line; none unless `onClose` is
  /// set.
  private var closeButton: DewCloseButton?
  /// What the ✕ does (the card's Esc and a click outside do the same, through its modal).
  func onClose(identifier: String, _ action: @escaping () -> Void) {
    let close = closeButton ?? DewCloseButton(identifier: identifier)
    close.action = action
    if closeButton == nil { addSubview(close) }
    closeButton = close
    needsLayout = true
  }

  init(app: AppState, title: String?, iconSpec: IconSpec?, iconColor: NSColor? = nil, iconFlipped: Bool = false, text: String? = nil,
       buttons: [PromptCard.Button] = [], content: NSView? = nil, identifier: String) {
    self.app = app
    glass = PanelGlass(app: app)
    self.content = content
    self.iconSpec = iconSpec
    self.iconColor = iconColor
    self.iconFlipped = iconFlipped
    rawText = text ?? ""
    colors = PaletteColors(app.palette)
    specs = buttons
    super.init(frame: .zero)
    wantsLayer = true
    glass.cornerRadius = 18
    glass.rimInset = 1
    addSubview(glass)
    icon.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    // Over the glass view (AppKit orders subviews' layers above layers added to the view itself).
    icon.zPosition = 10
    DewType.track(self.title, 22, weight: .bold)
    self.title.alignment = .left
    DewType.track(self.text, 13)
    self.text.textColor = .secondaryLabelColor
    self.text.alignment = .left
    self.text.attributedStringValue = Self.leading(PromptCard.markdown(rawText, link: colors.accent, strong: Self.strong))
    for view in [self.title, self.text] { view.isSelectable = false; addSubview(view) }
    // A link in the text (`Text(LocalizedStringKey(_))`: the tint, no underline) opens when clicked, as on the skinny
    // card: the field takes clicks then.
    if rawText.contains("](") {
      self.text.selectsText = true
      self.text.allowsEditingTextAttributes = true
    }
    if let content { addSubview(content) }
    self.buttons = buttons.map { spec in
      let button = PromptCard.ActionButton(app: app, raised: true, spec: spec)
      addSubview(button)
      return button
    }
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    outline.actions = ["path": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(outline)
    setTitle(title)
    setAccessibilityIdentifier(identifier)
    setAccessibilityRole(.group)
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      guard let self else { return }
      let linkChanged = self.colors.accent != colors.accent
      self.colors = colors
      if linkChanged, self.rawText.contains("](") {
        self.text.attributedStringValue = Self.leading(PromptCard.markdown(self.rawText, link: colors.accent, strong: Self.strong))
      }
      self.drawIcon()
    }
    drawIcon()
  }

  /// The icon (35 pt bold in its 40 pt box, `iconColor` or the accent) at the window's scale: drawn as the palette or the
  /// window changes, placed by `layout()`.
  private func drawIcon() {
    defer { needsLayout = true }
    guard let iconSpec else { drawnIcon = nil; return }
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    if case .symbol(let name) = iconSpec, !IconTextKind.isSingleEmoji(name),
       let image = SymbolImages.image(name, pointSize: 35, weight: .bold, color: iconColor ?? colors.accent, appearance: appearance, scale: scale) {
      drawnIcon = (image.image, image.scale, CGRect(origin: .zero, size: image.size), true)
    } else if let drawn = IconGlyph.draw(iconSpec, .init(color: iconColor ?? colors.accent, fontSize: 35, weight: .bold, size: 40, height: 40),
                                             cache: app.commandSystem?.imageCache, offline: false, appearance: appearance, scale: scale) {
      drawnIcon = (drawn.image, scale, drawn.frame, false)
    } else {
      drawnIcon = nil
    }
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

  /// A dialog whose id is set from outside (`report.thread`) has it on a container that isn't an element: each element
  /// in it carries the id (`AccessibilityFixes.identified`). Set for those dialogs; the others keep their elements' own
  /// ids.
  var handsIdentifier = false

  /// The icon (a layer) to VoiceOver, made once.
  private var iconElement: NSAccessibilityElement?

  override func accessibilityChildren() -> [Any]? {
    let children = super.accessibilityChildren() ?? []
    guard handsIdentifier else { return children }
    // The dialog first reads its icon (`IconGlyph`'s symbol, named as the symbol or by its name), as the prompt card's
    // (`PromptCard`).
    var elements = AccessibilityFixes.unignored(children)
    if let iconSpec, !icon.frame.isEmpty,
       let element = AccessibilityFixes.iconElement(iconSpec, parent: self, frame: icon.frame, reuse: iconElement, namesUnnamed: true) {
      iconElement = element
      elements.insert(element, at: 0)
    }
    return AccessibilityFixes.identified(accessibilityIdentifier(), elements)
  }

  override var isFlipped: Bool { true }

  func setTitle(_ string: String?) {
    title.stringValue = string ?? ""
    title.isHidden = (string ?? "").isEmpty
    needsLayout = true
  }

  /// `**strong**` in the wide dialog's body: semibold (in the reference capture "Recently closed" came out 3 px
  /// narrower than the bold system font's).
  static let strong: NSFont.Weight = .semibold

  /// The prompts' markdown, leading-aligned.
  static func leading(_ string: NSAttributedString) -> NSAttributedString {
    let out = NSMutableAttributedString(attributedString: string)
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .left
    paragraph.lineBreakStrategy = .standard
    out.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: out.length))
    return out
  }

  /// Return / Esc / a button's own keys press it, while the card is in a window.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    guard window != nil, !specs.isEmpty else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, event.window === self.window else { return event }
      for spec in self.specs where !spec.triggerKeys.isEmpty && event.matches(keyCapTokens: spec.triggerKeys) {
        spec.action()
        return nil
      }
      return event
    }
  }

  private var inner: CGFloat { Self.width - 80 }

  private struct Measure {
    var icon: CGFloat
    var title: CGFloat
    var text: CGFloat
    var buttons: CGFloat
  }

  /// The icon sits before the title on its row, not above it.
  private var inlineIcon: Bool { iconSpec != nil && !title.isHidden }
  /// The icon's 40 pt box and the 12 pt after it, before an inline title.
  private static let inlineIconRoom: CGFloat = 52

  /// The ✕'s square and the 12 pt before it, at the title's right.
  /// On the title's line, the ✕ takes this much of it (none on a card with a back link: the ✕ is on the link's row).
  private var closeRoom: CGFloat { closeButton == nil || backLink != nil ? 0 : DewCloseButton.side + 12 - 6 }
  /// The back link's line and the 8 pt under it, above the title.
  private var backRoom: CGFloat { backLink.map { ceil($0.fittingSize.height) + 8 } ?? 0 }

  private func measure() -> Measure {
    title.preferredMaxLayoutWidth = inner - (inlineIcon ? Self.inlineIconRoom : 0) - closeRoom
    text.preferredMaxLayoutWidth = inner
    return Measure(icon: iconSpec == nil || inlineIcon ? 0 : 10 + 40, title: title.isHidden ? 0 : ceil(title.intrinsicContentSize.height),
                   text: (text.stringValue.isEmpty) ? 0 : ceil(text.intrinsicContentSize.height),
                   buttons: buttons.isEmpty ? 0 : PromptCard.ActionButton.height)
  }

  /// Everything above the content, and below it.
  private func chrome(_ m: Measure) -> (above: CGFloat, below: CGFloat) {
    var above: CGFloat = 35 + backRoom + m.icon + 12 + (inlineIcon ? max(40, m.title) : m.title)
    if m.text > 0 { above += 18 + m.text + 18 }
    let below: CGFloat = (m.buttons > 0 ? 20 + m.buttons : 0) + 35
    return (above, below)
  }

  private func contentHeight(_ m: Measure) -> CGFloat {
    guard let content else { return 0 }
    let c = chrome(m)
    let available = (maxHeight ?? .greatestFiniteMagnitude) - c.above - 20 - c.below
    if let content = content as? DialogContent { return content.height(for: inner, available: max(0, available)) }
    return min(content.fittingSize.height, max(0, available))
  }

  override var fittingSize: NSSize {
    let m = measure()
    let c = chrome(m)
    let h = c.above + (content != nil ? 20 + contentHeight(m) : 0) + c.below
    return NSSize(width: Self.width, height: maxHeight.map { min(h, $0) } ?? h)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    glass.frame = bounds
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 17.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    let m = measure()
    var y: CGFloat = 35
    let x: CGFloat = 40
    if let backLink {
      let size = backLink.fittingSize
      backLink.frame = CGRect(x: x - 2, y: y, width: ceil(size.width), height: ceil(size.height))
      y += backRoom
    }
    if iconSpec != nil {
      let box = inlineIcon ? CGRect(x: x - 2, y: y + 12 + (max(40, m.title) - 40) / 2, width: 40, height: 40)
        : CGRect(x: x - 2, y: y + 10, width: 40, height: 40)
      icon.setAffineTransform(.identity)
      if let drawn = drawnIcon, drawn.prime {
        icon.contents = drawn.image
        icon.contentsScale = drawn.scale
        let s = drawn.frame.size
        // At its own size, leading in its box: `IconGlyph`'s symbol isn't resizable, so a 35 pt bold symbol taller than
        // the 40 pt box overflows it rather than shrinking (the trash was drawn 29 × 34 shrunk, 35 × 39 in the
        // reference capture).
        icon.frame = CGRect(x: box.minX, y: box.midY - s.height / 2, width: s.width, height: s.height)
      } else if let drawn = drawnIcon {
        icon.contents = drawn.image
        icon.contentsScale = drawn.scale
        icon.frame = drawn.frame.offsetBy(dx: box.minX, dy: box.minY)
      }
      // Mirrored about its own middle (`scaleEffect(x: -1)`).
      if iconFlipped { icon.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1)) }
      if !inlineIcon { y += 10 + 40 }
    }
    y += 12
    if !title.isHidden {
      if inlineIcon {
        let row = max(40, m.title)
        title.frame = CGRect(x: x - 2 + Self.inlineIconRoom, y: y + (row - m.title) / 2, width: inner + 4 - Self.inlineIconRoom - closeRoom,
                             height: m.title)
        y += row
      } else {
        title.frame = CGRect(x: x - 2, y: y, width: inner + 4 - closeRoom, height: m.title)
        y += m.title
      }
    }
    // With a back link, on its row, level with it, at the top right (the title has the whole width). Else on the title's
    // line: the middle of its first line of words, however many it wraps to. The plate 6 pt out past the padding so the ×
    // lines up with the content's right edge (Settings' ✕).
    if let closeButton {
      let line = min(m.title, ceil(NSLayoutManager().defaultLineHeight(for: title.font ?? DewType.font(22, weight: .bold))))
      // No title: the icon's middle, or the top padding.
      let middle = backLink.map { $0.frame.midY } ?? (!title.isHidden ? title.frame.minY + line / 2
        : iconSpec != nil ? icon.frame.midY : 35 + DewCloseButton.side / 2)
      closeButton.frame = CGRect(x: x + inner + 6 - DewCloseButton.side, y: middle - DewCloseButton.side / 2,
                                 width: DewCloseButton.side, height: DewCloseButton.side)
    }
    text.isHidden = m.text == 0
    if m.text > 0 {
      y += 18
      text.frame = CGRect(x: x - 2, y: y, width: inner + 4, height: m.text)
      y += m.text + 18
    }
    if let content {
      y += 20
      let h = contentHeight(m)
      content.frame = CGRect(x: x, y: y, width: inner, height: h)
      y += h
    }
    if !buttons.isEmpty {
      y += 20
      // One row against the right edge (`ModalButtonRow`).
      if let frames = ModalButtonRow.frames(widths: buttons.map(\.naturalWidth), roles: specs.prefix(buttons.count).map(\.role),
                                              cancels: specs.prefix(buttons.count).map(\.isCancel),
                                                              x: x, inner: inner, y: y, height: PromptCard.ActionButton.height) {
        for (button, frame) in zip(buttons, frames) { button.frame = frame }
        return
      }
      // In a row from the left (2 pt out), 8 apart; with more than two, a last cancel button goes to the right end.
      var bx = x - 2
      for (index, button) in buttons.enumerated() {
        let w = button.naturalWidth
        if buttons.count > 2, index == buttons.count - 1, specs[index].role == .cancelAction {
          button.frame = CGRect(x: x + inner - w, y: y, width: w, height: PromptCard.ActionButton.height)
        } else {
          button.frame = CGRect(x: bx, y: y, width: w, height: PromptCard.ActionButton.height)
        }
        bx += w + 8
      }
    }
  }
}

extension PromptCard.ActionButton {
  /// Its width in a row (not full width): the title, its key caps 5 pt after it (`hints.padding(.leading, 5)`), 15 pt
  /// each side (`ActionButtonStyle`'s padding). Without the caps, Cancel's "esc" sat on its title. Its layout goes to
  /// `inRow` too (the title 15 pt in, not centered).
  var naturalWidth: CGFloat {
    inRow = true
    // `idealWidth` counts the caps and their 5 pt once (the mirror before a skinny button's title only centers
    // it). Halving them again, as when it counted them twice, made every row button half its caps short: "Got it! ⏎",
    // "Later esc" and "Done esc" drew their caps over their titles (reports, alerts).
    return ceil(idealWidth)
  }
}

/// A scroll view only as tall as what's in it, up to a cap (ReportModalViews.swift's `CappedScroll`): its document is a
/// stack of rows laid out at the view's width.
@MainActor
final class CappedScroll: NSScrollView, DialogContent {
  let stack = Stack()
  var cap: CGFloat

  init(cap: CGFloat) {
    self.cap = cap
    super.init(frame: .zero)
    drawsBackground = false
    hasVerticalScroller = true
    autohidesScrollers = true
    scrollerStyle = .overlay
    documentView = stack
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(for width: CGFloat, available: CGFloat) -> CGFloat {
    min(max(stack.height(for: width), 1), cap, max(1, available))
  }

  override func layout() {
    super.layout()
    let h = stack.height(for: bounds.width)
    stack.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(h, bounds.height))
  }

  /// Rows, `spacing` apart, each at the stack's width and its own height.
  final class Stack: NSView {
    var spacing: CGFloat = 2
    var rows: [NSView] = [] {
      didSet {
        for row in oldValue where !rows.contains(where: { $0 === row }) { row.removeFromSuperview() }
        for row in rows where row.superview !== self { addSubview(row) }
        needsLayout = true
      }
    }

    override var isFlipped: Bool { true }

    func height(for width: CGFloat) -> CGFloat {
      guard !rows.isEmpty else { return 0 }
      return rows.reduce(0) { $0 + Self.rowHeight($1, width: width) } + spacing * CGFloat(rows.count - 1)
    }

    static func rowHeight(_ row: NSView, width: CGFloat) -> CGFloat {
      (row as? DialogContent)?.height(for: width, available: .greatestFiniteMagnitude) ?? row.fittingSize.height
    }

    override func layout() {
      super.layout()
      var y: CGFloat = 0
      for row in rows {
        let h = Self.rowHeight(row, width: bounds.width)
        row.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
        y += h + spacing
      }
    }
  }
}

/// A wrapping label that says how tall it is at a width, its lines broken as the kit's `WrapLabel` breaks them
/// (`.standard`). Plain strings only.
@MainActor
final class WrappingLabel: NSTextField, DialogContent {
  convenience init(_ string: String, font: NSFont, color: NSColor = .labelColor) {
    self.init(wrappingLabelWithString: string)
    lineBreakStrategy = .standard
    self.font = font
    textColor = color
    isSelectable = false
  }

  func height(for width: CGFloat, available: CGFloat) -> CGFloat {
    preferredMaxLayoutWidth = width
    return ceil(intrinsicContentSize.height)
  }
}

/// A link-styled text button (`.buttonStyle(.link)`): the accent's link color, a pointing hand, no fill.
@MainActor
final class LinkButton: NSButton {
  private let run: () -> Void
  /// Makes its words again at the Text size now.
  private var rewords: () -> Void = {}
  /// The quiet look: its words (and symbol) in the secondary color on glass (`Settings.secondaryText`), primary under the
  /// pointer: a way back, not a link out (a report's "‹ Your reports"). Off: the link color, as always.
  private let neutral: Bool
  private var hovering = false { didSet { if hovering != oldValue { rewords() } } }
  private var tracking: NSTrackingArea?

  /// `symbol`: an SF Symbol before the words, in the words' color (the report sheet's paperclip); none by default.
  /// `neutral`: the quiet look above.
  init(_ title: String, identifier: String? = nil, symbol: String? = nil, neutral: Bool = false, action: @escaping () -> Void) {
    run = action
    self.neutral = neutral
    super.init(frame: .zero)
    self.title = title
    isBordered = false
    bezelStyle = .inline
    setButtonType(.momentaryChange)
    if symbol != nil {
      imagePosition = .imageLeading
      imageHugsTitle = true
    }
    // Its words, and its symbol at the icon size beside them (`DewType.icon`), its ink on their capitals' middle
    // (design rule S6, `LinkButtonCell`).
    let words = { [weak self] in
      guard let self else { return }
      let color = !self.neutral ? NSColor.linkColor : self.hovering ? NSColor.labelColor : Settings.secondaryText
      self.attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: color, .font: DewType.font(12)])
      if symbol != nil { self.contentTintColor = color }
      if let symbol {
        let size = DewType.icon(11)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
          .withSymbolConfiguration(.init(pointSize: size, weight: .regular))
        self.image = image
        (self.cell as? LinkButtonCell)?.inkMiddle = image.flatMap {
          SymbolImages.inkMiddle(symbol, pointSize: size, inPictureOfHeight: $0.size.height, appearance: self.effectiveAppearance)
        }
      }
      self.invalidateIntrinsicContentSize()
    }
    words()
    // A Text size change: its words made again at the new size.
    rewords = words
    DewType.observe(self) { [weak self] in self?.rewords() }
    target = self
    self.action = #selector(fire)
    if let identifier { setAccessibilityIdentifier(identifier) }
    Pointer.button(self) { [weak self] in self?.isEnabled ?? false }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override class var cellClass: AnyClass? {
    get { LinkButtonCell.self }
    set {}
  }

  @objc private func fire() { run() }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    guard neutral else { return }
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { if neutral { hovering = true } }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { if neutral { hovering = false } }

  override var isEnabled: Bool {
    didSet {
      alphaValue = isEnabled ? 1 : 0.5
      if isEnabled != oldValue { Pointer.refresh(self) }
    }
  }
}

/// `LinkButton`'s cell: its symbol drawn with the middle of its ink on the middle of the title's capitals, half the cap
/// height above the title's baseline (design rule S6), where AppKit would center its picture's box on the title's box,
/// about half a point lower. The title stays where AppKit puts it.
private final class LinkButtonCell: NSButtonCell {
  /// How far down the symbol's picture the middle of its ink sits (points); nil: AppKit's own place.
  var inkMiddle: CGFloat?

  override func drawImage(_ image: NSImage, withFrame frame: NSRect, in controlView: NSView) {
    guard let ink = inkMiddle, let button = controlView as? NSButton, button.attributedTitle.length > 0,
          let font = button.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else {
      super.drawImage(image, withFrame: frame, in: controlView)
      return
    }
    // From the button's top (it's flipped): the capitals' middle, where the ink's middle goes.
    let capitals = button.firstBaselineOffsetFromTop - font.capHeight / 2
    let top = Pixel.round(capitals - ink * frame.height / max(1, image.size.height), scale: controlView.window?.backingScaleFactor ?? 2)
    var placed = frame
    placed.origin.y = controlView.isFlipped ? top : controlView.bounds.height - top - frame.height
    super.drawImage(image, withFrame: placed, in: controlView)
  }
}
