import AppKit
import DewCore

/// A modal card (Content/Components/ContentModalCard.swift's `ContentModalCard`, `ContentModalPageContent` and
/// `ContentModalActionButton`, in AppKit): 300 pt wide, 20 pt in; the icon (30 pt semibold in the accent, 10 above, 12
/// below), the title (title bold, centered, wrapping), the text (body in secondary, 18 above and below, 220 pt wide),
/// any content, then the buttons full width 8 apart (Return and Esc on the main and cancel ones' key caps); on the panel
/// glass (r18, rim 1 pt in) with the panel outline. Return and Esc, and any button's own keys, press its button.
///
/// **Bold** and *italic* in the text; key caps under the title for a command dialog.
///
/// `fillsWidth` (`ContentModalCard(width: nil)`): as wide as it's given, the title and text across it; `buttonsSideBySide`:
/// two or more buttons in one row at one width (three or more at least 128 pt each), the way out first and the main one on
/// the right, while all fit whole with their key caps (their padding giving way first), else one above another (without
/// key caps where even that is too narrow).
@MainActor
final class PromptCard: NSView {
  struct Button {
    var title: String
    var role: ActionButtonRole
    var keys: [String] = []
    var testID: String?
    /// ⏎ / ⎋ (or its own keys) press it (`ModalButton.shortcutEnabled`).
    var shortcutEnabled = true
    /// Off (`ModalButton.isEnabled`): dimmed, no click and no key; its owner's action still guards itself.
    var isEnabled = true
    /// A symbol 5 pt before the title (12 pt semibold: a page's Reload).
    var symbol: String? = nil
    /// A command dialog button's icon (`ModalButton.icon`: `IconGlyph` at 12 pt in a 20 × 15 frame just before the title,
    /// Clean up's tornado, Organize's lock).
    var icon: IconSpec? = nil
    /// A second E2E frame on the button: a command dialog's `modal.button.<title>` (`ModalActionButtonView`'s `e2eFrame`).
    var alsoTagged: String? = nil
    /// More ways to answer, in Dew's list (`DewMenuList`) under an arrow joined to the button (a split button:
    /// Dew Agent's site card's Allow, with "Allow once"). The list leads with this button's own answer, ticked (`moreList`).
    var more: [DewMenuItem] = []
    /// What VoiceOver calls the arrow.
    var moreLabel = "More options"
    /// The answers are the person's alone: the arrow refuses to open for input another agent delivers (`AgentInput`),
    /// saying this, and its list is hidden from `dew ui state`. Its rows' actions refuse on their own.
    var morePersonOnly: String? = nil
    /// This answer's words as its list's ticked first row, where the button's short title doesn't say how long it lasts
    /// beside the other rows (Allow: "Allow for this chat", "Allow until Dew quits"); nil: its title.
    var moreAnswer: String? = nil
    /// Off: the list is `more` alone, no ticked answer first (the Setup card's Open ⌄, kept as it was).
    var moreLeadsWithAnswer = true
    /// Dew's tooltip above it, which VoiceOver hears as its hint unless it has its own.
    var toolTip: String? = nil
    /// What VoiceOver adds after the title ("for the rest of this chat").
    var hint: String? = nil
    var action: () -> Void

    /// The arrow's list, as the needs-you card's: this answer ticked, a line, then `more`, every row whole
    /// (`DewMenuItem.splitList`).
    var moreList: [DewMenuItem] {
      guard moreLeadsWithAnswer else { return more }
      // Its own action; the list runs it on the main actor, where it was made.
      nonisolated(unsafe) let answer = action
      return DewMenuItem.splitList(answer: moreAnswer ?? title, action: { answer() }, more: more)
    }

    /// Cancel itself, the one Esc answers, leading a modal's row (`ModalButtonRow`): not a quiet way in Cancel's look.
    var isCancel: Bool {
      guard role == .cancelAction || role == .surpriseDanger else { return false }
      return keys.isEmpty ? shortcutEnabled && role == .cancelAction : keys.contains("esc")
    }

    /// `ContentModalButton.triggerShortcuts`.
    var triggerKeys: [String] {
      guard shortcutEnabled, isEnabled else { return [] }
      guard keys.isEmpty else { return keys }
      switch role {
      case .mainAction: return ["return"]
      case .cancelAction: return ["esc"]
      default: return []
      }
    }
  }

  private let app: AppState
  private let glass: PanelGlass
  private let outline = StillShapeLayer()
  private let icon = StillLayer()
  private let title = WrapLabel(wrappingLabelWithString: "")
  private let text = WrapLabel(wrappingLabelWithString: "")
  /// Its buttons: a split one for an answer with more answers in its ⌄ (a site's Allow once, `PromptCardSplit`).
  private var buttons: [any PromptCardButtonView] = []
  private var specs: [Button] = []
  private let content: NSView?
  private let contentSpacing: CGFloat?
  private var monitor: Any?
  private let iconSpec: IconSpec?
  /// The 30 pt box the icon sits in, in the card's own coordinates, as last laid out (null with no icon): centered above
  /// the title, or inline before its first line. A picture drawn over the card (an extension's icon) goes here.
  private(set) var iconBox: CGRect = .null
  private let iconColor: NSColor?
  private let iconFlipped: Bool
  /// Keys under the title: the tips' glass keys (`HintGlassKey`), 14 pt down.
  private let titleKeys: [String]
  /// Words beside `titleKeys` (the quit card's "Hold, or press again").
  private let titleKeysLabel = Label(labelWithString: "")
  /// `ContentModalCard`'s title block keeps its key cap row, empty without keys, so 8 pt always follow a title;
  /// `ModalDialogView`'s has the row (and the 8 pt) only with keys (`keyRowAlways: false`, the command dialogs).
  private let keyRowAlways: Bool
  /// The gap above the text (18; `ContentModalCard.textTopPadding`).
  private let textTop: CGFloat
  private var titleCaps: [CALayer] = []
  /// The text as given when it has a link (`[words](url)`): written again in the new accent when the palette's changes,
  /// so the link's tint follows it while the card is up.
  private let linkedText: String?
  /// The palette's colors as the card last read them (`layout()` reads this copy), and the icon drawn
  /// from them (placed by `layout()`).
  private var colors: PaletteColors
  /// Makes its words again at the Text size now (`DewType.observe`).
  private var rewords: () -> Void = {}
  private var paletteObservation: StateObservation?
  /// `prime`: the symbol at its own size (`symbol`); otherwise `glyph`, placed by its frame.
  private var drawnIcon: (frame: CGRect, prime: Bool, symbol: SymbolImages.Rendered?, glyph: IconGlyph.Drawn?)?
  static let width = Metrics.modalWidthSkinny
  /// The least room a button's words keep from its sides in a row at one width short of room, before the row stacks
  /// (design rule K3): its 12 pt above and below, so its words are never tighter at their ends than over and under them,
  /// and the way out's own padding (`AgentDialogDecline`).
  static let minimumInset: CGFloat = 12
  /// `ContentModalCard(width:)`: skinny unless given (Set up with Dew's preview is 720 pt).
  private(set) var cardWidth: CGFloat
  /// Widened from `width` to hold its row and title (`ModalCardWidth`).
  private var widenedWidth: CGFloat
  /// `ContentModalCard(width: nil)`: as wide as its frame (Dew Agent's Help card spans the chat); `cardWidth` is then only
  /// what `fittingSize` measures at.
  private let fillsWidth: Bool
  /// `ContentModalCard.buttonsSideBySide` (with two or more buttons).
  private let sideBySide: Bool
  /// Two buttons that share the row equally, the main one on the right (design rules K3, K8's opt-in row), rather than
  /// the leading card's row at their own widths (`ModalButtonRow`).
  private let shareRow: Bool

  convenience init(app: AppState, title: String?, icon: String?, iconFlipped: Bool = false, text: String?, buttons: [Button], content: NSView? = nil,
                   contentSpacing: CGFloat? = nil, width: CGFloat = PromptCard.width, keysOnly: [Button] = [], identifier: String) {
    self.init(app: app, title: title, iconSpec: icon.map { .symbol($0) }, iconFlipped: iconFlipped, text: text, buttons: buttons, content: content,
              contentSpacing: contentSpacing, width: width, keysOnly: keysOnly, identifier: identifier)
  }

