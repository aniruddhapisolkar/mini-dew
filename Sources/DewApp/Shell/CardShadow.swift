import AppKit
import Accelerate
import DewCore
import QuartzCore

/// The page cards' levitation shadow, on Core Animation: a soft lift below each card, black, stronger on a dark frame,
/// and no contact line all round it (design rule G2). The blurred shapes are drawn once per radius, appearance and
/// scale for a card just big enough for both corners (the slice), and each card's layer stretches it between the
/// corners (eight pieces: four corners, four edges), so a card that resizes or slides is never blurred again. Each
/// card's cut-out is baked into its pieces; a mask cutting out every card is put on only while one card's shadow can
/// fall on its neighbor (split screen), and there only while the cards move: once they have settled, every card's
/// cut-out is baked into each piece's own picture and the mask comes off.
///
/// The numbers (`lift`): 7 % light / 22 % dark, blur 6, 3 down.
/// The blur is Core Image's Gaussian with SwiftUI's radius as its sigma; checked against the reference pixels.
@MainActor
final class CardShadow: NSView {
  struct Card: Equatable {
    var rect: CGRect
    var cornerRadius: CGFloat
    var coverRadius: CGFloat
  }

  struct Layer: Hashable {
    var lightOpacity: Double
    var darkOpacity: Double
    var blur: CGFloat
    var x: CGFloat = 0
    var y: CGFloat
  }

  /// The shadow's layers: the cards' levitation, or a floating glass panel's (LiquidGlass.swift's `GlassPanelShadow`,
  /// `OuterShadowSlice.Spec.floatingPanel`, design rule G9: 14 % light / 38 % dark, blur 12, 2 right and 10 down,
  /// nothing above it; outside the panel only).
  struct Style: Hashable {
    var layers: [Layer]
    /// The layers are chained, not side by side: each shadow is cast by everything before it, the shape and the shadows
    /// already on it, so the contact shadow also darkens the soft one (about 1.3 × it past the edge). Measured on macOS
    /// 27 at 2x: side by side, the ⌘K panel's shadow was 5-9 levels lighter than the reference next to its edge.
    var stacked = false
    /// Nothing above the card's top edge, and beside it the shadow fades in from nothing over this many points down
    /// (`OuterShadowSlice.Spec.topFade`: eased, the stops 0, 0.156, 0.5, 0.844, 1). 0: as it falls, all round.
    var topFade: CGFloat = 0
    /// The room the shadow is drawn in past the card (the caller's reach), so nothing past it; the edge fades' reach
    /// too (`show`'s `fade`). Nil: as far as the blur goes.
    var limit: CGFloat?
    /// How far past a card its shadow reaches: `limit`, else an offset plus three blur radii.
    var reach: CGFloat { limit ?? (layers.map { max($0.y, abs($0.x)) + 3 * $0.blur }.max() ?? 0).rounded(.up) }
    func cornerExtent(cornerRadius: CGFloat) -> CGFloat { cornerRadius + reach }

    static let levitation = Style(layers: [Layer(lightOpacity: 0.07, darkOpacity: 0.22, blur: 6, y: 3)])
    /// The floating sidebar panel's (LiquidGlass.swift's `FloatingSidebarShadow`): a floating panel's, in its 48 pt room.
    /// One `.shadow` on the filled shape, the shape over it (stacked), cut out after.
    static let floatingSidebar = Style(layers: [floatingPanel], stacked: true, topFade: floatingPanelTopFade, limit: 48)
    /// Every floating glass panel's (`GlassPanelShadow`'s `.downward`), in its 40 pt room.
    static let glassPanel = Style(layers: [floatingPanel], stacked: true, topFade: floatingPanelTopFade, limit: 40)
    /// The sign-in card's glass and its app picture, which the first-launch intro reveals: the intro's own shadow (all
    /// round, with a contact line: `GlassPanelShadow`'s `.intro`, design rule X8), its layers side by side, so the
    /// intro's look doesn't change. The setup's app picture is `glassPanel`.
    static let glassPanelIntro = Style(layers: [Layer(lightOpacity: 0.11, darkOpacity: 0.32, blur: 16, y: 3),
                                                Layer(lightOpacity: 0.07, darkOpacity: 0.3, blur: 1.5, y: 0.5)])
    /// `OuterShadowSlice.Spec.floatingPanel` (design rule G9).
    private static let floatingPanel = Layer(lightOpacity: 0.14, darkOpacity: 0.38, blur: 12, x: 2, y: 10)
    /// `OuterShadowSlice.Spec.floatingPanelTopFade`.
    private static let floatingPanelTopFade: CGFloat = 16
  }

  let style: Style
  private var reach: CGFloat { style.reach }

  /// Each card's eight pieces: its four corners at their own size, its four edges stretched along it, outside the card.
  private var pieceLayers: [[CALayer]] = []
  /// Everything the shadow draws (the pieces), under the edge fades' mask (`fadeMask`) when there are any; the view's
  /// own layer keeps the split screen's mask.
  private let content = StillLayer()
  /// The edge fades (`show`'s `fade`): nothing past the room's edge, whole at the card's.
  private let fadeMask = StillLayer()
  private var fadePieces: [CALayer] = []
  private var fadeShown: FadeShown?
  /// The mask's plane as last made, kept for this shadow alone: a gap that changes with the window (an extension popup's,
  /// Lazy Search's sides in a live resize) replaces it instead of piling up.
  private var fadeMade: FadeImage?
  /// The pieces' layout the mask was last shown with (`FadePlane.layout`): another one takes its place at once.
  private var fadeLayout: [Int] = []
  private let maskLayer = StillShapeLayer()
  private var cards: [Card] = []

  /// What the pieces were last laid out for: a `show` of the same changes nothing.
  private struct Shown: Equatable {
    var cards: [Card]
    var cutouts: [Card] = []
    var dark: Bool
    var scale: CGFloat
    var size: CGSize
  }
  private var shown: Shown?

  /// What the fade mask was last made for.
  private struct FadeShown: Equatable {
    var fade: ShadowFade
    var frame: CGRect
    var scale: CGFloat
  }
  /// The mask's path is where the cards are now (it's kept while the pieces carry the cut themselves, so the next motion
  /// starts the mask from there).
  private var maskPathCurrent = false
  /// When the last motion of a piece or the mask ends (media time).
  private var motionEnds: CFTimeInterval = 0
  private var settleGeneration = 0
  /// How long the cards stay put before the cut is baked (a split drag's pauses, a live resize's steps keep the mask).
  private static let settleQuiet: Double = 0.2
  /// `DEW_SHADOW_TIMING=1`: a measuring switch. Each bake prints its main-thread time and size to stderr as
  /// `dew.shadow.bake ms=… px=… cards=…`, and each new slice `dew.shadow.slice ms=… px=… route=…`.
  private static let bakeTiming = ProcessInfo.processInfo.environment["DEW_SHADOW_TIMING"] == "1"

