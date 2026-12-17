import AppKit
import CoreGraphics
import Foundation

/// The New Page's own search: ⌘T, a New Page click and a New Side Page (the `createLastTab` requests) show Lazy Search
/// built into the New Page's picture as glass, not as the floating bar over an empty page. The picture is clear while
/// nothing is typed and frosts once something is, the glass melting into that frost (`TypingFrost`).
///
/// An incognito New Page has it too, on its ink with no picture (`IncognitoNewPage`): no blur and no frost, the hat fading
/// while something is typed. The tour's New Page has its own search too, its line over the field (`NewPageSearchHost`).
/// The floating bar (Space, ⇧⌘T, ⌘K, ⌘L, ⌥⌘N) keeps today's modal.
public enum NewPageSearchLook {
  /// Where the field and rows sit: the field card 58 pt tall (a 46 pt well, 6 round it) and 696 wide at 28 % of the pane;
  /// the rows' card 2.5 % of the column past it each side (714 pt of rows at full width).
  public static let spec = Spec()

  public struct Spec: Equatable, Sendable {
    /// The column's width (the field card's less `pad` each side, and the rows' before the overhang), shrunk to fit a
    /// narrow pane (margins first, then the field).
    public var width: CGFloat = 680
    /// The well's height.
    public var fieldHeight: CGFloat = 46
    /// The field card's top (less `pad`), as a share of the pane's height.
    public var top: Double = 0.28
    public var maxRows = 6
    public var fontSize: CGFloat = 18
    /// The field card's glass round its well. The card keeps its width (the column and `pad` each side) and its top; the
    /// well takes the rest.
    public var fieldPad: CGFloat = 6
    /// How far the rows' card reaches past the field card on each side, as a share of the column.
    public var resultsOverhang: Double = 0.025

    public init(width: CGFloat = 680, fieldHeight: CGFloat = 46, top: Double = 0.28, maxRows: Int = 6, fontSize: CGFloat = 18,
                fieldPad: CGFloat = 6, resultsOverhang: Double = 0.025) {
      self.width = width
      self.fieldHeight = fieldHeight
      self.top = top
      self.maxRows = maxRows
      self.fontSize = fontSize
      self.fieldPad = fieldPad
      self.resultsOverhang = resultsOverhang
    }

    /// The glass round the well and the rows (8, from design rule S1's scale): the well 8 pt in from its card's
    /// edge, the first row 8 pt under its card's top, and the highlighted row never touching an edge.
    public static let pad: CGFloat = 8
    /// The gap between the field's card and the rows' card.
    public static let cardGap: CGFloat = 10

    /// Rows shown for `count` options: none until something is typed.
    public func shownRows(_ count: Int, typing: Bool) -> Int { typing ? min(count, maxRows) : 0 }

    /// The column's width in a pane `paneWidth` wide: main and Side fit inside the visible card, margins shrinking
    /// before the field is clipped; no floor, a Side Page can be 200 pt.
    public func columnWidth(in paneWidth: CGFloat) -> CGFloat {
      max(0, min(width, paneWidth - 2 * Self.margin(in: paneWidth)))
    }

    /// The room each side of the column in a pane `paneWidth` wide.
    public static func margin(in paneWidth: CGFloat) -> CGFloat { paneWidth < 360 ? 12 : paneWidth < 720 ? 20 : 32 }

    /// The well's width for a `column`: the field card (the column and `pad` each side) less `fieldPad` each side.
    public func wellWidth(column: CGFloat) -> CGFloat { column + 2 * (Self.pad - fieldPad) }

    /// How far the rows' card reaches past the field card on each side in a pane `paneWidth` wide: `resultsOverhang` of the
    /// column, in whole points, the same both sides. Where the pane can't hold it inside the narrow-pane margins it
    /// shrinks first (the column keeps its width), down to none: never narrower than the field card.
    public func overhang(column: CGFloat, in paneWidth: CGFloat) -> CGFloat {
      guard resultsOverhang > 0 else { return 0 }
      let wanted = (column * resultsOverhang).rounded()
      let room = ((paneWidth - 2 * Self.margin(in: paneWidth) - column) / 2).rounded(.down)
      return max(0, min(wanted, room))
    }

    /// The rows' width (the bar's, its list's) for a `column` in a pane `paneWidth` wide: the column and the overhang each side.
    public func listWidth(column: CGFloat, in paneWidth: CGFloat) -> CGFloat { column + 2 * overhang(column: column, in: paneWidth) }

