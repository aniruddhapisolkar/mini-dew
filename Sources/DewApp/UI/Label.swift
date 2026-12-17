import AppKit

/// A one-line label whose natural width is its cell's: the text and the label's 2 pt inset either side. The app lays
/// labels out from that (framed 2 pt left of the text, its glyphs `width − 4` wide), as `Label(labelWithString:)`
/// measured up to macOS 26; from macOS 27 its intrinsic width is the bare text's, which cut the last letter to "…".
class Label: NSTextField {
  /// Its cell is what VoiceOver reads (`LabelCell`).
  override class var cellClass: AnyClass? {
    get { LabelCell.self }
    set { super.cellClass = newValue }
  }

  /// Out of the accessibility tree while it isn't drawn (faded to 0, itself or with what it's in). The cell
  /// decides for VoiceOver (`LabelCell`); this answers in-process callers.
  override func isAccessibilityElement() -> Bool { super.isAccessibilityElement() && AccessibilityFixes.isDrawn(self) }

  // Its origin goes on the window's pixel grid (`TextPixels`): a label centered or laid out on a fraction of a pixel
  // drew its words that fraction off the grid (0.35 px in a download row), each glyph's edges blended.
  override var frame: NSRect {
    get { super.frame }
    set { super.frame = TextPixels.snapped(newValue, in: superview) }
  }
  override func setFrameOrigin(_ newOrigin: NSPoint) {
    super.setFrameOrigin(TextPixels.snapped(NSRect(origin: newOrigin, size: frame.size), in: superview).origin)
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let snapped = TextPixels.snapped(super.frame, in: superview)
    if snapped.origin != super.frame.origin { super.setFrameOrigin(snapped.origin) }
  }

  // What's set on the label goes to its cell too, the element VoiceOver reads (`LabelCell`).
  override func setAccessibilityElement(_ accessibilityElement: Bool) {
    super.setAccessibilityElement(accessibilityElement)
    cell?.setAccessibilityElement(accessibilityElement)
  }
  override func setAccessibilityRole(_ accessibilityRole: NSAccessibility.Role?) {
    super.setAccessibilityRole(accessibilityRole)
    cell?.setAccessibilityRole(accessibilityRole)
  }
  override func setAccessibilityLabel(_ accessibilityLabel: String?) {
    super.setAccessibilityLabel(accessibilityLabel)
    cell?.setAccessibilityLabel(accessibilityLabel)
  }
  override func setAccessibilityIdentifier(_ accessibilityIdentifier: String?) {
    super.setAccessibilityIdentifier(accessibilityIdentifier)
    cell?.setAccessibilityIdentifier(accessibilityIdentifier)
  }
  override func setAccessibilityHelp(_ accessibilityHelp: String?) {
    super.setAccessibilityHelp(accessibilityHelp)
    cell?.setAccessibilityHelp(accessibilityHelp)
  }

  /// In a popover, vibrant, as primary and secondary text are there (measured pairs against the reference capture: 57
  /// gray against 29 on the light popover).
  /// A text field's VoiceOver action this label offers after all (its cell offers none of them, `LabelCell`): the
  /// title pill's title keeps Show Menu, for the pill's context menu. The cell asks this label whether it allows the
  /// action and sends the action to it.
  func keepsAccessibilityAction(_ selector: Selector) -> Bool { false }

  override var allowsVibrancy: Bool {
    guard let window else { return false }
    return String(describing: type(of: window)).contains("Popover")
  }

