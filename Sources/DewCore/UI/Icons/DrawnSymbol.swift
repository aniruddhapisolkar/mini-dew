import CoreGraphics
import Foundation

/// A symbol drawn for the person: a small SVG in a fixed subset that Dew's own
/// code turns into one outline in SF Symbols' units, so it is drawn, tinted, sized and placed as the SF Symbols beside
/// it are (`SymbolImages.drawn`). Dew Agent draws one when no SF Symbol fits; a command's icon names it as `custom:<id>`.
/// Kept per account and synced as a live-sync record of its own (`symbol`), source only: every Mac parses it again with
/// the same checks (`DrawnSymbolSVG`), so a record that comes in is as untrusted as a fresh one.
public struct DrawnSymbol: Identifiable, Hashable, Sendable {
  public var id: UUID
  /// What it shows, for the card and lists ("Teapot"). One line, at most 60 characters.
  public var name: String
  /// The SVG as drawn (`DrawnSymbolSVG`).
  public var svg: String
  /// The source's format: 1 is `DrawnSymbolSVG`'s. A newer one is kept as it is and not drawn here.
  public var format: Int
  /// Who drew it: Dew Agent (`agentMaker`), "you" or "agent" (an outside agent through `dew symbol`, never its name: the field stays
  /// readable on a sealed account). Anything else is kept as "agent" (`maker`).
  public var by: String

  /// Dew Agent as `by` says it (since sync format 2; before, its earlier id, `EarlierNames.agentID`, which reads as this).
  public static let agentMaker = "dewAgent"
  /// Who can have drawn one.
  public static let makers: Set<String> = [agentMaker, "you", "agent"]
  /// `by` as it's kept: one of `makers` (Dew Agent's earlier id as `agentMaker`), else "agent".
  public static func maker(_ by: String) -> String {
    if makers.contains(by) { return by }
    return EarlierNames.matches(by, EarlierNames.agentID) ? agentMaker : "agent"
  }
  public var createdAt: Date

  public static let currentFormat = 1
  public static let maxName = 60

  public init(id: UUID = UUID(), name: String, svg: String, format: Int = DrawnSymbol.currentFormat, by: String = DrawnSymbol.agentMaker,
              createdAt: Date = Date()) {
    self.id = id
    self.name = name
    self.svg = svg
    self.format = format
    self.by = Self.maker(by)
    self.createdAt = Date(timeIntervalSince1970: (createdAt.timeIntervalSince1970 * 1000).rounded() / 1000)
  }

  /// Whether this Dew can draw it: a format it knows, and a source that passes the checks.
  public var isDrawable: Bool { format == Self.currentFormat && (try? DrawnSymbolSVG.parse(svg)) != nil }

  /// The id of a lowercase UUID string, the form a command icon names (`custom:<id>`); nil for anything else.
  public static func id(from text: String) -> UUID? {
    guard text.count == 36, text == text.lowercased() else { return nil }
    return UUID(uuidString: text)
  }

  /// `id` as a command icon names it.
  public static func text(for id: UUID) -> String { id.uuidString.lowercased() }

  /// A name as kept: one line, at most 60 characters, nothing invisible; "Icon" when nothing is left.
  public static func cleanName(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      if scalar.properties.isWhitespace { scalars.append(" ") }
      else if scalar.properties.generalCategory != .control, scalar.properties.generalCategory != .format { scalars.append(scalar) }
    }
    let one = String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let cut = String(one.prefix(maxName))
    return cut.isEmpty ? "Icon" : cut
  }
}

/// Stroke widths by weight, in the outline's units (100 = the point size): a written stroke-width w is drawn at
/// w × width(weight) / 8.74, so 8.74 is a main line at any weight.
public enum DrawnSymbolWeight {
  /// SF Symbols' `minus` bar at 100 pt: regular to heavy from SF Symbols' own outlines, the
  /// others from AppKit's raster scaled to it (measured 30 Nov 2026, macOS 26.7.2). By `NSFont.Weight`'s raw value.
  static let table: [(weight: CGFloat, width: CGFloat)] = [
    (-0.8, 2.78), (-0.6, 3.71), (-0.4, 6.24), (0, 8.74), (0.23, 10.95), (0.3, 12.62), (0.4, 14.82), (0.56, 18.01), (0.62, 20.06),
  ]