    /// The well's top in the search's `area`: the field card's top is the column's spot at `top` less `pad`, whatever its
    /// own padding.
    public func fieldTop(in area: CGRect) -> CGFloat { (area.minY + area.height * top).rounded() - Self.pad + fieldPad }

    /// The well and the bar's frame in the search's `area` (the pane under its band) for a bar `barHeight` tall
    /// (`LazySearch.fittingHeight`): the well centered at `fieldTop` (or `top`, the answer strip's room), the bar the rows'
    /// width (`listWidth`) centered on it, so the rows reach past the field the same both sides.
    public func frames(in area: CGRect, barHeight: CGFloat, top: CGFloat? = nil) -> (well: CGRect, bar: CGRect) {
      let column = columnWidth(in: area.width)
      let well = wellWidth(column: column), list = listWidth(column: column, in: area.width)
      let y = top ?? fieldTop(in: area)
      return (CGRect(x: (area.midX - well / 2).rounded(), y: y, width: well, height: fieldHeight),
              CGRect(x: (area.midX - list / 2).rounded(), y: y, width: list, height: barHeight))
    }

    /// The glass cards in the pane for a field at `field` (the well) and the bar's frame `bar` (the well's row, then the
    /// rows' list and its 8 pt foot, `LazySearch.fittingHeight`), with `rowsShown`: the field card `fieldPad` round the well
    /// and, `cardGap` under it, the rows' card `pad` round the bar's width (as wide as the field card and at the same x when
    /// the bar is the column, the overhang past it each side when the bar is wider), with 8 pt above the first row and,
    /// the bar's foot, 8 under the last.
    public func cards(field: CGRect, bar: CGRect, rowsShown: Bool) -> (field: CGRect, rows: CGRect?) {
      let card = field.insetBy(dx: -fieldPad, dy: -fieldPad)
      guard rowsShown else { return (card, nil) }
      let top = card.maxY + Self.cardGap
      return (card, CGRect(x: bar.minX - Self.pad, y: top, width: bar.width + 2 * Self.pad, height: max(0, bar.maxY - top)))
    }

    /// The room between the well and the first row (`LazySearch.embeddedListGap`): down to the rows' card and 8 into it.
    public var listGap: CGFloat { fieldPad + Self.cardGap + Self.pad }

    /// How far under a row its raised key's drop shadow reaches (`Emboss`: 1.25 pt down plus three 1.5 pt blurs; the key's
    /// side 1.5 pt), rounded up.
    public static let rowShadowReach: CGFloat = 6

    /// The rows' list in the bar (the highlighted last row's drop shadow is never cut): `rowsBottom` is where the last row shown ends in the list, `contentHeight` the list's whole
    /// height. When every row shows, the list reaches into the bar's 8 pt foot, so the highlighted last row's drop shadow
    /// lies inside its clip, never cut; the card keeps its size (`height + foot` is the last row plus `pad`). With more rows
    /// than shown, the list reaches into the foot by the shadow's reach as an inset under its scrolling (`inset`): the rows
    /// still scroll on whole rows above it, and the band shows the last visible row's shadow (the next row's top, there,
    /// is its empty margin).
    public func list(rowsBottom: CGFloat, contentHeight: CGFloat, everyRowShown: Bool) -> (height: CGFloat, foot: CGFloat, inset: CGFloat) {
      // No row shown (nothing typed, however many rows wait): no list, so no rows' card under the field.
      guard rowsBottom > 0 else { return (0, Self.pad, 0) }
      let room = everyRowShown ? min(Self.pad, max(0, contentHeight - rowsBottom)) : min(Self.pad, Self.rowShadowReach)
      return (rowsBottom + room, Self.pad - room, everyRowShown ? 0 : room)
    }
  }
}