  override var intrinsicContentSize: NSSize {
    // Launch tally: every Label's measuring until the first layout ends (the window's, not only the sidebar's).
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("label.measure", launchTally) }
    // Measured once for what it's measured from: a label is asked its size several times in one pass (its own
    // layout, its superview's, a row's sizing), and each answer measured its text twice (`super` and the cell's).
    // Counted: 12-16k asks per press-second. Kept while its words, font, cell and width (when it wraps) stay the same;
    // every setter that can change them clears it, and AppKit's own invalidation does too (`invalidateIntrinsicContentSize`).
    // While it's being edited, or with `DEW_LABEL_MEASURE_EACH=1`, measured each time as before.
    guard !Self.measuresEachTime, currentEditor() == nil else { return measureText() }
    let key = MeasureKey(self)
    if let measured, measured.key == key {
      if ViewCounts.isOn { ViewCounts.fires["Label.size.kept", default: 0] += 1 }
      return measured.size
    }
    let size = measureText()
    measured = (key, size)
    return size
  }

  /// Its text's size: the cell's natural width (with its 2 pt inset either side), never narrower than `super`'s.
  private func measureText() -> NSSize {
    Self.measures &+= 1
    if ViewCounts.isOn { ViewCounts.fires["Label.size.measured", default: 0] += 1 }
    let size = super.intrinsicContentSize
    guard let cell, size.width != NSView.noIntrinsicMetric else { return size }
    return NSSize(width: max(size.width, ceil(cell.cellSize.width)), height: size.height)
  }

  // MARK: The size kept

  /// `DEW_LABEL_MEASURE_EACH=1`: every ask measures the text again, as before.
  static let measuresEachTime = ProcessInfo.processInfo.environment["DEW_LABEL_MEASURE_EACH"] == "1"
  /// How many times any `Label` measured its text (E2E: `UIRowWakeTests.swift`).
  private(set) static var measures = 0

  /// The last size and what it was measured from.
  private var measured: (key: MeasureKey, size: NSSize)?

  /// What a label's size is measured from, besides the attributes of an attributed string (their setters clear the size):
  /// its words, font and cell, its width only when it wraps (a one-line label's size doesn't depend on it), and the
  /// window's scale.
  private struct MeasureKey: Equatable {
    var text: String
    var font: NSFont?
    var wraps: Bool
    var scrollable: Bool
    var lineBreakMode: UInt
    var lineBreakStrategy: UInt
    var truncatesLastLine: Bool
    var alignment: Int
    var maximumLines: Int
    var preferredWidth: CGFloat
    var singleLine: Bool
    var bezeled: Bool
    var bordered: Bool
    var editable: Bool
    var controlSize: UInt
    /// Its width when it wraps (its lines break there), else -1.
    var width: CGFloat
    var scale: CGFloat

    @MainActor init(_ label: Label) {
      text = label.stringValue
      font = label.font
      let cell = label.cell
      wraps = cell?.wraps ?? false
      scrollable = cell?.isScrollable ?? false
      lineBreakMode = label.lineBreakMode.rawValue
      lineBreakStrategy = label.lineBreakStrategy.rawValue
      truncatesLastLine = cell?.truncatesLastVisibleLine ?? false
      alignment = label.alignment.rawValue
      maximumLines = label.maximumNumberOfLines
      preferredWidth = label.preferredMaxLayoutWidth
      singleLine = label.usesSingleLineMode
      bezeled = label.isBezeled
      bordered = label.isBordered
      editable = label.isEditable
      controlSize = label.controlSize.rawValue
      let breaksLines = wraps || label.lineBreakMode == .byWordWrapping || label.lineBreakMode == .byCharWrapping
      width = breaksLines ? label.bounds.width : -1
      scale = label.window?.backingScaleFactor ?? 0
    }
  }

  /// Measured again at the next ask.
  private func forgetSize() { measured = nil }

  override func invalidateIntrinsicContentSize() {
    measured = nil
    super.invalidateIntrinsicContentSize()
  }
  override func invalidateIntrinsicContentSize(for cell: NSCell) {
    measured = nil
    super.invalidateIntrinsicContentSize(for: cell)
  }

  // Every setter that can change the size clears it, whether or not AppKit invalidates the size for it.
  override var stringValue: String {
    get { super.stringValue }
    set { forgetSize(); if !settingString { store.setPlainString() }; super.stringValue = newValue }
  }
  override var attributedStringValue: NSAttributedString {
    get { super.attributedStringValue }
    set {
      forgetSize()
      store.set(string: newValue)
      settingString = true
      defer { settingString = false }
      super.attributedStringValue = newValue
    }
  }
  override var objectValue: Any? {
    get { super.objectValue }
    set { forgetSize(); super.objectValue = newValue }
  }
  override var placeholderString: String? {
    get { super.placeholderString }
    set { forgetSize(); super.placeholderString = newValue }
  }
  override var placeholderAttributedString: NSAttributedString? {
    get { super.placeholderAttributedString }
    set { forgetSize(); super.placeholderAttributedString = newValue }
  }
  override var font: NSFont? {
    get { super.font }
    set { forgetSize(); super.font = newValue }
  }
  override var alignment: NSTextAlignment {
    get { super.alignment }
    set { forgetSize(); super.alignment = newValue }
  }
  override var lineBreakMode: NSLineBreakMode {
    get { super.lineBreakMode }
    set { forgetSize(); super.lineBreakMode = newValue }
  }
  override var maximumNumberOfLines: Int {
    get { super.maximumNumberOfLines }
    set { forgetSize(); super.maximumNumberOfLines = newValue }
  }
  override var preferredMaxLayoutWidth: CGFloat {
    get { super.preferredMaxLayoutWidth }
    set { forgetSize(); super.preferredMaxLayoutWidth = newValue }
  }
  override var usesSingleLineMode: Bool {
    get { super.usesSingleLineMode }
    set { forgetSize(); super.usesSingleLineMode = newValue }
  }
  override var formatter: Formatter? {
    get { super.formatter }
    set { forgetSize(); super.formatter = newValue }
  }
  override var cell: NSCell? {
    get { super.cell }
    set { forgetSize(); super.cell = newValue }
  }
  override var controlSize: NSControl.ControlSize {
    get { super.controlSize }
    set { forgetSize(); super.controlSize = newValue }
  }
  /// Fonts and attributes set for an appearance come through the setters above; cleared here too, for any that don't.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    forgetSize()
  }

  // MARK: Its words drawn into a fresh store per color (TextStore)

  private var store = TextStore()
  /// An attributed string being set (AppKit may pass it through `stringValue`, which isn't a plain string then).
  private var settingString = false
  override func viewWillDraw() {
    store.willDraw(self)
    super.viewWillDraw()
  }
  override var textColor: NSColor? {
    get { super.textColor }
    set { store.set(textColor: newValue); super.textColor = newValue }
  }
}