  /// A command dialog (skinny): the same card, any icon (an emoji, a symbol) in `iconColor` (the accent by default), glass
  /// keys under the title.
  init(app: AppState, title: String?, iconSpec: IconSpec?, iconColor: NSColor? = nil, iconFlipped: Bool = false, titleKeys: [String] = [],
       titleKeysLabel: String? = nil, text: String?, buttons: [Button], content: NSView? = nil, contentSpacing: CGFloat? = nil,
       width: CGFloat = PromptCard.width,
       fillsWidth: Bool = false, buttonsSideBySide: Bool = false, buttonsShareRow: Bool = false, keysOnly: [Button] = [],
       keyRowAlways: Bool = true,
       textTop: CGFloat = 18, titleGlyph: (words: String, icon: IconSpec)? = nil, identifier: String) {
    self.textTop = textTop
    self.app = app
    cardWidth = width
    widenedWidth = width
    self.fillsWidth = fillsWidth
    shareRow = buttonsShareRow && buttons.count == 2
    sideBySide = buttonsSideBySide && buttons.count >= 2 || buttonsShareRow && buttons.count == 2
    glass = PanelGlass(app: app)
    self.content = content
    self.contentSpacing = contentSpacing
    self.iconSpec = iconSpec
    self.iconColor = iconColor
    self.titleKeys = titleKeys
    self.keyRowAlways = keyRowAlways
    self.iconFlipped = iconFlipped
    linkedText = text.flatMap { $0.contains("](") ? $0 : nil }
    colors = PaletteColors(app.palette)
    // `modalKeyHandling(buttons + keysOnly)`: a key with no button of its own (Esc closing a sheet).
    specs = buttons + keysOnly
    super.init(frame: .zero)
    wantsLayer = true
    // `smoothCornerRadius(18, insetBy: 1)` clips the card, its glass included, 1 pt in (r17); the rim is on that edge.
    glass.cornerRadius = 17
    glass.rimInset = 0
    // The clip itself (`smoothCornerRadius` is a clip): Apple's Liquid Glass draws its own dark edge and drop shadow
    // outside its shape, which the clip cuts away.
    glass.layer?.cornerRadius = 17
    glass.layer?.cornerCurve = .continuous
    glass.layer?.masksToBounds = true
    addSubview(glass)
    layer?.addSublayer(self.icon)
    // Over the glass subview's layer (a sublayer of the card's own layer is drawn under its subviews').
    self.icon.zPosition = 10
    self.title.stringValue = title ?? ""
    DewType.track(self.title, 22, weight: .bold)
    self.title.alignment = .center
    // An icon drawn in the title where its name is (Dew Agent's card for a button's new icon); the words stay its spoken name.
    if let titleGlyph, let title, let drawn = Self.glyphTitle(title, words: titleGlyph.words, icon: titleGlyph.icon, font: DewType.font(22, weight: .bold)) {
      // Its own runs (made again at a new Text size, below): not tracked.
      DewType.untrack(self.title)
      self.title.attributedStringValue = drawn
      self.title.setAccessibilityLabel(title)
    }
    self.title.isHidden = (title ?? "").isEmpty
    // `ContentModalCard`'s title frame (a command dialog's `ModalDialogView` has none: `untagTitle`).
    if !self.title.isHidden { ViewAnchors.tag(self.title, "contentModal.title") }
    // `ContentModalCard`'s own frame (`.e2eFrame("contentModal.card")`): where a click is on the card.
    ViewAnchors.tag(self, "contentModal.card")
    // Its markdown's runs carry their own fonts (made again at a new Text size, below): not tracked.
    self.text.font = DewType.font(13)
    self.text.textColor = .secondaryLabelColor
    self.text.alignment = .center
    if !fillsWidth {
      // Read from the left (`leading`).
      self.title.alignment = .left
      self.text.alignment = .left
    }
    let words = { [weak self] in
      guard let self else { return }
      self.text.attributedStringValue = Self.markdown(text ?? "", link: self.colors.accent)
      if !fillsWidth {
        let left = NSMutableAttributedString(attributedString: self.text.attributedStringValue)
        left.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: left.length)) { value, range, _ in
          guard let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle else { return }
          style.alignment = .left
          left.addAttribute(.paragraphStyle, value: style, range: range)
        }
        self.text.attributedStringValue = left
      }
    }
    words()
    // A Text size change: the markdown and a title with an icon in it made again at the new size, the card measured
    // again by its holder.
    rewords = { [weak self] in
      guard let self else { return }
      words()
      if let titleGlyph, let title,
         let drawn = Self.glyphTitle(title, words: titleGlyph.words, icon: titleGlyph.icon, font: DewType.font(22, weight: .bold)) {
        self.title.attributedStringValue = drawn
      }
      self.needsLayout = true
      self.superview?.needsLayout = true
    }
    DewType.observe(self) { [weak self] in self?.rewords() }
    self.text.isHidden = (text ?? "").isEmpty
    for view in [self.title, self.text] { view.isSelectable = false; addSubview(view) }
    self.titleKeysLabel.stringValue = titleKeysLabel ?? ""
    DewType.track(self.titleKeysLabel, 13, weight: .medium)
    self.titleKeysLabel.textColor = .secondaryLabelColor
    self.titleKeysLabel.isHidden = titleKeys.isEmpty || (titleKeysLabel ?? "").isEmpty
    // The keys are layers: the words read as one line with them ("Command Q, Hold, or press again"), set on the cell,
    // the element VoiceOver reads (`LabelCell`).
    if !self.titleKeysLabel.isHidden {
      self.titleKeysLabel.cell?.setAccessibilityValue(Keycap.spokenKeys(titleKeys) + ", " + (titleKeysLabel ?? ""))
    }
    addSubview(self.titleKeysLabel)
    // A link in the text (`Text` with markdown: the tint, no underline) opens when clicked: the field takes clicks then.
    if let text, text.contains("](") {
      self.text.selectsText = true
      self.text.allowsEditingTextAttributes = true
    }
    if let content { addSubview(content) }
    self.buttons = buttons.map { spec -> any PromptCardButtonView in
      let button: any PromptCardButtonView = spec.more.isEmpty ? ActionButton(app: app, raised: !fillsWidth, spec: spec)
        : SplitButton(app: app, spec: spec, raised: !fillsWidth)
      addSubview(button)
      return button
    }
    // A skinny card widens to hold its buttons' row (`ModalButtonRow`), or a shared row at one width: measured by
    // `idealWidth` there, as `naturalWidth` puts a button's title in a row's place (15 pt in) where a shared row centers it.
    if !fillsWidth, self.buttons.count >= 2 {
      let row = shareRow ? (self.buttons.map(\.idealWidth).max() ?? 0) * 2 + 8
        : ModalButtonRow.rowWidth(self.buttons.map(\.naturalWidth), roles: specs.prefix(self.buttons.count).map(\.role),
                                  cancels: specs.prefix(self.buttons.count).map(\.isCancel))
      cardWidth = max(cardWidth, min(ModalButtonRow.widestRowCard, row + 40))
    }
    // Read from the left, it widens to keep its title on one line too, its icon before it.
    if !fillsWidth, let title, !title.isEmpty {
      let one = ceil(NSAttributedString(string: title, attributes: [.font: DewType.font(22, weight: .bold)]).size().width)
      let needed = one + 40 + (iconSpec != nil ? Self.inlineIconRoom : 0) + 2
      cardWidth = max(cardWidth, min(ModalButtonRow.widestCard, needed))
    }
    widenedWidth = cardWidth
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    layer?.addSublayer(outline)
    setAccessibilityIdentifier(identifier)
    ViewAnchors.tag(self, "contentModal.card")
    setAccessibilityRole(.group)
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      guard let self else { return }
      let accentChanged = colors.accent != self.colors.accent
      self.colors = colors
      if accentChanged, let linkedText = self.linkedText {
        self.text.attributedStringValue = Self.markdown(linkedText, link: colors.accent)
      }
      self.drawIcon()
      self.needsLayout = true
    }
    drawIcon()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Its buttons dimmed (off: no click, no key) or on again, after it shows: Change Name's while its save is on its way.
  /// For a card whose buttons all start on.
  func setButtonsEnabled(_ on: Bool) {
    for case let button as ActionButton in buttons {
      button.isEnabled = on
      button.partsOpacity = on ? 1 : 0.5  // `StandardButtonStyle.disabledOpacity`, as a spec that's off
    }
  }

  /// The prompt's id is set on the card from outside, a container that isn't an element: each element in it carries the
  /// id (`AccessibilityFixes.identified`). Set by the prompts checked against the reference accessibility tree; the
  /// others keep their elements' own ids.
  var handsIdentifier = false

  /// The icon (a layer) to VoiceOver, made once.
  private var iconElement: NSAccessibilityElement?

  override func accessibilityChildren() -> [Any]? {
    let children = super.accessibilityChildren() ?? []
    guard handsIdentifier else { return children }
    // The card first reads its icon: a symbol an image named as it ("Lock", or its name when it has no description), an
    // emoji a text.
    var elements = AccessibilityFixes.unignored(children)
    if let iconSpec, !icon.frame.isEmpty,
       let element = AccessibilityFixes.iconElement(iconSpec, parent: self, frame: icon.frame, reuse: iconElement, namesUnnamed: true) {
      iconElement = element
      elements.insert(element, at: 0)
    }
    return AccessibilityFixes.identified(accessibilityIdentifier(), elements)
  }

  /// A command dialog tags no title frame: only a content prompt's card does.
  func untagTitle() { ViewAnchors.untag(title) }

  /// The weight a title's icon is drawn at (`glyphTitle`): what waits for a drawn icon's outline waits for this one.
  static let glyphWeight: NSFont.Weight = .semibold

  /// `title` with `icon` in place of `words`, drawn at the title's size in the label's color of whatever appearance it's
  /// drawn in (`IconGlyph`, as the buttons draw it), centered on the letters; nil when `words` isn't in it.
  static func glyphTitle(_ title: String, words: String, icon: IconSpec, font: NSFont) -> NSAttributedString? {
    guard let range = title.range(of: words) else { return nil }
    let style = IconGlyph.Style(color: .labelColor, fontSize: font.pointSize, weight: glyphWeight, size: 0, height: 0)
    guard let measured = IconGlyph.draw(icon, style, cache: nil, offline: true, appearance: NSApp.effectiveAppearance, scale: 2) else { return nil }
    let size = measured.frame.size
    let image = NSImage(size: size, flipped: false) { rect in
      let appearance = NSAppearance.currentDrawing()
      guard let drawn = IconGlyph.draw(icon, style, cache: nil, offline: true, appearance: appearance, scale: 2),
            let context = NSGraphicsContext.current?.cgContext else { return false }
      context.draw(drawn.image, in: rect)
      return true
    }
    let attachment = NSTextAttachment()
    attachment.image = image
    attachment.bounds = CGRect(x: 0, y: (font.capHeight - size.height) / 2, width: size.width, height: size.height)
    let out = NSMutableAttributedString(string: String(title[..<range.lowerBound]), attributes: [.font: font])
    out.append(NSAttributedString(attachment: attachment))
    out.append(NSAttributedString(string: String(title[range.upperBound...]), attributes: [.font: font]))
    let centered = NSMutableParagraphStyle()
    centered.alignment = .center
    out.addAttribute(.paragraphStyle, value: centered, range: NSRange(location: 0, length: out.length))
    return out
  }

  /// The icon at the window's scale in the card's appearance, in the accent (or `iconColor`), at 30 pt: drawn here, as the
  /// palette or the window changes; `layout()` only places it.
  private func drawIcon() {
    guard let iconSpec else { return }
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    if case .symbol(let name) = iconSpec, !IconTextKind.isSingleEmoji(name),
       var image = SymbolImages.image(name, pointSize: 30, weight: .semibold, color: iconColor ?? colors.accent, appearance: appearance, scale: scale) {
      // Before a title, a wide symbol (a key, two people) is drawn smaller to fit the icon's 30 pt (design rule K8), so
      // its left edge keeps the card's 20 pt and the title the 10 pt after it.
      if inlineIcon, image.size.width > 30,
         let fitted = SymbolImages.image(name, pointSize: (30 * 30 / image.size.width * 2).rounded(.down) / 2, weight: .semibold,
                                         color: iconColor ?? colors.accent, appearance: appearance, scale: scale) {
        image = fitted
      }
      drawnIcon = (CGRect(origin: .zero, size: image.size), true, image, nil)
    } else if let drawn = IconGlyph.draw(iconSpec, .init(color: iconColor ?? colors.accent, fontSize: 30, weight: .semibold, size: 30, height: 30,
                                                             palette: app.palette),
                                             cache: app.commandSystem?.imageCache, offline: false, appearance: appearance, scale: scale) {
      drawnIcon = (drawn.frame, false, nil, drawn)
    } else {
      drawnIcon = nil
    }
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

  /// Return / Esc / a button's own keys press it (`modalKeyHandling`), while the card is in a window.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    guard window != nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, event.window === self.window else { return event }
      // A card out of sight (hidden, or in a hidden place: a page under the sign-in or setup card) never answers a key.
      guard !self.isHiddenOrHasHiddenAncestor else { return event }
      // A page's card that isn't the focused page's, or has one of its place's own over it, leaves the keys alone.
      guard PageCardsLayerView.takesKeys(self) else { return event }
      // A key that ends an input method's composition (marked text in the field) is the field's (`ContentKeyMonitor`).
      if let editor = self.window?.firstResponder as? NSTextView, editor.hasMarkedText() { return event }
      for spec in self.specs where !spec.triggerKeys.isEmpty {
        if event.matches(keyCapTokens: spec.triggerKeys) {
          if InputLog.isOn {
            InputLog.note("modal key \(spec.triggerKeys.joined(separator: "+")) pressed \(spec.title) on \(self.title.stringValue.prefix(40))")
          }
          spec.action()
          return nil
        }
      }
      return event
    }
  }

  /// `Text(LocalizedStringKey(text))`'s markdown that the prompts use: **bold** and *italic*, 13 pt secondary, centered.
  static func markdown(_ text: String, link: NSColor? = nil, strong: NSFont.Weight = .bold) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    // The standard line breaking (no word left alone on the last line).
    paragraph.lineBreakStrategy = .standard
    let base: [NSAttributedString.Key: Any] = [.font: DewType.font(13), .foregroundColor: NSColor.secondaryLabelColor,
                                               .paragraphStyle: paragraph]
    let out = NSMutableAttributedString()
    var rest = Substring(text)
    while !rest.isEmpty {
      if rest.hasPrefix("\\"), let next = rest.dropFirst().first, next.isASCII, next.isPunctuation || next.isSymbol {
        // `\*`: markdown's escape, the character as typed (as `Text(LocalizedStringKey(_))` shows it).
        out.append(NSAttributedString(string: String(next), attributes: base))
        rest = rest.dropFirst(2)
      } else if rest.hasPrefix("["), let close = rest.range(of: "]("), let end = rest[close.upperBound...].firstIndex(of: ")"),
         let url = URL(string: String(rest[close.upperBound..<end])) {
        // `[words](url)`: the words in the tint, a link.
        let words = String(rest[rest.index(after: rest.startIndex)..<close.lowerBound])
        out.append(NSAttributedString(string: words, attributes: base.merging([.link: url, .foregroundColor: link ?? NSColor.linkColor,
                                                                               .underlineStyle: 0]) { $1 }))
        rest = rest[rest.index(after: end)...]
      } else if rest.hasPrefix("**"), let end = rest.dropFirst(2).range(of: "**") {
        out.append(NSAttributedString(string: String(rest[rest.index(rest.startIndex, offsetBy: 2)..<end.lowerBound]),
                                      attributes: base.merging([.font: DewType.font(13, weight: strong)]) { $1 }))
        rest = rest[end.upperBound...]
      } else if rest.hasPrefix("*"), let end = rest.dropFirst().firstIndex(of: "*") {
        let italic = NSFontManager.shared.convert(DewType.font(13), toHaveTrait: .italicFontMask)
        out.append(NSAttributedString(string: String(rest[rest.index(after: rest.startIndex)..<end]), attributes: base.merging([.font: italic]) { $1 }))
        rest = rest[rest.index(after: end)...]
      } else {
        let next = rest.dropFirst().firstIndex(where: { $0 == "*" || $0 == "[" || $0 == "\\" }) ?? rest.endIndex
        out.append(NSAttributedString(string: String(rest[rest.startIndex..<next]), attributes: base))
        rest = rest[next...]
      }
    }
    cascadeFallbacks(out)
    return out
  }

  /// Characters a run's font lacks (the emoji in a workspace's name) take the font Core Text's cascade gives for them
  /// (`CTFontCreateForString` on the run's font). Left to AppKit's own substitution, the house in Clean up's "9 pages
  /// in 🏠 Home will be marked" took about 1 pt more (the same 15 px picture, the words after it 1 px further right; the
  /// words before and every other line to the pixel), and that pushed "marked" to the next line at
  /// 220 pt, where the cascade's line is ~219.5 pt.
  static func cascadeFallbacks(_ text: NSMutableAttributedString) {
    let string = text.string as NSString
    var picks: [(range: NSRange, font: NSFont)] = []
    text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, range, _ in
      guard let font = value as? NSFont else { return }
      var location = range.location
      while location < NSMaxRange(range) {
        let sequence = NSIntersectionRange(string.rangeOfComposedCharacterSequence(at: location), range)
        location = max(location + 1, NSMaxRange(sequence))
        guard sequence.length > 0 else { continue }
        var units = [unichar](repeating: 0, count: sequence.length)
        string.getCharacters(&units, range: sequence)
        var glyphs = [CGGlyph](repeating: 0, count: sequence.length)
        // All in the run's own font: nothing to pick.
        if CTFontGetGlyphsForCharacters(font as CTFont, units, &glyphs, sequence.length) { continue }
        let picked = CTFontCreateForString(font as CTFont, string as CFString, CFRange(location: sequence.location, length: sequence.length))
        picks.append((sequence, picked as NSFont))
      }
    }
    for pick in picks { text.addAttribute(.font, value: pick.font, range: pick.range) }
  }

  /// The title's glass keys: a 24 pt face, 6 pt more after the title's 8, and room for their side under it.
  private static let titleKeyHeight: CGFloat = 24
  private static let titleKeysTop: CGFloat = 6
  private var keysHeight: CGFloat { Self.titleKeysTop + Self.titleKeyHeight + HintGlassKey.travel }
  /// The title's and text's width: 220 pt in a skinny card, the card's inside when it fills its width.
  private func textWidth(_ inner: CGFloat) -> CGFloat { fillsWidth || leading ? inner : min(220, inner) }

  /// A modal card (`ModalButtonRow`) reads from the left, its icon, title and text against the leading edge over the
  /// full width, not centered.
  private var leading: Bool { !fillsWidth }
  /// Read from the left, the icon sits before the title on its row, not above it.
  private var inlineIcon: Bool { leading && iconSpec != nil }
  /// The icon's 30 pt and the 10 pt after it, before an inline title.
  private static let inlineIconRoom: CGFloat = 40
  /// One line of the 22 pt bold title, as its field measures it.
  private static var titleLineHeight: CGFloat {
    let field = NSTextField(labelWithString: "Xg")
    field.font = DewType.font(22, weight: .bold)
    return ceil(field.intrinsicContentSize.height)
  }

  /// The icon's and title's row, read from the left: the title's first line and the 30 pt icon centered on each other,
  /// so a title on two lines keeps its icon beside its first line, not between the two. Tops and height from the row's
  /// top.
  private func inlineRow(_ titleHeight: CGFloat) -> (title: CGFloat, icon: CGFloat, height: CGFloat) {
    let first = min(titleHeight, Self.titleLineHeight)
    let row = max(30, first)
    let titleTop = (row - first) / 2
    return (titleTop, (row - 30) / 2, max(row, titleTop + titleHeight))
  }

  /// Room past the column for a field to break its lines where SwiftUI's `Text` breaks them at the column: the field's
  /// cell needs a little more than a line's width and its 2 pt either side before it keeps the line whole (macOS 27:
  /// "Preferences changed", 218.5 pt, broke in a 224 pt frame and drew "Preferences" alone; "7 pages in 🏠 Home will be
  /// marked", ~219.5 pt, broke before "marked"). The field is widened a point at a time, up to 12, until its cell keeps
  /// the text's widest line (TextKit's, as SwiftUI breaks it at the column) on one line: then every line SwiftUI keeps
  /// whole stays whole, and none takes the next word (it didn't fit the column, and no line is wider than the column).
  /// Given on both sides of a centered field, so its words stay where they were; none found, none given.
  static func room(_ field: NSTextField, column: CGFloat) -> CGFloat {
    let text = field.attributedStringValue
    guard text.length > 0, let line = widestLineText(text, width: column), let probe = field.cell?.copy() as? NSCell else { return 0 }
    probe.attributedStringValue = line
    let oneLine = probe.cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: CGFloat.greatestFiniteMagnitude)).height
    for extra in 0...12 {
      let width = column + 4 + CGFloat(extra)
      if probe.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: CGFloat.greatestFiniteMagnitude)).height <= oneLine + 0.5 {
        return CGFloat(extra)
      }
    }
    return 0
  }

  /// The widest of `text`'s lines broken at `width` as SwiftUI's `Text` breaks them (`lines`), without the spaces it
  /// ends with.
  private static func widestLineText(_ text: NSAttributedString, width: CGFloat) -> NSAttributedString? {
    lines(text, width: width).max { $0.width < $1.width }.map { text.attributedSubstring(from: $0.range) }
  }

  /// The height of the box the card sits in (`.frame(width:height:)`: the screen share prompt's and ask-for-name's 350 pt),
  /// nil for none. A card taller than its box gives its title one line, cut with an ellipsis, as SwiftUI compresses the
  /// stack there ("How should we call…": the app's card overflowed the box by the title's second line).
  var maxHeight: CGFloat? { didSet { if maxHeight != oldValue { needsLayout = true } } }

  private func measure(width: CGFloat) -> (iconSize: CGSize?, title: CGFloat, text: CGFloat, content: CGFloat, buttons: CGFloat) {
    let inner = width - 40
    // A wrapping field's max layout width is its frame's, the cell's 2 pt either side in it: the text's own 220 pt is
    // 224 here, as the frames below are (checked 27 Nov: "Preferences changed", 218.5 pt in 22 pt bold, broke
    // onto two lines at 216, where the reference capture keeps it on one at 220); and the room its cell needs to
    // keep whole the lines that fit the column (`room`).
    let titleColumn = textWidth(inner) - (inlineIcon ? Self.inlineIconRoom : 0)
    title.preferredMaxLayoutWidth = titleColumn + 4 + Self.room(title, column: titleColumn)
    text.preferredMaxLayoutWidth = textWidth(inner) + 4 + Self.room(text, column: textWidth(inner))
    let iconSize: CGSize? = iconSpec == nil ? nil : CGSize(width: 30, height: 30)
    // Filling its width, a stack's content is measured at that width (it has no fitting size of its own).
    let contentHeight = fillsWidth ? ((content as? ListRow)?.height(width: inner) ?? content?.fittingSize.height ?? 0)
      : ((content as? WidthMeasured)?.height(width: inner) ?? content?.fittingSize.height ?? 0)
    let h = ActionButton.height
    // Stacked, the next-to-last of three or more takes 7 pt more under it unless it's a cancel (`ModalDialogView`'s
    // `.padding(.bottom, 7)`, as `layout()` places them): measured without it, Your new setup's card was 7 pt short.
    let lastGap: CGFloat = buttons.count > 2 && specs[buttons.count - 2].role != .cancelAction ? 7 : 0
    // As `layout()` places them: a shared row (`shareRow`) never takes `ModalButtonRow`'s frames.
    let buttonsHeight: CGFloat = buttons.isEmpty ? 0 : (!shareRow && rowFrames(inner: inner, y: 0) != nil) || buttonRow(inner).row ? h
      : CGFloat(buttons.count) * h + CGFloat(buttons.count - 1) * 8 + lastGap
    return (iconSize, title.isHidden ? 0 : Self.wrappedHeight(title), text.isHidden ? 0 : Self.wrappedHeight(text),
            contentHeight, buttonsHeight)
  }

  /// A wrapping field's height at its `preferredMaxLayoutWidth`: the taller of its intrinsic size and its cell's. On macOS 26
  /// the intrinsic size measures the bare text, without the cell's 2 pt either side, so a text whose width falls in those
  /// 4 pt measured one line and drew two, its frame cutting the second (a passkey card's "… You sign in with" without
  /// "Touch ID."). The cell's measure is what it draws.
  private static func wrappedHeight(_ field: NSTextField) -> CGFloat {
    let intrinsic = field.intrinsicContentSize.height
    guard field.maximumNumberOfLines != 1, field.preferredMaxLayoutWidth > 0, let cell = field.cell else { return ceil(intrinsic) }
    let drawn = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: field.preferredMaxLayoutWidth, height: .greatestFiniteMagnitude)).height
    return ceil(max(intrinsic, drawn))
  }

  /// A centered title's or text's field, framed by its text: as wide as its widest line (counted up to a whole point),
  /// centered in the column, its origin then on the window's pixel grid (a half to the right); each line is centered in
  /// that width. A field framed across the whole column centered its lines there instead, so a text whose widest line
  /// counts up to an odd width drew every line half a pixel left at 1x (the backend stubs' "This needs the Dew backend
  /// and isn't in this build."). The field keeps at least the column's width (its lines break where they broke), only
  /// moved so its middle is the text's; `WrapLabel` snaps its origin, and the margins are whole points, so the snap
  /// lands on the text's grid point. nil text: the column as before.
  ///
  /// `wrapsFillColumn`: a text that doesn't size itself to its lines (the dialogs' titles) and wraps takes the whole
  /// column, as the field did; only on one line is it its own width. Measured: the two-line titles ("Change
  /// default / search engine", "An update / was found!") matched the reference framed across the column and drew 0.5 px
  /// right at their widest line's width, while the one-line "Send page" and every body text needed the widest line.
  static func centeredTextFrame(_ text: NSAttributedString?, column: CGFloat, center: CGFloat, y: CGFloat, height: CGFloat,
                               wrapsFillColumn: Bool = false) -> CGRect {
    let whole = CGRect(x: center - column / 2 - 2, y: y, width: column + 4, height: height)
    guard let text, text.length > 0, let widest = widestLine(text, width: column) else { return whole }
    if wrapsFillColumn, lineCount(text, width: column) > 1 { return whole }
    let w = min(ceil(widest - 0.001), column)
    let margin = ceil((column - w) / 2)
    return CGRect(x: center - w / 2 - 2 - margin, y: y, width: w + 4 + 2 * margin, height: height)
  }

  /// How many lines `text` takes at `width` (`widestLine`'s breaking).
  static func lineCount(_ text: NSAttributedString, width: CGFloat) -> Int { lines(text, width: width).count }

  /// The widest line of `text` broken at `width` as SwiftUI's `Text` breaks it (the standard strategy), without the
  /// spaces a line ends with.
  static func widestLine(_ text: NSAttributedString, width: CGFloat) -> CGFloat? { lines(text, width: width).map(\.width).max() }

  /// Each line's width (trailing spaces left out) of `text` broken at `width`.
  private static func lines(_ text: NSAttributedString, width: CGFloat) -> [(width: CGFloat, range: NSRange)] {
    let storage = NSTextStorage(attributedString: text)
    storage.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
      let style = ((value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
      style.lineBreakStrategy = .standard
      style.lineBreakMode = .byWordWrapping
      storage.addAttribute(.paragraphStyle, value: style, range: range)
    }
    let manager = NSLayoutManager()
    let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    manager.addTextContainer(container)
    storage.addLayoutManager(manager)
    manager.ensureLayout(for: container)
    let string = storage.string as NSString
    var out: [(width: CGFloat, range: NSRange)] = []
    var index = 0
    let glyphs = manager.numberOfGlyphs
    while index < glyphs {
      var glyphRange = NSRange()
      manager.lineFragmentRect(forGlyphAt: index, effectiveRange: &glyphRange)
      var characters = manager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
      // Without the spaces and break it ends with.
      while characters.length > 0,
            let scalar = Unicode.Scalar(string.character(at: NSMaxRange(characters) - 1)),
            CharacterSet.whitespacesAndNewlines.contains(scalar) {
        characters.length -= 1
      }
      let line = CTLineCreateWithAttributedString(storage.attributedSubstring(from: characters))
      out.append((CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)), characters))
      index = NSMaxRange(glyphRange)
    }
    return out
  }

  /// A modal card's row (`ModalButtonRow`): each button's frame, or nil to arrange them as before (a card that fills
  /// its width, or a row that doesn't fit; the buttons then go back to centering their titles).
  private func rowFrames(inner: CGFloat, y: CGFloat) -> [CGRect]? {
    guard leading, !buttons.isEmpty else { return nil }
    let frames = ModalButtonRow.frames(widths: buttons.map(\.naturalWidth), roles: specs.prefix(buttons.count).map(\.role),
                                       cancels: specs.prefix(buttons.count).map(\.isCancel), x: 20,
                                  inner: inner, y: y, height: ActionButton.height)
    if frames == nil { for button in buttons { button.inRow = false } }
    return frames
  }

  /// The buttons' arrangement at a width (`ViewThatFits`): a row (with key caps) while all fit whole at one width (three or
  /// more at least 128 pt each), or, short of that, while the widest fits with its padding down to `minimumInset`
  /// (design rule K3); else stacked, with key caps while the widest fits with them.
  private func buttonRow(_ inner: CGFloat) -> (row: Bool, caps: Bool) {
    guard sideBySide else { return (false, true) }
    let widest = buttons.map(\.idealWidth).max() ?? 0
    let n = CGFloat(buttons.count)
    if (buttons.count > 2 ? max(widest, 128) : widest) * n + 8 * (n - 1) <= inner { return (true, true) }
    if (buttons.map(\.minimumWidth).max() ?? 0) * n + 8 * (n - 1) <= inner { return (true, true) }
    // A shared row stays one row: its key caps make the room.
    if shareRow { return (true, false) }
    return (false, widest <= inner)
  }

  override var fittingSize: NSSize { NSSize(width: cardWidth, height: height(width: cardWidth)) }

  /// No wider than `room` (what's around it less its margins: a 400 pt mini-window's page less 20 pt each side, a pane's
  /// page less `PageCards.paneCardWidth`'s, `ModalCardWidth.room`): widened no further, and narrower than its own width
  /// where the room is (a page's card in a narrow pane), its title and text wrapping inside and its buttons narrowing.
  /// The width to take where the card's own doesn't fit its room, for a card with a narrow layout (the screen share
  /// picker's list alone, `ScreenSharePickerView`); nil: it narrows to the room.
  var narrowWidth: CGFloat?

  func fit(room: CGFloat) {
    var width = min(widenedWidth, room)
    if let narrowWidth, room < widenedWidth { width = min(narrowWidth, room) }
    guard width != cardWidth else { return }
    cardWidth = width
    needsLayout = true
  }

  /// `fit(room:)` for every card in `view`, itself or inside a wrapper (HTTP sign-in, Open another app, the extension
  /// prompts), as SwiftUI's `modalCardRoom` reaches every card under it.
  /// Its width where nothing narrows it (`ModalCardWidth`'s widened width), nil for a card that fills its width.
  var naturalWidth: CGFloat? { fillsWidth ? nil : widenedWidth }

  /// Its buttons sit in one row at its widened width (`ModalButtonRow`), not stacked (design rule K3). A caller with
  /// words that may run long (a workspace's name) builds the card again with shorter ones when this is false.
  var buttonsFitRow: Bool {
    !fillsWidth && ModalButtonRow.rowWidth(buttons.map(\.naturalWidth), roles: specs.prefix(buttons.count).map(\.role),
                                           cancels: specs.prefix(buttons.count).map(\.isCancel))
      <= widenedWidth - 40 + 0.5
  }

  /// The card in `view`, itself or inside a wrapper (`fitAll(in:room:)`'s).
  static func first(in view: NSView) -> PromptCard? {
    if let card = view as? PromptCard { return card }
    return view.subviews.lazy.compactMap(first(in:)).first
  }

  static func fitAll(in view: NSView, room: CGFloat) {
    if let card = view as? PromptCard { card.fit(room: room); return }
    // A card made again from its state keeps it (`ModalCardHost.room`).
    if let host = view as? ModalCardHost { host.room = room; return }
    for sub in view.subviews { fitAll(in: sub, room: room) }
  }

  /// Its height at a width (a card that fills its width is as tall as what it holds at that width).
  func height(width: CGFloat) -> CGFloat {
    fitTitle(width: width)
    return naturalHeight(width: width)
  }

  /// The title wraps, or (taller than `maxHeight`) keeps one line cut with an ellipsis.
  private func fitTitle(width: CGFloat) {
    title.maximumNumberOfLines = 0
    title.lineBreakMode = .byWordWrapping
    guard let maxHeight, !title.isHidden, naturalHeight(width: width) > maxHeight else { return }
    title.maximumNumberOfLines = 1
    title.lineBreakMode = .byTruncatingTail
  }

  private func naturalHeight(width: CGFloat) -> CGFloat {
    let m = measure(width: width)
    var h: CGFloat = 20
    if inlineIcon {
      // The icon and the title on one row (`leading`).
      h += 12 + inlineRow(m.title).height
    } else {
      h += (m.iconSize != nil ? 10 + 30 : 0) + 12
      h += m.title
    }
    // `VStack(spacing: 8) { title; ContentKeyCapRow }`: the row is there, empty, without keys, so 8 pt follow a title
    // (`ModalDialogView`: only with keys).
    if m.title > 0, keyRowAlways || !titleKeys.isEmpty { h += 8 }
    if !titleKeys.isEmpty { h += keysHeight }
    if m.text > 0 { h += textTop + m.text + (contentSpacing == nil ? 18 : 0) }
    if content != nil { h += (contentSpacing ?? 20) + m.content }
    if m.buttons > 0 { h += 20 + m.buttons }
    return h + 20
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    glass.frame = bounds.insetBy(dx: 1, dy: 1)
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 17.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    let width = fillsWidth ? bounds.width : cardWidth
    let inner = width - 40
    fitTitle(width: width)
    let m = measure(width: width)
    var y: CGFloat = 20
    if iconSpec != nil {
      // Inline (`inlineIcon`): centered on the title's first line, 12 pt down as the title is.
      let box = inlineIcon ? CGRect(x: 20, y: y + 12 + inlineRow(m.title).icon, width: 30, height: 30)
        : CGRect(x: (bounds.width - 30) / 2, y: y + 10, width: 30, height: 30)
      iconBox = box
      icon.setAffineTransform(.identity)
      if let drawn = drawnIcon, drawn.prime, let symbol = drawn.symbol {
        symbol.apply(to: icon)
        // `ContentIconPrime`: the symbol at its own size (`.fixedSize()`), centered on the 30 pt box, not shrunk into it.
        let s = drawn.frame.size
        icon.frame = CGRect(x: box.midX - s.width / 2, y: box.midY - s.height / 2, width: s.width, height: s.height)
      } else if let drawn = drawnIcon, let glyph = drawn.glyph {
        glyph.apply(to: icon)
        icon.frame = drawn.frame.offsetBy(dx: box.minX, dy: box.minY)
      }
      if iconFlipped { icon.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1)) }
      if !inlineIcon { y += 10 + 30 }
    }
    y += 12
    let tw = textWidth(inner)
    if !title.isHidden {
      let wraps = title.maximumNumberOfLines == 0
      let titleColumn = tw - (inlineIcon ? Self.inlineIconRoom : 0)
      let titleRoom = Self.room(title, column: titleColumn)
      // The room past the column: to the right of a leading title (its words stay put), both sides of a centered one.
      title.frame = inlineIcon ? CGRect(x: 18 + Self.inlineIconRoom, y: y + inlineRow(m.title).title, width: titleColumn + 4 + titleRoom, height: m.title)
        : leading ? CGRect(x: 18, y: y, width: tw + 4 + titleRoom, height: m.title)
        : Self.centeredTextFrame(wraps ? title.attributedStringValue : nil, column: tw, center: bounds.width / 2, y: y,
                                height: m.title, wrapsFillColumn: true).insetBy(dx: -titleRoom / 2, dy: 0)
      y += (inlineIcon ? inlineRow(m.title).height : m.title) + (keyRowAlways || !titleKeys.isEmpty ? 8 : 0)
    }
    for cap in titleCaps { cap.removeFromSuperlayer() }
    titleCaps = []
    if !titleKeys.isEmpty, let host = layer {
      // (macOS's order, ⌥⌘←; the glass keys 4 pt apart, the words 10 pt after them.)
      let more = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
      let drawn = ShortcutModifiers.menuOrdered(titleKeys).compactMap {
        HintGlassKey.drawn($0, height: Self.titleKeyHeight, more: more, appearance: appearance, scale: scale)
      }
      let w = drawn.reduce(0) { $0 + $1.layout.width } + 4 * CGFloat(max(drawn.count - 1, 0))
      let midY = y + Self.titleKeysTop + Self.titleKeyHeight / 2
      let keysX = leading ? 20 : (bounds.width - w) / 2
      // (`place` gives back the keys' width.)
      let end = keysX + Keycap.place(drawn, in: &titleCaps, parent: host, x: keysX, midY: midY, scale: scale, spacing: 4)
      for cap in titleCaps { cap.zPosition = 10 }
      if !titleKeysLabel.isHidden {
        titleKeysLabel.sizeToFit()
        let size = titleKeysLabel.frame.size
        // 10 pt after the keys (a field draws its words 2 pt in, as the title's 18 for 20), centered on the row with the
        // keys' side included.
        let rowMid = midY + HintGlassKey.travel / 2
        titleKeysLabel.frame = CGRect(x: end + 8, y: rowMid - size.height / 2, width: size.width, height: size.height)
      }
      y += keysHeight
    }
    if !text.isHidden {
      y += textTop
      let textRoom = Self.room(text, column: tw)
      text.frame = leading ? CGRect(x: 18, y: y, width: tw + 4 + textRoom, height: m.text)
        : Self.centeredTextFrame(text.attributedStringValue, column: tw, center: bounds.width / 2, y: y, height: m.text)
          .insetBy(dx: -textRoom / 2, dy: 0)
      y += m.text + (contentSpacing == nil ? 18 : 0)
    }
    if let content {
      y += contentSpacing ?? 20
      content.frame = CGRect(x: 20, y: y, width: inner, height: m.content)
      y += m.content
    }
    if !buttons.isEmpty {
      y += 20
      let stacks = (shareRow || rowFrames(inner: inner, y: y) == nil) && !buttonRow(inner).row
      for case let split as SplitButton in buttons { split.stacked = stacks }
      if !shareRow, let frames = rowFrames(inner: inner, y: y) {
        for (button, frame) in zip(buttons, frames) { button.frame = frame }
        return
      }
      let arrangement = buttonRow(inner)
      if sideBySide { for button in buttons { button.showsKeys = arrangement.caps } }
      if arrangement.row {
        // macOS order, all at one width: the answer on the right, the main one or a danger one (design rule K3); of three or
        // more, or beside an answer that isn't a main one, the way out on the left.
        let hasMain = specs.contains { $0.role == .mainAction }
        func rank(_ role: ActionButtonRole) -> Int {
          role == .mainAction ? 2 : role == .cancelAction && (buttons.count > 2 || !hasMain) ? 0 : 1
        }
        let ordered = zip(buttons, specs).sorted { rank($0.1.role) < rank($1.1.role) }.map(\.0)
        let n = CGFloat(buttons.count)
        let w = (inner - 8 * (n - 1)) / n
        for (k, button) in ordered.enumerated() { button.frame = CGRect(x: 20 + CGFloat(k) * (w + 8), y: y, width: w, height: ActionButton.height) }
        return
      }
      for (index, button) in buttons.enumerated() {
        button.frame = CGRect(x: 20, y: y, width: inner, height: ActionButton.height)
        y += ActionButton.height + 8
        if buttons.count > 2 && index == buttons.count - 2 && specs[index].role != .cancelAction { y += 7 }
      }
    }
  }

  /// An action button: 13 pt semibold, 15 × 12 pt in (down to 12 × 12 in a row short of room), r8, its role's colors, lighter hovered, 98 % pressed, on
  /// springs.
  final class ActionButton: NSView {
    static let height: CGFloat = 16 + 24
    private let app: AppState
    private let spec: Button
    private let label = Label(labelWithString: "")
    private let glyph = StillLayer()
    /// The fill while `partsOpacity` fades it: a layer of its own at that opacity (each part fades on its own; in the
    /// color it came out a level off).
    private let dimFill = StillLayer()
    /// A modal's raised key under the words (`ModalKeyFace`): nil for the flat fill (outside modals).
    private var face: ModalKeyFace?
    /// The pointer is over it; it shows as hovered only while it's on (SwiftUI's `pointerInside && isEnabled`).
    private var pointerInside = false
    private var hovering: Bool { pointerInside && isEnabled }
    private var pressed = false
    /// Hovered and pressed as last laid out: only a change of them eases the fill, on an interactive spring.
    private var shownHovering: Bool?
    private var shownPressed: Bool?
    private var tracking: NSTrackingArea?
    /// Its key caps after the title (`ContentModalActionButton.shortcuts`): ↩ and esc always on Done and Cancel, other
    /// keys while hovered; the same width mirrored (invisibly) before it, keeping the title centered.
    /// Its key caps; a click on them answers the first click as the button does (AppKit asks the view under the click).
    private let caps: NSView = FirstMouseFromSuperview()
    private var shownCaps: (keys: [String], hovering: Bool, color: NSColor)?
    /// The palette's colors as last read (`layout()` reads this copy).
    private var palette: PaletteColors
    private var paletteObservation: StateObservation?
    /// Its role (where a modal's row places it, `ModalButtonRow`).
    var role: ActionButtonRole { spec.role }
    /// `ModalButton.icon`'s frame before the title (`IconGlyph(font: 12, size: 15).frame(width: 20, height: 15)`).
    /// A `symbol` instead: its width and the 5 pt after it, as `layout()` places it (Show me's scope cut its title short).
    var iconWidth: CGFloat {
      if let symbol = spec.symbol, let g = SymbolImages.image(symbol, pointSize: 12, weight: .semibold, color: .labelColor,
                                                           appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        return g.size.width + 5
      }
      return spec.icon == nil ? 0 : 20
    }
    /// Off (`.disabled`): the arrow instead of the pointing hand; how it looks and clicks then is its owner's.
    var isEnabled = true {
      didSet {
        guard isEnabled != oldValue else { return }
        // Turned off mid-press: the press ends (a `.disabled` SwiftUI button lets go).
        if !isEnabled, pressed { setPressed(false) }
        needsLayout = true
        Pointer.refresh(self)
        setAccessibilityEnabled(isEnabled)  // VoiceOver says it's dimmed
      }
    }
    /// A disabled look (0.5): each part fades on its own, the fill (a layer at that opacity) and the title, glyph and
    /// key caps each over it; the button's own `alphaValue` faded them as one picture.
    var partsOpacity: CGFloat = 1 { didSet { if partsOpacity != oldValue { needsLayout = true } } }
    /// Its key caps (off where there's no room: `ContentModalActionButton(showsShortcuts: false)`).
    var showsKeys = true { didSet { if showsKeys != oldValue { shownCaps = nil; needsLayout = true } } }
    /// At its natural width in a row (`ModalActionButtonView`, not skinny): the title 15 pt in, its key caps 5 pt after it,
    /// not the title centered with the caps' room mirrored (the skinny style's).
    var inRow = false { didSet { if inRow != oldValue { needsLayout = true } } }

    /// Its width at its ideal size: the title whole, 15 pt in, and its key caps after it. The caps' mirror before the
    /// title only centers it: not part of what the button needs, so two buttons sit side by side where they fit
    /// (Dew Agent's site card's Allow and Don't allow).
    var idealWidth: CGFloat {
      let capsWidth = layoutCaps(ink: colors().ink)
      return label.intrinsicContentSize.width - 4 + iconWidth + 30 + (capsWidth > 0 ? capsWidth + 5 : 0)
    }
    /// Its title and key caps `minimumInset` from its sides (one with a glyph keeps its 15).
    var minimumWidth: CGFloat { idealWidth - (hasGlyph ? 0 : 2 * (15 - PromptCard.minimumInset)) }
    private var hasGlyph: Bool { spec.symbol != nil || spec.icon != nil }
    /// Its words' and key caps' room from its sides: 15 pt, down to `minimumInset` where a row at one width gives it less
    /// than its ideal (design rule K3).
    private func inset(caps: CGFloat) -> CGFloat {
      guard !hasGlyph else { return 15 }
      let content = label.intrinsicContentSize.width - 4 + (caps > 0 ? caps + 5 : 0)
      return min(15, max(PromptCard.minimumInset, (bounds.width - content) / 2))
    }

    /// `raised`: a modal's button, the raised key (`ModalKeyFace`); else the flat fill.
    init(app: AppState, raised: Bool = false, spec: Button) {
      self.app = app
      self.spec = spec
      palette = PaletteColors(app.palette)
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 8
      layer?.cornerCurve = .continuous
      DewType.track(label, 13, weight: .semibold)
      label.lineBreakMode = .byTruncatingTail
      label.stringValue = spec.title
      addSubview(label)
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityLabel(spec.title)
      let id = spec.testID ?? "promptModal.button.\(spec.title)"
      setAccessibilityIdentifier(id)
      ViewAnchors.tag(self, id)
      if let also = spec.alsoTagged { ViewAnchors.tag(self, also) }
      caps.wantsLayer = true
      addSubview(caps)
      if raised {
        let face = ModalKeyFace()
        addSubview(face, positioned: .below, relativeTo: nil)
        self.face = face
      }
      // A spec that's off (`Button.isEnabled`): dimmed as `.disabled` draws it, the arrow pointer, no click or key.
      if !spec.isEnabled {
        isEnabled = false
        partsOpacity = 0.5  // `StandardButtonStyle.disabledOpacity`
      }
      Pointer.button(self) { [weak self] in self?.isEnabled ?? false }
      paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
        self?.palette = colors
        self?.needsLayout = true
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// A button to VoiceOver, named by its title: its words and key caps aren't texts of their own (axids 26 Nov: "Log
    /// In", no children).
    override func accessibilityChildren() -> [Any]? { AccessibilityFixes.withoutTexts(super.accessibilityChildren() ?? []) }

    override var isFlipped: Bool { true }
    /// With a raised key, unclipped, so its shadow and key's bottom show under the button (`ModalKeyFace`).
    override var clipsToBounds: Bool {
      get { face == nil ? super.clipsToBounds : false }
      set { super.clipsToBounds = face == nil ? newValue : false }
    }

    /// Its ideal size: as wide as `idealWidth`, as tall as its 13 pt words with 12 pt above and below. A caller that
    /// sizes a row by its buttons (the agents' dialog, Dew Agent's ask card) read zero here and drew them 28 pt tall, the
    /// sheet 12 pt short.
    override var fittingSize: NSSize { NSSize(width: ceil(idealWidth), height: Self.height) }

    private func colors() -> (fill: NSColor, hovered: NSColor, ink: NSColor, hoveredInk: NSColor) {
      ActionColors.colors(for: spec.role, background: palette.background, accent: palette.accent, onAccent: palette.onAccent)
    }

    /// Light or dark changed (or it moved into a window of the other): its fill, words and keys take the new one. Laid
    /// out before it was in a window, a slow page's buttons kept the light fill under dark words (pixel kit, 2026-12-05).
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      shownCaps = nil
      needsLayout = true
    }

    override func layout() {
      super.layout()
      layoutContent()
      guard let face else { return }
      // The raised key: the role's fill on the face under the words.
      if face.frame != bounds { face.frame = bounds }
      // The clip AppKit may have put on the layer before the face came (its corner radius would cut the shadow too).
      layer?.masksToBounds = false
      let c = colors()
      face.fill = pressed ? c.hovered.highlighted(.low) : hovering ? c.hovered : c.fill
      face.neutral = ModalKeyFace.isNeutral(spec.role, hovered: hovering)
      face.pressed = pressed
      face.alphaValue = partsOpacity
      layer?.backgroundColor = nil
      dimFill.removeFromSuperlayer()
    }

    private func layoutContent() {
      let appearance = effectiveAppearance
      let c = colors()
      // `currentColor(pressed:hovered:)`.
      let fill = pressed ? c.hovered.highlighted(.low) : hovering ? c.hovered : c.fill
      // Only when the hover or the press changed: a theme switch, a new accent or any other layout gives the new color
      // at once (the eases are tied to those two alone), as does the first layout.
      let hoverChanged = shownHovering.map { $0 != hovering } ?? false
      let pressChanged = shownPressed.map { $0 != pressed } ?? false
      shownHovering = hovering
      shownPressed = pressed
      let fillMotion: Animation? = hoverChanged ? .interactiveSpring()
        : pressChanged ? (pressed ? .interactiveSpring() : .spring(response: 0.2, dampingFraction: 0.3)) : nil
      if face != nil {
        // The raised key's face draws the fill (in `layout()`).
      } else if partsOpacity < 1 {
        if dimFill.superlayer == nil {
          dimFill.cornerRadius = 8
          dimFill.cornerCurve = .continuous
          layer?.insertSublayer(dimFill, at: 0)
        }
        layer?.backgroundColor = nil
        dimFill.frame = bounds
        dimFill.backgroundColor = fill.cgColor(in: appearance)
        dimFill.opacity = Float(partsOpacity)
      } else {
        dimFill.removeFromSuperlayer()
        LayerMotion.replace(layer!, "backgroundColor", to: fill.cgColor(in: appearance), animation: AnimationPolicy.app(fillMotion))
      }
      label.textColor = hovering ? c.hoveredInk : c.ink
      label.alphaValue = partsOpacity
      glyph.opacity = Float(partsOpacity)
      caps.alphaValue = partsOpacity
      label.stringValue = spec.title
      let s = label.intrinsicContentSize
      var glyphWidth: CGFloat = 0
      if let symbol = spec.symbol, let g = SymbolImages.image(symbol, pointSize: 12, weight: .semibold, color: hovering ? c.hoveredInk : c.ink,
                                                             appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
        if glyph.superlayer == nil { layer?.addSublayer(glyph) }
        g.apply(to: glyph)
        glyphWidth = g.size.width + 5
        let x = inRow ? 15 : (bounds.width - glyphWidth - (s.width - 4)) / 2
        glyph.frame = CGRect(x: x, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
      } else if let spec = spec.icon,
                let g = IconGlyph.draw(spec, .init(color: hovering ? c.hoveredInk : c.ink, fontSize: 12, size: 20, height: 15),
                                           cache: nil, offline: true, appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
        // In its 20 × 15 frame, the title right after it (`HStack(spacing: 0)`), the two centered together.
        if glyph.superlayer == nil { layer?.addSublayer(glyph) }
        g.apply(to: glyph)
        glyph.contentsScale = window?.backingScaleFactor ?? 2
        glyphWidth = 20
        let box = CGRect(x: inRow ? 15 : (bounds.width - 20 - (s.width - 4)) / 2, y: (bounds.height - 15) / 2, width: 20, height: 15)
        glyph.frame = g.frame.offsetBy(dx: box.minX, dy: box.minY)
      }
      let capsWidth = layoutCaps(ink: c.ink)
      if inRow {
        let x = spec.icon != nil && glyphWidth > 0 ? 15 + 20 - 2 : glyphWidth > 0 ? glyph.frame.maxX + 5 - 2 : 15 - 2
        label.frame = CGRect(x: x, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
        return
      }
      // Short of room, the caps' invisible mirror before the title gives way first (`.frame(minWidth: 0, idealWidth: 0)`
      // `.layoutPriority(-1)`): the title moves right of center, and is cut only once the mirror is gone (a
      // step card's "Don't allow" read "Don't all…" beside its esc in a row of two).
      let rightCaps = capsWidth > 0 ? capsWidth + 5 : 0
      let pad = inset(caps: capsWidth)
      let spare = bounds.width - 2 * pad - (s.width - 4) - rightCaps
      if glyphWidth == 0, spare < rightCaps {
        // 2 pt short of the mirror's room, as measured (the step card's "Don't allow": its words 2 px left
        // of flush, 2 px more before esc): the key caps' ZStack stretches (its clear plate `.frame(maxWidth: .infinity)`)
        // and the stack's spacers keep a point each.
        let x = pad + max(0, spare - 2)
        label.frame = CGRect(x: x - 2, y: (bounds.height - s.height) / 2, width: min(s.width - 4, bounds.width - 2 * pad - rightCaps) + 4, height: s.height)
        return
      }
      let labelX = spec.icon != nil && glyphWidth > 0 ? (bounds.width - 20 - (s.width - 4)) / 2 + 20 - 2
        : glyphWidth > 0 ? glyph.frame.maxX + 5 - 2 : (bounds.width - s.width) / 2
      if glyphWidth == 0 {
        // Skinny: the mirrored caps before the title are invisible and give way first. The title takes all it needs up
        // to the caps; what's left goes to the mirror, then to the two spacers alike: centered while the mirror fits
        // whole, else against the caps. Mirrored whole on both sides, "Use DuckDuckGo as default!" was cut ("…as
        // defa…"). 15 pt either side (the caps end 15 pt in: measured, the title against them ends there).
        let inner = bounds.width - 2 * pad
        let right = capsWidth > 0 ? capsWidth + 5 : 0
        let tw = min(s.width - 4, max(0, inner - right))
        let rest = max(0, inner - right - tw)
        let mirror = min(right, rest)
        label.frame = CGRect(x: pad + mirror + (rest - mirror) / 2 - 2, y: (bounds.height - s.height) / 2, width: tw + 4, height: s.height)
        return
      }
      let room = bounds.width - 26 - (capsWidth > 0 ? 2 * (capsWidth + 5) : 0)
      label.frame = CGRect(x: max(labelX, (bounds.width - room) / 2 - 2), y: (bounds.height - s.height) / 2, width: min(s.width, room + 4), height: s.height)
    }

    /// `ContentKeyCapView(style: .actionButton(role), size: 17)`: no cap, the key in the role's ink at 50 % (all of it
    /// hovered), 13 pt: a letter upper-cased rounded medium kerned −0.75, a word (esc, space…) rounded medium, a symbol
    /// rounded bold; 2 pt either side; 15 pt in from the button's end. Returns their width.
    private func layoutCaps(ink: NSColor) -> CGFloat {
      // Laid out even while hidden, so a button in a row keeps its hover-only keys' room (`ModalActionButtonView.hints`).
      let keys = showsKeys ? spec.triggerKeys : []
      let shown = hovering || [.mainAction, .cancelAction].contains(spec.role)
      let color = ink.withAlphaComponent(ink.alphaComponent * (hovering ? 1 : 0.5))
      if shownCaps?.keys != keys || shownCaps?.hovering != hovering || shownCaps?.color != color {
        shownCaps = (keys, hovering, color)
        caps.subviews.forEach { $0.removeFromSuperview() }
        caps.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        var x: CGFloat = 0
        let scale = window?.backingScaleFactor ?? 2
        func rounded(_ weight: NSFont.Weight) -> NSFont {
          // text-size: a key's face in the button (ContentKeyCapView, 17 pt box) keeps its size, as keycaps do.
          let base = NSFont.systemFont(ofSize: 13, weight: weight)
          return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 13) } ?? base  // text-size: a key's face
        }
        // In macOS's order (⌥⌘←); shift as its symbol, ⇧.
        for key in ShortcutModifiers.menuOrdered(keys) {
          let symbol = Keycap.symbol(key)
          x += 2
          // The shared key table's kind (`KeyGlyph`, as ContentKeyCapView's `characterType`).
          let kind = Keycap.kind(symbol)
          if kind == .symbol,
             let image = SymbolImages.image(symbol, pointSize: 13, weight: .bold, color: color, appearance: effectiveAppearance, scale: scale) {
            let l = StillLayer()
            image.apply(to: l)
            l.frame = CGRect(x: x, y: (17 - image.size.height) / 2, width: image.size.width, height: image.size.height)
            caps.layer?.addSublayer(l)
            x += image.size.width
          } else if kind == .slash,
                    let slash = Keycap.slashLayer(pointSize: 13, color: color, appearance: effectiveAppearance, scale: scale, flipped: caps.isFlipped) {
            slash.layer.position = CGPoint(x: x + slash.size.width / 2, y: 17 / 2)
            caps.layer?.addSublayer(slash.layer)
            x += slash.size.width
          } else {
            let single = kind != .special
            let text = single ? symbol.uppercased() : symbol
            let field = Label(labelWithAttributedString: NSAttributedString(string: text, attributes: [
              .font: rounded(.medium), .foregroundColor: color, .kern: single ? -0.75 : 0,
            ]))
            // A label from an attributed string is selectable: it showed a text cursor over the key's word.
            field.isSelectable = false
            let fs = field.intrinsicContentSize
            field.frame = CGRect(x: x - 2, y: (17 - fs.height) / 2, width: fs.width, height: fs.height)
            caps.addSubview(field)
            x += fs.width - 4
          }
          x += 2
        }
        caps.frame.size = CGSize(width: x, height: 17)
      }
      let width = caps.frame.width
      caps.isHidden = width == 0 || !shown
      caps.frame.origin = CGPoint(x: bounds.width - inset(caps: width) - width, y: (bounds.height - 17) / 2)
      return width
    }

    private func setPressed(_ on: Bool) {
      pressed = on
      // A face goes down onto its side instead of shrinking.
      if face != nil { needsLayout = true; return }
      let scale: CGFloat = on ? 0.98 : 1
      let transform = PeekSpring.transform(scale: CGSize(width: scale, height: scale), of: layer!, size: bounds.size)
      LayerMotion.replace(layer!, "transform", to: NSValue(caTransform3D: transform),
                              animation: AnimationPolicy.app(on ? .interactiveSpring() : .spring(response: 0.2, dampingFraction: 0.3)))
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
    override func mouseEntered(with event: NSEvent) { pointerInside = true; needsLayout = true }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { pointerInside = false; needsLayout = true }
    // The first click in a window that isn't key presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// One target: a click on its title or its key caps is the button's. A key cap's word (Cancel's "esc") took the
    /// click itself, so the button did nothing.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {
      // Off (its spec's, or its owner's `isEnabled`): no press, as a `.disabled` SwiftUI button.
      guard isEnabled else { return }
      setPressed(true)
    }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      guard pressed else { return }
      setPressed(false)
      // A press whose button was hidden meanwhile (its card pushed behind "+N more") acts on nothing.
      guard window != nil, AccessibilityFixes.isDrawn(self) else { return }
      if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { spec.action() }
    }

    /// VoiceOver's press (AXPress) runs its action, as a click does; not while it's off (`.disabled`).
    override func accessibilityPerformPress() -> Bool {
      guard isEnabled, window != nil, AccessibilityFixes.isDrawn(self) else { return false }
      spec.action()
      return true
    }
  }
}