  /// A main line's width at `weight` (`NSFont.Weight.rawValue`), between the table's weights by straight line.
  public static func strokeWidth(_ weight: CGFloat) -> CGFloat {
    guard let first = table.first, let last = table.last else { return 8.74 }
    if weight <= first.weight { return first.width }
    if weight >= last.weight { return last.width }
    for (a, b) in zip(table, table.dropFirst()) where weight <= b.weight {
      let t = (weight - a.weight) / (b.weight - a.weight)
      return a.width + (b.width - a.width) * t
    }
    return last.width
  }

  /// The width the SVG's own numbers are written at: regular.
  public static let written: CGFloat = 8.74
}

/// What's wrong with a drawn symbol's SVG, worded for whoever wrote it (a model reads it and draws again).
public struct DrawnSymbolProblem: Error, Equatable, Sendable, CustomStringConvertible {
  public var description: String
  public init(_ description: String) { self.description = description }
}

/// One outline from a drawn symbol's source at one weight: black paints and white erases, in the order written.
public enum DrawnSymbolOutline {
  /// About where the outline at `weight` lies, from the parts' own boxes with their strokes' half widths, without
  /// stroking or joining anything: what a drawn icon's slot is sized to while its outline is made off the main thread
  /// (`IconGlyph`). Within a unit or so of the outline's box (a miter or an erased edge can differ). Nil when the source
  /// doesn't parse.
  public static func estimatedBox(_ svg: String, weight: CGFloat = 0) -> CGRect? {
    guard let parts = try? DrawnSymbolSVG.parse(svg) else { return nil }
    let scale = DrawnSymbolWeight.strokeWidth(weight) / DrawnSymbolWeight.written
    var box = CGRect.null
    for part in parts where !part.erase {
      switch part.paint {
      case .fill: box = box.union(part.path.boundingBoxOfPath)
      case .stroke(let width, _, _):
        let half = width * scale / 2
        box = box.union(part.path.boundingBoxOfPath.insetBy(dx: -half, dy: -half))
      }
    }
    let canvas = CGRect(x: 0, y: 0, width: DrawnSymbolSVG.canvas, height: DrawnSymbolSVG.canvas).insetBy(dx: -5, dy: -5)
    return box.isNull ? nil : box.intersection(canvas)
  }

  /// The outline (y down, the 120-unit canvas: 100 units = the point size) at `weight` (`NSFont.Weight.rawValue`).
  public static func make(_ svg: String, weight: CGFloat = 0) throws(DrawnSymbolProblem) -> CGPath {
    try make(DrawnSymbolSVG.parse(svg), weight: weight)
  }

  public static func make(_ parts: [DrawnSymbolSVG.Part], weight: CGFloat = 0) throws(DrawnSymbolProblem) -> CGPath {
    let scale = DrawnSymbolWeight.strokeWidth(weight) / DrawnSymbolWeight.written
    var ink: CGPath?
    for part in parts {
      let shape: CGPath
      switch part.paint {
      case .fill(let evenOdd):
        shape = part.path.normalized(using: evenOdd ? .evenOdd : .winding)
      case .stroke(let width, let cap, let join):
        shape = part.path.copy(strokingWithWidth: width * scale, lineCap: cap, lineJoin: join, miterLimit: 4)
      }
      if part.erase {
        if let current = ink { ink = current.subtracting(shape) }
      } else {
        ink = ink.map { $0.union(shape) } ?? shape.normalized()
      }
    }
    guard var ink else { throw DrawnSymbolProblem("draws nothing: paint with black") }
    // Its strokes included: inside the 120 box at regular (what keeping it checks), and clipped just past it at any other
    // weight (black's lines are 2.3 times regular's), so a 16 pt icon is never wider than about 21 points. A lighter
    // weight's thinner lines aren't the check: a drawing refused at regular mustn't pass there.
    let box = CGRect(x: 0, y: 0, width: DrawnSymbolSVG.canvas, height: DrawnSymbolSVG.canvas)
    if weight == 0 {
      guard box.insetBy(dx: -0.01, dy: -0.01).contains(ink.boundingBoxOfPath) else {
        throw DrawnSymbolProblem("goes outside the 120 × 120 box with its strokes: keep every line, with its width, inside 5 to 115")
      }
    } else if !box.insetBy(dx: -5, dy: -5).contains(ink.boundingBoxOfPath) {
      ink = ink.intersection(CGPath(rect: box.insetBy(dx: -5, dy: -5), transform: nil))
    }
    let inked = ink.boundingBoxOfPath
    guard !inked.isNull, inked.width >= 10 || inked.height >= 10, inked.width > 0.5, inked.height > 0.5 else {
      throw DrawnSymbolProblem("draws almost nothing: the drawing must be at least 10 units across")
    }
    return ink
  }
}