/// What a label's words are drawn into: a fresh backing store each time their color changes.
///
/// Core Animation keeps an AppKit view's drawing in a backing store whose format it picks from the first drawing: words
/// in one color (black or white, at any alpha) go into an alpha-only store (A8) with the color put on when
/// composited. A later drawing in another color (the window going dark or light, a hovered or dimmed label, a new
/// color in its string) turns that store into a color one (BGRA8888) for good, and words drawn there come out a level
/// lighter at their edges: about half the glyph edge pixels of every label once the app had gone dark and back
/// (measured). So before a drawing whose colors aren't the last drawing's, the label lets its store go and
/// Core Animation makes a new one from that drawing, the same as for a label just made.
struct TextStore {
  /// What the words were last drawn in: the appearance (a dynamic color's look), the colors set, enabled (a disabled
  /// label's color), the cell's background style (an emphasized one's color).
  private struct Ink: Equatable {
    var appearance: NSAppearance.Name
    var colors: Int
    var enabled: Bool
    var style: Int
  }
  private var drawn: Ink?
  /// Counts the changes of the colors set: the text color, and the colors an attributed string carries.
  private var colors = 0
  private var textColor: NSColor?
  private var stringColors: [NSColor] = []

  /// The text color set (`textColor`): a change only if it isn't the same color.
  mutating func set(textColor color: NSColor?) {
    if color != textColor { colors &+= 1 }
    textColor = color
  }

  /// A string set with its own attributes: a change if its colors aren't the last string's.
  mutating func set(string: NSAttributedString) {
    var found: [NSColor] = []
    string.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: string.length)) { value, _, _ in
      if let color = value as? NSColor { found.append(color) }
    }
    if found != stringColors { colors &+= 1 }
    stringColors = found
  }

  /// A plain string set: drawn in the text color again, a change if the last string had colors of its own.
  mutating func setPlainString() {
    if !stringColors.isEmpty { colors &+= 1 }
    stringColors = []
  }

  /// Before a drawing: a new store when the colors aren't the last drawing's.
  @MainActor mutating func willDraw(_ field: NSTextField) {
    let ink = Ink(appearance: field.effectiveAppearance.name, colors: colors, enabled: field.isEnabled,
                  style: field.cell?.backgroundStyle.rawValue ?? 0)
    defer { drawn = ink }
    guard let drawn, drawn != ink, field.currentEditor() == nil, let layer = field.layer else { return }
    Self.renew(layer, of: field)
  }

  /// Lets the view's drawn contents go (every backing store in its layer tree, never an image someone set) and asks for a
  /// drawing, which makes the store anew. The tree includes the text field's own inner views (on macOS 26 its words are in
  /// a layer AppKit's inner view owns): a walk that stopped at another view's layer left the store as it was in the app.
  @MainActor static func renew(_ layer: CALayer, of view: NSView) {
    func walk(_ l: CALayer) {
      if let contents = l.contents, CFGetTypeID(contents as CFTypeRef) != CGImage.typeID {
        l.contents = nil
        l.setNeedsDisplay()
      }
      for sub in l.sublayers ?? [] { walk(sub) }
    }
    walk(layer)
    func mark(_ v: NSView) { v.needsDisplay = true; v.subviews.forEach(mark) }
    mark(view)
  }
}

