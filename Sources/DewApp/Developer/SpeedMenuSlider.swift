import AppKit
import DewCore

/// The Developer menu's Speed slider (`MenuBarModel.speedSlider`): 2× faster to 100× slower on a log scale
/// (`DeveloperSpeed.sliderPosition`), titled like the menu's items, the setting beside it, set as it's dragged
/// (`CommandContext.setDeveloperSpeedFactor`, which slows Dew at once: the whole clock or Dew's moves, as the checkbox
/// under it says). A system menu's own slider and type, in the menu's insets.
@MainActor
final class SpeedMenuSlider: NSView {
  private let context: any CommandContext
  private let title = NSTextField(labelWithString: "Speed")
  private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
  private let value = NSTextField(labelWithString: "")
  static let size = NSSize(width: 300, height: 28)
  /// Where the menu draws its items' titles, from its left edge: past its checkmark column while an item in it is checked
  /// (the menu shows the column only then), else at its plain inset.
  static func titleInset(stateColumn: Bool) -> CGFloat { stateColumn ? 28 : 14 }
  private var titleInset = SpeedMenuSlider.titleInset(stateColumn: true)

  init(context: any CommandContext) {
    self.context = context
    super.init(frame: NSRect(origin: .zero, size: Self.size))
    title.font = .menuFont(ofSize: 0)  // text-size: a system menu's own type, as its items
    slider.isContinuous = true
    slider.controlSize = .small
    slider.target = self
    slider.action = #selector(slid(_:))
    slider.setAccessibilityLabel("Speed")
    value.font = .menuFont(ofSize: NSFont.systemFontSize(for: .small))  // text-size: a system menu's own type, as its items
    value.textColor = .secondaryLabelColor
    value.alignment = .right
    addSubview(title)
    addSubview(slider)
    addSubview(value)
    sync(stateColumn: true)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Where the factor is now (a choice made elsewhere while the menu was closed), and the title where the menu draws its
  /// items' (`stateColumn`: an item in it is checked).
  func sync(stateColumn: Bool) {
    let factor = context.developerSpeedFactor
    slider.doubleValue = DeveloperSpeed.sliderPosition(lengthFactor: factor)
    show(factor)
    let inset = Self.titleInset(stateColumn: stateColumn)
    if inset != titleInset {
      titleInset = inset
      needsLayout = true
    }
  }

  private func show(_ factor: Double) {
    value.stringValue = DeveloperSpeed.sliderLabel(lengthFactor: factor)
    slider.setAccessibilityValueDescription(DeveloperSpeed.title(lengthFactor: factor))
  }

  @objc private func slid(_ sender: NSSlider) {
    let factor = DeveloperSpeed.lengthFactor(sliderPosition: sender.doubleValue)
    show(factor)
    context.setDeveloperSpeedFactor(factor)
  }

  override func layout() {
    super.layout()
    // The menu's item insets: titles start where the menu draws its items' (`titleInset`), and end 14 pt before the edge.
    let titleWidth = ceil(title.intrinsicContentSize.width)
    title.frame = NSRect(x: titleInset, y: (bounds.height - title.intrinsicContentSize.height) / 2, width: titleWidth,
                         height: title.intrinsicContentSize.height)
    let valueWidth: CGFloat = 68
    value.frame = NSRect(x: bounds.width - 14 - valueWidth, y: (bounds.height - 16) / 2, width: valueWidth, height: 16)
    let sliderX = title.frame.maxX + 10
    slider.frame = NSRect(x: sliderX, y: (bounds.height - 20) / 2, width: value.frame.minX - 8 - sliderX, height: 20)
  }
}
