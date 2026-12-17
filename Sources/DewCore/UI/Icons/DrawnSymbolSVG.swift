import CoreGraphics
import Foundation

/// The SVG subset a drawn symbol is written in (`DrawnSymbol`), read by Dew's own code only. Model-written, so untrusted:
/// it never reaches NSImage, WebKit, Core SVG or Quick Look. Foundation's `XMLParser` reads it with external entities
/// off, after a check that refuses doctypes, entities, processing instructions and links outright.
///
/// - `<svg viewBox="0 0 120 120">`, y down; 100 units are the point size.
/// - Elements: svg, g, path, circle, ellipse, rect, line, polyline, polygon. Attributes: their geometry, fill, stroke,
///   stroke-width, stroke-linecap, stroke-linejoin, fill-rule, transform (translate, scale, rotate, matrix), and on svg
///   viewBox, xmlns, width, height. Nothing else.
/// - Colors: black (`black`, `#000`, `#000000`, `currentColor`) paints, white (`white`, `#fff`, `#ffffff`) erases,
///   `none` draws nothing. Fill defaults to black, stroke to none, as in SVG.
/// - A stroke's width is written at regular weight and drawn at the weight in use (`DrawnSymbolWeight`); its ends and
///   corners are round unless it says otherwise.
/// - At most 8 KB, 64 elements, 60 lines and curves, 8 levels deep; numbers finite and within ±1,000; a stroke at most
///   16 wide; every part inside −10 to 130 once placed, and the drawing with its strokes inside the 120 box. Outlining and
///   stroking costs by how often curves cross: 532 drawings from the 2026-11-30 eval used 15 at the median and 39 at most,
///   and 60 crossing curves stroked at black take about 0.45 s (the review's 432 took 4 s). The catalog outlines off the
///   main thread anyway (`DrawnSymbolCatalog`).
public enum DrawnSymbolSVG {
  public static let canvas: CGFloat = 120
  public static let maxBytes = 8_000
  public static let maxElements = 64
  /// Lines and curves in all (an arc counts its quarter-turns, a circle 4).
  public static let maxSegments = 60
  static let tooManySegments = "has more than 60 lines and curves: an icon needs far fewer (most have 15 to 30)"
  public static let maxStrokeWidth: CGFloat = 16
  public static let maxDepth = 8
  public static let maxNumber: Double = 1_000
  /// Where a placed part may reach.
  public static let bounds = CGRect(x: -10, y: -10, width: 140, height: 140)

  public struct Part: @unchecked Sendable {
    public enum Paint: Equatable, Sendable {
      case fill(evenOdd: Bool)
      /// The width as written (regular weight).
      case stroke(width: CGFloat, cap: CGLineCap, join: CGLineJoin)
    }
    /// Placed on the canvas (its transforms applied).
    public var path: CGPath
    public var paint: Paint
    /// White: it takes away what's under it.
    public var erase: Bool
  }

  static let elements: Set<String> = ["svg", "g", "path", "circle", "ellipse", "rect", "line", "polyline", "polygon"]
  static let paintAttributes: Set<String> = ["fill", "stroke", "stroke-width", "stroke-linecap", "stroke-linejoin", "fill-rule", "transform"]
  static let geometry: [String: Set<String>] = [
    "svg": ["viewBox", "xmlns", "width", "height"],
    "g": [],
    "path": ["d"],
    "circle": ["cx", "cy", "r"],
    "ellipse": ["cx", "cy", "rx", "ry"],
    "rect": ["x", "y", "width", "height", "rx", "ry"],
    "line": ["x1", "y1", "x2", "y2"],
    "polyline": ["points"],
    "polygon": ["points"],
  ]