/// A wrapping label that breaks lines with `lineBreakStrategy` `.standard` (it includes `.pushOut`, which keeps a lone
/// word off a last line). An `NSTextField`'s default is none, which broke a word later.
///
/// Not selectable unless `selectsText` says so.
final class WrapLabel: NSTextField {
  /// Whether a press on its words selects them. Off by default: `wrappingLabelWithString` makes a selectable field, and
  /// a press on its words started a text selection whose tracking kept the mouse-up, so the tile, card or row it sits
  /// in never got its click. Off, a press goes on to what it's in (as `Label`'s), with
  /// no I-beam and no taking the keyboard. On where the text is meant to be selected or holds a link (a link opens only
  /// from a selectable field).
  var selectsText = false {
    didSet { super.isSelectable = selectsText || isEditable }
  }

  /// Follows `selectsText`: `isSelectable = true` alone (as `wrappingLabelWithString` sets it) leaves it unselectable. An
  /// editable one stays selectable (AppKit makes a field that isn't selectable not editable either).
  override var isSelectable: Bool {
    get { super.isSelectable }
    set { super.isSelectable = newValue && (selectsText || isEditable) }
  }

  /// Again before it's shown, in case AppKit set the cell itself.
  override func viewWillMove(toSuperview newSuperview: NSView?) {
    super.viewWillMove(toSuperview: newSuperview)
    let selects = selectsText || isEditable
    if super.isSelectable != selects { super.isSelectable = selects }
  }

  /// Its cell is what VoiceOver reads (`LabelCell`).
  override class var cellClass: AnyClass? {
    get { LabelCell.self }
    set { super.cellClass = newValue }
  }