/// The New Page's typing frost. While the New Page's own search has something typed (`LazySearchModel.frostsItsNewPage`)
/// the whole picture takes the glass's own frost (the same blur, sigma 26.5) under a wash of the picture's own color
/// (`NewPageSearchContrast.pictureWash`) at `washOpacity`; the cards melt into it: the same frosted page under each, the
/// picture's color lifted toward white over it (`liftShare`, `liftLevel`) so the glass sits a step lighter than the page
/// and its whole outline reads, their tight drop shadow down to `shadowShare`, the rim light kept, and in light a very
/// light soft shadow all round (`halo`). Faded in and out on slowSmooth, a 0.15 s crossfade under Reduce Motion
/// (design rule M7). At rest (nothing typed) the picture is clear and the cards are the raised glass with their full
/// emboss.
public enum TypingFrost {
  /// The frosted sheet's wash: how much of the picture's color lies over the blur.
  public static let washOpacity = 0.75
  /// In dark, the typing tint is solved over the frosted picture under the cards only, this far round them in points for
  /// the blur's reach (`NewPageSearchContrast.typingRegion`).
  public static let cardsReach: CGFloat = 24
  /// The card's step over the frosted page while typing, in points of wash: the page shows `washOpacity` of the color,
  /// a card `washOpacity + cardStep`. Light 10 points (the edges come from the halo too); dark none.
  public static func cardStep(dark: Bool) -> Double { dark ? 0 : 0.10 }
  /// The card's own tint level over the washed page that makes the step: 1 − (1 − washOpacity − cardStep) / (1 − washOpacity).
  public static func cardTintOpacity(dark: Bool) -> Double { 1 - (1 - washOpacity - cardStep(dark: dark)) / (1 - washOpacity) }
  /// The tight drop shadow while typing, as a share of its strength at rest; the rim light stays whole.
  public static func shadowShare(dark: Bool) -> Double { dark ? 0.10 : 0.15 }

  /// A soft shadow round a card (drawn outside its shape only, never through the glass).
  public struct Halo: Equatable, Sendable {
    /// Black's opacity at the shadow's heart (Core Animation's `shadowOpacity`).
    public var opacity: Double
    /// Its blur (Core Animation's `shadowRadius`), in points.
    public var blur: Double
    /// How far down it lies, in points: small, so it shows along the left and right edges too, not only the bottom.
    public var drop: Double
    public init(opacity: Double, blur: Double, drop: Double) {
      self.opacity = opacity
      self.blur = blur
      self.drop = drop
    }
  }
  /// The very light drop shadow while typing: in light, wide and soft so the left, bottom and bottom-left edges read on
  /// the paler page; none in dark.
  public static func halo(dark: Bool) -> Halo? { dark ? nil : Halo(opacity: 0.10, blur: 5, drop: 1.5) }

  /// The lifted tint: the card's tint color is the picture's color with its HSLuv lightness moved this share of the way
  /// toward white, so the glass is a step lighter than the frosted page (its outline reads where more of the same color
  /// would change nothing).
  public static func liftShare(dark: Bool) -> Double { dark ? 0.24 : 0.50 }
  /// The lifted tint's lowest level over the frosted page (light: the card's step, 0.40).
  public static func liftLevel(dark: Bool) -> Double { dark ? 0.30 : cardTintOpacity(dark: false) }
  /// The typing tint's color from the picture's `wash`.
  public static func tintColor(_ wash: RGBA, dark: Bool) -> RGBA { NewPageSearchContrast.shifted(wash, dark: false, by: liftShare(dark: dark)) }
  /// The typing tint's lowest level.
  public static func tintFloor(dark: Bool) -> Double { max(cardTintOpacity(dark: dark), liftLevel(dark: dark)) }
}

