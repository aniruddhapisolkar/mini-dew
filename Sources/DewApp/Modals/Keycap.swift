import AppKit
import DewCore

/// A key cap, drawn in Core Graphics: at least as wide as a clear `square.fill` at `size`, a 3 pt continuous rounded
/// rect 1 pt in from the top and bottom, filled (or a 1.5 pt outline), and the key 1 pt in: a single character (or a
/// number) upper-cased at 75 % of the size, rounded medium, kerned −0.75; `/` as a minus turned 120°; a symbol at 70 %,
/// bold (⇧ for shift); a word (`space`, `tab`, `esc`…) at 70 %, rounded medium, 5 pt each side and 2 pt up; 2 pt either
/// side of the cap. Colors: primary on the accent, secondary on accentAlt (a step lighter highlighted), plain on
/// secondary (70 % filled); popped out, on the frame color with its soft shadow.
///
/// `.text` keys in a row are one line of text instead (`KeycapText`, `textLine`): "⇧⌘K" as a macOS menu sets it. Rows
/// write the modifiers in macOS's order (`ShortcutModifiers.menuOrdered`: ⌥⌘←).
///
/// The action-button style's keys (13 pt, no cap) are drawn where those buttons are (`PromptCard`, `ActionKeyCaps`),
/// from the same `kind`; `slashLayer` draws their `/`.
@MainActor
enum Keycap {
  enum Style { case primary, secondary, plain, text }

  /// A drawn cap: `image` covers `layout` (the cap's layout box, its 2 pt sides included) and `margin` more on every
  /// side, for the popped-out shadow, in whole pixels (up to a pixel more at its right and bottom).
  struct Drawn {
    let image: CGImage
    let layout: CGSize
    let margin: CGFloat
  }

  /// The name a cap draws a token as, from the shared key table (`KeyGlyph`, as KeycapView's `symbol`): a saved
  /// "arrow.right" draws a right arrow, never its name; `<` and `>` as themselves.
  static func symbol(_ token: String) -> String { KeyGlyph.symbol(for: token) }

  enum Kind { case singleCharacter, slash, symbol, special }

  /// An action button's `/` key (`.slash`): the minus at `pointSize` medium turned 120° clockwise, in a layer the size
  /// of the unturned symbol. `flipped`: the host's coordinates run top-down.
  static func slashLayer(pointSize: CGFloat, color: NSColor, appearance: NSAppearance, scale: CGFloat, flipped: Bool) -> (layer: CALayer, size: CGSize)? {
    guard let image = SymbolImages.image("minus", pointSize: pointSize, weight: .medium, color: color, appearance: appearance, scale: scale) else { return nil }
    let l = StillLayer()
    image.apply(to: l)
    l.bounds = CGRect(origin: .zero, size: image.size)
    // Clockwise on screen: a positive turn where y runs down, a negative one where it runs up.
    l.setAffineTransform(CGAffineTransform(rotationAngle: (flipped ? 1 : -1) * 120 * .pi / 180))
    return (l, image.size)
  }

  /// KeycapView's `kind(of:)`: a few punctuation keys and the table's words as words, `/` turned, the table's SF Symbols as
  /// symbols, a character (or number) upper-cased; a key no table knows written as itself, never an SF Symbol that doesn't
  /// exist (an empty cap).
  static func kind(_ s: String) -> Kind {
    if [";", "[", "]", ","].contains(s) || KeyGlyph.words.contains(s) { return .special }
    if s == "/" { return .slash }
    if KeyGlyph.symbolNames.contains(s) { return .symbol }
    if s.count == 1 || s.allSatisfy(\.isNumber) { return .singleCharacter }
    return .special
  }

  /// KeycapView's style for a token list (`style(for:)`): ⇧ / → combos in the secondary (split screen) style.
  static func style(for tokens: [String]) -> Style {
    tokens.contains("shift") || tokens.contains("arrow.right") ? .secondary : .primary
  }

  private struct Key: Hashable {
    var token: String, highlighted: Bool, poppedOut: Bool, size: CGFloat, style: Int, filled: Bool, scale: CGFloat
    var colors: String
  }

  private static var cache: [Key: Drawn] = [:]

  static func image(_ token: String, highlighted: Bool = false, poppedOut: Bool = false, size: CGFloat = 24, style: Style = .primary,
                    filled: Bool = true, palette: Palette?, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    var colors = PaletteColors()
    if let palette {
      colors.background = palette.background
      colors.accent = palette.accent
      colors.accentAlt = palette.accentAlt
    }
    return image(token, highlighted: highlighted, poppedOut: poppedOut, size: size, style: style, filled: filled, colors: colors,
                 appearance: appearance, scale: scale)
  }