  /// Held to one line, its natural width holds the cell's 2 pt either side, as `Label`'s does: on macOS 26 a wrapping field measures
  /// the bare text, so a title that fits on one line broke before its last word (a tooltip's "Show left panel" showed
  /// "Show").
  override var intrinsicContentSize: NSSize {
    let size = super.intrinsicContentSize
    // Held to one line only: a label that may wrap keeps AppKit's measure (its lines break where they break).
    guard maximumNumberOfLines == 1, let cell, size.width != NSView.noIntrinsicMetric else { return size }
    let limit = preferredMaxLayoutWidth > 0 ? preferredMaxLayoutWidth : CGFloat.greatestFiniteMagnitude
    let fit = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: limit, height: .greatestFiniteMagnitude))
    return NSSize(width: max(size.width, min(ceil(fit.width), limit)), height: size.height)
  }

  // Its origin goes on the window's pixel grid (`TextPixels`): a label centered or laid out on a fraction of a pixel
  // drew its words that fraction off the grid, each glyph's edges blended.
  override var frame: NSRect {
    get { super.frame }
    set { super.frame = TextPixels.snapped(newValue, in: superview) }
  }
  override func setFrameOrigin(_ newOrigin: NSPoint) {
    super.setFrameOrigin(TextPixels.snapped(NSRect(origin: newOrigin, size: frame.size), in: superview).origin)
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let snapped = TextPixels.snapped(super.frame, in: superview)
    if snapped.origin != super.frame.origin { super.setFrameOrigin(snapped.origin) }
  }


  /// Out of the accessibility tree while it isn't drawn (`Label`'s).
  override func isAccessibilityElement() -> Bool { super.isAccessibilityElement() && AccessibilityFixes.isDrawn(self) }

  // What's set on the label goes to its cell too (`Label`'s).
  override func setAccessibilityElement(_ accessibilityElement: Bool) {
    super.setAccessibilityElement(accessibilityElement)
    cell?.setAccessibilityElement(accessibilityElement)
  }
  override func setAccessibilityRole(_ accessibilityRole: NSAccessibility.Role?) {
    super.setAccessibilityRole(accessibilityRole)
    cell?.setAccessibilityRole(accessibilityRole)
  }
  override func setAccessibilityLabel(_ accessibilityLabel: String?) {
    super.setAccessibilityLabel(accessibilityLabel)
    cell?.setAccessibilityLabel(accessibilityLabel)
  }
  override func setAccessibilityIdentifier(_ accessibilityIdentifier: String?) {
    super.setAccessibilityIdentifier(accessibilityIdentifier)
    cell?.setAccessibilityIdentifier(accessibilityIdentifier)
  }
  override func setAccessibilityHelp(_ accessibilityHelp: String?) {
    super.setAccessibilityHelp(accessibilityHelp)
    cell?.setAccessibilityHelp(accessibilityHelp)
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    lineBreakStrategy = .standard
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    lineBreakStrategy = .standard
  }

  override var attributedStringValue: NSAttributedString {
    get { super.attributedStringValue }
    set {
      // A paragraph style of its own would override the field's strategy: give it the same.
      // An attributed string without a paragraph style breaks greedily whatever the field's strategy (measured: 247
      // against the reference's 216 at the same width): every range gets one, with the field's alignment.
      let m = NSMutableAttributedString(attributedString: newValue)
      let fieldAlignment = alignment
      m.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: m.length)) { value, range, _ in
        let copy: NSMutableParagraphStyle
        if let style = value as? NSParagraphStyle {
          guard style.lineBreakStrategy != .standard else { return }
          copy = style.mutableCopy() as! NSMutableParagraphStyle
        } else {
          copy = NSMutableParagraphStyle()
          copy.alignment = fieldAlignment
          copy.lineBreakMode = .byWordWrapping
        }
        copy.lineBreakStrategy = .standard
        m.addAttribute(.paragraphStyle, value: copy, range: range)
      }
      store.set(string: m)
      settingString = true
      defer { settingString = false }
      super.attributedStringValue = m
    }
  }

  // Its words drawn into a fresh store per color (`TextStore`, as `Label`'s).
  private var store = TextStore()
  private var settingString = false
  override func viewWillDraw() {
    store.willDraw(self)
    super.viewWillDraw()
  }
  override var textColor: NSColor? {
    get { super.textColor }
    set { store.set(textColor: newValue); super.textColor = newValue }
  }
  override var stringValue: String {
    get { super.stringValue }
    set { if !settingString { store.setPlainString() }; super.stringValue = newValue }
  }
}

/// A label's element to VoiceOver. AppKit reads an NSTextField through its cell (the control is ignored, its cell
/// stands in its place), so what was set on the label alone never reached VoiceOver: the axdump suite's md walk
/// listed texts set out of the tree (Clear's word, Settings' tab names, the workspace title's
/// name) and read Settings' group headings as plain texts. `Label` and `WrapLabel` pass their settings on to it, and it
/// leaves the tree while its label isn't drawn.
final class LabelCell: NSTextFieldCell {
  override func isAccessibilityElement() -> Bool {
    guard super.isAccessibilityElement() else { return false }
    nonisolated(unsafe) let label = controlView
    return MainActor.assumeIsolated { label.map(AccessibilityFixes.isDrawn) ?? true }
  }

  /// A heading (Settings' group titles) is named by its words and has no value (`AXHeading label="Basics"`): the cell
  /// answered its string as a value too (`AXHeading label="Basics" value=Basics`, the axdump suite with the grant),
  /// which VoiceOver can read twice. A plain text keeps its words as its value.
  override func accessibilityValue() -> Any? {
    accessibilityRole() == NSAccessibility.Role(rawValue: "AXHeading") ? nil : super.accessibilityValue()
  }

