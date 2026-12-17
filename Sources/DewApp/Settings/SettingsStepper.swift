import AppKit

/// A number in steps (`Settings.Control.stepper`; Plan & usage's own amount of credits): its words (a total, secondary
/// 13 pt), a field, plain 13 pt on primary 7 % (r6) like a keyword row's, and a stepper. What's typed counts as it's
/// typed, as the nearest value the row allows (a button beside it takes it without the field losing the keys first); the
/// field shows that value once editing ends (↩, or a click elsewhere). A stepper click counts at once; holding repeats.
/// The words follow every step and keystroke here, without the page: a new subtitle would make the row again and end a
/// held stepper.
@MainActor
final class SettingsStepper: NSView, NSTextFieldDelegate {
  static let fieldWidth: CGFloat = 84
  static let height: CGFloat = 24

  private let field = NSTextField()
  private let plate = StillLayer()
  private let stepper = NSStepper()
  private let words = Label(labelWithString: "")
  private var format: (Int) -> String
  private var detail: (Int) -> String
  private var range: ClosedRange<Int>
  private var step: Int
  var set: (Int) -> Void

  init(id: String, label: String, value: Int, range: ClosedRange<Int>, step: Int, format: @escaping (Int) -> String,
       detail: @escaping (Int) -> String, set: @escaping (Int) -> Void) {
    self.format = format
    self.detail = detail
    self.range = range
    self.step = step
    self.set = set
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(plate)
    words.font = Settings.titleFont
    words.textColor = Settings.secondaryText
    AccessibilityFixes.setIdentifier("preferences.stepper.\(id).detail", on: words)
    addSubview(words)
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.font = Settings.titleFont
    field.alignment = .right
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    field.delegate = self
    field.setAccessibilityLabel(label)
    AccessibilityFixes.setIdentifier("preferences.stepper.\(id).field", on: field)
    addSubview(field)
    stepper.controlSize = .regular
    stepper.autorepeat = true
    stepper.valueWraps = false
    stepper.target = self
    stepper.action = #selector(stepped)
    stepper.setAccessibilityLabel(label)
    AccessibilityFixes.setIdentifier("preferences.stepper.\(id)", on: stepper)
    addSubview(stepper)
    ViewAnchors.tag(self, "preferences.stepper.\(id)")
    show(value, range: range, step: step, format: format, detail: detail)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The row's values in place; the field keeps what's being typed.
  func show(_ value: Int, range: ClosedRange<Int>, step: Int, format: @escaping (Int) -> String, detail: @escaping (Int) -> String) {
    self.range = range
    self.step = step
    self.format = format
    self.detail = detail
    stepper.minValue = Double(range.lowerBound)
    stepper.maxValue = Double(range.upperBound)
    stepper.increment = Double(step)
    stepper.integerValue = value
    if field.currentEditor() == nil { field.stringValue = format(value) }
    say(value)
  }

  /// The words for `value`, and room for them.
  private func say(_ value: Int) {
    let text = detail(value)
    guard words.stringValue != text else { return }
    words.stringValue = text
    invalidateIntrinsicContentSize()
    superview?.needsLayout = true
    needsLayout = true
  }

  /// The nearest value allowed: in steps, in range.
  static func nearest(_ value: Int, range: ClosedRange<Int>, step: Int) -> Int {
    let stepped = Int((Double(value) / Double(max(1, step))).rounded()) * max(1, step)
    return min(range.upperBound, max(range.lowerBound, stepped))
  }

  /// What was typed, as a number: its digits ("12,500" and "12500 credits" are 12500); nil with none.
  static func typed(_ text: String) -> Int? { Int(text.filter(\.isNumber).prefix(9)) }

  @objc private func stepped() {
    window?.makeFirstResponder(nil)
    field.stringValue = format(stepper.integerValue)
    say(stepper.integerValue)
    set(stepper.integerValue)
  }

  func controlTextDidChange(_ obj: Notification) {
    guard let typed = Self.typed(field.stringValue) else { return }
    let value = Self.nearest(typed, range: range, step: step)
    say(value)
    guard value != stepper.integerValue else { return }
    stepper.integerValue = value
    // The page refreshes in place (same shape); `show` leaves the field being typed in alone.
    set(value)
  }

  private func commitTyped() {
    guard let typed = Self.typed(field.stringValue) else {
      field.stringValue = format(stepper.integerValue)
      return
    }
    let value = Self.nearest(typed, range: range, step: step)
    field.stringValue = format(value)
    say(value)
    guard value != stepper.integerValue else { return }
    stepper.integerValue = value
    set(value)
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
    window?.makeFirstResponder(nil)
    return true
  }

  func controlTextDidEndEditing(_ obj: Notification) { commitTyped() }

  // Pointer action: none — a click focuses the field
  override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(field) }

  override var intrinsicContentSize: NSSize {
    NSSize(width: wordsWidth + Self.fieldWidth + 4 + stepper.intrinsicContentSize.width, height: Self.height)
  }

  private var wordsWidth: CGFloat {
    words.stringValue.isEmpty ? 0 : ceil(words.intrinsicContentSize.width) - 4 + 10
  }

  override func layout() {
    super.layout()
    let w = words.intrinsicContentSize
    words.frame = CGRect(x: -2, y: (bounds.height - w.height) / 2, width: w.width, height: w.height)
    let x = wordsWidth
    let plateRect = CGRect(x: x, y: 0, width: Self.fieldWidth, height: bounds.height)
    Shapes.fill(plate, plateRect, radius: 6)
    plate.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: effectiveAppearance)
    let f = ceil(field.intrinsicContentSize.height)
    field.frame = CGRect(x: x + 8 - 2, y: (bounds.height - f) / 2, width: Self.fieldWidth - 16 + 4, height: f)
    let s = stepper.intrinsicContentSize
    stepper.frame = CGRect(x: x + Self.fieldWidth + 4, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
  }
}
