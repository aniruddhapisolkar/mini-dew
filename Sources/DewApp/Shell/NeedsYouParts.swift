import AppKit
import DewCore

// The parts a card at a window's top right is made of:
// a column of parts each laid out at the card's width, words, a carved well, the button row (design rule K3), the reply
// field, the chips row and the toast's text action. Each part says its height at a width (`CornerPart`), so a card is
// measured before it's placed.

/// A part of a corner card: its height at a width, laid out at its bounds' width.
@MainActor
protocol CornerPart: NSView {
  func height(width: CGFloat) -> CGFloat
}

/// Parts one under another (`VStack(alignment: .leading, spacing:)`), `top` above the first; a hidden part takes no room.
@MainActor
final class CornerStack: NSView, CornerPart {
  private(set) var parts: [any CornerPart]
  var spacing: CGFloat
  var top: CGFloat
  /// Gaps of their own above some parts (by the part's index, added to `spacing`).
  var extraAbove: [Int: CGFloat] = [:]

  init(_ parts: [any CornerPart], spacing: CGFloat, top: CGFloat = 0) {
    self.parts = parts
    self.spacing = spacing
    self.top = top
    super.init(frame: .zero)
    for part in parts { addSubview(part) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var shown: [(index: Int, part: any CornerPart)] {
    parts.enumerated().filter { !$0.element.isHidden }.map { ($0.offset, $0.element) }
  }

  func height(width: CGFloat) -> CGFloat {
    let shown = self.shown
    guard !shown.isEmpty else { return 0 }
    var h = top
    for (k, item) in shown.enumerated() {
      if k > 0 { h += spacing }
      h += extraAbove[item.index] ?? 0
      h += item.part.height(width: width)
    }
    return h
  }

  override func layout() {
    super.layout()
    var y = top
    for (k, item) in shown.enumerated() {
      if k > 0 { y += spacing }
      y += extraAbove[item.index] ?? 0
      let h = item.part.height(width: bounds.width)
      item.part.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
      y += h
    }
  }
}

/// Words at the card's width: wrapped, or cut after `lines` lines; selectable where asked (`selectable`).
@MainActor
final class CornerText: NSView, CornerPart {
  let label = WrapLabel(wrappingLabelWithString: "")
  /// At most this wide (`.frame(maxWidth:)`), from the leading edge.
  var maxWidth: CGFloat = .greatestFiniteMagnitude

  /// Its words, made again at a new Text size (`DewType.observe`): the expression it was given, read each time.
  private var make: () -> NSAttributedString

  init(_ text: @escaping @autoclosure () -> NSAttributedString, lines: Int = 0, selectable: Bool = false, middle: Bool = false) {
    make = text
    super.init(frame: .zero)
    label.attributedStringValue = text()
    label.maximumNumberOfLines = lines
    if lines > 0 {
      label.lineBreakMode = middle ? .byTruncatingMiddle : .byTruncatingTail
      label.cell?.truncatesLastVisibleLine = true
    }
    label.selectsText = selectable
    label.drawsBackground = false
    addSubview(label)
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      self.label.attributedStringValue = self.make()
      self.cornerCardResized()
    }
  }

  /// `font` is read again at each Text size change (pass `DewType.font(…)`).
  convenience init(_ text: String, font: @escaping @autoclosure () -> NSFont, color: NSColor, lines: Int = 0, lineSpacing: CGFloat = 0,
                   selectable: Bool = false, middle: Bool = false) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = lineSpacing
    paragraph.lineBreakMode = lines == 1 ? (middle ? .byTruncatingMiddle : .byTruncatingTail) : .byWordWrapping
    let make = { NSAttributedString(string: text, attributes: [.font: font(), .foregroundColor: color, .paragraphStyle: paragraph]) }
    self.init(make(), lines: lines, selectable: selectable, middle: middle)
  }

  /// New words (the expression read again at each Text size change).
  func set(_ text: @escaping @autoclosure () -> NSAttributedString) {
    make = text
    label.attributedStringValue = text()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    let w = min(width, maxWidth)
    return ceil(label.sizeThatFits(NSSize(width: w + 4, height: .greatestFiniteMagnitude)).height)
  }

