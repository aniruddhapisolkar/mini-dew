import AppKit

/// Settings › Appearance › Text "Text size" (`dew settings text-size`): how big Dew's own text is, this Mac's only (not
/// synced: a laptop and a big screen want different sizes). Web pages keep their own ⌘+ zoom. Five stops by the body
/// size (13 pt today): Default is today's sizes bit for bit. macOS gives other apps no way to read its own Text size
/// slider (Accessibility › Display), so this is Dew's own; a named choice, so a later "same as the Mac" fits beside them.
public enum TextSize: String, Sendable, CaseIterable, Codable {
  case smaller, `default`, large, larger, largest

  /// What the slider names it.
  public var title: String {
    switch self {
    case .smaller: return "Smaller"
    case .default: return "Default"
    case .large: return "Large"
    case .larger: return "Larger"
    case .largest: return "Largest"
    }
  }

  /// Body text (13 pt at Default) at this size.
  public var bodySize: CGFloat {
    switch self {
    case .smaller: return 12
    case .default: return 13
    case .large: return 14
    case .larger: return 15
    case .largest: return 17
    }
  }

  /// Every size Dew draws is multiplied by this (`DewType.size`).
  public var scale: CGFloat { bodySize / 13 }

  /// An automated run's size from launch (`DEW_E2E_TEXT_SIZE=largest`): the pixel suites shoot the whole app at a stop
  /// without a step of their own. Nil outside automated runs.
  public static var launchOverride: TextSize? {
    guard TestLaunch.isAutomated() else { return nil }
    return ProcessInfo.processInfo.environment["DEW_E2E_TEXT_SIZE"].flatMap(TextSize.init(rawValue:))
  }
}

/// Dew's own text at the chosen `TextSize`: `size(13)` is 13 at Default and 17 at Largest. Each scaled size is a whole
/// point (design rule T1), never under 11, the ladder's smallest (or the size asked for, when that is already smaller);
/// at Default every size is the one asked for, half points included, so nothing moves for anyone who never chose.
///
/// The whole app follows it, as macOS's own Text size does in Finder and Mail: text by `font`/`track`, rows that hold a
/// line of text by `height` (they grow by as much as the body line does), icons beside text by `icon` (half as much).
/// Fixed: the top bar's height, keycaps, stoplights, strokes, radii, web pages (their own zoom) and the first-launch
/// intro.
///
/// A label set with `track` follows a change live: its font is made again at the new size and its views lay out again.
/// Views that measure or draw text themselves `observe` the change and redo it, in the same frame.
@MainActor
public enum DewType {
  /// The designs Dew's text uses (design rules T4, T5): the system font, SF Mono, tabular digits (still SF Pro),
  /// rounded, and the brand display face (`DewFont.display`, for reading-surface titles; hero moments keep fixed
  /// sizes).
  public enum Design: Sendable {
    case `default`, monospaced, monospacedDigit, rounded, display
  }

  /// The chosen size's scale (`TextSize.scale`). Set through `apply`, on the main thread only; read anywhere (a font
  /// made off the main thread, a constant's initializer), so sizing never needs the main actor.
  public nonisolated(unsafe) private(set) static var scale: CGFloat = 1

  /// Posted after the size changed, every tracked label took it and every observer ran.
  public static let didChange = Notification.Name("DewType.didChange")

  /// `base` at the chosen size.
  public nonisolated static func size(_ base: CGFloat) -> CGFloat {
    guard scale != 1 else { return base }
    return max(min(11, base), (base * scale).rounded())
  }

  /// The font (in `design`, italic when asked) at `size(base)`.
  public nonisolated static func font(_ base: CGFloat, weight: NSFont.Weight = .regular, design: Design = .default,
                                      italic: Bool = false) -> NSFont {
    let made = upright(size(base), weight: weight, design: design)
    guard italic else { return made }
    // The upright face's descriptor with the italic trait, its weight kept (Medium stays Medium Italic).
    return NSFont(descriptor: made.fontDescriptor.withSymbolicTraits(.italic), size: made.pointSize) ?? made
  }

  private nonisolated static func upright(_ points: CGFloat, weight: NSFont.Weight, design: Design) -> NSFont {
    switch design {
    case .default: return .systemFont(ofSize: points, weight: weight)
    case .monospaced: return .monospacedSystemFont(ofSize: points, weight: weight)
    case .monospacedDigit: return .monospacedDigitSystemFont(ofSize: points, weight: weight)
    case .rounded:
      let system = NSFont.systemFont(ofSize: points, weight: weight)
      guard let rounded = system.fontDescriptor.withDesign(.rounded) else { return system }
      return NSFont(descriptor: rounded, size: points) ?? system
    case .display: return DewFont.display(points, weight: weight)
    }
  }