  /// The parts in drawing order, or what's wrong.
  public static func parse(_ text: String) throws(DrawnSymbolProblem) -> [Part] {
    guard text.utf8.count <= maxBytes else { throw DrawnSymbolProblem("is over \(maxBytes) bytes") }
    let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    // An XML declaration at the very start is fine; nothing else that starts with <! or <?.
    let afterDeclaration = body.hasPrefix("<?xml") ? String(body[(body.range(of: "?>")?.upperBound ?? body.endIndex)...]) : body
    if afterDeclaration.contains("<!") || afterDeclaration.contains("<?") {
      throw DrawnSymbolProblem("has a doctype, comment or instruction: write only the svg and its shapes")
    }
    if body.contains("&") { throw DrawnSymbolProblem("has an entity (&): write plain numbers and names") }
    let lowered = body.lowercased()
    for word in ["href", "javascript", "url(", "<script", "<style", "<image", "<foreignobject", "<use", "<text"] where lowered.contains(word) {
      throw DrawnSymbolProblem("has \(word), which isn't taken: only svg, g, path, circle, ellipse, rect, line, polyline, polygon")
    }
    let reader = Reader()
    let parser = XMLParser(data: Data(body.utf8))
    parser.shouldResolveExternalEntities = false
    parser.shouldProcessNamespaces = false
    parser.shouldReportNamespacePrefixes = false
    parser.delegate = reader
    let ok = parser.parse()
    if let problem = reader.problem { throw problem }
    guard ok else { throw DrawnSymbolProblem("isn't well-formed SVG") }
    guard reader.sawSVG else { throw DrawnSymbolProblem("has no <svg viewBox=\"0 0 120 120\"> around it") }
    guard reader.parts.contains(where: { !$0.erase }) else { throw DrawnSymbolProblem("draws nothing: paint with black") }
    return reader.parts
  }

  // MARK: Reading

  private final class Reader: NSObject, XMLParserDelegate {
    struct Style {
      var transform = CGAffineTransform.identity
      var fill: String?
      var stroke: String?
      var strokeWidth: CGFloat?
      var cap: String?
      var join: String?
      var fillRule: String?
    }

    var parts: [Part] = []
    var problem: DrawnSymbolProblem?
    var elements = 0
    var segments = 0
    var sawSVG = false
    var stack: [Style] = [Style()]