  /// A text field's actions a label doesn't have: a cell answers yes to them all (it's a text field's cell), so
  /// VoiceOver listed Cancel, Confirm, Decrement, Delete, Increment, Pick, Press, Raise and Show Menu on every static
  /// text, which should offer none (checked 27 Nov: the Dew Agent tips card's AX dump on macOS 27).
  private static let fieldActions: Set<Selector> = [
    #selector(NSAccessibilityProtocol.accessibilityPerformConfirm), #selector(NSAccessibilityProtocol.accessibilityPerformPick),
    #selector(NSAccessibilityProtocol.accessibilityPerformCancel), #selector(NSAccessibilityProtocol.accessibilityPerformPress),
    #selector(NSAccessibilityProtocol.accessibilityPerformIncrement), #selector(NSAccessibilityProtocol.accessibilityPerformDecrement),
    #selector(NSAccessibilityProtocol.accessibilityPerformRaise), #selector(NSAccessibilityProtocol.accessibilityPerformDelete),
    #selector(NSAccessibilityProtocol.accessibilityPerformShowMenu),
  ]

  /// Off for a text field's actions while the label can't be typed in or selected. Asked off the main thread (an
  /// in-process query answers on its own thread), it gives AppKit's answer rather than reach for the cell's state.
  override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
    guard Self.fieldActions.contains(selector), Thread.isMainThread else { return super.isAccessibilitySelectorAllowed(selector) }
    nonisolated(unsafe) let cell = self
    return MainActor.assumeIsolated {
      // An action its label keeps (`Label.keepsAccessibilityAction`): the label's own answer.
      if let label = cell.controlView as? Label, label.keepsAccessibilityAction(selector) {
        return label.isAccessibilitySelectorAllowed(selector)
      }
      return (cell.isEditable || cell.isSelectable) && super.isAccessibilitySelectorAllowed(selector)
    }
  }

  /// Show Menu goes to a label that keeps it (VoiceOver acts on the cell, the label's element).
  override func accessibilityPerformShowMenu() -> Bool {
    guard Thread.isMainThread else { return super.accessibilityPerformShowMenu() }
    nonisolated(unsafe) let cell = self
    return MainActor.assumeIsolated {
      if let label = cell.controlView as? Label, label.keepsAccessibilityAction(#selector(NSAccessibilityProtocol.accessibilityPerformShowMenu)) {
        return label.accessibilityPerformShowMenu()
      }
      return super.accessibilityPerformShowMenu()
    }
  }
}

// MARK: The cell's 2 pt inset

extension NSTextField {
  /// Frames a label (a `Label`, `WrapLabel` or any borderless field) by where its TEXT goes: the cell draws its text
  /// 2 pt in from the frame on each side, so the frame starts 2 pt left of `text` and is 4 pt wider. A label framed at
  /// the text's own x drew its words 2 pt right of where the layout puts them.
  func place(text: CGRect) {
    frame = CGRect(x: text.minX - 2, y: text.minY, width: text.width + 4, height: text.height)
  }
}

/// A text's placement: its origin on the window's pixel grid, a half going right and down. Rounded in the window's
/// space, so a label in a container that sits on a fraction still lands on whole pixels; before it's in a window, left
/// as asked (it's snapped once it arrives).
/// Inside a `PixelRoot` (a list cell) the grid starts at that view's top-left corner instead.
@MainActor
enum TextPixels {
  static func snapped(_ frame: NSRect, in superview: NSView?) -> NSRect {
    guard let superview, let window = superview.window else { return frame }
    let scale = window.backingScaleFactor
    guard scale > 0 else { return frame }
    // The top-left corner in the window (y up): x half to the right, y half down the screen (to the smaller y), from
    // the grid's own corner.
    let topLeft = NSPoint(x: frame.minX, y: superview.isFlipped ? frame.minY : frame.maxY)
    let inWindow = superview.convert(topLeft, to: nil)
    let grid = Pixel.gridTopLeftInWindow(of: superview) ?? .zero
    let x = ((inWindow.x - grid.x) * scale + 0.5).rounded(.down) / scale + grid.x
    let y = ((inWindow.y - grid.y) * scale - 0.5).rounded(.up) / scale + grid.y
    guard abs(x - inWindow.x) > 0.001 || abs(y - inWindow.y) > 0.001 else { return frame }
    let back = superview.convert(NSPoint(x: x, y: y), from: nil)
    return NSRect(x: back.x, y: superview.isFlipped ? back.y : back.y - frame.height, width: frame.width, height: frame.height)
  }
}