/// The page questions on `PromptCard` (Content/Modals/PromptModalViews.swift's `PromptModalView`, and
/// PageDialogModalViews.swift's): a confirmation, a page's alert / confirm / prompt, a permission and a camera,
/// microphone or screen request, and Set up with Dew's preview (`ModalsExtras.setupPreview`). The rest (sign-in, external apps,
/// certificates, devices, files, What's new, agents' questions) are not built yet: a placeholder card says so and closes.
@MainActor
enum PromptCards {
  static func view(for modal: ModalPresenter.Modal, presenter: ModalPresenter, app: AppState) -> NSView {
    let dismiss: () -> Void = { [weak presenter] in presenter?.remove(id: modal.id) }
    switch modal {
    case .confirmation(let request):
      let buttons = request.buttons.map { button in
        var spec = PromptCard.Button(title: button.title, role: role(for: button.style), keys: button.keyboardShortcut ?? [],
                                     action: button.action)
        // Its other answers in its ⌄ (a split button, design rule K5), the person's alone on a person-only card.
        spec.more = button.more.map { answer in
          DewMenuItem.button(answer.title, image: NSImage(size: NSSize(width: 16, height: 16)), checked: false, action: answer.action)
        }
        if request.personOnly, !spec.more.isEmpty { spec.morePersonOnly = AgentPresence.onlyYouAnswer }
        return spec
      }
      // A destructive confirm's icon in the danger color (design rule K8), where it asks for it.
      let iconColor: NSColor? = request.iconIsDanger ? .mildDanger : nil
      if !request.items.isEmpty {
        let shown = request.shownItems
        return PromptCard(app: app, title: request.title, iconSpec: .symbol(request.icon), iconColor: iconColor, iconFlipped: request.flipsIcon,
                              text: request.message.isEmpty ? nil : request.message, buttons: buttons,
                              content: ConfirmationItems(items: shown.items, more: shown.more), contentSpacing: 12,
                              buttonsShareRow: request.buttonsShareRow, identifier: "modal.confirmation")
      }
      return PromptCard(app: app, title: request.title, iconSpec: .symbol(request.icon), iconColor: iconColor, iconFlipped: request.flipsIcon,
                            text: request.message.isEmpty ? nil : request.message, buttons: buttons,
                            buttonsShareRow: request.buttonsShareRow, identifier: "modal.confirmation")
    case .jsDialog(let request, let tabTitle):
      // prompt()'s field (`contentSpaciousTextField(inModal: true)`: plain, 10 × 8 pt in on the panel color raised a step
      // at 70 %, r7), seeded with the page's default; it takes the keys, not the page under the card.
      var field: ModalField?
      var content: NSView?
      if request.kind == .prompt {
        let f = ModalField(app: app, placeholder: "")
        f.value = request.defaultPrompt
        field = f
        content = VerticalStack([f], spacing: 0)
        // Only on the card that takes the keys (not a split view's other pane's: `PageCardsLayerView.takesKeys`).
        DispatchQueue.main.async { if PageCardsLayerView.takesKeys(f) { f.focus() } }
      }
      let respond = { (accept: Bool) in
        request.respond(accept: accept, text: request.kind == .prompt ? field?.value : nil)
        dismiss()
      }
      // A page's "Leave site?" (a reload, a link, a typed address, Back or Forward): what leaving does, Leave or Reload
      // in the danger color and Stay, sharing the row (design rules K3, K8).
      if request.kind == .beforeUnload {
        let copy = LeaveCopy.pageDialog(isReload: request.isReload, origin: request.origin)
        return PromptCard(app: app, title: copy.title, iconSpec: .symbol(LeaveCopy.icon), iconColor: .mildDanger, text: copy.message,
                              buttons: [PromptCard.Button(title: copy.verb, role: .mildDanger, keys: ["return"]) { respond(true) },
                                        PromptCard.Button(title: "Stay", role: .cancelAction) { respond(false) }],
                              buttonsShareRow: true, identifier: "modal.jsDialog")
      }
      var buttons = [PromptCard.Button(title: "Got it!", role: .mainAction) { respond(true) }]
      if request.kind != .alert { buttons.append(PromptCard.Button(title: "Cancel", role: .cancelAction) { respond(false) }) }
      return PromptCard(app: app, title: PromptCopy.alertTitle(tabTitle: tabTitle, origin: request.origin), icon: PromptCopy.fallbackAlertIcon,
                            text: request.message, buttons: buttons, content: content, identifier: "modal.jsDialog")
    case .permission(let request, _):
      // The page cards' shared answers (`PageCards.answers`): Don't allow ⌄ (Never allow) and Allow once ⌄ (Always allow) where Chrome
      // can grant once (location); else "Always allow" / "Not now".
      let rows = PermissionRows(rows: PromptCopy.rows(for: request.kinds, pageURL: request.pageURL), note: nil)
      let buttons = (PageCards.answers(for: modal, done: dismiss) ?? []).map(\.button)
      return PromptCard(app: app, title: PromptCopy.host(request.origin), icon: PromptCopy.permissionIcon(for: request.kinds),
                            text: PromptCopy.permissionText(for: request.kinds), buttons: buttons, content: rows, contentSpacing: 12,
                            identifier: "modal.permission")
    case .mediaCapture(let request, _, _):
      // A screen share the person picks the source of (`ScreenSharePickerView`, Chromium patch 0053).
      if let picker = (request as? WatchedMediaCaptureRequest)?.picker {
        let width = picker.isThisPageOnly ? PromptCard.width : Metrics.modalWidthWide
        let content = ScreenSharePickerView(app: app, picker: picker, width: width - 40)
        let buttons = [
          // Each answer waits out the card's answer guard (`PageCards.answerWaiting`), as a site question's answers do.
          PromptCard.Button(title: ScreenSharePicker.shareTitle, role: .mainAction, testID: "modal.screenShare.share") { [weak content] in
            guard !PageCards.answerWaiting(screenShare: request), let content, let source = content.source else { return }
            request.share(source, sound: content.soundOn)
            dismiss()
          },
          PromptCard.Button(title: ScreenSharePicker.refuseTitle, role: .cancelAction, testID: "modal.screenShare.refuse") {
            guard !PageCards.answerWaiting(screenShare: request) else { return }
            request.respond(allowed: [], remember: false)
            dismiss()
          },
        ]
        let card = PromptCard(app: app, title: PromptCopy.host(request.origin), iconSpec: .symbol(ScreenSharePicker.sharingIcon),
                                  text: picker.isThisPageOnly ? ScreenSharePicker.thisPagePrompt : ScreenSharePicker.prompt,
                                  buttons: buttons, content: content, contentSpacing: 12, width: width, buttonsSideBySide: true,
                                  textTop: ScreenSharePicker.promptTopPadding, identifier: "modal.mediaCapture")
        // Where the wide card doesn't fit (a pane that can't grow to it), the list alone in a skinny card.
        if !picker.isThisPageOnly { card.narrowWidth = PromptCard.width }
        return card
      }
      // As a permission (`PageCards.answers`); screen sharing: Don't allow and Allow, neither kept.
      let screen = PromptCopy.isScreenShare(request.kinds)
      let rows = PermissionRows(rows: PromptCopy.rows(for: request.kinds), note: MediaNote.note(for: request, screenShare: screen))
      let buttons = (PageCards.answers(for: modal, done: dismiss) ?? []).map(\.button)
      // An extension's own page (its popup, side panel or a page of its own): the extension by name, not its id.
      let extensionName = ExtensionsSystem.name(asking: request.origin, in: app.extensions)
      return PromptCard(app: app, title: extensionName ?? PromptCopy.host(request.origin),
                            icon: PromptCopy.mediaCaptureIcon(for: request.kinds),
                            text: extensionName == nil ? "This website would like to:" : "This extension would like to:",
                            buttons: buttons, content: rows, contentSpacing: 12, identifier: "modal.mediaCapture")
    case .setupPreview(let model):
      // Set up with Dew's preview: the private side's sheet (`ModalsExtras.setupPreview`).
      if let view = AppExtras.modals?.setupPreview(model, app: app) { return view }
      return ModalStub.card(app: app, title: "Question", dismiss: dismiss)
    case .whatsNew(let card):
      return WhatsNew.view(app: app, card: card, reports: (NSApp.delegate as? AppDelegate)?.services?.backend?.reports, dismiss: dismiss)
    default:
      if let view = PagePromptCards.view(for: modal, presenter: presenter, app: app) { return view }
      Stub.notBuilt("page question \(String(describing: modal).prefix(40))")
      return ModalStub.card(app: app, title: "Question", dismiss: dismiss)
    }
  }