  override func layout() {
    super.layout()
    let w = min(bounds.width, maxWidth)
    label.frame = CGRect(x: -2, y: 0, width: w + 4, height: bounds.height)
  }
}

/// A fixed-height part (a gap, a row of its own drawn by its owner).
@MainActor
final class CornerBox: NSView, CornerPart {
  let content: NSView
  let fixedHeight: (CGFloat) -> CGFloat

  init(_ content: NSView, height: @escaping (CGFloat) -> CGFloat) {
    self.content = content
    fixedHeight = height
    super.init(frame: .zero)
    addSubview(content)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  func height(width: CGFloat) -> CGFloat { fixedHeight(width) }

  override func layout() {
    super.layout()
    content.frame = bounds
  }
}

/// A card's carved well (design rule G5, `AgentInsetCardWell`) holding words to read whole before deciding (an exact
/// call, an outgoing message, a restore's files): 12 pt (monospaced for code), selectable, 9 pt in, scrolling inside
/// past 160 pt.
@MainActor
final class CornerWell: NSView, CornerPart {
  static let maxHeight: CGFloat = 160
  private let well: AgentInsetCardWell
  private let scroll = NSScrollView()
  private let document = Flipped()
  private let text: WrapLabel

  init(app: AppState, text words: String, code: Bool = false, id: String) {
    well = AgentInsetCardWell(app: app)
    text = WrapLabel(wrappingLabelWithString: words)
    super.init(frame: .zero)
    addSubview(well)
    DewType.track(text, 12, design: code ? .monospaced : .default)
    text.textColor = .labelColor
    text.selectsText = true
    text.drawsBackground = false
    text.setAccessibilityElement(false)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.verticalScrollElasticity = .none
    scroll.horizontalScrollElasticity = .none
    scroll.documentView = document
    document.addSubview(text)
    addSubview(scroll)
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel(words)
    setAccessibilityIdentifier(id)
    ViewAnchors.tag(self, id)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func wordsHeight(inner: CGFloat) -> CGFloat {
    ceil(text.sizeThatFits(NSSize(width: max(0, inner) + 4, height: .greatestFiniteMagnitude)).height)
  }

  /// The words' width at the well's `width`: 9 in each side, less a legacy scroll bar's width when the words scroll
  /// (laid out at the well's width they would run under the bar, their right edge clipped).
  private func inner(_ width: CGFloat) -> CGFloat {
    let full = max(0, width - 18)
    guard NSScroller.preferredScrollerStyle == .legacy, wordsHeight(inner: full) + 18 > Self.maxHeight else { return full }
    return max(0, full - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy))
  }

  func height(width: CGFloat) -> CGFloat { min(Self.maxHeight, wordsHeight(inner: inner(width)) + 18) }

  override func layout() {
    super.layout()
    well.frame = bounds
    scroll.frame = bounds
    let inner = inner(bounds.width)
    let wh = wordsHeight(inner: inner)
    document.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: max(bounds.height, wh + 18))
    text.frame = CGRect(x: 9 - 2, y: 9, width: inner + 4, height: wh)
  }

  final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }
}

/// Buttons that sit together (design rule K3, `NeedsYouButtonRow`): side by side, one width, at least 128 each, 8
/// apart, trailing, the way out first and the one main action last and filled, a dialog button's height (40); no keys
/// (nothing approves by default). A button with more answers is a split button (`Don't allow ⌄` too) whose list shows
/// every row whole. More than fit in one row: none (a needs-you card's ↗ is its way to them), or, for a page card
/// (`sharesRow`), the row shared equally, their words cut short, never stacked.
@MainActor
final class CornerButtonRow: NSView, CornerPart {
  static let minWidth: CGFloat = 128
  static let spacing: CGFloat = 8
  static let rowHeight: CGFloat = PromptCard.ActionButton.height

  private let sharesRow: Bool
  private(set) var views: [NSView] = []
  private var tips: [ToolTip] = []

