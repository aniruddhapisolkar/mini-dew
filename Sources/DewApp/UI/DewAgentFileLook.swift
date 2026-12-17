import AppKit
import DewCore

/// How a file the person gave Dew Agent looks, in its chip over the field (`DewAgentChip`'s file form) and in its
/// question's bubble (`PersonBubbleLine`): a PDF's first page, else its kind's symbol in the secondary color on a plate of
/// primary 6 %.
@MainActor
enum DewAgentFileLook {
  /// A thumbnail (a JPEG) as an image.
  static func image(_ jpeg: Data) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
  }

  /// The tile's layers for a file: its first page filling the tile, or the plate and the kind's symbol (`pointSize`)
  /// centered on it. Laid out by `layout`.
  @MainActor
  final class Tile {
    let plate = StillLayer()
    let page = StillLayer()
    let glyph = StillLayer()
    private let name: String?
    private let pointSize: CGFloat

    /// `thumbnail` (a JPEG) filling the tile, else `symbol` on the plate: a report's picture or recording
    /// (`ReportMediaStrip`) takes the same tile.
    init(thumbnail: Data?, symbol: String, pointSize: CGFloat) {
      self.pointSize = pointSize
      if let thumbnail, let picture = DewAgentFileLook.image(thumbnail) {
        page.contents = picture
        name = nil
      } else {
        name = symbol
      }
      page.contentsGravity = .resizeAspectFill
      for layer in [plate, page] {
        layer.masksToBounds = true
        layer.cornerCurve = .continuous
      }
    }

    var layers: [CALayer] { [plate, page, glyph] }

    func layout(_ rect: CGRect, radius: CGFloat, appearance: NSAppearance, scale: CGFloat) {
      plate.frame = rect
      plate.cornerRadius = radius
      page.frame = rect
      page.cornerRadius = radius
      page.isHidden = name != nil
      // A page on white, as paper; a symbol on a plate of primary 6 %.
      plate.backgroundColor = (name == nil ? NSColor.white : NSColor.labelColor.opacity(0.06)).cgColor(in: appearance)
      glyph.isHidden = name == nil
      guard let name, let image = SymbolImages.image(name, pointSize: pointSize, color: .secondaryLabelColor, appearance: appearance,
                                                    scale: scale) else { return }
      image.apply(to: glyph)
      glyph.bounds = CGRect(origin: .zero, size: image.size)
      glyph.position = CGPoint(x: rect.midX, y: rect.midY)
    }
  }
}