  /// What a question's view is built for: a new one when this changes. Set up with Dew's preview by its model, so a
  /// setup shown again (the pages changed under it, a new model with its notice) is a new sheet.
  static func viewKey(for modal: ModalPresenter.Modal) -> String {
    if case .setupPreview(let model) = modal { return "setupPreview.\(model.id)" }
    // The modal's own id (each request object's identity) first: a request prints as its type alone, so two prompts of
    // one kind would share a key and the second keep the first's card (ui/permission guide). A
    // screen share picker made again (its page shown again with other pages, `PageCards.refreshPicker`): a new card.
    if case .mediaCapture(let request, _, _) = modal, let picker = (request as? WatchedMediaCaptureRequest)?.picker {
      return "\(modal.id).\(String(describing: modal)).\(picker.pages.map(\.id.uuidString).joined(separator: ","))"
    }
    return "\(modal.id).\(String(describing: modal))"
  }

  static func role(for style: ConfirmationRequest.Button.Style) -> ActionButtonRole {
    switch style {
    case .main: return .mainAction
    case .secondary: return .secondaryAction
    case .cancel: return .cancelAction
    case .danger: return .mildDanger
    }
  }
}

/// A card's content that is as tall as it lays out at a width (`PromptCard`'s inside, narrower in a narrow pane).
@MainActor
protocol WidthMeasured: NSView {
  func height(width: CGFloat) -> CGFloat
}