  /// Each button a raised key on its role's own fill, as a modal's (design rule G14, `ModalKeyFace`; the way out too,
  /// gray), flat while pressed; one with a ⌄ list a raised split key, as a modal's.
  init(app: AppState, buttons: [PromptCard.Button], sharesRow: Bool = false) {
    self.sharesRow = sharesRow
    super.init(frame: .zero)
    // macOS's order in a row: the way out first, the main one last, the others between in their own order.
    func rank(_ button: PromptCard.Button) -> Int { button.role == .mainAction ? 2 : button.role == .cancelAction ? 0 : 1 }
    let ordered = buttons.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    for spec in ordered {
      var spec = spec
      spec.shortcutEnabled = false
      // Only the one main action wears the accent (design rule C2): a secondary one beside it takes the way out's
      // neutral fill.
      if spec.role == .secondaryAction { spec.role = .cancelAction }
      let view = PromptCard.makeButton(app: app, spec: spec, raised: true)
      view.showsKeys = false
      addSubview(view)
      views.append(view)
      if let text = spec.toolTip {
        let host = (view as? PromptCard.SplitButton)?.answerView ?? view
        if spec.more.isEmpty { host.setAccessibilityHelp(spec.hint ?? text) }
        tips.append(ToolTip(on: host, app: app, text: { text }, side: .above))
      }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Every button's width side by side: the widest one's words, at least 128.
  private var eachWidth: CGFloat {
    let widest = views.map { ($0 as? (any PromptCardButtonView))?.idealWidth ?? $0.fittingSize.width }.max() ?? 0
    return max(Self.minWidth, ceil(widest))
  }

  private func fits(_ width: CGFloat) -> Bool {
    let n = CGFloat(views.count)
    return n * eachWidth + max(0, n - 1) * Self.spacing <= width + 0.5
  }

  func height(width: CGFloat) -> CGFloat {
    guard !views.isEmpty else { return 0 }
    return fits(width) || sharesRow ? Self.rowHeight : 0
  }

  override func layout() {
    super.layout()
    let n = CGFloat(views.count)
    guard n > 0 else { return }
    let fits = fits(bounds.width)
    let w = fits ? eachWidth : max(0, (bounds.width - (n - 1) * Self.spacing) / n)
    var x = fits ? bounds.width - n * w - (n - 1) * Self.spacing : 0
    for view in views {
      view.isHidden = !fits && !sharesRow
      view.frame = CGRect(x: x, y: 0, width: w, height: Self.rowHeight)
      x += w + Self.spacing
    }
  }
}

/// Steps in order as a breadcrumb ("Open Enpass › Click Enpass in Dew › Click Allow"): the card's
/// 12 pt words in medium, each step kept whole on its line, a quiet "›" between them that stays with the step before it.
@MainActor
enum CornerSteps {
  static func make(_ steps: [String], ink: HintInk, id: String) -> CornerText {
    // Made again at a new Text size (`CornerText`), at the body's line spacing (`CornerCard.bodyWords`).
    func words() -> NSAttributedString {
      let style = CornerCard.bodyWords(" ", ink: ink.body).attribute(.paragraphStyle, at: 0, effectiveRange: nil) ?? NSParagraphStyle.default
      let step: [NSAttributedString.Key: Any] = [.font: DewType.font(12, weight: .bold), .foregroundColor: ink.body, .paragraphStyle: style]
      let mark: [NSAttributedString.Key: Any] = [.font: DewType.font(13, weight: .semibold), .foregroundColor: ink.quietLabel, .paragraphStyle: style]
      let words = NSMutableAttributedString()
      for (i, text) in steps.enumerated() {
        if i > 0 {
          words.append(NSAttributedString(string: "\u{00A0}", attributes: step))
          words.append(NSAttributedString(string: "›", attributes: mark))
          words.append(NSAttributedString(string: " ", attributes: step))
        }
        words.append(NSAttributedString(string: text.replacingOccurrences(of: " ", with: "\u{00A0}"), attributes: step))
      }
      return words
    }
    let view = CornerText(words())
    view.setAccessibilityElement(true)
    view.setAccessibilityRole(.staticText)
    view.setAccessibilityLabel(steps.joined(separator: ", then "))
    view.setAccessibilityIdentifier(id)
    ViewAnchors.tag(view, id)
    return view
  }
}
