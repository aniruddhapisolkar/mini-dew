import CoreGraphics
import Foundation

/// What a drawing still gets wrong as an SF Symbol, measured, in words the drawer acts on (`dew symbol draw`'s notes). A
/// drawer tends to stop early and judge its own drawing kindly, so the notes say what was measured: the size beside SF
/// Symbols, the center, how many separate parts, and gaps that close at 16 points or at a heavier weight. Uses only
/// CoreGraphics.
public enum DrawnSymbolReview {
  /// SF Symbols' longer side at regular, in the canvas's units: circle 99.6, square 89.9, magnifyingglass 96, star 110.
  public static let sizes: ClosedRange<CGFloat> = 85...112
  public static let maxOffCenter: CGFloat = 5
  public static let maxParts = 6
  /// A gap under this (units) closes at 16 points: about a point.
  public static let minGap: CGFloat = 6

  /// The notes for `svg` drawn at regular, with `heavier` (`NSFont.Weight.rawValue`) the heaviest weight its place uses;
  /// empty when nothing is off. Nil when it doesn't draw at all (the parse's problem says why).
  public static func notes(_ svg: String, heavier: CGFloat = 0.3) -> [String]? {
    guard let parts = try? DrawnSymbolSVG.parse(svg), let regular = try? DrawnSymbolOutline.make(parts, weight: 0) else { return nil }
    var out: [String] = []
    let box = regular.boundingBoxOfPath
    let longer = max(box.width, box.height)
    if longer < sizes.lowerBound {
      out.append("It's small beside SF Symbols: \(Int(longer.rounded())) units on its longer side; most are 90 to 105.")
    } else if longer > sizes.upperBound {
      out.append("It's large beside SF Symbols: \(Int(longer.rounded())) units on its longer side; most are 90 to 105.")
    }
    let dx = box.midX - DrawnSymbolSVG.canvas / 2, dy = box.midY - DrawnSymbolSVG.canvas / 2
    if abs(dx) > maxOffCenter || abs(dy) > maxOffCenter {
      out.append("It sits off center: its middle is at \(Int(box.midX.rounded())),\(Int(box.midY.rounded())). Center it on 60,60.")
    }
    let ink = Grid(regular)
    let pieces = ink.components()
    if pieces > maxParts {
      out.append("It has \(pieces) separate parts: at 16 points keep to 5 or fewer.")
    }
    let holes = ink.holes()
    if Grid(regular, grow: minGap / 2).holes() < holes {
      out.append("A gap under \(Int(minGap)) units closes at 16 points: open it to at least 8.")
    } else if heavier > 0, let heavy = try? DrawnSymbolOutline.make(parts, weight: heavier), Grid(heavy).holes() < holes {
      out.append("A gap closes at a heavier weight: open the tightest gap a little.")
    }
    return out
  }

  /// The ink on a grid of 2 cells a unit over −10…130 (no antialiasing): what's ink, and how it hangs together.
  struct Grid {
    static let side = 280
    var cells: [Bool]

    init(_ path: CGPath, grow: CGFloat = 0) {
      let n = Self.side
      var bytes = [UInt8](repeating: 0, count: n * n)
      bytes.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(data: raw.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
        ctx.setShouldAntialias(false)
        ctx.scaleBy(x: 2, y: 2)
        ctx.translateBy(x: 10, y: 10)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.addPath(path)
        ctx.fillPath()
        if grow > 0 {
          ctx.setStrokeColor(gray: 1, alpha: 1)
          ctx.setLineWidth(grow * 2)
          ctx.setLineJoin(.round)
          ctx.addPath(path)
          ctx.strokePath()
        }
      }
      cells = bytes.map { $0 > 127 }
    }

    /// Separate pieces of ink (4-neighbor).
    func components() -> Int { count(where: { $0 }, skipBorder: false) }

    /// Pieces of background the ink closes in (not reaching the grid's edge).
    func holes() -> Int { count(where: { !$0 }, skipBorder: true) }

    private func count(where wanted: (Bool) -> Bool, skipBorder: Bool) -> Int {
      let n = Self.side
      var seen = [Bool](repeating: false, count: n * n)
      var total = 0
      var stack: [Int] = []
      for start in 0..<(n * n) where !seen[start] && wanted(cells[start]) {
        var touchesEdge = false
        var size = 0
        seen[start] = true
        stack.append(start)
        while let i = stack.popLast() {
          size += 1
          let x = i % n, y = i / n
          if x == 0 || y == 0 || x == n - 1 || y == n - 1 { touchesEdge = true }
          for j in [x > 0 ? i - 1 : -1, x < n - 1 ? i + 1 : -1, y > 0 ? i - n : -1, y < n - 1 ? i + n : -1]
          where j >= 0 && !seen[j] && wanted(cells[j]) {
            seen[j] = true
            stack.append(j)
          }
        }
        // Specks under a cell square are antialiasing's, not parts or holes.
        if size >= 4, !(skipBorder && touchesEdge) { total += 1 }
      }
      return total
    }
  }
}
