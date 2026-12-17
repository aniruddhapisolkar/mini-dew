import AppKit
import DewCore

/// The fixed stand-in for the desktop under the glass frame in snapshots and tests (on Core Animation): a diagonal blue
/// → yellow → green → red gradient, top left to bottom right, with 30 pt white stripes at 55 % every 120 pt from the
/// left edge. Inside the window, under the glass, only while `AppState.showsStandInDesktop`.
@MainActor
final class StandInDesktop: NSView {
  /// A `CAGradientLayer`, the layer SwiftUI's `LinearGradient` draws with: Core Animation's own dither, the end
  /// point SwiftUI computes so the lines of one color square to the diagonal in points, and the stops blended the way
  /// SwiftUI blends them (`stops`).
  private let gradient = StillGradientLayer()
  private var stripes: [CALayer] = []
  /// The main window's root (RootView's, which ignores the safe area) is the title bar's height taller; the mini-window's
  /// and the setup snapshots' are laid over their own bounds (not measured there).
  var reachesTitleBar = false { didSet { if reachesTitleBar != oldValue { needsLayout = true } } }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    gradient.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
    layer?.addSublayer(gradient)
    layer?.masksToBounds = true
    for _ in 0..<40 {
      let stripe = StillLayer()
      stripe.backgroundColor = NSColor.white.withAlphaComponent(0.55).cgColor
      stripe.actions = ["bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(stripe)
      stripes.append(stripe)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    // The stand-in's box is taller than the window, from the window's top down, as a root that ignores the safe area
    // has it (seen in the reference layer tree: the gradient layer at (0, -24, 1200, 704) in the window
    // frame's y-up space, a 1200 x 680 window whose title bar is 32 pt: 24 pt past its bottom edge), so the gradient
    // runs corner to corner of that taller box. 24 is what the reference root measured; the title bar's 32 put
    // the colors further off (Dew Agent chat, same Mac: 5.95M px at 32, 4.46M at 24). Never more than the title bar (0 in
    // full screen).
    let reach = reachesTitleBar ? min(titleBarReach, Self.rootReach) : 0
    let box = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height + reach)
    if gradient.frame != box || gradient.colors == nil {
      gradient.frame = box
      gradient.colors = Self.stops.colors
      gradient.locations = Self.stops.locations
      gradient.startPoint = .zero
      gradient.endPoint = Self.endPoint(box.size)
    }
    for (index, stripe) in stripes.enumerated() {
      stripe.frame = CGRect(x: CGFloat(index) * 120, y: 0, width: 30, height: bounds.height)
    }
  }

  /// How far the reference root box reaches past the window (measured: 24 pt under a 32 pt title bar).
  static let rootReach: CGFloat = 24

  /// The title bar's height, 0 outside a window. `contentLayoutRect` is in the
  /// window's own space (y up), as the content view's bounds are under a full-size one.
  private var titleBarReach: CGFloat {
    guard let window, let content = window.contentView else { return 0 }
    return max(0, content.bounds.height - window.contentLayoutRect.maxY).rounded()
  }

  /// SwiftUI's `GradientLayer` for `LinearGradient(colors:startPoint: .topLeading, endPoint: .bottomTrailing)`: the unit
  /// end point at which a unit-space gradient's lines run square to the box's diagonal in points (1200 x 704:
  /// (1.2018, 0.4136), as this gives).
  static func endPoint(_ size: CGSize) -> CGPoint {
    let w2 = size.width * size.width, h2 = size.height * size.height, d = w2 * w2 + h2 * h2
    guard d > 0 else { return CGPoint(x: 1, y: 1) }
    return CGPoint(x: w2 * (w2 + h2) / d, y: h2 * (w2 + h2) / d)
  }

  /// The space SwiftUI's `GradientLayer` blends its stops in: a calibrated RGB ("CG Cal RGB", gamma 2.2), the layer's
  /// `colorSpace` read; made here from the same profile bytes with the public `CGColorSpace(iccData:)`.
  private static let blendSpace: CGColorSpace? = {
    let hex: String = [
      "000001f06170706c040000006d6e74725247422058595a2007df00010001000000000000616373704150504c000000004150504c000000",
      "000000000000000000000000000000f6d6000100000000d32d6170706cb20c45b6ad943c18539a429df682add200000000000000000000",
      "0000000000000000000000000000000000000000000a64657363000000fc00000030637072740000012c00000050777470740000017c00",
      "000014626b707400000190000000147258595a000001a4000000146758595a000001b8000000146258595a000001cc0000001472545243",
      "000001e00000001062545243000001e00000001067545243000001e0000000106d6c756300000000000000010000000c656e5553000000",
      "140000001c00430047002000430061006c00200052004700426d6c756300000000000000010000000c656e5553000000340000001c0043",
      "006f00700079007200690067006800740020004100700070006c006500200049006e0063002e002c0020003200300031003558595a2000",
      "0000000000fcac0000fb640000f95858595a200000000000000000000000000000000058595a200000000000013e4d00000000ffffed1a",
      "58595a2000000000ffff709f00010000ffffaa3558595a200000000000003d9d000000000001549b706172610000000000000000000233",
      "33",
    ].joined()
    var data = Data(capacity: hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
      data.append(byte)
      index = next
    }
    return CGColorSpace(iccData: data as CFData)
  }()

  /// The stops as SwiftUI hands them to its `GradientLayer`: the four colors with a midpoint between each two, at
  /// sixths (read). Setting the layer's `colorSpace` would blend them in `blendSpace` (0 px off),
  /// but that key isn't public: so each sixth is blended here in `blendSpace`, 64 steps, and handed over in extended
  /// sRGB (1200 x 704 against the reference capture: 326,203 of 844,800 px off, max 3; the Core Graphics picture
  /// before this was 712,138 off, max 4).
  static let stops: (colors: [CGColor], locations: [NSNumber]) = {
    let seven: [[CGFloat]] = [[0.12, 0.44, 0.85], [0.5726441144943237, 0.5985468029975891, 0.6267468929290771], [0.95, 0.69, 0.20],
                              [0.6507670283317566, 0.7116086483001709, 0.35741400718688965], [0.17, 0.71, 0.45],
                              [0.6808289885520935, 0.5364578366279602, 0.32505324482917786], [0.91, 0.25, 0.18]]
    guard let ext = CGColorSpace(name: CGColorSpace.extendedSRGB) else { return ([], []) }
    let steps = 64
    let color = { (c: [CGFloat]) in CGColor(colorSpace: ext, components: c + [1]) ?? CGColor(gray: 0, alpha: 1) }
    guard let blend = blendSpace else {
      return (seven.map(color), (0..<seven.count).map { NSNumber(value: Double($0) / Double(seven.count - 1)) })
    }
    let inBlend = seven.map { color($0).converted(to: blend, intent: .defaultIntent, options: nil)?.components ?? $0 + [1] }
    var colors: [CGColor] = [], locations: [NSNumber] = []
    for segment in 0..<(seven.count - 1) {
      for step in (segment == 0 ? 0 : 1)...steps {
        let t = CGFloat(step) / CGFloat(steps), a = inBlend[segment], b = inBlend[segment + 1]
        let mixed = CGColor(colorSpace: blend, components: (0..<3).map { a[$0] + (b[$0] - a[$0]) * t } + [1])
        colors.append(mixed?.converted(to: ext, intent: .defaultIntent, options: nil) ?? color(seven[segment]))
        locations.append(NSNumber(value: Double((CGFloat(segment) + t) / CGFloat(seven.count - 1))))
      }
    }
    return (colors, locations)
  }()
}
