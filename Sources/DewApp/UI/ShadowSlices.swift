import CoreGraphics
import Foundation

/// SwiftUI's card-shadow slices (`CardLevitationShadow.slice`: `ImageRenderer` over `Cast`), made ahead of time through
/// public API and carried as a table per macOS major,
/// `CardShadowSlices-<major>.txt`. RenderBox draws the slice on the GPU; the app's Metal port of its blur
/// (`BlurMetal`) comes within a level of alpha but not exact (the contact layer's continuous corner, the lift's
/// scaled layer), and those levels showed at every card's corners. The table holds SwiftUI's own bytes, so the public
/// route reads it first and blurs on its own only for a slice it doesn't carry (another radius, scale or macOS).
///
/// The bytes are the GPU's: the table is made on the Macs the app is checked on (one on macOS 26, one on 27).
enum ShadowSlices {
  /// The running macOS major's table, if the app carries one.
  static let tableName: String? = {
    let name = "CardShadowSlices-\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)"
    return Bundle.main.url(forResource: name, withExtension: "txt") == nil ? nil : name
  }()

  private struct Key: Hashable {
    var radius: Int
    var continuous: Bool
    var dark: Bool
    var scale: Int
  }

  /// Each slice's size and packed alpha, read the first time a card's shadow is drawn.
  private static let entries: [Key: (width: Int, height: Int, packed: Substring)] = {
    guard let tableName, let url = Bundle.main.url(forResource: tableName, withExtension: "txt"),
          let text = try? String(contentsOf: url, encoding: .utf8),
          text.split(separator: "\n").contains("# layers: lift") else { return [:] }
    var out: [Key: (width: Int, height: Int, packed: Substring)] = [:]
    for line in text.split(separator: "\n") where !line.hasPrefix("#") {
      let f = line.split(separator: "\t")
      guard f.count == 7, let radius = Int(f[0]), let scale = Int(f[3]), let width = Int(f[4]), let height = Int(f[5]) else { continue }
      out[Key(radius: radius, continuous: f[1] == "continuous", dark: f[2] == "dark", scale: scale)] = (width, height, f[6])
    }
    return out
  }()

  /// The cards' levitation layer (`CardLevitationShadow.lift`; no contact line, design rule G2), light
  /// and dark: a request for other layers isn't the table's slice. A table made before (lift and contact) says so in
  /// its header (no `# layers: lift` line) and isn't read.
  private static let light: [(alpha: Double, blur: CGFloat, y: CGFloat)] = [(0.07, 6, 3)]
  private static let darkLayers: [(alpha: Double, blur: CGFloat, y: CGFloat)] = [(0.22, 6, 3)]

  /// The table's slice for this request, if it is one (the levitation layers on `CardLevitationShadow.slice`'s canvas:
  /// the card `2 × (radius + 21) + 2` square, padded by the reach of 21) and the table carries it; else nil.
  static func alpha(canvas: CGSize, card: CGRect, cornerRadius: CGFloat, continuous: Bool,
                    layers: [(alpha: Double, blur: CGFloat, y: CGFloat)], scale: CGFloat) -> (alpha: [UInt8], width: Int, height: Int)? {
    func same(_ a: [(alpha: Double, blur: CGFloat, y: CGFloat)]) -> Bool {
      a.count == layers.count && zip(a, layers).allSatisfy { $0.alpha == $1.alpha && $0.blur == $1.blur && $0.y == $1.y }
    }
    let dark: Bool
    if same(light) { dark = false } else if same(darkLayers) { dark = true } else { return nil }
    let reach: CGFloat = 21
    let side = 2 * (cornerRadius + reach) + 2
    guard cornerRadius == cornerRadius.rounded(), scale == scale.rounded(),
          card == CGRect(x: reach, y: reach, width: side, height: side),
          canvas == CGSize(width: side + 2 * reach, height: side + 2 * reach) else { return nil }
    let entry = entries[Key(radius: Int(cornerRadius), continuous: continuous, dark: dark, scale: Int(scale))]
    guard let entry, entry.width == Int((canvas.width * scale).rounded()), entry.height == Int((canvas.height * scale).rounded()),
          let packed = Data(base64Encoded: String(entry.packed)),
          let raw = try? (packed as NSData).decompressed(using: .zlib) as Data,
          raw.count == entry.width * entry.height else { return nil }
    return ([UInt8](raw), entry.width, entry.height)
  }

  /// The table and how many slices it holds, for the launch line's log.
  static var note: String { "\(tableName.map { "\($0).txt" } ?? "none for this macOS"), \(entries.count) slices" }
}
