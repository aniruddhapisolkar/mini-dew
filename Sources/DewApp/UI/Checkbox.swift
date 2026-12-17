import AppKit

/// A checkbox whose title sits a point nearer the box than AppKit's checkbox draws it (checked 27 Nov: "Remember
/// for this site" started 1 px right of the reference capture at 1x and 2 px at 2x, the box in the same place). Still
/// one `NSButton`: VoiceOver reads its title, the whole title takes the click and Space toggles it. Use it for every
/// titled checkbox in the app.
final class Checkbox: NSButton {
  /// SwiftUI's gap between the box and the title, less AppKit's.
  static let titleShift: CGFloat = -1

  override class var cellClass: AnyClass? {
    get { CheckboxCell.self }
    set { super.cellClass = newValue }
  }

  convenience init(title: String, target: AnyObject? = nil, action: Selector? = nil) {
    self.init(frame: .zero)
    setButtonType(.switch)
    self.title = title
    self.target = target
    self.action = action
  }
}

final class CheckboxCell: NSButtonCell {
  private var titled: Bool { !title.isEmpty }

  override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
    super.drawTitle(title, withFrame: frame.offsetBy(dx: Checkbox.titleShift, dy: 0), in: controlView)
  }

  override var cellSize: NSSize {
    let size = super.cellSize
    return titled ? NSSize(width: size.width + Checkbox.titleShift, height: size.height) : size
  }
}