/// The New Page search's glass and the contrast model its DewCore test checks it with (design rule C10: text 4.5:1,
/// icons and marks 3:1, on the composed surface in light, dark and Magic; design rule C11: fixed inside the glass,
/// never a solid card).
///
/// The glass (never solid, frosted enough to read): the picture stays sharp, and under each card the New Page's own
/// picture blurred by 28 (the frost the page renders off the main thread), over it a tint of the palette's background
/// (in Magic the picture's own color), at the lowest level where every ink passes, then the emboss. The tint keeps the
/// background's color; only where that can't pass at the contrast gate's level is its lightness moved toward white
/// (light) or black (dark), the least that passes, and only past full white or black is the level raised.
///
/// The highlighted row: the raised key (design rule G14) on that glass, one level up (design rule G13) and still glass:
/// the tint again over the card at `raisedStep`, so the picture shows through it at the share of light the frame's 0.65
/// → a card's 0.80 leaves (35 % → 20 %). Dark lifts the tint 10 levels, as the floating panel's row does.
///
/// The typing frost (`TypingFrost`): at rest the glass is gated over the clear picture's blur (`tint`). While something
/// is typed the card's base is the frosted page (the blur, the picture's color at 75 % over it; pending: that wash
/// over the sharp picture), and its tint is that color lifted toward white (`typingTint`), raised only as far as
/// design rule C10 asks; in dark it is solved over the picture under the cards only, and the gray ink is brighter there
/// (`typingSecondaryInk`).
///
/// Rows use the secondary ink (design rule C9), tuned here to 64 % (design rule C11: the ink at the spot).
public enum NewPageSearchContrast {
  /// The highlighted row's tint over the card's glass (`LazySearchRaisedRow` on a New Page): one level up,
  /// design rule G13's step (frame 0.65 → card 0.80) as the share of the picture left showing, 1 − 0.20 / 0.35. Over a
  /// card at level L the picture shows through the row at (1 − L) × 0.57: never opaque.
  public static let raisedStep = 1 - 0.20 / 0.35
  /// Secondary ink and the placeholder: design rule C9's primary at 62 %, tuned to 64 % at this spot (design rule C11:
  /// tune the ink, never the glass).
  public static let secondaryInk = 0.64
  /// The gray ink in dark on the page's glass while typing: the lowest that lets the glass meet the frosted page by it on
  /// D10 aurora, under the primary's 85 % so the two still read apart.
  public static let brighterSecondaryInk = 0.75
  /// The gray ink (secondary text and the placeholder) on the page's glass while typing, in this appearance.
  public static func typingSecondaryInk(dark: Bool) -> Double { dark ? brighterSecondaryInk : secondaryInk }
  /// Primary ink: `labelColor`'s 85 % (the search's icon too, so icons hold 4.5:1 where 3:1 is asked).
  public static let primaryInk = 0.85
  /// The carved well's fill over the glass (the concave recipe: the frame's highlight, black 8 % light / white 10 % dark,
  /// at 60 %).
  public static func wellOverlay(dark: Bool) -> (ink: RGBA, opacity: Double) {
    dark ? (RGBA(r: 1, g: 1, b: 1), 0.10 * 0.6) : (RGBA(r: 0, g: 0, b: 0), 0.08 * 0.6)
  }

  /// The glass's tint level bounds: never under `floor` (the glass reads as a surface, never melted into the picture),
  /// starting at `start` (the contrast gate's frost levels).
  public static func floor(dark: Bool) -> Double { dark ? 0.40 : 0.34 }
  public static func start(dark: Bool) -> Double { dark ? 0.70 : 0.58 }
  /// The most the level ever rises to; the gate test fails anything that needs more.
  public static let ceiling = 0.9
  /// While the blur is still being worked out, the glass lies on the sharp picture: its tint's level then
  /// (`tint(pending:)`), raised further only where that can't pass.
  public static func pendingOpacity(dark: Bool) -> Double { dark ? 0.88 : 0.80 }

  /// The ink color: black in light, white in dark.
  public static func ink(dark: Bool) -> RGBA { dark ? RGBA(r: 1, g: 1, b: 1) : RGBA(r: 0, g: 0, b: 0) }

  /// The glass's tint: a color and how much of it lies over the frost.
  public struct Tint: Equatable, Sendable {
    public var color: RGBA
    public var opacity: Double
    public init(color: RGBA, opacity: Double) {
      self.color = color
      self.opacity = opacity
    }
  }

  // MARK: The tint

  private struct Key: Hashable {
    var look: String
    var dark: Bool
    var background: String
    var pending: Bool
    var typing: Bool
    /// Where the typing tint was solved (dark: the cards' region in the pane), empty for the rest tint.
    var place = ""
  }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var kept: [Key: Tint] = [:]

  /// The glass's tint on `look` with the palette's `background` (opaque, as the window resolves it), in light or dark: the
  /// lowest level from `floor` to `start` where every ink passes over the background's own color; else that color's
  /// lightness moved the least toward white or black that passes at `start`; else full white or black at the lowest level
  /// up to `ceiling`. `pending`: the same over the sharp picture (`sharp`) while the blur is worked out, from
  /// `pendingOpacity`. Kept per picture, appearance and background (a few ms the first time).
  public static func tint(on look: NewPageBackdrop.Look, background: RGBA, dark: Bool, pending: Bool = false) -> Tint {
    cached(Key(look: lookKey(look), dark: dark, background: background.hex, pending: pending, typing: false)) {
      pending
        ? solve(bases: [sharp(look)], background: background, dark: dark, low: pendingOpacity(dark: dark), high: pendingOpacity(dark: dark))
        : solve(bases: [frost(look)], background: background, dark: dark, low: floor(dark: dark), high: start(dark: dark))
    }
  }

