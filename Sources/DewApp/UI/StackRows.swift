import AppKit
import DewCore

/// A column of views, leading-aligned, 0 pt apart unless said, each as tall as it asks at the column's width; `inset`
/// around it.
@MainActor
final class VStack: NSView, ListRow {
  struct Item {
    var view: ListRow
    var spacing: CGFloat
    /// Its own width (left-aligned) instead of the column's.
    var fitsWidth = false
  }

  var items: [Item] = [] {
    didSet {
      for old in oldValue where !items.contains(where: { $0.view === old.view }) { old.view.removeFromSuperview() }
      for item in items where item.view.superview !== self { addSubview(item.view) }
      needsLayout = true
    }
  }
  var inset = NSEdgeInsets()
  /// `.accessibilityElement(children: .combine)`: one element read as this, its rows not heard on their own.
  var combinedLabel: String? {
    didSet {
      setAccessibilityElement(combinedLabel != nil)
      setAccessibilityRole(combinedLabel == nil ? nil : .group)
      setAccessibilityLabel(combinedLabel)
    }
  }

  override var isFlipped: Bool { true }

  override func accessibilityChildren() -> [Any]? { combinedLabel == nil ? super.accessibilityChildren() : [] }

  func add(_ view: ListRow, spacing: CGFloat, fitsWidth: Bool = false) { items.append(Item(view: view, spacing: spacing, fitsWidth: fitsWidth)) }

  func height(width: CGFloat) -> CGFloat {
    let w = width - inset.left - inset.right
    var h = inset.top
    for (k, item) in items.enumerated() { h += (k > 0 ? item.spacing : 0) + item.view.height(width: w) }
    return h + inset.bottom
  }

  override func layout() {
    super.layout()
    let w = bounds.width - inset.left - inset.right
    var y = inset.top
    for (k, item) in items.enumerated() {
      if k > 0 { y += item.spacing }
      let h = item.view.height(width: w)
      let width = item.fitsWidth ? min(w, item.view.fittingSize.width) : w
      item.view.frame = CGRect(x: inset.left, y: y, width: width, height: h)
      y += h
    }
  }
}

/// A wrapping label as a stack's row, as tall as its text at the row's width.
@MainActor
final class TextRow: NSView, ListRow {
  let label: NSTextField

  /// Its words at `size` (at Default) in `weight`, following the person's Text size.
  convenience init(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor, lines: Int = 0) {
    self.init(text, font: DewType.font(size, weight: weight), color: color, lines: lines)
    DewType.track(label, size, weight: weight)
  }

  init(_ text: String, font: NSFont, color: NSColor = .labelColor, lines: Int = 0) {
    label = WrapLabel(wrappingLabelWithString: text)
    label.font = font
    label.textColor = color
    label.maximumNumberOfLines = lines
    super.init(frame: .zero)
    addSubview(label)
  }

  init(attributed: NSAttributedString) {
    label = WrapLabel(wrappingLabelWithString: "")
    label.attributedStringValue = attributed
    super.init(frame: .zero)
    addSubview(label)
  }

  /// Its words as `make` draws them (its runs' fonts from `DewType`), made again at each Text size.
  convenience init(attributed make: @escaping @MainActor () -> NSAttributedString) {
    self.init(attributed: make())
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      self.label.attributedStringValue = make()
      self.agentTextSizeRelayout()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize {
    let s = label.intrinsicContentSize
    return NSSize(width: s.width - 4, height: s.height)
  }

  func height(width: CGFloat) -> CGFloat { ceil(label.sizeThatFits(NSSize(width: width + 4, height: .greatestFiniteMagnitude)).height) }

  override func layout() {
    super.layout()
    label.frame = CGRect(x: -2, y: 0, width: bounds.width + 4, height: bounds.height)
  }
}
