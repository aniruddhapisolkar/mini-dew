import AppKit
import DewCore

/// The stoplights' hovered glyphs (×, −, the full-screen arrows): dark ink over each light, as macOS's own stoplights
/// draw them, so they read on every accent. They were the light's color at 50 % multiplied over it, which a light
/// accent (fig) all but hid.
enum StoplightGlyph {
  static let ink = NSColor.black.withAlphaComponent(0.6)
}

final class NativeZoomButtonNSView: TopBarTrackingNSView {
  /// Transparent parent: the button is still hit-tested, hover-tracked and accessible, but never drawn.
  private let veil = NSView()
  private let button = NSWindow.standardWindowButton(.zoomButton, for: [.titled, .closable, .miniaturizable, .resizable])

  override init(frame: NSRect) {
    super.init(frame: frame)
    veil.alphaValue = 0
    addSubview(veil)
    if let button { veil.addSubview(button) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    veil.frame = bounds
    button?.frame = veil.bounds
  }

  /// The system's button inside, for tests.
  var systemButton: NSButton? { button }

  /// Set while hidden if the button was enabled: it's disabled then, and enabled again when shown.
  private var disabledWhileHidden = false

  /// Hidden behind a modal (`nativeZoomButtonShown`), and disabled too: the button tracks the pointer itself
  /// (`ThemeWidgetView`), and a disabled one opens no window menu even if that tracking still fires. Shown again, it's
  /// enabled again if it was before.
  func setShown(_ shown: Bool) {
    guard isHidden == shown else { return }
    if shown {
      if disabledWhileHidden { button?.isEnabled = true }
      disabledWhileHidden = false
      isHidden = false
    } else {
      if let button, button.isEnabled {
        button.isEnabled = false
        disabledWhileHidden = true
      }
      isHidden = true
    }
  }

  // Hidden behind a modal (`nativeZoomButtonShown`): the hover ends, and shown again under a still pointer it's reported,
  // as a new button's was when it came into the window.
  override func viewDidHide() {
    super.viewDidHide()
    endHover()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    reportHoverUnderPointer()
  }

  // Pointer action: none — the hidden zoom button's hover look
  override func mouseEntered(with event: NSEvent) {
    guard !isHiddenOrHasHiddenAncestor else { return }
    super.mouseEntered(with: event)
  }
}
