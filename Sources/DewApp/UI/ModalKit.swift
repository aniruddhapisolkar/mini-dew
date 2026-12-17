import AppKit
import DewCore

// Shared pieces for the modal cards (extensions, passwords and autofill pop-ups, the page's content modals), built on
// the app's kit (`PromptCard`, `PanelGlass`, `SymbolImages`, `LayerMotion`, `StateObservation`).

/// A modal card that sizes itself: the command layer and the shell's modal layer place it at its `fittingSize`,
/// centered in the layer's frame.
@MainActor
class SizedModal: NSView {
  override var isFlipped: Bool { true }

  /// How much further down than the layer's usual top the card goes (the centered extension popup's own top padding).
  func extraTop(windowHeight: CGFloat) -> CGFloat { 0 }

  /// The prompt card this modal shows (`ModalDialogView` skinny), if it wraps one: the modal layer frames it as that card.
  var promptCard: PromptCard? { nil }

  /// Whether its glass is the r18 panel's, 1 pt in (`ModalDialogView`'s and `SignInModalView`'s `PanelGlass(cornerRadius: 18,
  /// rimInset: 1)`): the modal layer's shadow goes round it at r17, as round a bare `PromptCard`.
  var isR18Panel: Bool { promptCard != nil }

  /// A card that draws its own shadow (an agent's dialog, `AgentDialogCard`): no panel glass for the layer's
  /// `glassPanelShadow` to go round.
  var drawsOwnShadow: Bool { false }

  /// Asks whoever places this view to place it again (its size changed with its state).
  func sizeChanged() {
    needsLayout = true
    superview?.needsLayout = true
  }
}

/// A card (`ContentModalCard`, `ModalDialogView` skinny: `PromptCard`) whose title, text and buttons follow its state:
/// `spec` is read inside a `StateObservation`, and the card is made again around the same content view when what it
/// read changes (or on `rebuild()`, for the view's own state).
@MainActor
final class ModalCardHost: SizedModal {
  struct Spec {
    var title: String?
    var icon: IconSpec?
    var iconColor: NSColor?
    var titleKeys: [String] = []
    var text: String?
    var buttons: [PromptCard.Button]
    var contentSpacing: CGFloat?
    /// `ContentModalCard` keeps its key cap row (and the 8 pt under the title) without keys; `ModalDialogView` doesn't
    /// (`PromptCard.keyRowAlways`).
    var keyRowAlways = true
  }

  private let app: AppState
  private let cardIdentifier: String
  private let content: NSView?
  private let spec: () -> Spec
  private(set) var card: PromptCard?
  override var promptCard: PromptCard? { card }
  /// The card's room where it shows (`PromptCard.fit(room:)`: a mini-window's page, a page's card in a narrow pane),
  /// kept for the cards made again.
  var room: CGFloat = .infinity {
    didSet {
      guard room != oldValue else { return }
      card?.fit(room: room)
      sizeChanged()
    }
  }
  private var observation: StateObservation?

  init(app: AppState, identifier: String, content: NSView? = nil, spec: @escaping () -> Spec) {
    self.app = app
    self.cardIdentifier = identifier
    self.content = content
    self.spec = spec
    super.init(frame: .zero)
    wantsLayer = true
    rebuild()
    observation = StateObservation(read: { [weak self] in _ = self?.spec() }, changed: { [weak self] _ in self?.rebuild() })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The card again, from `spec` now.
  func rebuild() {
    let s = spec()
    // The new card takes the content view first (`addSubview` moves it), then the old one goes.
    let next = PromptCard(app: app, title: s.title, iconSpec: s.icon, iconColor: s.iconColor, titleKeys: s.titleKeys, text: s.text,
                              buttons: s.buttons, content: content, contentSpacing: s.contentSpacing, keyRowAlways: s.keyRowAlways,
                              identifier: cardIdentifier)
    next.fit(room: room)
    card?.removeFromSuperview()
    addSubview(next)
    card = next
    sizeChanged()
  }

  override var fittingSize: NSSize { card?.fittingSize ?? .zero }

  override func layout() {
    super.layout()
    card?.frame = bounds
  }
}

/// A plain text field on a tinted plate (`ContentSpaciousTextField(inModal:)`: 10 × 8 pt in; `passwordFieldChrome`: 13 pt,
/// 8 × 6 pt in), r7, the panel color raised a step at 70 %.
@MainActor
final class ModalField: NSView, NSTextFieldDelegate {
  let field: NSTextField
  private let app: AppState
  private let inset: CGSize
  var onSubmit: (() -> Void)?
  /// The person typed in it.
  var onEdit: (() -> Void)?

