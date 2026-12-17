import AppKit
import DewCore

/// The chat's field in its box (design rules A1, A4): the text (body size, 3 pt
/// between lines, at most 300 pt high, `DewAgentFieldTextView`) with its placeholder (the longest that fits whole,
/// never cut), what goes before Send (`controlsBeforeSend`) and Send, 10 pt apart, centered on the field's last line; 15
/// pt in on the left, 10 elsewhere, on Dew's embossed glass in a sidebar card's corners; 15 pt from the chat's sides
/// and bottom. Send is the Agents hub's (`ComposerSendButton`, 28 pt), 14 pt from the box's end and 11 from its bottom
/// as in the hub (and 11 from its top on one line: a one-line box is the hub's 50 pt). What sits over the field
/// (`topRoom`, `placeTop`) and the focus ring (`showsFocusRing`) are its owner's.
/// Ask Dew's panel uses it as it is; Dew Agent's chat adds its pictures, auto mode chip, Attach and Stop.
@MainActor
class ChatFieldBox: NSView {
  /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only brings
  /// the window forward); a background test run's posted press is no such click (`ActivatingPress`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
  let card: EmbossedCard
  /// The accent ring round the box while focused, for an owner that draws one (`showsFocusRing`).
  let outline = StillShapeLayer()
  let scroll = NSScrollView()
  let field = DewAgentFieldTextView()
  let placeholder = Label(labelWithString: "")
  /// Send (and Stop, and dictation's look, for an owner that has them): `dewAgent.chat.send`, `dewAgent.chat.stop`.
  let send: ComposerSendButton
  /// The field's words' height, as last measured (`measure`).
  var fieldHeight: CGFloat = 17
  /// What the placeholder says, when the owner has one choice (`placeholderOptions`).
  var placeholderWords = "" { didSet { if placeholderWords != oldValue { needsLayout = true } } }
  /// Its height changed (a line more or less): what it's in lays out again.
  var onHeightChange: (() -> Void)?

  /// The field's least height: one line.
  static var minFieldHeight: CGFloat { DewType.height(17) }
  static let maxFieldHeight: CGFloat = 300