  /// The card's tint while something is typed (`TypingFrost`), over the frosted page (`typingBase`) that the picture's
  /// color `wash` (`pictureWash`) makes: that color lifted (`TypingFrost.tintColor`) at its floor when every ink passes;
  /// else, as `tint` solves it, the lowest level of it up to `start` (pending: `pendingOpacity`), its lightness moved, or
  /// white or black raised up to `ceiling`. Readability first, never solid. In dark it is solved over the picture under
  /// `cards` (their union in a `size` pane) with the brighter gray ink; in light, and without cards, over the whole picture.
  public static func typingTint(on look: NewPageBackdrop.Look, wash: RGBA, dark: Bool, pending: Bool = false,
                                size: CGSize = paneSize, cards: CGRect? = nil) -> Tint {
    let region = dark ? cards.map { typingRegion(cards: $0, in: size) } : nil
    let place = region.map { r in "\(Int(size.width))x\(Int(size.height))@\(r.minX),\(r.minY),\(r.width),\(r.height)" } ?? "all"
    let color = TypingFrost.tintColor(wash, dark: dark)
    let low = TypingFrost.tintFloor(dark: dark)
    return cached(Key(look: lookKey(look), dark: dark, background: wash.hex, pending: pending, typing: true, place: place)) {
      solve(bases: [typingBase(look, wash: wash, pending: pending, size: size, region: region)], background: color,
            dark: dark, low: low, high: max(low, pending ? pendingOpacity(dark: dark) : start(dark: dark)),
            secondary: typingSecondaryInk(dark: dark))
    }
  }

  /// What lies under a card while something is typed: the frosted page, the picture's color at the typing frost's wash
  /// over the glass's blur (pending: over the sharp picture), sampled over `region` of a `size` pane (nil: the whole
  /// picture's).
  public static func typingBase(_ look: NewPageBackdrop.Look, wash: RGBA, pending: Bool = false, size: CGSize = paneSize,
                                region: CGRect? = nil) -> [RGBA] {
    let area = region ?? wholePicture
    let base = pending ? sharp(look, size: region == nil ? paneSize : size, region: area)
      : frost(look, size: region == nil ? paneSize : size, region: area)
    return washed(base, wash: wash)
  }

  /// The dark typing tint's region: the cards' union `cards` (points, y down, in a `size` pane) with
  /// `TypingFrost.cardsReach` round it, kept inside the pane, as a share of the pane (the solver's unit square), its edges on an 8 pt grid outward so a row
  /// coming or going doesn't solve again for a point.
  public static func typingRegion(cards: CGRect, in size: CGSize) -> CGRect {
    guard size.width > 0, size.height > 0 else { return wholePicture }
    let grown = cards.insetBy(dx: -TypingFrost.cardsReach, dy: -TypingFrost.cardsReach)
    func down(_ v: CGFloat) -> CGFloat { (v / 8).rounded(.down) * 8 }
    func up(_ v: CGFloat) -> CGFloat { (v / 8).rounded(.up) * 8 }
    let minX = max(0, down(grown.minX)), minY = max(0, down(grown.minY))
    let maxX = min(size.width, up(grown.maxX)), maxY = min(size.height, up(grown.maxY))
    guard maxX > minX, maxY > minY else { return wholePicture }
    return CGRect(x: minX / size.width, y: minY / size.height, width: (maxX - minX) / size.width, height: (maxY - minY) / size.height)
  }

  /// The pane the whole-picture model samples, and where in it (the contrast gate's region: x 5-95 %, y 8-92 %).
  public static let paneSize = CGSize(width: 1200, height: 760)
  public static let wholePicture = CGRect(x: 0.05, y: 0.08, width: 0.9, height: 0.84)

  private static func cached(_ key: Key, _ make: () -> Tint) -> Tint {
    lock.lock()
    if let hit = kept[key] {
      lock.unlock()
      return hit
    }
    lock.unlock()
    let found = make()
    lock.lock()
    kept[key] = found
    if kept.count > 64 { kept.removeAll() }
    lock.unlock()
    return found
  }