/// `PermissionRowsView`: each kind's symbol in a 20 pt column, its label (body, secondary) and detail (callout, tertiary,
/// 2 pt under it), 8 pt apart; the macOS note under them (callout, tertiary, in the text column, 4 pt up).
@MainActor
final class PermissionRows: NSView, WidthMeasured {
  private var labels: [NSTextField] = []
  private var details: [NSTextField?] = []
  private var icons: [CALayer] = []
  private let rows: [PromptCopy.Row]
  private let note: NSTextField?
  /// A corner card's rows (`PermissionRowsView(bodyInk:)`): each row's words in that
  /// card's body ink at its 12 pt, their column on its title's (an 11 pt icon in 12 pt, 6 gap). Nil: the centered card's.
  private let bodyInk: NSColor?
  private var iconColumn: CGFloat { bodyInk == nil ? 20 : 12 }
  private var column: CGFloat { iconColumn + (bodyInk == nil ? 8 : 6) }
  init(rows: [PromptCopy.Row], note: String?, bodyInk: NSColor? = nil) {
    self.rows = rows
    self.bodyInk = bodyInk
    self.note = note.map { Self.text($0, size: 12, color: .tertiaryLabelColor) }
    super.init(frame: .zero)
    wantsLayer = true
    for row in rows {
      let label = Self.text(row.label, size: bodyInk == nil ? 13 : 12, color: bodyInk ?? .secondaryLabelColor)
      addSubview(label)
      labels.append(label)
      let detail = row.detail.map { Self.text($0, size: 12, color: .tertiaryLabelColor) }
      if let detail { addSubview(detail) }
      details.append(detail)
      let icon = StillLayer()
      layer?.addSublayer(icon)
      icons.append(icon)
    }
    if let note = self.note {
      addSubview(note)
      ViewAnchors.tag(note, "modal.mediaCapture.macOSNote")
    }
  }