    func fail(_ text: String, _ parser: XMLParser) {
      if problem == nil { problem = DrawnSymbolProblem(text) }
      parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes a: [String: String]) {
      guard problem == nil else { return }
      elements += 1
      guard elements <= maxElements else { return fail("has more than \(maxElements) elements", parser) }
      guard stack.count <= maxDepth else { return fail("nests deeper than \(maxDepth) levels", parser) }
      guard let own = geometry[name] else {
        return fail("<\(name)> isn't drawn: only svg, g, path, circle, ellipse, rect, line, polyline, polygon", parser)
      }
      if name == "svg" {
        guard !sawSVG, stack.count == 1 else { return fail("has an svg inside the svg", parser) }
        sawSVG = true
        if let box = a["viewBox"] {
          let n = box.split(whereSeparator: { $0 == " " || $0 == "," }).map { Double($0) }
          guard n == [0, 0, 120, 120] else { return fail("viewBox is \"0 0 120 120\"", parser) }
        }
        if let ns = a["xmlns"], ns != "http://www.w3.org/2000/svg" { return fail("xmlns is the SVG one or left out", parser) }
      } else if !sawSVG {
        return fail("starts with <svg viewBox=\"0 0 120 120\">", parser)
      }
      for key in a.keys where !own.contains(key) && !paintAttributes.contains(key) {
        return fail("\(name) has \(key), which isn't taken", parser)
      }
      var style = stack[stack.count - 1]
      if let t = a["transform"] {
        guard let m = DrawnSymbolSVG.transform(t) else {
          return fail("transform \"\(t.prefix(40))\" isn't taken: use translate, scale, rotate or matrix", parser)
        }
        style.transform = m.concatenating(style.transform)
      }
      if let v = a["fill"] { style.fill = v }
      if let v = a["stroke"] { style.stroke = v }
      if let v = a["stroke-width"] {
        guard let w = DrawnSymbolSVG.number(v), w > 0, w <= DrawnSymbolSVG.maxStrokeWidth else {
          return fail("stroke-width is a number from 0 to 16: 8.5 for a main line", parser)
        }
        style.strokeWidth = w
      }
      if let v = a["stroke-linecap"] {
        guard ["round", "butt", "square"].contains(v) else { return fail("stroke-linecap is round, butt or square", parser) }
        style.cap = v
      }
      if let v = a["stroke-linejoin"] {
        guard ["round", "miter", "bevel"].contains(v) else { return fail("stroke-linejoin is round, miter or bevel", parser) }
        style.join = v
      }
      if let v = a["fill-rule"] {
        guard ["nonzero", "evenodd"].contains(v) else { return fail("fill-rule is nonzero or evenodd", parser) }
        style.fillRule = v
      }
      stack.append(style)
      guard name != "svg", name != "g" else { return }
      do {
        try add(name, a, style)
      } catch {
        fail(error.description, parser)
      }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
      if stack.count > 1 { stack.removeLast() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { fail("has text in it: draw shapes only", parser) }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { fail("has a CDATA section", parser) }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: any Error) {
      if problem == nil { problem = DrawnSymbolProblem("isn't well-formed SVG (line \(parser.lineNumber))") }
    }

    /// Black, white or none; nil for a color that's none of them.
    enum Ink { case paint, erase, none }
    func ink(_ value: String?, default fallback: Ink) -> Ink? {
      guard let v = value?.trimmingCharacters(in: .whitespaces).lowercased() else { return fallback }
      switch v {
      case "black", "#000", "#000000", "currentcolor": return .paint
      case "white", "#fff", "#ffffff": return .erase
      case "none": return Ink.none
      default: return nil
      }
    }

    func add(_ name: String, _ a: [String: String], _ style: Style) throws(DrawnSymbolProblem) {
      func num(_ key: String) throws(DrawnSymbolProblem) -> CGFloat? {
        guard let text = a[key] else { return nil }
        guard let v = DrawnSymbolSVG.number(text) else { throw DrawnSymbolProblem("\(name) \(key) isn't a number") }
        return v
      }
      func need(_ key: String) throws(DrawnSymbolProblem) -> CGFloat {
        guard let v = try num(key) else { throw DrawnSymbolProblem("\(name) needs \(key)") }
        return v
      }
      let path = CGMutablePath()
      switch name {
      case "path":
        guard let d = a["d"] else { throw DrawnSymbolProblem("path needs d") }
        segments += try DrawnSymbolPathData.append(d, to: path, budget: maxSegments - segments)
      case "circle":
        let r = try need("r")
        guard r > 0 else { throw DrawnSymbolProblem("circle r is above 0") }
        let cx = try need("cx"), cy = try need("cy")
        path.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
      case "ellipse":
        let rx = try need("rx"), ry = try need("ry")
        guard rx > 0, ry > 0 else { throw DrawnSymbolProblem("ellipse rx and ry are above 0") }
        let cx = try need("cx"), cy = try need("cy")
        path.addEllipse(in: CGRect(x: cx - rx, y: cy - ry, width: 2 * rx, height: 2 * ry))
      case "rect":
        let w = try need("width"), h = try need("height")
        guard w > 0, h > 0 else { throw DrawnSymbolProblem("rect width and height are above 0") }
        let x = try num("x"), y = try num("y"), rxText = try num("rx"), ryText = try num("ry")
        let r = CGRect(x: x ?? 0, y: y ?? 0, width: w, height: h)
        let rx = min(max(rxText ?? ryText ?? 0, 0), w / 2), ry = min(max(ryText ?? rxText ?? 0, 0), h / 2)
        if rx > 0, ry > 0 { path.addRoundedRect(in: r, cornerWidth: rx, cornerHeight: ry) } else { path.addRect(r) }
      case "line":
        path.move(to: CGPoint(x: try need("x1"), y: try need("y1")))
        path.addLine(to: CGPoint(x: try need("x2"), y: try need("y2")))
      default: // polyline, polygon
        let fields = (a["points"] ?? "").split(whereSeparator: { $0 == " " || $0 == "," || $0.isNewline || $0 == "\t" })
        let n = fields.compactMap { DrawnSymbolSVG.number(String($0)) }
        guard n.count == fields.count, n.count >= 4, n.count % 2 == 0 else { throw DrawnSymbolProblem("\(name) needs points as x,y pairs") }
        path.move(to: CGPoint(x: n[0], y: n[1]))
        for i in stride(from: 2, to: n.count, by: 2) { path.addLine(to: CGPoint(x: n[i], y: n[i + 1])) }
        if name == "polygon" { path.closeSubpath() }
        segments += n.count / 2
      }
      if name != "path" { segments += name == "rect" ? 8 : name == "line" ? 1 : 4 }
      guard segments <= maxSegments else { throw DrawnSymbolProblem(DrawnSymbolSVG.tooManySegments) }
      var t = style.transform
      guard !path.isEmpty, let placed = path.copy(using: &t) else { return }
      let box = placed.boundingBoxOfPath
      guard !box.isNull, bounds.contains(box) else {
        throw DrawnSymbolProblem("\(name) goes outside the 120 × 120 box (it may reach 10 units past an edge, no further)")
      }
      guard let fill = ink(style.fill, default: .paint) else { throw DrawnSymbolProblem("fill is black, white or none") }
      guard let stroke = ink(style.stroke, default: .none) else { throw DrawnSymbolProblem("stroke is black, white or none") }
      // An open line has nothing to fill (SVG fills it as if closed; a symbol's lines would come out as wedges).
      if fill != .none, name != "line", name != "polyline" {
        parts.append(Part(path: placed, paint: .fill(evenOdd: style.fillRule == "evenodd"), erase: fill == .erase))
      }
      if stroke != .none {
        // A stroke's width scales with the element's transform (its average scale), as SVG draws it.
        let k = sqrt(abs(style.transform.a * style.transform.d - style.transform.b * style.transform.c))
        let cap: CGLineCap = style.cap == "butt" ? .butt : style.cap == "square" ? .square : .round
        let join: CGLineJoin = style.join == "miter" ? .miter : style.join == "bevel" ? .bevel : .round
        let width = (style.strokeWidth ?? DrawnSymbolWeight.written) * (k > 0 ? k : 1)
        parts.append(Part(path: placed, paint: .stroke(width: min(width, DrawnSymbolSVG.maxStrokeWidth * 2), cap: cap, join: join),
                          erase: stroke == .erase))
      }
    }
  }

