import AppKit
import DewCore

/// A determinate linear bar in a color of Dew's own. AppKit's `NSProgressIndicator` draws only the system accent (a
/// tint reaches it only through an appearance AppKit doesn't publish), so the app draws the bar itself, on published
/// API only: the track and the filled part, two Core Animation layers, the filled part from the leading edge in the
/// accent.
///
/// Its size is AppKit's bar's: the view is as tall as an `NSProgressIndicator` (`.bar`, regular) says it wants
/// (`height`), so layout around it is the same as before. The bar in it is `thickness` tall, centered, with round ends.
/// A new fraction is shown at once (both bars here are built again for each new value, as they were with AppKit's).
@MainActor
final class AccentProgressBar: NSView {
  /// The view's height: AppKit's determinate bar's (measured once).
  static let height: CGFloat = {
    let bar = NSProgressIndicator()
    bar.style = .bar
    bar.isIndeterminate = false
    return max(1, ceil(bar.intrinsicContentSize.height))
  }()

  /// The drawn bar's thickness inside the view.
  static var thickness: CGFloat { min(height, 6) }

  var fraction: Double { didSet { if fraction != oldValue { needsLayout = true } } }
  var accent: NSColor { didSet { needsLayout = true } }
  /// The drawn bar's thickness, when not `Self.thickness`: a known wait's 3 pt bar (design rule K26, the toast's).
  private let ownThickness: CGFloat?

  private let track = StillLayer()
  private let fill = StillLayer()

  init(fraction: Double, accent: NSColor, thickness: CGFloat? = nil) {
    self.fraction = fraction
    self.accent = accent
    ownThickness = thickness
    super.init(frame: .zero)
    wantsLayer = true
    for l in [track, fill] {
      l.masksToBounds = true
      layer?.addSublayer(l)
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.progressIndicator)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

  override func accessibilityValue() -> Any? { NSNumber(value: min(max(fraction, 0), 1)) }
  override func accessibilityMinValue() -> Any? { NSNumber(value: 0) }
  override func accessibilityMaxValue() -> Any? { NSNumber(value: 1) }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let t = min(ownThickness ?? Self.thickness, bounds.height)
    let rect = CGRect(x: 0, y: ((bounds.height - t) / 2).rounded(), width: bounds.width, height: t)
    track.frame = rect
    track.cornerRadius = t / 2
    // `systemFill`: AppKit's color for thin tracks (a slider's, a bar's).
    track.backgroundColor = NSColor.systemFill.cgColor(in: appearance)
    let f = min(max(fraction, 0), 1)
    // At 0, nothing filled; above it, never narrower than the round end.
    let w = f == 0 ? 0 : max(t, rect.width * f)
    fill.frame = CGRect(x: rect.minX, y: rect.minY, width: w, height: t)
    fill.cornerRadius = t / 2
    fill.backgroundColor = accent.cgColor(in: appearance)
    fill.isHidden = w == 0
  }
}