  private static func text(_ string: String, size: CGFloat, color: NSColor) -> NSTextField {
    let label = WrapLabel(wrappingLabelWithString: string)
    DewType.track(label, size)
    label.textColor = color
    label.isSelectable = false
    return label
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize { NSSize(width: PromptCard.width - 40, height: place(width: PromptCard.width - 40, apply: false)) }
  /// Its height at `width` (a narrow pane's card's column).
  func height(width: CGFloat) -> CGFloat { place(width: width, apply: false) }

  override func layout() {
    super.layout()
    _ = place(width: bounds.width, apply: true)
  }

  /// Lays the rows out at `width` (or only measures them) and returns their height.
  private func place(width: CGFloat, apply: Bool) -> CGFloat {
    var y: CGFloat = 0
    var first = true
    func height(_ label: NSTextField, _ w: CGFloat) -> CGFloat {
      label.preferredMaxLayoutWidth = w + 4  // framed `w + 4` below: the text's own `w` (the title's note above)
      return ceil(label.intrinsicContentSize.height)
    }
    let column = self.column
    let rowHeight: CGFloat = bodyInk == nil ? 18 : 15
    let textWidth = width - column
    for (index, label) in labels.enumerated() {
      if !first { y += 8 }
      first = false
      let top = y
      let lh = height(label, textWidth)
      if apply { label.frame = CGRect(x: column - 2, y: y, width: textWidth + 4, height: lh) }
      y += lh
      if let detail = details[index] {
        y += 2
        let dh = height(detail, textWidth)
        if apply { detail.frame = CGRect(x: column - 2, y: y, width: textWidth + 4, height: dh) }
        y += dh
      }
      y = max(y, top + rowHeight)
      // In the primary ink, a centered card's and a corner card's alike: the symbol takes the card's color, not its
      // label's secondary (checked 27 Nov: in the secondary, the extension prompt's globe was 125 levels
      // against the reference capture's 38).
      if apply, let image = SymbolImages.image(rows[index].icon, pointSize: bodyInk == nil ? 13 : 11, color: .labelColor,
                                              appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: icons[index])
        icons[index].frame = CGRect(x: (iconColumn - image.size.width) / 2, y: top + (rowHeight - image.size.height) / 2,
                                    width: image.size.width, height: image.size.height)
      }
    }
    if let note {
      let x = labels.isEmpty ? 0 : column
      if !first { y += 8 - 4 }
      first = false
      let nh = height(note, width - x)
      if apply { note.frame = CGRect(x: x - 2, y: y, width: width - x + 4, height: nh) }
      y += nh
    }
    return y
  }
}