  // MARK: Numbers and transforms

  /// A plain number within ±1,000 ("12", "-3.5", "1e2"); nil for anything else (NaN, infinity, units, percentages).
  static func number(_ text: String) -> CGFloat? {
    let t = text.trimmingCharacters(in: .whitespaces)
    guard !t.isEmpty, t.count <= 24, t.allSatisfy({ $0.isASCII && ($0.isNumber || "+-.eE".contains($0)) }),
          let v = Double(t), v.isFinite, abs(v) <= maxNumber else { return nil }
    return CGFloat(v)
  }

  /// `translate`, `scale`, `rotate` and `matrix`, in the order written (the first outermost, as SVG has it); nil for
  /// anything else or a degenerate one.
  static func transform(_ text: String) -> CGAffineTransform? {
    var t = CGAffineTransform.identity
    let scanner = Scanner(string: text)
    scanner.charactersToBeSkipped = CharacterSet(charactersIn: " ,\n\t")
    var count = 0
    while !scanner.isAtEnd {
      count += 1
      guard count <= 8, let name = scanner.scanCharacters(from: .letters), scanner.scanString("(") != nil else { return nil }
      var n: [CGFloat] = []
      while let v = scanner.scanDouble() {
        guard v.isFinite, abs(v) <= maxNumber, n.count < 6 else { return nil }
        n.append(CGFloat(v))
      }
      guard scanner.scanString(")") != nil else { return nil }
      let m: CGAffineTransform
      switch (name, n.count) {
      case ("translate", 1): m = CGAffineTransform(translationX: n[0], y: 0)
      case ("translate", 2): m = CGAffineTransform(translationX: n[0], y: n[1])
      case ("scale", 1): m = CGAffineTransform(scaleX: n[0], y: n[0])
      case ("scale", 2): m = CGAffineTransform(scaleX: n[0], y: n[1])
      case ("rotate", 1): m = CGAffineTransform(rotationAngle: n[0] * .pi / 180)
      case ("rotate", 3):
        m = CGAffineTransform(translationX: n[1], y: n[2]).rotated(by: n[0] * .pi / 180).translatedBy(x: -n[1], y: -n[2])
      case ("matrix", 6): m = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5])
      default: return nil
      }
      // Each later one applies inside the earlier ones.
      t = m.concatenating(t)
    }
    let det = t.a * t.d - t.b * t.c
    guard count > 0, abs(det) > 1e-6 else { return nil }
    return t
  }
}