  init(app: AppState, placeholder: String, secure: Bool = false, inset: CGSize = CGSize(width: 10, height: 8), font: NSFont? = nil) {
    self.app = app
    self.inset = inset
    field = secure ? NSSecureTextField() : NSTextField()
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 7
    layer?.cornerCurve = .continuous
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    // 13 pt by default, following Text size; a font given is the caller's to keep.
    if let font { field.font = font } else { DewType.track(field, 13) }
    field.placeholderString = placeholder
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    field.target = self
    field.action = #selector(submitted)
    field.delegate = self
    addSubview(field)
  }

  func controlTextDidChange(_ obj: Notification) { onEdit?() }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  var value: String {
    get { field.stringValue }
    set { field.stringValue = newValue }
  }

  /// The text's line: the font's line height, not the cell's measure (the sign-in code field's 15 pt monospaced medium:
  /// 18 pt, where the cell's 19 made the plate 35 pt, not 34, and put every row under it a pixel low). 16 pt for 13 pt
  /// system text either way.
  private var lineHeight: CGFloat { NSLayoutManager().defaultLineHeight(for: field.font ?? DewType.font(13)) }

  var height: CGFloat { lineHeight + inset.height * 2 }

  @objc private func submitted() { onSubmit?() }

  func focus() { window?.makeFirstResponder(field) }

  override func layout() {
    super.layout()
    layer?.backgroundColor = app.palette.background.highlighted(.low).opacity(0.7).cgColor(in: effectiveAppearance)
    let fh = ceil(field.intrinsicContentSize.height)
    // The cell draws its text 2 pt in, so the field starts 2 pt out.
    // The cell's text box from the line's top (`inset.height` in, as before: the code field's words already sat in
    // place).
    field.frame = CGRect(x: inset.width - 2, y: (bounds.height - lineHeight) / 2, width: max(0, bounds.width - inset.width * 2 + 4), height: fh)
  }

  // Pointer action: none — a click focuses the field
  override func mouseDown(with event: NSEvent) { focus() }
}

/// A vertical stack of views at the stack's width, `spacing` apart (a card's content).
@MainActor
final class VerticalStack: NSView, WidthMeasured {
  private(set) var rows: [NSView]
  let spacing: CGFloat
  /// Each row's height at a width (nil: its `fittingSize`).
  var heightOf: ((NSView, CGFloat) -> CGFloat)?
  /// Rows narrower than the stack: centered, at their fitting width.
  var centered: Set<ObjectIdentifier> = []