  private static func lookKey(_ look: NewPageBackdrop.Look) -> String {
    look.art ?? "\(look.shape)|" + look.stops.map { "\($0.color.hex)@\($0.location)" }.joined(separator: ",")
  }

  private static func solve(bases: [[RGBA]], background: RGBA, dark: Bool, low: Double, high: Double, secondary: Double = secondaryInk) -> Tint {
    // Every ink passes over each base.
    func ok(_ tint: Tint) -> Bool { bases.allSatisfy { passes(base: $0, tint: tint, dark: dark, secondary: secondary) } }
    let levels = stride(from: low, through: high + 0.0001, by: 0.02).map { min($0, high) }
    let opaque = RGBA(r: background.r, g: background.g, b: background.b)
    // The background's own color, at the lowest level that passes.
    for level in levels where ok(Tint(color: opaque, opacity: level)) {
      return Tint(color: opaque, opacity: level)
    }
    // Its lightness moved the least that passes at the contrast gate's level, then that color's lowest level.
    let extreme = shifted(opaque, dark: dark, by: 1)
    if ok(Tint(color: extreme, opacity: high)) {
      var lo = 0.0, hi = 1.0
      for _ in 0..<8 {
        let mid = (lo + hi) / 2
        if ok(Tint(color: shifted(opaque, dark: dark, by: mid), opacity: high)) {
          hi = mid
        } else {
          lo = mid
        }
      }
      let color = shifted(opaque, dark: dark, by: hi)
      for level in levels where ok(Tint(color: color, opacity: level)) {
        return Tint(color: color, opacity: level)
      }
      return Tint(color: color, opacity: high)
    }
    // Full white or black, the level raised as little as passes.
    var level = high
    while level < ceiling {
      level = min(ceiling, level + 0.02)
      if ok(Tint(color: extreme, opacity: level)) { break }
    }
    return Tint(color: extreme, opacity: level)
  }

  /// `color` with its HSLuv lightness moved `share` of the way to white (light) or black (dark), hue and saturation kept.
  public static func shifted(_ color: RGBA, dark: Bool, by share: Double) -> RGBA {
    guard share > 0 else { return color }
    var hsl = color.hsluv
    hsl.lightness = dark ? hsl.lightness * (1 - share) : hsl.lightness + (100 - hsl.lightness) * share
    let moved = RGBA(hsluv: hsl)
    return RGBA(r: min(1, max(0, moved.r)), g: min(1, max(0, moved.g)), b: min(1, max(0, moved.b)))
  }

  /// `base` under the typing frost's wash (`opacity` of `wash` over each spot).
  public static func washed(_ base: [RGBA], wash: RGBA, opacity: Double = TypingFrost.washOpacity) -> [RGBA] {
    base.map { RGBA(r: wash.r, g: wash.g, b: wash.b).composited(over: $0, opacity: opacity) }
  }

  /// The typing frost's color for `look` in light or dark: the picture's own color as the Magic palette takes it (its
  /// background for that picture), whatever the theme; the picture's average where that is pure white or black (never
  /// an accent, never white or black). Kept per picture and appearance.
  @MainActor public static func pictureWash(on look: NewPageBackdrop.Look, dark: Bool) -> RGBA {
    let key = "\(lookKey(look))|\(dark)"
    if let hit = washes[key] { return hit }
    let palette = Palette(setting: .magic, systemIsDark: dark, showsWallpaper: true)
    palette.apply(wallpaper: look.wallpaperColors, showsWallpaper: true)
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSAppearance.currentDrawing()
    let c = palette.background.rgba(for: appearance)
    var color = RGBA(r: c.r, g: c.g, b: c.b)
    let lightness = color.hsluv.lightness
    if lightness > 99 || lightness < 1, let average = look.wallpaperColors.average { color = RGBA(r: average.r, g: average.g, b: average.b) }
    if washes.count > 64 { washes.removeAll() }
    washes[key] = color
    return color
  }
  @MainActor private static var washes: [String: RGBA] = [:]

  private static func passes(base: [RGBA], tint: Tint, dark: Bool, secondary: Double) -> Bool {
    let low = lowest(over: glassSurfaces(base, tint: tint), dark: dark, face: highlightFace(tint.color, dark: dark), secondary: secondary)
    return low.primary >= Contrast.text && low.secondary >= Contrast.text && low.highlighted >= Contrast.text
      && low.well >= Contrast.text
  }