/// `ConfirmationItemsView`: each item's symbol (13 pt medium, secondary) in a 20 × 18 box, its title (body, secondary, one
/// line) and detail (callout, tertiary, 2 pt under), 8 pt apart; past the limit "and N more" (body, tertiary) 28 pt in.
@MainActor
final class ConfirmationItems: NSView, WidthMeasured {
  private let items: [ConfirmationRequest.Item]
  private var titles: [NSTextField] = []
  private var details: [NSTextField?] = []
  private var icons: [CALayer] = []
  private let moreLabel: NSTextField?

  init(items: [ConfirmationRequest.Item], more: Int) {
    self.items = items
    moreLabel = more > 0 ? Label(labelWithString: "and \(more) more") : nil
    super.init(frame: .zero)
    wantsLayer = true
    for item in items {
      let title = Label(labelWithString: item.title)
      DewType.track(title, 13)
      title.textColor = .secondaryLabelColor
      title.lineBreakMode = .byTruncatingTail
      addSubview(title)
      titles.append(title)
      let detail: NSTextField? = item.detail.map {
        let label = WrapLabel(wrappingLabelWithString: $0)
        DewType.track(label, 12)
        label.textColor = .tertiaryLabelColor
        label.isSelectable = false
        return label
      }
      if let detail { addSubview(detail) }
      details.append(detail)
      let icon = StillLayer()
      layer?.addSublayer(icon)
      icons.append(icon)
    }
    if let moreLabel {
      DewType.track(moreLabel, 13)
      moreLabel.textColor = .tertiaryLabelColor
      AccessibilityFixes.setIdentifier("modal.confirmation.more", on: moreLabel)
      addSubview(moreLabel)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { NSSize(width: PromptCard.width - 40, height: place(width: PromptCard.width - 40, apply: false)) }
  func height(width: CGFloat) -> CGFloat { place(width: width, apply: false) }

  override func layout() {
    super.layout()
    _ = place(width: bounds.width, apply: true)
  }

  private func place(width: CGFloat, apply: Bool) -> CGFloat {
    var y: CGFloat = 0
    let x: CGFloat = 28
    for (index, title) in titles.enumerated() {
      if index > 0 { y += 8 }
      let top = y
      let th = ceil(title.intrinsicContentSize.height)
      if apply { title.frame = CGRect(x: x - 2, y: y, width: min(title.intrinsicContentSize.width, width - x + 4), height: th) }
      y += th
      if let detail = details[index] {
        detail.preferredMaxLayoutWidth = width - x + 4  // its frame's width, as `measure`'s title
        let dh = ceil(detail.intrinsicContentSize.height)
        y += 2
        if apply { detail.frame = CGRect(x: x - 2, y: y, width: width - x + 4, height: dh) }
        y += dh
      }
      y = max(y, top + 18)
      if apply, let image = SymbolImages.image(items[index].icon, pointSize: 13, weight: .medium, color: .secondaryLabelColor,
                                              appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: icons[index])
        icons[index].frame = CGRect(x: (20 - image.size.width) / 2, y: top + (18 - image.size.height) / 2, width: image.size.width, height: image.size.height)
      }
    }
    if let moreLabel {
      if !titles.isEmpty { y += 8 }
      let s = moreLabel.intrinsicContentSize
      if apply { moreLabel.frame = CGRect(x: x - 2, y: y, width: s.width, height: s.height) }
      y += ceil(s.height)
    }
    return y
  }
}

/// What macOS keeps from Dew of a media request, said under its rows (MediaCaptureModalView's `macOSNote`).
@MainActor
enum MediaNote {
  static func note(for request: any MediaCaptureRequest, screenShare: Bool) -> String? {
    let kinds = request.kinds
    let turnedOff = request.macOSTurnedOff
    let camera = turnedOff.contains(.camera) || kinds.contains(.camera) && SystemPermission.camera.status() == .denied
    let microphone = turnedOff.contains(.microphone) || kinds.contains(.microphone) && SystemPermission.microphone.status() == .denied
    switch (camera, microphone) {
    case (true, true): return "Camera and microphone are off for Dew in System Settings."
    case (true, false): return "Camera is off for Dew in System Settings."
    case (false, true): return "Microphone is off for Dew in System Settings."
    default: break
    }
    if screenShare, SystemPermission.screenRecording.status() != .granted { return "Screen Recording is off for Dew in System Settings." }
    return nil
  }
}

/// `ActionButtonStyle.colors(for:background:accent:)` on NSColor: a role's fill, hovered fill, ink and hovered ink.
@MainActor
enum ActionColors {
  /// `onAccent`: the words on a filled key (`PaletteColors.onAccent`: Light or Dark's own in Magic); else `background`.
  static func colors(for role: ActionButtonRole, background: NSColor, accent: NSColor,
                     onAccent: NSColor? = nil) -> (fill: NSColor, hovered: NSColor, ink: NSColor, hoveredInk: NSColor) {
    let fill: NSColor
    switch role {
    case .mainAction: fill = accent
    case .secondaryAction: fill = accent.saturate(by: 5).lighten(by: 7)
    case .cancelAction, .surpriseDanger: fill = background.highlighted(.low)
    case .touchIdAction: fill = .labelColor
    case .mildDanger: fill = .mildDanger
    }
    let hovered: NSColor
    switch role {
    case .mainAction, .secondaryAction: hovered = fill.highlighted(.low)
    case .cancelAction: hovered = background.highlighted(.mild)
    case .touchIdAction: hovered = NSColor.labelColor.opacity(0.8)
    case .mildDanger, .surpriseDanger: hovered = NSColor.mildDanger.opacity(0.8)
    }
    let ink: NSColor
    switch role {
    case .mainAction, .secondaryAction, .mildDanger: ink = onAccent ?? background
    case .cancelAction, .surpriseDanger: ink = quietInk(on: fill)
    case .touchIdAction: ink = .staticBackground
    }
    let hoveredInk: NSColor
    switch role {
    case .surpriseDanger: hoveredInk = onAccent ?? background
    case .cancelAction: hoveredInk = quietInk(on: hovered, hovered.highlighted(.low))  // hovered, and pressed
    default: hoveredInk = ink
    }
    return (fill, hovered, ink, hoveredInk)
  }