  init(_ rows: [NSView], spacing: CGFloat) {
    self.rows = rows
    self.spacing = spacing
    super.init(frame: .zero)
    for row in rows { addSubview(row) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(of row: NSView, width: CGFloat) -> CGFloat {
    if let heightOf { return heightOf(row, width) }
    if let field = row as? ModalField { return field.height }
    if let text = row as? NSTextField {
      text.preferredMaxLayoutWidth = width
      return ceil(text.intrinsicContentSize.height)
    }
    return row.fittingSize.height
  }

  private var shown: [NSView] { rows.filter { !$0.isHidden } }

  override var fittingSize: NSSize {
    let width = PromptCard.width - 40
    return NSSize(width: width, height: height(width: width))
  }

  /// Its height laid out at `width` (a card's inside, narrower in a narrow pane).
  func height(width: CGFloat) -> CGFloat {
    let rows = shown
    return rows.reduce(0) { $0 + height(of: $1, width: width) } + CGFloat(max(0, rows.count - 1)) * spacing
  }

  override func layout() {
    super.layout()
    var y: CGFloat = 0
    for row in shown {
      let h = height(of: row, width: bounds.width)
      if centered.contains(ObjectIdentifier(row)) {
        let w = min(bounds.width, row.fittingSize.width)
        row.frame = CGRect(x: ((bounds.width - w) / 2).rounded(), y: y, width: w, height: h)
      } else {
        row.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
      }
      y += h + spacing
    }
  }
}

/// A wrapping label in a font and color, at the full height of its lines. With no font, 13 pt following Text size;
/// `wrappingLabel(_:size:weight:design:…)` follows it at another size. A font given is set once (the caller keeps it).
@MainActor
func wrappingLabel(_ text: String, font: NSFont? = nil, color: NSColor = .labelColor, alignment: NSTextAlignment = .left,
                 lines: Int = 0) -> NSTextField {
  let label = wrappingLabel(text, size: 13, color: color, alignment: alignment, lines: lines)
  if let font {
    DewType.untrack(label)
    label.font = font
  }
  return label
}

/// A wrapping label at `size` (in `weight`, `design`), following Text size (`DewType.track`).
@MainActor
func wrappingLabel(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, design: DewType.Design = .default,
                   color: NSColor = .labelColor, alignment: NSTextAlignment = .left, lines: Int = 0) -> NSTextField {
  // The kit's labels (macOS 27): one line at its cell's width (a bare NSTextField's cut "Extensions" to "Extensi…"),
  // more lines broken as `WrapLabel` breaks them.
  let label: NSTextField = lines == 1 ? Label(labelWithString: text) : WrapLabel(wrappingLabelWithString: text)
  DewType.track(label, size, weight: weight, design: design)
  label.textColor = color
  label.alignment = alignment
  label.isSelectable = false
  label.maximumNumberOfLines = lines
  label.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
  return label
}

/// A closure as a target-action pair.
@MainActor
final class ClosureAction: NSObject {
  private let perform: () -> Void
  init(_ perform: @escaping () -> Void) { self.perform = perform }
  @objc func run() { perform() }

  /// Gives `control` this action, kept alive by it.
  static func attach(_ control: NSControl, _ perform: @escaping () -> Void) {
    let action = ClosureAction(perform)
    control.target = action
    control.action = #selector(run)
    objc_setAssociatedObject(control, "dew.g3.action", action, .OBJC_ASSOCIATION_RETAIN)
  }
}

/// Text in a 'markdown' string (`Text(LocalizedStringKey(_))`): **bold** and *italic*, left aligned (`PromptCard`
/// centers its own).
@MainActor
func markdownLabel(_ text: String, font: NSFont? = nil, color: NSColor = .secondaryLabelColor,
                    alignment: NSTextAlignment = .left) -> NSAttributedString {
  let font = font ?? DewType.font(13)
  let centered = NSMutableAttributedString(attributedString: PromptCard.markdown(text))
  let paragraph = NSMutableParagraphStyle()
  paragraph.alignment = alignment
  let whole = NSRange(location: 0, length: centered.length)
  centered.addAttribute(.paragraphStyle, value: paragraph, range: whole)
  centered.addAttribute(.foregroundColor, value: color, range: whole)
  centered.enumerateAttribute(.font, in: whole) { value, range, _ in
    let traits = (value as? NSFont)?.fontDescriptor.symbolicTraits ?? []
    // `font` is already at the size (`DewType.font`): only its weight changes here.
    var resized = NSFont.systemFont(ofSize: font.pointSize, weight: traits.contains(.bold) ? .bold : .regular)  // text-size: already scaled
    if traits.contains(.italic) { resized = NSFontManager.shared.convert(resized, toHaveTrait: .italicFontMask) }
    centered.addAttribute(.font, value: resized, range: range)
  }
  return centered
}