  // MARK: The model

  /// The frost under the glass in the search's room (the pane, unit square, y down, of a `size` pane): one color per
  /// sampled spot. The blur is taken as the mean of the picture over the blur's reach (±2 sigma, 53 pt each way): a
  /// Gaussian never goes past its sharpest local mean, so this is the safe side.
  public static func frost(_ look: NewPageBackdrop.Look, size: CGSize = paneSize, region: CGRect = wholePicture, samples: Int = 16) -> [RGBA] {
    spots(size: size, region: region, samples: samples).map { mean(look, around: $0, in: size, reach: 53) }
  }

  /// The sharp picture under the glass while its blur is pending: every dot.
  public static func sharp(_ look: NewPageBackdrop.Look, size: CGSize = paneSize, region: CGRect = wholePicture, samples: Int = 16) -> [RGBA] {
    spots(size: size, region: region, samples: samples).map { look.color(at: $0, in: size) }
  }

  private static func spots(size: CGSize, region: CGRect, samples: Int) -> [CGPoint] {
    let step: CGFloat = 1 / CGFloat(max(1, samples - 1))
    var out: [CGPoint] = []
    for row in 0..<samples {
      for column in 0..<samples {
        out.append(CGPoint(x: (region.minX + region.width * CGFloat(column) * step) * size.width,
                           y: (region.minY + region.height * CGFloat(row) * step) * size.height))
      }
    }
    return out
  }

  /// The glass over `base`: its tint composited on each spot.
  public static func glassSurfaces(_ base: [RGBA], tint: Tint) -> [RGBA] {
    base.map { tint.color.composited(over: $0, opacity: tint.opacity) }
  }

  /// The mean of the picture (or gradient) over a square `reach` points each way of `point`.
  private static func mean(_ look: NewPageBackdrop.Look, around point: CGPoint, in size: CGSize, reach: CGFloat) -> RGBA {
    var r = 0.0, g = 0.0, b = 0.0, n = 0.0
    let steps = 6
    for dy in -steps...steps {
      for dx in -steps...steps {
        let px: CGFloat = point.x + reach * CGFloat(dx) / CGFloat(steps)
        let py: CGFloat = point.y + reach * CGFloat(dy) / CGFloat(steps)
        let p = CGPoint(x: min(size.width - 1, max(0, px)), y: min(size.height - 1, max(0, py)))
        let c = look.color(at: p, in: size)
        r += c.r; g += c.g; b += c.b; n += 1
      }
    }
    return RGBA(r: r / n, g: g / n, b: b / n)
  }

  /// The highlighted row's tint (`LazySearchRaisedRow` with the glass's tint for the background): the tint in light,
  /// lifted 10 levels in dark.
  public static func highlightFace(_ tint: RGBA, dark: Bool) -> RGBA {
    dark ? tint.lighten(by: 10, invertInDarkMode: false) : tint
  }

  /// The highlighted row over the card's glass `surfaces`, as drawn: its `face` at `raisedStep` over each spot.
  public static func raisedSurfaces(_ surfaces: [RGBA], face: RGBA) -> [RGBA] {
    surfaces.map { face.composited(over: $0, opacity: raisedStep) }
  }

  /// The search's inks' lowest contrast over the glass `surfaces`: primary text (and the icons), secondary text, the
  /// highlighted row's text on its raised key (`raisedSurfaces` of `face`), and the placeholder in the carved well, the
  /// gray ones at `secondary` (brighter while typing in dark).
  public static func lowest(over surfaces: [RGBA], dark: Bool, face: RGBA, secondary: Double = secondaryInk)
    -> (primary: Double, secondary: Double, highlighted: Double, well: Double) {
    let ink = ink(dark: dark)
    let overlay = wellOverlay(dark: dark)
    let well = surfaces.map { overlay.ink.composited(over: $0, opacity: overlay.opacity) }
    return (ink.minimumContrast(over: surfaces, opacity: primaryInk),
            ink.minimumContrast(over: surfaces, opacity: secondary),
            ink.minimumContrast(over: raisedSurfaces(surfaces, face: face), opacity: primaryInk),
            ink.minimumContrast(over: well, opacity: secondary))
  }
}