  /// `image(…palette:…)` from a stored copy of the palette's colors (for a view's `layout()`, which reads no palette).
  static func image(_ token: String, highlighted: Bool = false, poppedOut: Bool = false, size: CGFloat = 24, style: Style = .primary,
                    filled: Bool = true, colors: PaletteColors, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    let theme = (background: colors.background, accent: colors.accent, accentAlt: colors.accentAlt)
    // The colors, resolved in the appearance.
    let background: NSColor
    if poppedOut {
      background = theme.background
    } else {
      switch style {
      case .primary: background = theme.accent.highlighted(highlighted ? .mild : nil)
      case .secondary: background = theme.accentAlt.highlighted(highlighted ? .mild : nil)
      case .plain: background = filled ? NSColor.secondaryLabelColor.opacity(0.7) : .secondaryLabelColor
      case .text: background = .clear
      }
    }
    let foreground: NSColor
    switch style {
    case .primary, .secondary:
      if poppedOut {
        foreground = (style == .primary ? theme.accent : theme.accentAlt).highlighted(highlighted ? .mild : nil)
      } else {
        foreground = theme.background.highlighted(highlighted ? .low : nil)
      }
    case .text, .plain:
      foreground = highlighted ? .labelColor : .secondaryLabelColor
    }
    let ink = filled ? foreground : background
    let backgroundCG = background.cgColor(in: appearance), inkCG = ink.cgColor(in: appearance)
    let key = Key(token: token, highlighted: highlighted, poppedOut: poppedOut, size: size,
                  style: [Style.primary, .secondary, .plain, .text].firstIndex(of: style) ?? 0, filled: filled, scale: scale,
                  colors: "\(backgroundCG.components ?? [])|\(inkCG.components ?? [])|\(appearance.name.rawValue)")
    if let cached = cache[key] { return cached }

    let name = symbol(token)
    let kind = kind(name)
    let fontSize = kind == .special || kind == .symbol ? size * 0.7 : size * 0.75
    let rounded: (NSFont.Weight) -> NSFont = { weight in
      let base = NSFont.systemFont(ofSize: fontSize, weight: weight)  // text-size: a keycap's face keeps its size
      return NSFont(descriptor: base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor, size: fontSize) ?? base
    }
    // The key's content, with its padding (1 pt; a word's 5 pt sides and 2 pt below on top of it).
    var text: NSAttributedString?
    var glyph: NSImage?
    var rotation: CGFloat = 0
    var pad = NSEdgeInsets(top: 1, left: 1, bottom: 1, right: 1)
    switch kind {
    case .singleCharacter:
      text = NSAttributedString(string: name.uppercased(), attributes: [.font: rounded(.medium), .kern: -0.75])
    case .slash:
      glyph = NSImage(systemSymbolName: "minus", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: fontSize, weight: .medium))
      rotation = 120
    case .symbol:
      glyph = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: fontSize, weight: .bold))
    case .special:
      text = NSAttributedString(string: name, attributes: [.font: rounded(.medium)])
      pad.left += 5; pad.right += 5; pad.bottom += 2
    }
    let contentSize: CGSize = {
      if let text { let s = text.size(); return CGSize(width: ceil(s.width), height: ceil(s.height)) }
      return glyph?.size ?? .zero
    }()
    // The clear square that sets the cap's least size (`square.fill` at the size).
    let square = NSImage(systemSymbolName: "square.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: size, weight: .regular))?.size ?? CGSize(width: size, height: size)
    let capWidth = max(square.width, contentSize.width + pad.left + pad.right)
    let capHeight = max(square.height, size, contentSize.height + pad.top + pad.bottom)
    let side: CGFloat = style == .text ? 0 : 2
    let layout = CGSize(width: capWidth + 2 * side, height: capHeight)
    let margin: CGFloat = poppedOut ? 6 : 0
    let canvas = CGSize(width: layout.width + 2 * margin, height: layout.height + 2 * margin)
    // Whole pixels at exactly `scale`, the canvas at the picture's top left (the part of a pixel left over at its right
    // and bottom): a canvas of a fractional height (`square.fill`'s is not a whole number) was squeezed into its
    // pixels, and the cap's rect fell between pixels, blurred top and bottom.
    let pixels = CGSize(width: ceil(canvas.width * scale), height: ceil(canvas.height * scale))
    let points = CGSize(width: pixels.width / scale, height: pixels.height / scale)
    let below = points.height - canvas.height
    func pixel(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }
    // In Display P3 when the cap or its ink is the brand's P3 accent (`TintBitmap`), else sRGB.
    let drawnImage = TintBitmap.image(pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height), points: points,
                                      inks: [background, ink], appearance: appearance) {
      guard let cg = NSGraphicsContext.current?.cgContext else { return }
      // Drawn with y up: the cap's box, centered in the canvas.
      let box = CGRect(x: margin + side, y: margin + below, width: capWidth, height: capHeight)
      if poppedOut {
        // PoppedOutShadow: `compositingGroup().shadow(black 2 %, r2).shadow(primary 50 %, r1, 1 down).shadow(black 2 %, r2)`,
        // each shadow under everything before it: three groups, the outermost's shadow set first (a group's shadow falls
        // when it's composited; inside, the shadow is off).
        let faint = NSColor.black.withAlphaComponent(0.02).cgColor
        cg.setShadow(offset: .zero, blur: 2 * 2, color: faint)
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        cg.setShadow(offset: CGSize(width: 0, height: -1), blur: 1 * 2, color: NSColor.labelColor.opacity(0.5).cgColor(in: appearance))
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        cg.setShadow(offset: .zero, blur: 2 * 2, color: faint)
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
      }
      // The rect: the cap's height, 1 pt in from top and bottom, centered, its frame's edges on pixels.
      let rectHeight = size
      let frameTop = box.maxY - pixel((box.height - rectHeight) / 2)
      let rect = CGRect(x: box.minX, y: frameTop - rectHeight + 1, width: pixel(box.maxX) - box.minX, height: rectHeight - 2)
      if style != .text {
        let path = Shapes.continuous(filled ? rect : rect.insetBy(dx: 0.75, dy: 0.75), radius: 3)
        cg.addPath(path)
        if filled {
          cg.setFillColor(backgroundCG)
          cg.fillPath()
        } else {
          cg.setStrokeColor(backgroundCG)
          cg.setLineWidth(1.5)
          cg.strokePath()
        }
      }
      // The key, centered in the box less its padding.
      let inner = CGRect(x: box.minX + pad.left, y: box.minY + pad.bottom, width: box.width - pad.left - pad.right,
                         height: box.height - pad.top - pad.bottom)
      if let text {
        let ink = NSMutableAttributedString(attributedString: text)
        ink.addAttribute(.foregroundColor, value: NSColor(cgColor: inkCG) ?? .labelColor, range: NSRange(location: 0, length: ink.length))
        let s = ink.size()
        ink.draw(at: CGPoint(x: pixel(inner.midX - s.width / 2), y: pixel(inner.midY - s.height / 2)))
      } else if let glyph {
        // One color over the whole symbol: the symbol's shape filled with the ink (a one-color palette configuration
        // drew ⌘ and ⌥ faint gray on the cap, the letter beside them full ink).
        let s = glyph.size
        let r = CGRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height)
        cg.saveGState()
        // Its frame's origin on a pixel.
        cg.translateBy(x: pixel(inner.midX - s.width / 2) + s.width / 2, y: pixel(inner.midY - s.height / 2) + s.height / 2)
        // Turned clockwise on screen; y is up here.
        cg.rotate(by: -rotation * .pi / 180)
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        glyph.draw(in: r)
        cg.setBlendMode(.sourceIn)
        cg.setFillColor(inkCG)
        cg.fill(r)
        cg.endTransparencyLayer()
        cg.restoreGState()
      }
      if poppedOut {
        cg.endTransparencyLayer()
        cg.endTransparencyLayer()
        cg.endTransparencyLayer()
      }
    }
    guard let image = drawnImage else { return nil }
    let drawn = Drawn(image: image, layout: layout, margin: margin)
    cache[key] = drawn
    return drawn
  }

  // MARK: Keys as text

  /// KeycapView's `TextGlyph`: a character or word, or an SF Symbol for a key with no character (a click).
  enum TextGlyph: Equatable { case text(String), symbol(String) }

  /// KeycapView's `menuCharacters`: the character a macOS menu writes for a key whose cap draws an SF Symbol.
  static let menuCharacters: [String: String] = [
    "command": "⌘", "option": "⌥", "control": "⌃", "shift": "⇧", "globe": "fn",
    "arrow.left": "←", "arrow.right": "→", "arrow.up": "↑", "arrow.down": "↓", "delete.left": "⌫", "delete.right": "⌦",
    "return": "↩",
    "plus": "+", "minus": "-", "questionmark": "?", "exclamationmark": "!", "dollarsign": "$", "at": "@",
  ]

  /// KeycapView's `menuWords`: keys written as a word, set off from their neighbors by a thin space.
  static let menuWords: [String: String] = ["space": "space", "tab": "tab", "esc": "esc", "escape": "esc"]

  /// KeycapView's `spokenNames`: what VoiceOver says for a key ("option E", not "⌥ E").
  static let spokenNames: [String: String] = [
    "command": "command", "option": "option", "control": "control", "shift": "shift", "globe": "function",
    "arrow.left": "left arrow", "arrow.right": "right arrow", "arrow.up": "up arrow", "arrow.down": "down arrow",
    "delete.left": "delete", "delete.right": "forward delete", "arrow.up.to.line": "page up",
    "arrow.down.to.line": "page down", "arrow.up.left": "home", "arrow.down.right": "end", "clear": "clear", "return": "return", "esc": "escape", "escape": "escape", "space": "space", "tab": "tab",
    "cursorarrow.rays": "click",
  ]

  /// KeycapView's `textGlyphs`: a shortcut's keys as one line of `.text` keys reads them, as a macOS menu sets "⌥⌘N": the
  /// modifiers in macOS's order, modifiers and arrows as their characters in the letter's own font, the key as its
  /// upper-case letter, a few named keys as words with a thin space between them and the other keys.
  static func textGlyphs(_ tokens: [String]) -> [TextGlyph] {
    let symbols = ShortcutModifiers.menuOrdered(tokens).map(symbol)
    return symbols.enumerated().map { index, symbol in
      if let word = menuWords[symbol] {
        // One thin space between a word and its neighbor: after the word when a key follows, before it otherwise.
        let next = symbols.indices.contains(index + 1) ? symbols[index + 1] : nil
        if let next, menuWords[next] == nil { return .text(word + "\u{2009}") }
        return .text((index == 0 ? "" : "\u{2009}") + word)
      }
      if let character = menuCharacters[symbol] { return .text(character) }
      switch kind(symbol) {
      case .singleCharacter, .special: return .text(symbol.uppercased())
      case .slash: return .text("/")
      case .symbol: return .symbol(symbol)
      }
    }
  }

  /// KeycapView's `spokenKeys`: the keys as VoiceOver says them, in the order they're drawn ("option command left arrow").
  static func spokenKeys(_ tokens: [String]) -> String {
    ShortcutModifiers.menuOrdered(tokens).map { token in
      let name = symbol(token)
      if let spoken = spokenNames[name] { return spoken }
      if let character = menuCharacters[name] { return character }
      return token.count == 1 ? token.uppercased() : token
    }.joined(separator: " ")
  }

  private struct LineKey: Hashable {
    var tokens: [String], size: CGFloat, scale: CGFloat, color: String
  }

  private static var lineCache: [LineKey: Drawn] = [:]

  /// `KeycapText` (`KeycapView.textKeys`): the keys as one run of text in one font, rounded semibold at 72 % of the size,
  /// no kerning added (the spacing a menu's "⌘Z" has), a key with no character as its SF Symbol in the run; primary
  /// highlighted, else secondary, or `ink` where the caller's surface needs another gray to read (the side panel's glass);
  /// at its own size (`fixedSize`). As one `Drawn` (no 2 pt sides), so a row places it as a cap.
  static func textLine(_ tokens: [String], size: CGFloat = 24, highlighted: Bool = false, ink: NSColor? = nil, appearance: NSAppearance,
                       scale: CGFloat) -> Drawn? {
    guard !tokens.isEmpty else { return nil }
    let color = ink ?? (highlighted ? NSColor.labelColor : NSColor.secondaryLabelColor)
    // Resolved in the appearance (the cache key, and the ink: a dynamic color drawn into a bitmap reads the current one).
    let cgColor = color.cgColor(in: appearance)
    let resolved = NSColor(cgColor: cgColor) ?? color
    let key = LineKey(tokens: tokens, size: size, scale: scale, color: "\(cgColor.components ?? [])|\(appearance.name.rawValue)")
    if let cached = lineCache[key] { return cached }
    let fontSize = size * 0.72
    let base = NSFont.systemFont(ofSize: fontSize, weight: .semibold)  // text-size: a keycap's line keeps its size
    let font = NSFont(descriptor: base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor, size: fontSize) ?? base
    let line = NSMutableAttributedString()
    var run = ""
    func flush() {
      guard !run.isEmpty else { return }
      line.append(NSAttributedString(string: run, attributes: [.font: font, .foregroundColor: resolved]))
      run = ""
    }
    for glyph in textGlyphs(tokens) {
      switch glyph {
      case .text(let text): run += text
      case .symbol(let name):
        flush()
        // `Text(Image(systemName:))` in the run: the symbol at the text's size and weight, on its baseline.
        // In the run's color once (`Tint.image`): a one-color palette put a see-through ink's alpha on it twice.
        if let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
          .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: fontSize, weight: .semibold)) {
          let image = Tint.image(symbol, color: resolved)
          let attachment = NSTextAttachment()
          attachment.image = image
          // On the text's baseline by the symbol's own (its alignment rect: the image's size carries padding), as
          // `Text(Image(systemName:))` sets it.
          let align = image.alignmentRect
          attachment.bounds = CGRect(x: 0, y: -align.minY, width: image.size.width, height: image.size.height)
          line.append(NSAttributedString(attachment: attachment))
        }
      }
    }
    flush()
    let measured = line.size()
    // Its size on the pixel grid (half points at 2×), not whole points.
    let layout = CGSize(width: ceil(measured.width * scale) / scale, height: ceil(measured.height * scale) / scale)
    // A point more on every side: glyphs' ink (⌘, the arrows, a symbol) can reach past the line's box, and isn't
    // clipped.
    let margin: CGFloat = 1
    let canvas = CGSize(width: layout.width + 2 * margin, height: layout.height + 2 * margin)
    guard layout.width > 0, let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((canvas.width * scale).rounded(.up)),
                                                       pixelsHigh: Int((canvas.height * scale).rounded(.up)), bitsPerSample: 8,
                                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                       bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = canvas
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    appearance.performAsCurrentDrawingAppearance { line.draw(at: CGPoint(x: margin, y: margin)) }
    NSGraphicsContext.restoreGraphicsState()
    guard let image = rep.cgImage else { return nil }
    let drawn = Drawn(image: image, layout: layout, margin: margin)
    lineCache[key] = drawn
    return drawn
  }

  /// `KeycapRow` / `ContentKeyCapRow`: the keys in macOS's order, a cap each, or with `.text` one line (`textLine`).
  static func row(_ tokens: [String], highlighted: Bool = false, poppedOut: Bool = false, size: CGFloat = 24, style: Style,
                  filled: Bool = true, palette: Palette?, appearance: NSAppearance, scale: CGFloat) -> [Drawn] {
    if style == .text {
      return textLine(tokens, size: size, highlighted: highlighted, appearance: appearance, scale: scale).map { [$0] } ?? []
    }
    return ShortcutModifiers.menuOrdered(tokens).compactMap {
      image($0, highlighted: highlighted, poppedOut: poppedOut, size: size, style: style, filled: filled, palette: palette,
            appearance: appearance, scale: scale)
    }
  }

  /// `row(…palette:…)` from a stored copy of the palette's colors (for a view's `layout()`, which reads no palette).
  static func row(_ tokens: [String], highlighted: Bool = false, poppedOut: Bool = false, size: CGFloat = 24, style: Style,
                  filled: Bool = true, colors: PaletteColors, appearance: NSAppearance, scale: CGFloat) -> [Drawn] {
    if style == .text {
      return textLine(tokens, size: size, highlighted: highlighted, appearance: appearance, scale: scale).map { [$0] } ?? []
    }
    return ShortcutModifiers.menuOrdered(tokens).compactMap {
      image($0, highlighted: highlighted, poppedOut: poppedOut, size: size, style: style, filled: filled, colors: colors,
            appearance: appearance, scale: scale)
    }
  }

  /// A row of caps as layers in `parent`, from `origin` (their layout boxes' top left), centered on `midY`, `spacing`
  /// apart (none by default). Returns the row's width.
  @discardableResult
  static func place(_ drawn: [Drawn], in layers: inout [CALayer], parent: CALayer, x: CGFloat, midY: CGFloat, scale: CGFloat,
                    spacing: CGFloat = 0) -> CGFloat {
    var cx = x
    for (i, cap) in drawn.enumerated() {
      if i > 0 { cx += spacing }
      let layer = StillLayer()
      layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer.contents = cap.image
      layer.contentsScale = scale
      // Its origin on the pixel grid (a centered half-point height put it on a quarter point: blurred).
      let ox = (cx * scale).rounded() / scale, oy = ((midY - cap.layout.height / 2) * scale).rounded() / scale
      // The picture at its own size (whole pixels: `image`), so it isn't resampled.
      layer.frame = CGRect(x: ox - cap.margin, y: oy - cap.margin, width: CGFloat(cap.image.width) / scale, height: CGFloat(cap.image.height) / scale)
      parent.addSublayer(layer)
      layers.append(layer)
      cx += cap.layout.width
    }
    return cx - x
  }
}