  /// A row's height that holds `lines` lines of body text: `base` plus each line's growth, the whole points the body
  /// line (13 pt) grows by at this size. Never less than `base`: Smaller keeps today's rows and hit targets.
  public nonisolated static func height(_ base: CGFloat, lines: Int = 1) -> CGFloat {
    guard scale > 1 else { return base }
    return base + CGFloat(max(1, lines)) * lineGain
  }

  /// An icon beside text (an SF Symbol's point size, a favicon's side) at the chosen size: half the text's growth, in
  /// whole points, never smaller than `base` (15 → 17 at Largest).
  public nonisolated static func icon(_ base: CGFloat) -> CGFloat {
    guard scale > 1 else { return base }
    return max(base, (base * (1 + (scale - 1) / 2)).rounded())
  }

  /// `control`'s font at `size(base)` now, and again each time the size changes. Call it again when its recipe changes
  /// (a row rebound to an italic title). Not for a control showing an attributed string with fonts of its own: setting
  /// its font would flatten them; its owner rebuilds the string in an `observe` block instead (and `untrack`s it).
  public static func track(_ control: NSControl, _ base: CGFloat, weight: NSFont.Weight = .regular, design: Design = .default,
                           italic: Bool = false) {
    keep(control, Tracked(view: control, base: base, weight: weight, design: design, italic: italic))
  }

  /// A text view's font at `size(base)`, as `track` for a control (plain text views: an editor, a field's own view).
  public static func track(_ textView: NSTextView, _ base: CGFloat, weight: NSFont.Weight = .regular, design: Design = .default,
                           italic: Bool = false) {
    keep(textView, Tracked(view: textView, base: base, weight: weight, design: design, italic: italic))
  }

  /// Stops following the size for `view` (it now shows an attributed string its owner sizes).
  public static func untrack(_ view: NSView) {
    tracked[ObjectIdentifier(view)] = nil
  }

  private static func keep(_ view: NSView, _ entry: Tracked) {
    // Labels of closed pages drop out now and then (a new label at a freed one's address replaces its entry anyway).
    if tracked.count >= pruneAt {
      tracked = tracked.filter { $0.value.view != nil }
      observers = observers.filter { $0.value.owner != nil }
      pruneAt = max(512, (tracked.count + observers.count) * 2)
    }
    tracked[ObjectIdentifier(view)] = entry
    entry.refont()
  }

  /// `redo` runs each time the size changes, while `owner` lives: for a view that measures or draws its own text
  /// (attributed strings, `draw(at:)`, CATextLayers, cached widths). It runs after every tracked label took the new
  /// size, in the same frame. One per owner: observing again replaces it.
  public static func observe(_ owner: AnyObject, _ redo: @escaping @MainActor () -> Void) {
    observers[ObjectIdentifier(owner)] = Observer(owner: owner, redo: redo)
  }

  /// The new size: every tracked label takes it and its views lay out again, observers redo theirs, then `didChange`.
  public static func apply(_ size: TextSize) {
    guard size.scale != scale else { return }
    scale = size.scale
    lineGain = Self.measuredLineGain()
    // In one frame, nothing animating (the cards' layers would ease to their new heights).
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    var gone: [ObjectIdentifier] = []
    for (key, entry) in tracked {
      guard let control = entry.view else { gone.append(key); continue }
      entry.refont()
      control.invalidateIntrinsicContentSize()
      var view: NSView? = control
      while let v = view {
        v.needsLayout = true
        view = v.superview
      }
    }
    for key in gone { tracked[key] = nil }
    var left: [ObjectIdentifier] = []
    for (key, entry) in observers {
      guard entry.owner != nil else { left.append(key); continue }
      entry.redo()
    }
    for key in left { observers[key] = nil }
    NotificationCenter.default.post(name: didChange, object: nil)
  }

  /// Whole points the 13 pt body line grows by at this size (0 at Default and Smaller).
  private nonisolated static func measuredLineGain() -> CGFloat {
    func line(_ points: CGFloat) -> CGFloat {
      let f = NSFont.systemFont(ofSize: points)
      return ceil(f.ascender - f.descender + f.leading)
    }
    return max(0, line(size(13)) - line(13))
  }

  private struct Tracked {
    weak var view: NSView?
    var base: CGFloat
    var weight: NSFont.Weight
    var design: Design
    var italic: Bool

    @MainActor func refont() {
      let made = DewType.font(base, weight: weight, design: design, italic: italic)
      if let control = view as? NSControl { control.font = made } else if let text = view as? NSTextView { text.font = made }
    }
  }

  private struct Observer {
    weak var owner: AnyObject?
    var redo: @MainActor () -> Void
  }

  private static var tracked: [ObjectIdentifier: Tracked] = [:]
  private static var observers: [ObjectIdentifier: Observer] = [:]
  private static var pruneAt = 512
  private nonisolated(unsafe) static var lineGain: CGFloat = 0
}
