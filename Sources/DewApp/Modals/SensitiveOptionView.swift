import AppKit
import DewCore

/// A dialog's switch (`SensitiveOperation.Option`, Reset account's "Also make a new key"): Settings' small switch
/// (`SettingsSwitch`, design rule K21) and its label on one line, the lines that say what it changes under it (12 pt
/// secondary). Locked: shown as it is, not to be changed. A change goes to the option, which shows the dialog again
/// with it.
@MainActor
final class SensitiveOptionView: NSView, WidthMeasured {
  private let stack: VerticalStack

  init(app: AppState, option: SensitiveOperation.Option) {
    let row = SwitchLine(app: app, option: option)
    let lines = option.lines.map { wrappingLabel($0, size: 12, color: .secondaryLabelColor) }
    stack = VerticalStack([row] + lines, spacing: 6)
    super.init(frame: .zero)
    addSubview(stack)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { stack.fittingSize }
  func height(width: CGFloat) -> CGFloat { stack.height(width: width) }

  override func layout() {
    super.layout()
    stack.frame = bounds
  }

  /// The switch and its label.
  private final class SwitchLine: NSView {
    private let toggle = SettingsSwitch()
    private let label: NSTextField

    init(app: AppState, option: SensitiveOperation.Option) {
      label = wrappingLabel(option.title, lines: 1)
      toggle.controlSize = .small
      SettingsSwitch.tint(option.locked ? .secondaryLabelColor : app.palette.accent, toggle)
      toggle.state = option.isOn ? .on : .off
      toggle.isEnabled = !option.locked
      toggle.setAccessibilityLabel(option.title)
      super.init(frame: .zero)
      ClosureAction.attach(toggle) { [weak toggle] in
        guard let toggle else { return }
        option.changed(toggle.state == .on)
      }
      AccessibilityFixes.setIdentifier(option.id, on: toggle)
      ViewAnchors.tag(toggle, option.id)
      addSubview(toggle)
      addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { NSSize(width: PromptCard.width - 40, height: 20) }

    override func layout() {
      super.layout()
      let s = toggle.fittingSize
      toggle.frame = CGRect(x: 0, y: ((bounds.height - s.height) / 2).rounded(), width: s.width, height: s.height)
      let h = ceil(label.intrinsicContentSize.height)
      label.frame = CGRect(x: s.width + 8, y: ((bounds.height - h) / 2).rounded(), width: max(0, bounds.width - s.width - 8), height: h)
    }
  }
}