/// SVG path data (`d`): M L H V C S Q T A Z, absolute and relative.
enum DrawnSymbolPathData {
  /// Adds `d` to `path`; the lines and curves it held (an arc its quarter-turns). Refuses past `budget` of them.
  static func append(_ d: String, to path: CGMutablePath, budget: Int) throws(DrawnSymbolProblem) -> Int {
    let tokens = tokenize(d)
    if let bad = tokens.lazy.compactMap({ if case .bad(let text) = $0 { text } else { nil } }).first {
      throw DrawnSymbolProblem("path d: \"\(bad.prefix(20))\" isn't a number or a command (M L H V C S Q T A Z)")
    }
    var i = 0, count = 0
    var p = CGPoint.zero, start = CGPoint.zero
    var lastCubic: CGPoint?, lastQuad: CGPoint?
    var command: Character?
    func number() throws(DrawnSymbolProblem) -> CGFloat {
      guard i < tokens.count, case .number(let v) = tokens[i] else {
        throw DrawnSymbolProblem("path d: a number is missing after \(command.map(String.init) ?? "the start")")
      }
      i += 1
      return v
    }
    func point(_ relative: Bool) throws(DrawnSymbolProblem) -> CGPoint {
      let x = try number(), y = try number()
      return relative ? CGPoint(x: p.x + x, y: p.y + y) : CGPoint(x: x, y: y)
    }
    while i < tokens.count {
      if case .command(let c) = tokens[i] {
        command = c
        i += 1
      } else if command == nil {
        throw DrawnSymbolProblem(path.isEmpty ? "path d starts with M" : "path d: a number follows Z")
      }
      guard let c = command else { break }
      count += 1
      guard count <= budget else { throw DrawnSymbolProblem(DrawnSymbolSVG.tooManySegments) }
      if path.isEmpty, c != "M", c != "m" { throw DrawnSymbolProblem("path d starts with M") }
      let relative = c.isLowercase
      switch Character(c.uppercased()) {
      case "M":
        p = try point(relative)
        start = p
        path.move(to: p)
        // Pairs after a move are lines.
        command = relative ? "l" : "L"
        lastCubic = nil; lastQuad = nil
      case "L":
        p = try point(relative); path.addLine(to: p); lastCubic = nil; lastQuad = nil
      case "H":
        let x = try number(); p = CGPoint(x: relative ? p.x + x : x, y: p.y); path.addLine(to: p); lastCubic = nil; lastQuad = nil
      case "V":
        let y = try number(); p = CGPoint(x: p.x, y: relative ? p.y + y : y); path.addLine(to: p); lastCubic = nil; lastQuad = nil
      case "C":
        let c1 = try point(relative), c2 = try point(relative), e = try point(relative)
        path.addCurve(to: e, control1: c1, control2: c2); lastCubic = c2; lastQuad = nil; p = e
      case "S":
        let c1 = lastCubic.map { CGPoint(x: 2 * p.x - $0.x, y: 2 * p.y - $0.y) } ?? p
        let c2 = try point(relative), e = try point(relative)
        path.addCurve(to: e, control1: c1, control2: c2); lastCubic = c2; lastQuad = nil; p = e
      case "Q":
        let c1 = try point(relative), e = try point(relative)
        path.addQuadCurve(to: e, control: c1); lastQuad = c1; lastCubic = nil; p = e
      case "T":
        let c1 = lastQuad.map { CGPoint(x: 2 * p.x - $0.x, y: 2 * p.y - $0.y) } ?? p
        let e = try point(relative)
        path.addQuadCurve(to: e, control: c1); lastQuad = c1; lastCubic = nil; p = e
      case "A":
        let rx = try number(), ry = try number(), rotation = try number()
        let large = try flag(tokens, &i), sweep = try flag(tokens, &i)
        let e = try point(relative)
        count += arc(path, from: p, to: e, rx: rx, ry: ry, degrees: rotation, large: large, sweep: sweep) - 1
        guard count <= budget else { throw DrawnSymbolProblem(DrawnSymbolSVG.tooManySegments) }
        p = e; lastCubic = nil; lastQuad = nil
      case "Z":
        path.closeSubpath(); p = start; lastCubic = nil; lastQuad = nil
        // Z takes no numbers: whatever follows it is a new command's.
        command = nil
      default:
        throw DrawnSymbolProblem("path d: \(c) isn't taken (M L H V C S Q T A Z)")
      }
    }
    return count
  }