  var trimmed: String { field.string.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// `addsField`: the field and its placeholder are this box's own subviews (false: the owner puts them elsewhere, as the
  /// hub's composer does).
  init(app: AppState, addsField: Bool = true) {
    card = EmbossedCard(app: app)
    send = ComposerSendButton(app: app)
    send.sendID = "dewAgent.chat.send"
    send.stopID = "dewAgent.chat.stop"
    super.init(frame: .zero)
    wantsLayer = true
    card.cornerRadius = DewAgentChatMetrics.cornerRadius
    addSubview(card)
    outline.fillColor = nil
    outline.zPosition = 5
    layer?.addSublayer(outline)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    field.configure()
    scroll.documentView = field
    if addsField { addSubview(scroll) }
    ViewAnchors.tag(scroll, "dewAgent.chat.input")
    DewType.track(placeholder, NSFont.systemFontSize)
    // When even the last of the placeholders doesn't fit, it's one line cut with "…" at its end, not clipped
    // mid-letter.
    placeholder.lineBreakMode = .byTruncatingTail
    AccessibilityFixes.setIdentifier("dewAgent.chat.placeholder", on: placeholder)
    if addsField { addSubview(placeholder) }
    addSubview(send)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Leaving the window, the field gives up the keyboard.
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil, let window, window.firstResponder === field { window.makeFirstResponder(nil) }
    super.viewWillMove(toWindow: newWindow)
  }

  /// The field takes the keyboard, its caret at the end.
  func focusField() {
    guard let window else { return }
    if window.firstResponder !== field { window.makeFirstResponder(field) }
    field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0))
  }

  // MARK: The owner's parts

  /// Whether the box is laid out here (false: the owner lays out its own, as the hub's composer).
  var laysOutBox: Bool { true }
  /// The 2 pt ring round the box, and its color, while it's shown.
  var showsFocusRing: Bool { false }
  var focusRingColor: NSColor { .clear }
  /// What goes before Send on its row, from Send outwards, 10 pt apart (a hidden one takes no room).
  var controlsBeforeSend: [NSView] { [] }
  /// What the row is as tall as, besides the field: Send, and what the owner adds.
  var rowEnds: [NSView] { [send] }
  /// What the field says, longest first: the first that fits whole is shown.
  var placeholderOptions: [String] { [placeholderWords] }
  /// The room over the field for what the owner puts there (its height and 8 pt under it), `width` wide.
  func topRoom(width: CGFloat) -> CGFloat { 0 }
  /// That room's frame, from the field's leading edge to the card's inset.
  func placeTop(_ frame: CGRect) {}
  /// The box was laid out.
  func boxDidLayOut() {}

  // MARK: Measures

  /// The field's shown height: its lines, one at least, 300 pt at most.
  var shownFieldHeight: CGFloat { min(max(fieldHeight, Self.minFieldHeight), Self.maxFieldHeight) }

  /// The words measured again: a line more or less tells the owner (`onHeightChange`).
  func measure() {
    guard let container = field.textContainer, let layout = field.layoutManager else { return }
    layout.ensureLayout(for: container)
    let font = DewAgentFieldTextView.font
    let line = ceil(font.ascender - font.descender + font.leading)
    let used = max(ceil(layout.usedRect(for: container).height), line)
    if abs(fieldHeight - used) > 0.5 {
      fieldHeight = used
      onHeightChange?()
    }
  }

  /// The words' width in the field's scroll view `width` wide: all of it, less a scroll bar's room while its lines run
  /// past the 300 pt and scroll bars show (Show scroll bars: Always, or a mouse plugged in), so they wrap at what shows
  /// of them. The box sizes the field to it (`fitFieldWidth`); laid out wider, the words ran under the scroll bar and each
  /// layout pass wrapped them again, which can keep the window's layout from settling. One step settles it: narrower,
  /// the lines are never fewer, wider never more.
  private func textWidth(in width: CGFloat) -> CGFloat {
    guard scroll.scrollerStyle == .legacy, fieldHeight > Self.maxFieldHeight + 0.5 else { return width }
    let size = NSScrollView.contentSize(forFrameSize: NSSize(width: width, height: Self.maxFieldHeight), horizontalScrollerClass: nil,
                                        verticalScrollerClass: NSScroller.self, borderType: scroll.borderType,
                                        controlSize: .regular, scrollerStyle: .legacy)
    return max(1, size.width)
  }

  /// The field as wide as its words in a scroll view `width` wide (`textWidth`), its lines measured again when that
  /// changed.
  func fitFieldWidth(_ width: CGFloat) {
    let width = textWidth(in: width)
    guard abs(field.frame.width - width) > 0.5 else { return }
    field.frame.size.width = width
    measure()
  }

  /// The middle of the field's last line from its bottom (`.alignmentGuide(.dewAgentFieldLastLine)`; one line: its middle).
  static var lastLineFromBottom: CGFloat { max(DewAgentFieldTextView.lineHeight, minFieldHeight) / 2 }

  /// The row (`HStack(alignment: .dewAgentFieldLastLine, spacing: 10)`): what's before Send and Send sit beside the
  /// field's last line, as in Messages, and stay put as the field grows. Its parts' room above that line and below it.
  var rowExtents: (above: CGFloat, below: CGFloat) {
    let fh = shownFieldHeight, half = Self.lastLineFromBottom
    // Send counts with the room that puts it `sendInset` from the card's top and bottom past the box's 10 pt padding.
    let ends = rowEnds.map { $0.fittingSize.height / 2 + ($0 === send ? Self.sendInset - 10 : 0) }
    return (max(fh - half, ends.max() ?? 0), max(half, ends.max() ?? 0))
  }

  var rowHeight: CGFloat { rowExtents.above + rowExtents.below }

  /// Send's room from the card's bottom (and top on one line), and from its end, as in the Agents hub's composer.
  static let sendInset: CGFloat = 11
  static let sendEndInset: CGFloat = 14

  func height(width: CGFloat) -> CGFloat { rowHeight + 20 + 15 + topRoom(width: width - 30 - 25) }

  // MARK: Layout

  /// The longest placeholder that fits whole in `fieldRect` (`ViewThatFits`); narrower than the shortest of several:
  /// none. Over the field's first line, `x` its leading edge.
  func placePlaceholder(in fieldRect: CGRect, x: CGFloat) {
    let words = placeholderOptions
    let font = placeholder.font ?? DewType.font(NSFont.systemFontSize)
    let fits = words.first { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) <= fieldRect.width }
    let shown = fits ?? (words.count > 1 ? "" : words.first ?? "")
    if placeholder.stringValue != shown { placeholder.stringValue = shown }
    placeholder.textColor = .secondaryLabelColor
    let ps = placeholder.intrinsicContentSize
    placeholder.frame = CGRect(x: x - 2, y: fieldRect.minY, width: min(ps.width, fieldRect.width + 4), height: ps.height)
  }

  override func layout() {
    super.layout()
    guard laysOutBox else { return }
    let appearance = effectiveAppearance
    let rect = CGRect(x: 15, y: 0, width: bounds.width - 30, height: bounds.height - 15)
    card.frame = rect
    outline.frame = bounds
    outline.isHidden = !showsFocusRing
    outline.lineWidth = 2
    outline.path = Shapes.continuous(rect, radius: DewAgentChatMetrics.cornerRadius)
    outline.strokeColor = focusRingColor.cgColor(in: appearance)
    // What's over the field first, from its leading edge to the card's inset; then, from the end: Send, what goes
    // before it, then the field, 10 pt apart; Send and the rest centered on the field's last line.
    let room = topRoom(width: rect.width - 25)
    placeTop(CGRect(x: rect.minX + 15, y: rect.minY + 10, width: max(0, rect.width - 25), height: max(0, room - 8)))
    let line = rect.minY + 10 + room + rowExtents.above
    let ss = send.fittingSize
    send.frame = CGRect(x: rect.maxX - Self.sendEndInset - ss.width, y: line - ss.height / 2,
                        width: ss.width, height: ss.height)
    var end = send.frame.minX
    for control in controlsBeforeSend where !control.isHidden {
      let cs = control.fittingSize
      control.frame = CGRect(x: end - 10 - cs.width, y: line - cs.height / 2, width: cs.width, height: cs.height)
      end = control.frame.minX
    }
    let fh = shownFieldHeight
    let fieldTop = line + Self.lastLineFromBottom - fh
    let fieldRect = CGRect(x: rect.minX + 15, y: fieldTop, width: max(0, end - 10 - rect.minX - 15), height: fh)
    scroll.frame = fieldRect
    fitFieldWidth(fieldRect.width)
    field.frame = CGRect(x: 0, y: 0, width: field.frame.width, height: max(fh, fieldHeight))
    placePlaceholder(in: fieldRect, x: fieldRect.minX)
    boxDidLayOut()
  }

  /// The placeholder and the card take no clicks: a click on them is the field's.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === placeholder || hit === card ? field : hit
  }

  // No first mouse: the click that makes the window key doesn't focus the field (the first-click spec's tap areas).
  // On the text itself the field is an `NSTextView`, whose own answer stands.
  // Pointer action: none — a click focuses the field
  override func mouseDown(with event: NSEvent) { focusField() }
}