  /// `ActionButtonStyle.quietInk(on:)`: the secondary gray at 70 %, made opaque on its fill and moved the least for
  /// 4.5:1 there; with two fills (hovered and pressed), the ink that reads on both.
  static func quietInk(on fills: NSColor...) -> NSColor {
    let inks = fills.map { NSColor.secondaryLabelColor.opacity(0.7).flattened(over: $0).readable(on: $0) }
    guard inks.count > 1 else { return inks[0] }
    return .dynamic { appearance in
      let window = ColorMath.isDark(appearance) ? RGBA(r: 0.12, g: 0.12, b: 0.12) : RGBA(r: 1, g: 1, b: 1)
      let under = fills.map { $0.srgbRGBA(for: appearance).composited(over: window) }
      func worst(_ ink: NSColor) -> Double {
        let rgba = ink.srgbRGBA(for: appearance)
        return under.map { rgba.composited(over: $0).contrastRatio(with: $0) }.min() ?? 0
      }
      return inks.max { worst($0) < worst($1) } ?? inks[0]
    }
  }
}

@MainActor
extension PageCards.Answer {
  /// As a card's button: its ⌄ the person's alone (`AgentInput`), its rows shown whole, as main's corner cards had them.
  var button: PromptCard.Button {
    let run = action
    var button = PromptCard.Button(title: title, role: role) { MainActor.assumeIsolated { run() } }
    if !more.isEmpty {
      button.more = more
      button.moreLabel = moreLabel
      button.morePersonOnly = "Only you can answer this."
    }
    return button
  }
}
