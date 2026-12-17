import AppKit
import DewCore

/// A Settings row's choice on a slider (`Settings.Control.slider`; Text size): the chosen stop's name in the rows'
/// secondary gray, then a small "A" (11 pt), a native `NSSlider` that snaps to its stops (ticks below, the track filled
/// with the accent up to the knob, as Passwords' length slider; the Mac's gray in an inactive window, as the rows'
/// switches), and a big "A" (15 pt). The A's stay their size whatever the text size: they show the scale, not the text.
/// A new stop counts at once, while it's dragged, so an open Settings window is its own preview; the view stays (its
/// value isn't part of the row's shape), so the drag goes on as the page lays out again.
@MainActor
final class SettingsSlider: NSView {
  /// The slider's own width, between the A's: 5 stops about 22 pt apart.
  static let trackWidth: CGFloat = 112
  static let height: CGFloat = 24

  private let slider = StopSlider()
  private let name = Label(labelWithString: "")
  private let small = Label(labelWithString: "A")
  private let big = Label(labelWithString: "A")
  private var titles: [String]
  private var shown: Int
  private var accent: NSColor
  private var keyObservers: [NSObjectProtocol] = []
  var picked: (Int) -> Void = { _ in }

  init(id: String, label: String, titles: [String], selected: Int, accent: NSColor) {
    self.titles = titles
    self.shown = selected
    self.accent = accent
    super.init(frame: .zero)
    DewType.track(name, 13)
    name.alignment = .right
    name.setAccessibilityElement(false)  // the slider reads it as its value
    AccessibilityFixes.setIdentifier("preferences.slider.\(id).value", on: name)
    addSubview(name)
    for (glyph, size) in [(small, CGFloat(11)), (big, CGFloat(15))] {
      glyph.font = .systemFont(ofSize: size) // text-size: the A's show the scale, so they keep their sizes
      glyph.setAccessibilityElement(false)
      addSubview(glyph)
    }
    slider.minValue = 0
    slider.maxValue = Double(max(1, titles.count - 1))
    slider.numberOfTickMarks = titles.count
    slider.allowsTickMarkValuesOnly = true
    slider.tickMarkPosition = .below
    slider.isContinuous = true
    slider.controlSize = .small
    slider.target = self
    slider.action = #selector(moved)
    slider.titles = titles
    slider.setAccessibilityLabel(label)
    AccessibilityFixes.setIdentifier("preferences.slider.\(id)", on: slider)
    ViewAnchors.tag(slider, "preferences.slider.\(id)")
    addSubview(slider)
    show(selected, accent: accent)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The chosen stop and the accent, as the row was refreshed: the knob moves only when the stop differs (a drag isn't
  /// pulled back by the page's own refresh after its pick).
  func show(_ selected: Int, accent: NSColor) {
    shown = selected
    if Int(slider.doubleValue.rounded()) != selected { slider.doubleValue = Double(selected) }
    name.stringValue = titles.indices.contains(selected) ? titles[selected] : ""
    if accent != self.accent {
      self.accent = accent
      applyTint()
    }
    needsLayout = true
  }

  @objc private func moved() {
    let stop = Int(slider.doubleValue.rounded())
    guard stop != shown else { return }
    shown = stop
    name.stringValue = titles.indices.contains(stop) ? titles[stop] : ""
    picked(stop)
  }

  /// The name's slot: as wide as the widest stop's name, so the slider never moves as the name changes.
  private var nameWidth: CGFloat {
    let font = name.font ?? DewType.font(13)
    return titles.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
  }

  override var intrinsicContentSize: NSSize {
    let h = max(Self.height, ceil(name.intrinsicContentSize.height))
    return NSSize(width: nameWidth + 10 + small.intrinsicContentSize.width + 2 + Self.trackWidth + 2 + big.intrinsicContentSize.width,
                  height: h)
  }

  override func layout() {
    super.layout()
    let h = bounds.height
    var x: CGFloat = 0
    let ns = name.intrinsicContentSize
    name.frame = CGRect(x: x - 2, y: (h - ns.height) / 2, width: nameWidth + 4, height: ns.height)
    x += nameWidth + 10
    let ss = small.intrinsicContentSize
    // The A's sit on the track's line (their middles a little under the knob's center, as the ticks hang below).
    small.frame = CGRect(x: x - 2, y: (h - ss.height) / 2 - 1, width: ss.width, height: ss.height)
    x += ss.width - 4 + 2
    let sh = slider.intrinsicContentSize.height
    slider.frame = CGRect(x: x, y: (h - sh) / 2, width: Self.trackWidth, height: sh)
    x += Self.trackWidth + 2
    let bs = big.intrinsicContentSize
    big.frame = CGRect(x: x - 2, y: (h - bs.height) / 2 - 1, width: bs.width, height: bs.height)
    name.textColor = Settings.secondaryText
    for glyph in [small, big] { glyph.textColor = Settings.secondaryText }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    for o in keyObservers { NotificationCenter.default.removeObserver(o) }
    keyObservers = []
    guard let window else { return }
    for note in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      keyObservers.append(NotificationCenter.default.addObserver(forName: note, object: window, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.applyTint() }
      })
    }
    applyTint()
  }

  /// The accent while the window is key; the Mac's own gray fill in an inactive window, as `SettingsSwitch`.
  private func applyTint() {
    slider.trackFillColor = window?.isKeyWindow == false ? nil : accent
  }

  /// VoiceOver reads the stop's name as the slider's value ("Text size, Larger"), not its index.
  final class StopSlider: NSSlider {
    var titles: [String] = []
    override func accessibilityValue() -> Any? {
      let k = Int(doubleValue.rounded())
      return titles.indices.contains(k) ? titles[k] : super.accessibilityValue()
    }
  }
}