  init(style: Style = .levitation) {
    self.style = style
    super.init(frame: .zero)
    wantsLayer = true
    maskLayer.fillRule = .evenOdd
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// The cards casting the shadow, in this view's coordinates; `animation` moves them on the shell's curve.
  ///
  /// Each card's own cut-out (its cover shape) is baked into its pieces, and the pieces never cover the card past its
  /// corners: nothing is masked while one card shows, and the page's frames never reach a layer of this view. Only
  /// where a card's shadow can fall on another card (split screen: the gap is narrower than the shadow's reach) does
  /// one mask cut every card out, and only while the cards move: `settleQuiet` after the last motion each piece carries
  /// that cut in a picture of its own and the mask comes off (`settle`).
  ///
  /// `gated`: whether "Enable animations" off makes the move instant (`LayerMotion`'s rule). A shadow following a raw
  /// animation (the command bar's Tab press) passes false, so it keeps moving with its card.
  ///
  /// `cutouts`: cards that cut the shadow out but cast none here (theirs is drawn in another layer, the sliding side
  /// card's in its own host, `SideCardHostView`).
  ///
  /// `fade`: the room past `fadeFrame`'s edges (the first card's rect by default) before something cuts the shadow off,
  /// a window's edge: it fades to nothing within it, on the cards' motion. Only the room under the style's reach counts
  /// (`within`).
  func show(_ newCards: [Card], cutouts newCutouts: [Card] = [], fade: ShadowFade = .none, fadeFrame: CGRect? = nil,
            animation: Animation?, gated: Bool = true) {
    let cards = newCards.filter { $0.cornerRadius > 0 }
    let cutouts = newCutouts.filter { $0.cornerRadius > 0 }
    self.cards = cards
    guard let layer else { return }
    let dark = ColorMath.isDark(effectiveAppearance)
    let scale = window?.backingScaleFactor ?? 2
    if content.superlayer !== layer { layer.addSublayer(content) }
    if content.frame != layer.bounds { content.frame = layer.bounds }
    showFade(fade.within(reach: reach), frame: fadeFrame ?? cards.first?.rect, scale: scale, animation: animation, gated: gated)
    // Nothing new: every set below would change nothing (a motion under way goes on), and baked pieces stay baked.
    let now = Shown(cards: cards, cutouts: cutouts, dark: dark, scale: scale, size: bounds.size)
    guard now != shown else { return }
    shown = now
    while pieceLayers.count < cards.count {
      let pieces = (0..<8).map { _ -> CALayer in
        let piece = StillLayer()
        piece.actions = ["contents": NSNull()]
        content.addSublayer(piece)
        return piece
      }
      pieceLayers.append(pieces)
    }
    while pieceLayers.count > cards.count { pieceLayers.removeLast().forEach { $0.removeFromSuperlayer() } }
    let reach = self.reach
    // A card's shadow reaching another card: the one mask, cutting every card out.
    let all = cards + cutouts
    let overlaps = cards.indices.contains { i in
      all.indices.contains { j in i != j && cards[i].rect.insetBy(dx: -reach, dy: -reach).intersects(all[j].rect) }
    }
    for (layers, card) in zip(pieceLayers, cards) {
      guard let slice = Self.slice(style, cornerRadius: card.cornerRadius, coverRadius: card.coverRadius, dark: dark, scale: scale),
            card.rect.width >= 2 * slice.extent, card.rect.height >= 2 * slice.extent else {
        // A card smaller than two corners (a Lazy Search with one or two rows: 107 pt for the 128 the slices need) had no
        // shadow at all: its whole shadow drawn at its own size, on the first piece.
        layers.forEach { $0.isHidden = true }
        // Drawn for the card no longer than both corners need along a side longer than that (the strip at the top: the
        // window's width, 44 pt tall), the layer stretching its middle row or column, which is the same all along: drawn
        // at the window's width it took a 3 s main-thread stall on the first show (a plane the width squared, blurred on
        // the CPU).
        let corners = (2 * (max(card.cornerRadius, 1.53 * card.coverRadius) + style.reach) + 2).rounded(.up)
        let drawn = CGSize(width: min(card.rect.width, corners), height: min(card.rect.height, corners))
        if let whole = Self.whole(style, size: drawn, cornerRadius: card.cornerRadius, coverRadius: card.coverRadius, dark: dark,
                                  scale: scale), let piece = layers.first {
          piece.isHidden = false
          piece.contents = whole.image
          piece.contentsScale = scale
          let px = CGFloat(whole.image.width), py = CGFloat(whole.image.height)
          let stretchX = card.rect.width > drawn.width, stretchY = card.rect.height > drawn.height
          piece.contentsCenter = CGRect(x: stretchX ? (px / 2).rounded(.down) / px : 0, y: stretchY ? (py / 2).rounded(.down) / py : 0,
                                        width: stretchX ? 1 / px : 1, height: stretchY ? 1 / py : 1)
          LayerMotion.set(piece, frame: card.rect.insetBy(dx: -whole.reach, dy: -whole.reach), animation: animation, gated: gated)
        }
        continue
      }
      let frames = Self.pieceFrames(card.rect, reach: slice.reach, cap: slice.reach + slice.extent)
      for (index, piece) in layers.enumerated() {
        piece.isHidden = false
        // A short card's stretch (above) undone.
        if piece.contentsCenter != CGRect(x: 0, y: 0, width: 1, height: 1) { piece.contentsCenter = CGRect(x: 0, y: 0, width: 1, height: 1) }
        piece.contents = slice.pieces[index]
        piece.contentsScale = scale
        LayerMotion.set(piece, frame: frames[index], animation: animation, gated: gated)
      }
    }
    guard overlaps else {
      settleGeneration &+= 1
      settleTask?.cancel()
      settleTask = nil
      maskPathCurrent = false
      if layer.mask != nil { layer.mask = nil }
      return
    }
    let path = CGMutablePath()
    path.addRect(bounds.insetBy(dx: -reach, dy: -reach))
    for card in all {
      path.addPath(Shapes.roundedRect(card.rect, radius: card.coverRadius))
    }
    // Put on now. Its path moves with the cards from where they were when it was on, or the pieces carried the cut (it was
    // kept there); otherwise it's out of date and takes where the cards are going, at once.
    let attached = layer.mask === maskLayer
    if !attached { layer.mask = maskLayer }
    LayerMotion.set(maskLayer, path: path, animation: attached || maskPathCurrent ? animation : nil, gated: gated)
    maskPathCurrent = true
    if let animation, !gated || AnimationPolicy.app.enabled {
      motionEnds = max(motionEnds, CACurrentMediaTime() + animation.duration)
    }
    scheduleSettle()
  }

  /// The edge fades over everything drawn: a mask over `frame` grown by the reach, nothing past it, in up to six pieces
  /// (`fadePlane`): the fades' corners at their own size, the stretches between them one pixel wide or tall, so a panel
  /// that grows or moves (Lazy Search's rows, the theme picker's fit) is never blurred again. None: no mask, the shadow
  /// as it falls.
  private func showFade(_ fade: ShadowFade, frame: CGRect?, scale: CGFloat, animation: Animation?, gated: Bool) {
    guard !fade.isNone, let frame, frame.width > 0, frame.height > 0 else {
      fadeShown = nil
      if content.mask != nil { content.mask = nil }
      return
    }
    let reach = self.reach
    let outer = frame.insetBy(dx: -reach, dy: -reach)
    let now = FadeShown(fade: fade, frame: frame, scale: scale)
    guard now != fadeShown else { return }
    let attached = content.mask === fadeMask
    guard let result = Self.fadePlane(fade, reach: reach, size: outer.size, scale: scale, made: fadeMade) else {
      // Tried again on the next `show`.
      fadeShown = nil
      if content.mask != nil { content.mask = nil }
      return
    }
    let (plane, made) = result
    let moving = attached && fadeShown?.fade == fade && fadeShown?.scale == scale && fadeLayout == plane.layout
    fadeShown = now
    fadeMade = made
    fadeLayout = plane.layout
    while fadePieces.count < plane.pieces.count {
      let piece = StillLayer()
      piece.actions = ["contents": NSNull()]
      fadeMask.addSublayer(piece)
      fadePieces.append(piece)
    }
    // A piece made now (or a mask coming back) takes its place at once; one already there moves with the card. A new
    // layout also ends what was moving, where a frame stays the same (`set` leaves a motion on an unchanged frame).
    let motion = moving ? animation : nil
    if !moving {
      for layer in fadePieces + [fadeMask] { ["bounds.size", "position"].forEach { LayerMotion.stop(layer, $0) } }
    }
    for (k, piece) in fadePieces.enumerated() {
      piece.isHidden = k >= plane.pieces.count
      guard k < plane.pieces.count else { continue }
      piece.contents = plane.pieces[k].image
      piece.contentsScale = scale
      LayerMotion.set(piece, frame: plane.pieces[k].frame, animation: motion, gated: gated)
    }
    LayerMotion.set(fadeMask, frame: outer, animation: motion, gated: gated)
    if !attached { content.mask = fadeMask }
  }

  /// Bakes the cut once the cards have stood still for `settleQuiet` after their last motion (a later change starts over).
  private var settleTask: Task<Void, Never>?

  private func scheduleSettle() {
    if let main = window as? MainWindow, main.isResizingDivider {
      main.onDividerRelease(self) { $0.scheduleSettle() }
      return
    }
    settleGeneration &+= 1
    let generation = settleGeneration
    let wait = max(0, motionEnds - CACurrentMediaTime()) + Self.settleQuiet
    // One sleeper at a time: a split drag changes the cards every frame.
    settleTask?.cancel()
    settleTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(wait))
      guard !Task.isCancelled, let self, self.settleGeneration == generation else { return }
      self.settleTask = nil
      self.settle()
    }
  }

  /// The cards are at rest in split screen: each piece gets its own picture with every card's cover cut out, exactly what
  /// the mask cut from it, and the mask comes off, so the running pages' frames don't pay its offscreen pass. In one
  /// transaction with no actions: the same pixels before and after. The next change gives the pieces their slices again
  /// and puts the mask back, moving from here.
  private func settle() {
    guard let layer, layer.mask === maskLayer, let shown else { return }
    // Still moving (a motion that began later, a live resize): later.
    if inLiveResize || (window as? MainWindow)?.isResizingDivider == true || CACurrentMediaTime() < motionEnds {
      scheduleSettle()
      return
    }
    // Every picture or none: a piece that can't be made keeps the mask on.
    let started = Self.bakeTiming ? CACurrentMediaTime() : 0
    guard let pictures = bakedPieces(shown) else { return }
    if Self.bakeTiming {
      let pixels = pictures.joined().reduce(0) { $0 + $1.width * $1.height }
      let line = String(format: "dew.shadow.bake ms=%.3f px=%d cards=%d\n", (CACurrentMediaTime() - started) * 1000, pixels, pictures.count)
      FileHandle.standardError.write(Data(line.utf8))
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (layers, images) in zip(pieceLayers, pictures) where images.count == layers.count {
      for (piece, image) in zip(layers, images) { piece.contents = image }
    }
    layer.mask = nil
    CATransaction.commit()
  }

  /// Each card's eight pieces with every card's cover shape cut out (the mask's even-odd cut: one minus the covers'
  /// antialiased coverage), as `show` laid them out; an empty list for a card whose pieces are hidden.
  private func bakedPieces(_ shown: Shown) -> [[CGImage]]? {
    let covers = (shown.cards + shown.cutouts).map { (rect: $0.rect, path: Shapes.roundedRect($0.rect, radius: $0.coverRadius)) }
    var result: [[CGImage]] = []
    for card in shown.cards {
      guard let slice = Self.slice(style, cornerRadius: card.cornerRadius, coverRadius: card.coverRadius, dark: shown.dark,
                                   scale: shown.scale),
            card.rect.width >= 2 * slice.extent, card.rect.height >= 2 * slice.extent else {
        result.append([])
        continue
      }
      let frames = Self.pieceFrames(card.rect, reach: slice.reach, cap: slice.reach + slice.extent)
      var images: [CGImage] = []
      for (index, frame) in frames.enumerated() {
        guard let image = Self.cut(slice, piece: index, frame: frame, covers: covers, scale: shown.scale) else { return nil }
        images.append(image)
      }
      result.append(images)
    }
    return result
  }

  /// One piece as its layer shows it, with the covers cut out. Its pixels: a corner's are the slice's, 1:1; an edge's are
  /// stretched along the card as the layer stretches its slice (linear, edge pixels extended), to its frame's length in
  /// whole pixels. The covers are filled in the piece's own pixels, in this view's (top-down) points.
  ///
  /// The work is the piece's size only where it must be: a corner is copied, and an edge whose slice is the same all
  /// along it (`Slice.uniform`, every slice the cards use) is its slice's one row or column repeated, which is exactly
  /// what the stretch gives there; the cut is worked out only in the pixels the covers can reach. An edge that isn't
  /// uniform is stretched pixel by pixel (`stretched`). The same bytes either way.
  static func cut(_ slice: Slice, piece index: Int, frame: CGRect, covers: [(rect: CGRect, path: CGPath)],
                  scale: CGFloat) -> CGImage? {
    guard frame.width > 0, frame.height > 0 else { return slice.pieces[index] }
    let source = slice.rects[index]
    let sx = Int(source.minX), sy = Int(source.minY), sw = Int(source.width)
    let width = index == 4 || index == 5 ? max(1, Int((frame.width * scale).rounded())) : sw
    let height = index == 6 || index == 7 ? max(1, Int((frame.height * scale).rounded())) : Int(source.height)
    let count = width * height
    // The covers over this piece (one pixel's antialiasing past them included).
    let near = covers.filter { $0.rect.insetBy(dx: -1, dy: -1).intersects(frame) }
    var cover = [UInt8](repeating: 0, count: count)
    if !near.isEmpty {
      let drawn = cover.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
        // Rows top-down (the slice's), in this view's points: the frame's top left at the first pixel.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / frame.width, y: -CGFloat(height) / frame.height)
        context.translateBy(x: -frame.minX, y: -frame.minY)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        for item in near { context.addPath(item.path) }
        context.fillPath(using: .evenOdd)  // as the live mask's even-odd cut
        return true
      }
      guard drawn else { return nil }
    }
    guard slice.uniform[index] else {
      return stretched(slice, piece: index, width: width, height: height, cover: cover)
    }
    // Each cover's rect in the piece's pixels, two pixels wider each way: its fill and antialiasing lie inside.
    let toX = CGFloat(width) / frame.width, toY = CGFloat(height) / frame.height
    let boxes = near.compactMap { item -> (x: Range<Int>, y: Range<Int>)? in
      let x0 = max(0, Int(((item.rect.minX - frame.minX) * toX).rounded(.down)) - 2)
      let x1 = min(width, Int(((item.rect.maxX - frame.minX) * toX).rounded(.up)) + 2)
      let y0 = max(0, Int(((item.rect.minY - frame.minY) * toY).rounded(.down)) - 2)
      let y1 = min(height, Int(((item.rect.maxY - frame.minY) * toY).rounded(.up)) + 2)
      return x0 < x1 && y0 < y1 ? (x0..<x1, y0..<y1) : nil
    }
    let pixels = slice.pixels
    return slice.alpha.withUnsafeBufferPointer { alpha in
      // The slice's alpha at a piece pixel: a corner's own; an edge's row (top, bottom) or column (left, right), the same
      // all along it, so exactly the stretch's value.
      func base(_ x: Int, _ y: Int) -> UInt8 {
        switch index {
        case 4, 5: alpha[(sy + y) * pixels + sx]
        case 6, 7: alpha[sy * pixels + sx + x]
        default: alpha[(sy + y) * pixels + sx + x]
        }
      }
      return blackImage(width: width, height: height) { rgba in
        switch index {
        case 4, 5:
          for y in 0..<height {
            let row = rgba.baseAddress! + y * width
            row.update(repeating: Self.black(alpha[(sy + y) * pixels + sx]), count: width)
          }
        case 6, 7:
          for x in 0..<width { rgba[x] = Self.black(alpha[sy * pixels + sx + x]) }
          for y in 1..<max(1, height) { (rgba.baseAddress! + y * width).update(from: rgba.baseAddress!, count: width) }
        default:
          for y in 0..<height {
            for x in 0..<width { rgba[y * width + x] = Self.black(alpha[(sy + y) * pixels + sx + x]) }
          }
        }
        // The cut, as `stretched` makes it: alpha × (1 − cover), from the slice's value (two boxes may share pixels).
        for box in boxes {
          for y in box.y {
            for x in box.x {
              let i = y * width + x
              let c = cover[i]
              guard c != 0 else { continue }
              rgba[i] = Self.black(UInt8(max(0, min(255, (Float(base(x, y)) * (1 - Float(c) / 255)).rounded()))))
            }
          }
        }
      }
    }
  }

  /// An edge whose slice changes along it, stretched pixel by pixel (the layer's linear stretch, edge pixels extended), the
  /// covers cut out.
  private static func stretched(_ slice: Slice, piece index: Int, width: Int, height: Int, cover: [UInt8]) -> CGImage? {
    let source = slice.rects[index]
    let sx = Int(source.minX), sy = Int(source.minY), sw = Int(source.width), sh = Int(source.height)
    let count = width * height
    // Output pixel `i` of `to` over `from` source pixels: the two it reads and how far between them.
    func position(_ i: Int, _ to: Int, _ from: Int) -> (Int, Int, Float) {
      guard to != from else { return (i, i, 0) }
      let p = min(max((Float(i) + 0.5) * Float(from) / Float(to) - 0.5, 0), Float(from - 1))
      let low = Int(p.rounded(.down))
      return (low, min(low + 1, from - 1), p - Float(low))
    }
    let xs = (0..<width).map { position($0, width, sw) }
    var alpha = [Float](repeating: 0, count: count)
    for y in 0..<height {
      let (y0, y1, ty) = position(y, height, sh)
      let row0 = (sy + y0) * slice.pixels + sx, row1 = (sy + y1) * slice.pixels + sx
      for x in 0..<width {
        let (x0, x1, tx) = xs[x]
        let a0 = Float(slice.alpha[row0 + x0]), a1 = Float(slice.alpha[row0 + x1])
        let b0 = Float(slice.alpha[row1 + x0]), b1 = Float(slice.alpha[row1 + x1])
        let top = a0 + (a1 - a0) * tx, bottom = b0 + (b1 - b0) * tx
        alpha[y * width + x] = top + (bottom - top) * ty
      }
    }
    return blackImage(width: width, height: height) { rgba in
      for i in 0..<count {
        rgba[i] = black(UInt8(max(0, min(255, (alpha[i] * (1 - Float(cover[i]) / 255)).rounded()))))
      }
    }
  }

  /// The eight pieces' frames around `rect`, in the order of `Slice.pieces`: corners top left, top right, bottom left,
  /// bottom right (each `cap` square, reaching `cap − reach` into the card), then the edges top, bottom, left, right
  /// (`reach` thick, outside the card, between the corners).
  static func pieceFrames(_ rect: CGRect, reach: CGFloat, cap: CGFloat) -> [CGRect] {
    let outer = rect.insetBy(dx: -reach, dy: -reach)
    let between = CGSize(width: max(0, outer.width - 2 * cap), height: max(0, outer.height - 2 * cap))
    return [
      CGRect(x: outer.minX, y: outer.minY, width: cap, height: cap),
      CGRect(x: outer.maxX - cap, y: outer.minY, width: cap, height: cap),
      CGRect(x: outer.minX, y: outer.maxY - cap, width: cap, height: cap),
      CGRect(x: outer.maxX - cap, y: outer.maxY - cap, width: cap, height: cap),
      CGRect(x: outer.minX + cap, y: outer.minY, width: between.width, height: reach),
      CGRect(x: outer.minX + cap, y: outer.maxY - reach, width: between.width, height: reach),
      CGRect(x: outer.minX, y: outer.minY + cap, width: reach, height: between.height),
      CGRect(x: outer.maxX - reach, y: outer.minY + cap, width: reach, height: between.height),
    ]
  }

  /// Scales and fades the shadow with its card's own transition: the shadow grows and shrinks with it. `point`: the
  /// scale's anchor in this view's (top-down) coordinates, the card's anchor point there. Inserting: from `scale` and
  /// clear to full size and opaque.
  func transition(scale: CGFloat, about point: CGPoint, inserting: Bool, animation: Animation, gated: Bool = true) {
    guard let layer else { return }
    let dx = point.x - layer.bounds.width * layer.anchorPoint.x
    let dy = point.y - layer.bounds.height * layer.anchorPoint.y
    var small = CATransform3DMakeTranslation(dx, dy, 0)
    small = CATransform3DScale(small, scale, scale, 1)
    small = CATransform3DTranslate(small, -dx, -dy, 0)
    if inserting {
      // A reused shadow may still be running its last card's leaving fade and shrink, and its presentation is that
      // card's last frame: both are stopped, and the new card's comes in from `scale` and clear explicitly (before,
      // it didn't scale in at all, or from the old anchor, part-visible).
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      LayerMotion.stop(layer, "opacity")
      layer.removeAnimation(forKey: "dew.transform")
      layer.opacity = 0
      layer.transform = small
      CATransaction.commit()
      LayerMotion.set(layer, "opacity", to: 1, animation: animation, gated: gated)
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.transform = CATransform3DIdentity
      CATransaction.commit()
      if !gated || AnimationPolicy.app.enabled, let grow = animation.caAnimation(keyPath: "transform", in: layer) as? CABasicAnimation {
        grow.fromValue = NSValue(caTransform3D: small)
        grow.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        LayerMotion.startsShown(grow)
        layer.add(grow, forKey: "dew.transform")
      }
    } else {
      LayerMotion.set(layer, "opacity", to: 0, animation: animation, gated: gated)
      LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: small), animation: animation, gated: gated)
    }
  }

  // MARK: The slice

  private struct SliceKey: Hashable {
    var style: Style
    var cornerRadius: CGFloat
    var coverRadius: CGFloat
    var dark: Bool
    var scale: CGFloat
  }

  /// A card's shadow, cut into its eight pieces (`pieceFrames`' order), and how far its corners reach into the card.
  struct Slice {
    var pieces: [CGImage]
    var extent: CGFloat
    /// The style's reach in whole pixels.
    var reach: CGFloat
    /// The whole slice's alpha (top-down rows, `pixels` square) and each piece's pixels in it (`pieces`' order): what a
    /// baked piece is made from.
    var alpha: [UInt8]
    var pixels: Int
    var rects: [CGRect]
    /// For each piece, whether it's the same all along the card (true for the corners, which aren't stretched): an edge
    /// whose every row (top, bottom) or column (left, right) is one value, so its stretch is that value repeated.
    var uniform: [Bool]
  }

  private static var slices: [SliceKey: Slice] = [:]

  private struct WholeKey: Hashable {
    var slice: SliceKey
    var width: Int
    var height: Int
  }
  private static var wholes: [WholeKey: (image: CGImage, reach: CGFloat)] = [:]

  /// A card's whole shadow at its own size, for a card too small to slice: the same layers, blur and cut-out as `slice`,
  /// on a square plane (the blur's) of the card's longer side, cropped to the card plus `reach` all round.
  static func whole(_ style: Style, size: CGSize, cornerRadius: CGFloat, coverRadius: CGFloat, dark: Bool,
                    scale: CGFloat) -> (image: CGImage, reach: CGFloat)? {
    guard scale > 0, size.width > 0, size.height > 0 else { return nil }
    let w = Int((size.width * scale).rounded()), h = Int((size.height * scale).rounded())
    let key = WholeKey(slice: SliceKey(style: style, cornerRadius: cornerRadius, coverRadius: coverRadius, dark: dark, scale: scale),
                       width: w, height: h)
    if let made = wholes[key] { return made }
    let reach = (style.reach * scale).rounded(.up) / scale
    let r = Int((reach * scale).rounded())
    let pixels = max(w, h) + 2 * r
    let count = pixels * pixels
    let side = CGFloat(pixels) / scale
    let cardW = CGFloat(w) / scale, cardH = CGFloat(h) / scale
    // The card at the plane's top left, `reach` in (Core Graphics' origin is at the bottom: its y from there).
    let cardY = side - reach - cardH
    func coverage(_ path: CGPath, alpha: Double) -> [Float]? {
      var mask = [UInt8](repeating: 0, count: count)
      let drawn = mask.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(data: bytes.baseAddress, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
        context.scaleBy(x: scale, y: scale)
        context.setAlpha(alpha)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.addPath(path)
        context.fillPath()
        return true
      }
      return drawn ? mask.map { Float($0) / 255 } : nil
    }
    guard var total = layersCoverage(style, dark: dark, scale: scale, pixels: pixels, shape: { dx, down, alpha in
      coverage(Shapes.roundedRect(CGRect(x: reach + dx, y: cardY - down, width: cardW, height: cardH), radius: cornerRadius), alpha: alpha)
    }) else { return nil }
    Self.fadeIn(&total, width: pixels, height: pixels, top: reach, over: style.topFade, scale: scale)
    guard let cover = coverage(Shapes.roundedRect(CGRect(x: reach, y: cardY, width: cardW, height: cardH), radius: coverRadius), alpha: 1)
    else { return nil }
    for i in 0..<count { total[i] *= 1 - cover[i] }
    let alpha = total.map { UInt8(max(0, min(255, ($0 * 255).rounded()))) }
    guard let image = blackImage(alpha: alpha, width: pixels, height: pixels)?
      .cropping(to: CGRect(x: 0, y: 0, width: w + 2 * r, height: h + 2 * r)) else { return nil }
    wholes[key] = (image, reach)
    return (image, reach)
  }

  /// The blurred shapes of a card just big enough for both corners, with `reach` around it, with the card's cover shape
  /// cut out (what the mask did), cut into its corners and edges. Blurred on the CPU by Accelerate, a true Gaussian
  /// with SwiftUI's radius as its sigma and the edges extended (Core Image's `clampedToExtent`), in the slice's own
  /// sRGB values as Core Image's sRGB working space did. Core Image was the first thing in the launch to use it, so the
  /// window's first layout paid its setup: 73 to 81 ms (the launch lines, `dew.shell.cardShadow`); a 240-pixel
  /// slice takes Accelerate well under a millisecond.
  ///
  /// The corners reach the corner's extent into the card, and at least the cover's corner (a continuous corner runs
  /// 1.53 radii along each edge), in whole pixels so the pieces cut cleanly; the 2 pt between them is the stretched
  /// edge.
  static func slice(_ style: Style, cornerRadius: CGFloat, coverRadius: CGFloat, dark: Bool, scale: CGFloat) -> Slice? {
    let key = SliceKey(style: style, cornerRadius: cornerRadius, coverRadius: coverRadius, dark: dark, scale: scale)
    if let slice = slices[key] { return slice }
    guard scale > 0 else { return nil }
    let started = bakeTiming ? CACurrentMediaTime() : 0
    defer {
      if bakeTiming, let made = slices[key] {
        let line = String(format: "dew.shadow.slice ms=%.3f px=%d route=%@\n", (CACurrentMediaTime() - started) * 1000, made.pixels * made.pixels,
                          style == .levitation ? RenderPath.chosen.rawValue : "own")
        FileHandle.standardError.write(Data(line.utf8))
      }
    }
    let reach = (style.reach * scale).rounded(.up) / scale
    let extent = (max(style.cornerExtent(cornerRadius: cornerRadius), 1.52866483 * coverRadius) * scale).rounded(.up) / scale
    let inner = 2 * extent + 2
    let side = inner + 2 * reach
    let pixels = Int((side * scale).rounded())
    guard pixels > 0 else { return nil }
    let count = pixels * pixels
    // An alpha mask of `path`, at `alpha`.
    func coverage(_ path: CGPath, alpha: Double) -> [Float]? {
      var mask = [UInt8](repeating: 0, count: count)
      let drawn = mask.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(data: bytes.baseAddress, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
        context.scaleBy(x: scale, y: scale)
        context.setAlpha(alpha)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.addPath(path)
        context.fillPath()
        return true
      }
      return drawn ? mask.map { Float($0) / 255 } : nil
    }
    // The layers' coverage, composited: each over the ones before it (`a + below × (1 − a)`), all black. The cards' own
    // style is the slice SwiftUI's `ImageRenderer` draws, drawn by RenderBox (`RenderBoxShadow`, exact: the same bytes
    // on every Mac), when the slice is that one (the same canvas: its corners reach the corner's extent);
    // `DEW_RENDER=public` (the default) draws it with the Metal port of RenderBox's blur (`BlurMetal`); otherwise, and
    // for the other styles or with `DEW_RENDER=cg`, the app's own Gaussian.
    var total = [Float](repeating: 0, count: count)
    if let picture = renderBoxSlice(style, cornerRadius: cornerRadius, dark: dark, scale: scale, side: side, inner: inner, reach: reach,
                                    extent: extent), picture.width == pixels, picture.height == pixels {
      for i in 0..<count { total[i] = Float(picture.alpha[i]) / 255 }
    } else {
      // The card's shape moved down (Core Graphics' origin is at the bottom: "down" is −y).
      guard let layers = layersCoverage(style, dark: dark, scale: scale, pixels: pixels, shape: { dx, down, alpha in
        coverage(Shapes.roundedRect(CGRect(x: reach + dx, y: reach - down, width: inner, height: inner), radius: cornerRadius), alpha: alpha)
      }) else { return nil }
      total = layers
    }
    // Nothing above the card, fading in beside it (`topFade`): the shape and its shadow under the top mask.
    Self.fadeIn(&total, width: pixels, height: pixels, top: reach, over: style.topFade, scale: scale)
    // The cut-out: nothing under the card's cover shape, its edge antialiased as the mask's was.
    guard let cover = coverage(Shapes.roundedRect(CGRect(x: reach, y: reach, width: inner, height: inner), radius: coverRadius), alpha: 1)
    else { return nil }
    for i in 0..<count { total[i] *= 1 - cover[i] }
    let alpha = total.map { UInt8(max(0, min(255, ($0 * 255).rounded()))) }
    guard let image = blackImage(alpha: alpha, width: pixels, height: pixels) else { return nil }
    // The pieces, in the image's pixels (top-down rows, as it shows).
    let r = Int((reach * scale).rounded())
    let c = Int(((reach + extent) * scale).rounded())
    let mid = pixels - 2 * c
    guard mid > 0 else { return nil }
    let rects = [
      CGRect(x: 0, y: 0, width: c, height: c),
      CGRect(x: pixels - c, y: 0, width: c, height: c),
      CGRect(x: 0, y: pixels - c, width: c, height: c),
      CGRect(x: pixels - c, y: pixels - c, width: c, height: c),
      CGRect(x: c, y: 0, width: mid, height: r),
      CGRect(x: c, y: pixels - r, width: mid, height: r),
      CGRect(x: 0, y: c, width: r, height: mid),
      CGRect(x: pixels - r, y: c, width: r, height: mid),
    ]
    let pieces = rects.compactMap { image.cropping(to: $0) }
    guard pieces.count == rects.count else { return nil }
    let uniform = rects.indices.map { index -> Bool in
      let x0 = Int(rects[index].minX), y0 = Int(rects[index].minY), w = Int(rects[index].width), h = Int(rects[index].height)
      switch index {
      case 4, 5: return (y0..<y0 + h).allSatisfy { y in (x0..<x0 + w).allSatisfy { alpha[y * pixels + $0] == alpha[y * pixels + x0] } }
      case 6, 7: return (x0..<x0 + w).allSatisfy { x in (y0..<y0 + h).allSatisfy { alpha[$0 * pixels + x] == alpha[y0 * pixels + x] } }
      default: return true
      }
    }
    let slice = Slice(pieces: pieces, extent: extent, reach: reach, alpha: alpha, pixels: pixels, rects: rects, uniform: uniform)
    slices[key] = slice
    return slice
  }

  /// Makes the cards' slices for the main screen's scale, light and dark, off the main thread (RenderBox's first picture
  /// is slow): the radius is the cards' at the OS's default window corner, as `WindowCorners` falls back to.
  static func warmUpSlices() {
    let windowRadius: CGFloat
    if #available(macOS 26, *) { windowRadius = 16 } else { windowRadius = 10 }
    let cornerRadius = ShellGeometry.cardCornerRadius(windowCornerRadius: windowRadius)
    let scale = NSScreen.main?.backingScaleFactor ?? 2
    let style = Style.levitation
    let reach = (style.reach * scale).rounded(.up) / scale
    let extent = (max(style.cornerExtent(cornerRadius: cornerRadius), 1.52866483 * cornerRadius) * scale).rounded(.up) / scale
    guard reach == style.reach, extent == style.cornerExtent(cornerRadius: cornerRadius) else { return }
    let inner = 2 * extent + 2, side = inner + 2 * reach
    RenderBoxShadow.warmUp([false, true].map { dark in
      RenderBoxShadow.Request(canvas: CGSize(width: side, height: side), card: CGRect(x: reach, y: reach, width: inner, height: inner),
                                  cornerRadius: cornerRadius, continuous: WindowCorners.layerCurve == .continuous,
                                  layers: style.layers.map { .init(alpha: dark ? $0.darkOpacity : $0.lightOpacity, blur: $0.blur, y: $0.y) },
                                  scale: scale)
    })
  }

  /// The slice for the cards' levitation shadow, by RenderBox: a frame of `2 × cornerExtent + 2` padded by the reach,
  /// both layers' shapes (the corner in the window's style) drawn as `ImageRenderer` has them drawn. Nil for another
  /// style, a slice of another canvas, or when RenderBox can't (the caller blurs on its own).
  private static func renderBoxSlice(_ style: Style, cornerRadius: CGFloat, dark: Bool, scale: CGFloat, side: CGFloat, inner: CGFloat,
                                     reach: CGFloat, extent: CGFloat) -> (alpha: [UInt8], width: Int, height: Int)? {
    guard style == .levitation, reach == style.reach, extent == style.cornerExtent(cornerRadius: cornerRadius) else { return nil }
    return RenderBoxShadow.alpha(canvas: CGSize(width: side, height: side), card: CGRect(x: reach, y: reach, width: inner, height: inner),
                                     cornerRadius: cornerRadius, continuous: WindowCorners.layerCurve == .continuous,
                                     layers: style.layers.map { .init(alpha: dark ? $0.darkOpacity : $0.lightOpacity, blur: $0.blur, y: $0.y) },
                                     scale: scale)
  }

  /// `topFade`'s mask on a plane (rows from the top): nothing above `top` (points), fading in from nothing to whole
  /// `over` points below it on eased stops (0, 0.156, 0.5, 0.844, 1, a linear gradient between them, sampled at each
  /// row's center). Nothing when `over` is 0.
  static func fadeIn(_ plane: inout [Float], width: Int, height: Int, top: CGFloat, over: CGFloat, scale: CGFloat) {
    guard over > 0, scale > 0 else { return }
    let ease: [Float] = [0, 0.156, 0.5, 0.844, 1]
    for row in 0..<height {
      let t = Float(((CGFloat(row) + 0.5) / scale - top) / over)
      let f: Float
      if t <= 0 {
        f = 0
      } else if t >= 1 {
        f = 1
      } else {
        let p = t * 4, i = min(3, Int(p))
        f = ease[i] + (ease[i + 1] - ease[i]) * (p - Float(i))
      }
      guard f < 1 else { continue }
      for x in 0..<width { plane[row * width + x] *= f }
    }
  }

  /// The edge fades' mask, in pieces laid out over a frame of `size` (the card's fade frame grown by `reach`, the card at
  /// (`reach`, `reach`)): Surfaces.swift's `ShadowFade.drawMask`. Each limited edge's room is a rectangle feathered inward
  /// on that edge alone (a Gaussian of a fifth of its gap, 0.6 of the gap in), so it is nothing at the room's edge and
  /// whole at the card's, and the edges' masks multiply; where a rounded corner joins two limited edges with the bottom
  /// (`cornerRadius`, a window's corner) they are one rounded rectangle, feathered by the narrower gap.
  ///
  /// Only near the limited edges does the mask change: it is made on a small plane holding them (`2 × reach + the corner`
  /// each, a pixel between) and the rest is that pixel stretched, so a panel of any size has the same pieces; a panel
  /// too small for that gets its whole mask at its own size.
  struct FadePlane {
    var pieces: [(image: CGImage, frame: CGRect)]
    /// The plane's cells and whether they stretch: the same layout moves its pieces, another replaces them.
    var layout: [Int]
  }

  /// A mask plane as made (`fadeImage`), and what for.
  struct FadeImage {
    fileprivate var key: FadeKey
    var image: CGImage
    var columns: [Int]
    var rows: [Int]
  }

  fileprivate struct FadeKey: Hashable {
    var fade: ShadowFade
    var reach: CGFloat
    var scale: CGFloat
    /// The frame in pixels where a whole mask is made (0 where the pieces stretch).
    var width: Int
    var height: Int
  }
  /// `made`: the plane this shadow last made, used again when it's the same.
  static func fadePlane(_ fade: ShadowFade, reach: CGFloat, size: CGSize, scale: CGFloat,
                        made previous: FadeImage?) -> (FadePlane, FadeImage)? {
    guard scale > 0, !fade.isNone else { return nil }
    let wp = Int((size.width * scale).rounded()), hp = Int((size.height * scale).rounded())
    guard wp > 0, hp > 0 else { return nil }
    let margin = Int(((2 * reach + fade.cornerRadius) * scale).rounded(.up))
    let lp = fade.leading != nil ? margin : 0, rp = fade.trailing != nil ? margin : 0, bp = fade.bottom != nil ? margin : 0
    // Pixel columns: the left fade, a stretched pixel, the right fade (or the whole width); rows: a stretched pixel, then
    // the bottom fade (or the whole height). Nothing is limited above.
    let stretchX = lp + rp + 1 < wp, stretchY = bp + 1 < hp
    let columns = stretchX ? [lp, 1, rp] : [wp]
    let rows = stretchY ? [1, bp] : [hp]
    let key = FadeKey(fade: fade, reach: reach, scale: scale, width: stretchX ? 0 : wp, height: stretchY ? 0 : hp)
    let made: FadeImage
    if let previous, previous.key == key {
      made = previous
    } else {
      guard let image = fadeImage(fade, reach: reach, full: (wp, hp), columns: columns, rows: rows, scale: scale) else { return nil }
      made = FadeImage(key: key, image: image, columns: columns, rows: rows)
    }
    // The pieces: each cell of the plane at its own size, the stretched ones across the rest of the frame.
    func spans(_ cells: [Int], full: Int, stretched: Bool) -> [(source: Int, length: Int, at: Int, to: Int)] {
      guard stretched else { return [(0, full, 0, full)] }
      if cells.count == 3 {
        return [(0, cells[0], 0, cells[0]), (cells[0], 1, cells[0], full - cells[2]), (cells[0] + 1, cells[2], full - cells[2], full)]
      }
      return [(0, 1, 0, full - cells[1]), (1, cells[1], full - cells[1], full)]
    }
    var pieces: [(image: CGImage, frame: CGRect)] = []
    for column in spans(made.columns, full: wp, stretched: stretchX) where column.length > 0 && column.to > column.at {
      for row in spans(made.rows, full: hp, stretched: stretchY) where row.length > 0 && row.to > row.at {
        guard let image = made.image.cropping(to: CGRect(x: column.source, y: row.source, width: column.length, height: row.length))
        else { return nil }
        let frame = CGRect(x: CGFloat(column.at) / scale, y: CGFloat(row.at) / scale,
                           width: CGFloat(column.to - column.at) / scale, height: CGFloat(row.to - row.at) / scale)
        pieces.append((image, frame))
      }
    }
    return (FadePlane(pieces: pieces, layout: made.columns + made.rows + [stretchX ? 1 : 0, stretchY ? 1 : 0]), made)
  }

  /// The mask's plane (`columns` × `rows` pixels, rows from the top), the full frame's (`full` pixels) with its stretched
  /// middle taken out: the far edges' rooms move in by what was taken out.
  private static func fadeImage(_ fade: ShadowFade, reach: CGFloat, full: (Int, Int), columns: [Int], rows: [Int],
                                scale: CGFloat) -> CGImage? {
    let width = columns.reduce(0, +), height = rows.reduce(0, +)
    let count = width * height
    let size = CGSize(width: CGFloat(full.0) / scale, height: CGFloat(full.1) / scale)
    let cutX = CGFloat(full.0 - width) / scale, cutY = CGFloat(full.1 - height) / scale
    // Past an edge with no limit the room runs well off the mask, so nothing there fades.
    let outside = size.width + size.height + 2 * reach
    /// The room, feathered: each limited edge moved in by 0.6 of its own gap; on the plane (the far edges moved in).
    func room(leading: CGFloat?, bottom: CGFloat?, trailing: CGFloat?) -> CGRect {
      let minX = leading.map { reach - $0 + 0.6 * $0 } ?? -outside
      let maxX = trailing.map { size.width - reach + $0 - 0.6 * $0 - cutX } ?? size.width + outside
      let maxY = bottom.map { size.height - reach + $0 - 0.6 * $0 - cutY } ?? size.height + outside
      return CGRect(x: minX, y: -outside, width: max(0, maxX - minX), height: max(0, maxY + outside))
    }
    /// The room's rect (or rounded rect) filled, then blurred.
    func limit(_ rect: CGRect, blur: CGFloat, cornerRadius: CGFloat = 0) -> [Float]? {
      var mask = [UInt8](repeating: 0, count: count)
      let drawn = mask.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
        // Points from the top left (rows from the top).
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.addPath(cornerRadius > 0 ? Shapes.continuous(rect, radius: cornerRadius) : CGPath(rect: rect, transform: nil))
        context.fillPath()
        return true
      }
      guard drawn else { return nil }
      var plane = mask.map { Float($0) / 255 }
      gaussianBlur(&plane, width: width, height: height, sigma: Float(blur * scale))
      return plane
    }
    var total = [Float](repeating: 1, count: count)
    func multiply(_ plane: [Float]?) -> Bool {
      guard let plane else { return false }
      for i in 0..<count { total[i] *= plane[i] }
      return true
    }
    let limited = [fade.leading, fade.bottom, fade.trailing].compactMap { $0 }
    if fade.cornerRadius > 0, fade.bottom != nil, limited.count >= 2, let narrowest = limited.min() {
      guard multiply(limit(room(leading: fade.leading, bottom: fade.bottom, trailing: fade.trailing), blur: 0.2 * narrowest,
                           cornerRadius: max(0, fade.cornerRadius - 0.6 * narrowest))) else { return nil }
    } else {
      if let leading = fade.leading, !multiply(limit(room(leading: leading, bottom: nil, trailing: nil), blur: 0.2 * leading)) { return nil }
      if let bottom = fade.bottom, !multiply(limit(room(leading: nil, bottom: bottom, trailing: nil), blur: 0.2 * bottom)) { return nil }
      if let trailing = fade.trailing, !multiply(limit(room(leading: nil, bottom: nil, trailing: trailing), blur: 0.2 * trailing)) { return nil }
    }
    return blackImage(alpha: total.map { UInt8(max(0, min(255, ($0 * 255).rounded()))) }, width: width, height: height)
  }

  /// Premultiplied black in sRGB: only the alpha byte carries anything.
  private static func blackImage(alpha: [UInt8], width: Int, height: Int) -> CGImage? {
    var rgba = [UInt8](repeating: 0, count: alpha.count * 4)
    for i in 0..<alpha.count { rgba[i * 4 + 3] = alpha[i] }
    return rgba.withUnsafeMutableBytes { bytes in
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
      return context.makeImage()
    }
  }

  /// A pixel of `blackImage`'s bytes as one word: premultiplied black, `alpha` in its alpha byte (the fourth).
  private static func black(_ alpha: UInt8) -> UInt32 { (UInt32(alpha) << 24).littleEndian }

  /// `blackImage`'s picture from its pixels as words (`black`), filled in place: the same bytes, made without the alpha
  /// plane and its pass.
  private static func blackImage(width: Int, height: Int, fill: (UnsafeMutableBufferPointer<UInt32>) -> Void) -> CGImage? {
    var rgba = [UInt32](repeating: 0, count: width * height)
    rgba.withUnsafeMutableBufferPointer { fill($0) }
    return rgba.withUnsafeMutableBytes { bytes in
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
      return context.makeImage()
    }
  }

  /// The layers' coverage, black, on a square plane of `pixels`; `shape(dx, down, alpha)` is the card's shape moved `dx`
  /// right and `down` points at `alpha`. Side by side (`Cast`), each layer's blurred shape lies over the ones before it (`a + below ×
  /// (1 − a)`). Stacked (`Style.stacked`), each shadow is the blur of everything before it (the shape over its shadows so
  /// far) moved down, at the layer's opacity, under it: the shape's own coverage stays in, for the cover to cut out.
  private static func layersCoverage(_ style: Style, dark: Bool, scale: CGFloat, pixels: Int,
                                     shape: (_ dx: CGFloat, _ down: CGFloat, _ alpha: Double) -> [Float]?) -> [Float]? {
    let count = pixels * pixels
    func opacity(_ layer: Layer) -> Double { dark ? layer.darkOpacity : layer.lightOpacity }
    guard style.stacked else {
      var total = [Float](repeating: 0, count: count)
      for layer in style.layers {
        guard var plane = shape(layer.x, layer.y, opacity(layer)) else { return nil }
        gaussianBlur(&plane, side: pixels, sigma: Float(layer.blur * scale))
        for i in 0..<count { total[i] = plane[i] + total[i] * (1 - plane[i]) }
      }
      return total
    }
    // The view after `n` shadows, moved `dx` right and `down`: the one before over its shadow.
    func view(_ n: Int, dx: CGFloat, down: CGFloat) -> [Float]? {
      guard n > 0 else { return shape(dx, down, 1) }
      let layer = style.layers[n - 1]
      guard var above = view(n - 1, dx: dx, down: down), var cast = view(n - 1, dx: dx + layer.x, down: down + layer.y) else { return nil }
      gaussianBlur(&cast, side: pixels, sigma: Float(layer.blur * scale))
      let alpha = Float(opacity(layer))
      for i in 0..<count { above[i] += alpha * cast[i] * (1 - above[i]) }
      return above
    }
    return view(style.layers.count, dx: 0, down: 0)
  }

  /// A separable Gaussian of `sigma` pixels over a square plane, 3 sigma each way, the edge pixels extended past the edges.
  private static func gaussianBlur(_ plane: inout [Float], side: Int, sigma: Float) {
    gaussianBlur(&plane, width: side, height: side, sigma: sigma)
  }

  /// `gaussianBlur(_:side:sigma:)` over a `width` × `height` plane.
  private static func gaussianBlur(_ plane: inout [Float], width: Int, height: Int, sigma: Float) {
    guard sigma > 0, width > 0, height > 0 else { return }
    let radius = Int((3 * sigma).rounded(.up))
    var kernel = (-radius...radius).map { x -> Float in exp(-Float(x * x) / (2 * sigma * sigma)) }
    let sum = kernel.reduce(0, +)
    kernel = kernel.map { $0 / sum }
    var scratch = [Float](repeating: 0, count: plane.count)
    let rowBytes = width * MemoryLayout<Float>.stride
    plane.withUnsafeMutableBytes { src in
      scratch.withUnsafeMutableBytes { dst in
        var a = vImage_Buffer(data: src.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
        var b = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
        let n = UInt32(kernel.count)
        // Across, into the scratch plane; then down, back into the plane.
        vImageConvolve_PlanarF(&a, &b, nil, 0, 0, kernel, 1, n, 0, vImage_Flags(kvImageEdgeExtend))
        vImageConvolve_PlanarF(&b, &a, nil, 0, 0, kernel, n, 1, 0, vImage_Flags(kvImageEdgeExtend))
      }
    }
  }
}

/// Where a panel's shadow stops short of its reach (the room it's given): `leading`, `bottom`, `trailing`, the room
/// past that edge before something cuts the shadow off (a window's edge), where it fades to nothing, following a
/// window's rounded corner where two of them meet (`cornerRadius`). nil, or room as far as the shadow reaches: as it
/// falls. Nothing is above a panel's shadow anyway (its style's `topFade`).
struct ShadowFade: Hashable {
  var leading: CGFloat?
  var bottom: CGFloat?
  var trailing: CGFloat?
  /// The corner radius where two limited edges meet (a window's corner); 0: square.
  var cornerRadius: CGFloat = 0

  /// No fades: the shadow as it falls.
  static let none = ShadowFade()

  var isNone: Bool { leading == nil && bottom == nil && trailing == nil }

  /// Only the room under `reach` (the rest needs no fade); a gap of nothing fades within a quarter point.
  func within(reach: CGFloat) -> ShadowFade {
    func room(_ value: CGFloat?) -> CGFloat? { value.flatMap { $0 < reach ? max(0.25, $0) : nil } }
    return ShadowFade(leading: room(leading), bottom: room(bottom), trailing: room(trailing), cornerRadius: cornerRadius)
  }
}