  enum Token: Equatable { case command(Character), number(CGFloat), bad(String) }

  static func tokenize(_ d: String) -> [Token] {
    var out: [Token] = []
    var current = ""
    func flush() {
      guard !current.isEmpty else { return }
      out.append(DrawnSymbolSVG.number(current).map(Token.number) ?? .bad(current))
      current = ""
    }
    var previous: Character = " "
    for ch in d {
      if "MLHVCSQTAZmlhvcsqtaz".contains(ch) { flush(); out.append(.command(ch)) }
      else if ch == "," || ch.isWhitespace { flush() }
      else if (ch == "-" || ch == "+") && previous != "e" && previous != "E" { flush(); current.append(ch) }
      else if ch == "." && current.contains(".") { flush(); current.append(ch) }
      else { current.append(ch) }
      previous = ch
    }
    flush()
    return out
  }

  /// An arc flag: 0 or 1, which SVG lets run into the next number ("a5 5 0 0110 10").
  static func flag(_ tokens: [Token], _ i: inout Int) throws(DrawnSymbolProblem) -> Bool {
    guard i < tokens.count, case .number(let v) = tokens[i], v == 0 || v == 1 else {
      throw DrawnSymbolProblem("path d: an arc's flags are 0 or 1, written apart")
    }
    i += 1
    return v == 1
  }

  /// An SVG arc (endpoint form) as cubic curves; how many it took.
  @discardableResult
  static func arc(_ path: CGMutablePath, from p0: CGPoint, to p1: CGPoint, rx rxIn: CGFloat, ry ryIn: CGFloat, degrees: CGFloat,
                  large: Bool, sweep: Bool) -> Int {
    var rx = abs(rxIn), ry = abs(ryIn)
    guard rx > 0, ry > 0, p0 != p1 else { path.addLine(to: p1); return 1 }
    let phi = degrees * .pi / 180, cosP = cos(phi), sinP = sin(phi)
    let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
    let x1 = cosP * dx + sinP * dy, y1 = -sinP * dx + cosP * dy
    let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
    if lambda > 1 { rx *= sqrt(lambda); ry *= sqrt(lambda) }
    let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
    let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
    var coef = den > 0 ? sqrt(max(0, num / den)) : 0
    if large == sweep { coef = -coef }
    let cxp = coef * rx * y1 / ry, cyp = -coef * ry * x1 / rx
    let cx = cosP * cxp - sinP * cyp + (p0.x + p1.x) / 2, cy = sinP * cxp + cosP * cyp + (p0.y + p1.y) / 2
    func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat { atan2(ux * vy - uy * vx, ux * vx + uy * vy) }
    let start = angle(1, 0, (x1 - cxp) / rx, (y1 - cyp) / ry)
    var delta = angle((x1 - cxp) / rx, (y1 - cyp) / ry, (-x1 - cxp) / rx, (-y1 - cyp) / ry)
    if !sweep, delta > 0 { delta -= 2 * .pi } else if sweep, delta < 0 { delta += 2 * .pi }
    let segments = max(1, Int((abs(delta) / (.pi / 2)).rounded(.up)))
    let step = delta / CGFloat(segments)
    let t = 4 / 3 * tan(step / 4)
    var th = start
    func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: cx + rx * x * cosP - ry * y * sinP, y: cy + rx * x * sinP + ry * y * cosP) }
    for _ in 0..<segments {
      let c1 = cos(th), s1 = sin(th), c2 = cos(th + step), s2 = sin(th + step)
      path.addCurve(to: map(c2, s2), control1: map(c1 - t * s1, s1 + t * c1), control2: map(c2 + t * s2, s2 - t * c2))
      th += step
    }
    return segments
  }
}
