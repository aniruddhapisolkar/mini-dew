import AppKit
import CoreImage
import DewCore
import IOSurface

/// A new page's backdrop in its card, on Core Animation: the dithered picture where its look has one (`look.picture`,
/// `BackdropArt`: the 4 daily backgrounds and 8 Custom presets), filling the space it reaches (aspect fill, centered)
/// and scaled without smoothing so its dots stay crisp; else the gradient (`NewPageLook`), 33 samples along its ray so
/// it mixes in sRGB like CSS, linear along its angle or radial in its ellipse, the last color carrying on past the
/// end. Drawn by RenderBox as SwiftUI's `Canvas` fill draws it (`SwiftUIGradient`), dither included; Core Graphics only
/// where RenderBox can't be reached. While it shows, the palette takes its colors from it (`apply(wallpaper:)`, and
/// `showsWallpaper` while any backdrop is counted shown); it's looked at again when the day changes (the system's
/// `NSCalendarDayChanged`: at midnight, on a clock or time zone change, on waking on a new day), so one left on screen
/// moves on to the next day's. An incognito new page is `IncognitoNewPage`'s.
///
/// Frosted (`NewPageFrost`: a Dew Agent chat's tab, where the picture's dots fought the words over it):
/// the picture blurred to its soft colors (28 pt, its edges normalized to keep the picture's color, as an opaque
/// blur's are), under a veil toward the window's appearance (white at 55 % in light, black at 50 % in dark). A blur
/// radius of 28 spreads like a Gaussian of 26.5 pt's deviation (`frostBlurSigma`, fitted to reference captures), mixed
/// in sRGB's encoded values as Core Animation mixes them. A still picture, so it's blurred once per size (Core Image in
/// sRGB, at a quarter of the screen's scale: nothing finer survives the blur) and shown stretched smooth; a gradient
/// has nothing a 28 pt blur changes, so it only takes the veil.
///
/// Three ways to draw the gradient, picked by the app's render flag (`DEW_RENDER`, `RenderPath`): `public` (the
/// default: the app's own Metal shader doing RenderBox's arithmetic, public API only, the same bytes), `renderbox`
/// (a test arm) and `cg` (Core Graphics, 1-2 levels off). Bounded cache of rendered `.public` Metal
/// gradient surfaces (`IOSurface`, max 2 entries) shared across `NewPage` instances so repeated `⌘T` opens hit a cached
/// `IOSurface` (0.05 ms) instead of blocking the main thread on `MTLCommandBuffer.waitUntilCompleted()`. Exact same
/// Metal bytes.
private struct NewPageGradientCacheKey: Equatable, Sendable {
  var look: NewPageBackdrop.Look
  var pointWidthBits: UInt64
  var pointHeightBits: UInt64
  var width: Int
  var height: Int
  var scaleBits: UInt64
  var reachBits: UInt64
  var space: String

  init(look: NewPageBackdrop.Look, size: CGSize, pixels: (width: Int, height: Int), scale: CGFloat, reach: CGFloat) {
    self.look = look
    pointWidthBits = Double(size.width).bitPattern
    pointHeightBits = Double(size.height).bitPattern
    width = pixels.width
    height = pixels.height
    scaleBits = Double(scale).bitPattern
    reachBits = Double(reach).bitPattern
    space = GradientMetal.surfaceSpace as String
  }
}

private final class NewPageGradientCache: @unchecked Sendable {
  static let shared = NewPageGradientCache()
  private let lock = NSLock()
  private var entries: [(key: NewPageGradientCacheKey, surface: IOSurface)] = []

  func surface(for key: NewPageGradientCacheKey) -> IOSurface? {
    lock.lock()
    defer { lock.unlock() }
    return entries.first(where: { $0.key == key })?.surface
  }

  func store(_ surface: IOSurface, for key: NewPageGradientCacheKey) {
    lock.lock()
    defer { lock.unlock() }
    entries.removeAll { $0.key == key }
    entries.append((key, surface))
    if entries.count > 2 { entries.removeFirst(entries.count - 2) }
  }
}

@MainActor
final class NewPage: NSView {
  /// The surface behind a pane, shared by the page card and a swipe landing that hasn't shown its page yet.
  enum Backdrop { case plain, frosted }

  static func backdrop(for tab: BrowserTab?, incognito: Bool, liveChat: Bool = false) -> Backdrop? {
    if liveChat { return .frosted }
    if let page = tab?.dewPage {
      guard page != .catchTheRaccoon else { return nil }
      return page.isFrosted || NativePages.isLive(tab?.url) ? .frosted : .plain
    }
    return !incognito && (tab?.isNewPage ?? true) ? .plain : nil
  }

  private let app: AppState
  /// The gradient: SwiftUI's `Canvas` fill through RenderBox (`SwiftUIGradient`, byte for byte, its dither tile
  /// anchored at this layer's origin as at a Canvas's), or a picture Core Graphics draws when RenderBox can't be
  /// reached (1-2 levels off all over: no dither).
  private let gradient: CALayer = GradientPath.chosen == .renderbox ? SwiftUIGradient.layer() ?? StillLayer() : StillLayer()
  private var drawsWithRenderBox: Bool { !(gradient is StillLayer) }
  /// The `Canvas` fill's exact bytes: through RenderBox, or the public route's own shader.
  private var drawsExactGradient: Bool { drawsWithRenderBox || GradientPath.chosen == .public }
  /// The dithered picture (`look.picture`), over the gradient's layer while the look has one: nearest-neighbor both ways
  /// (`.interpolation(.none)`), aspect fill in the box the backdrop reaches, its edges on device pixels (`filledFrame`).
  private let picture = StillLayer()
  /// The frost's veil (`NewPageFrost`), over the picture or gradient while `frosted`.
  private let veil = StillLayer()
  /// The typing frost (`TypingFrost`), over the picture and under the search while the New Page's own search has
  /// something typed (`setTypingFrost`): the picture blurred as the glass's cards blur it (`glassFrost`, the same image;
  /// none on a gradient, and none while it's pending: the wash alone meanwhile, then the blur fades in) under the picture's
  /// own color at `TypingFrost.washOpacity` (`typingWash`), faded in and out as one.
  private let typingFrost = CALayer()
  private let typingBlur = StillLayer()
  private let typingWash = StillLayer()
  /// The typing frost is in (the host's say).
  private(set) var typingFrostOn = false
#if DEW_E2E
  /// E2E: the typing frost's opacity as shown (its crossfade under Reduce Motion, `NewPageSearchLooksProbe`).
  var e2eTypingFrostOpacity: Float { typingFrost.presentation()?.opacity ?? typingFrost.opacity }
#endif
  /// Under frosted glass (`NewPageBackgroundView(frosted:)`): a Dew Agent chat's tab.
  var frosted = false {
    didSet {
      guard frosted != oldValue else { return }
      drawn = nil
      needsLayout = true
      // A view reused for a page of the other kind (`NewPageBackgroundView`'s `onChange(of: frosted)`): counted again by
      // kind, and its colors reported again.
      if !standIn, shown, countedFrosted != frosted {
        countedFrosted = frosted
        app.palette.backdropChangedKind(frosted: frosted)
        report(NewPageLook.look(app.palette))
      }
    }
  }
  /// The kind it was counted as while shown (`Palette.backdropAppeared(frosted:)`), so it leaves as the kind it came.
  private var countedFrosted = false
  /// The search's glass is waiting for its blur: the host's tint is raised over the sharp picture meanwhile.
  private(set) var frostPending = false {
    didSet { if frostPending != oldValue { onFrostPendingChange?(frostPending) } }
  }
  var onFrostPendingChange: ((Bool) -> Void)?
  /// The blur being worked out off the main thread, by what it's for: a finished one applies only while this matches.
  private var frostJob: FrostKey?
  private struct FrostKey: Equatable {
    var art: ObjectIdentifier
    var box: CGSize
    var scale: CGFloat
    var space: String
  }
  /// The New Page's own search's glass frosts the picture under it (`NewPageSearchHost`; the picture stays
  /// sharp): the page works out the same blur as its frost (kept, or off the main thread) without frosting the pane, and
  /// hands it over as `glassFrost`.
  var searchGlass = false {
    didSet {
      guard searchGlass != oldValue else { return }
      drawn = nil
      needsLayout = true
    }
  }
  /// The blurred picture and where it lies (the picture's box, in this view) for the search's glass; nil while pending, for a
  /// gradient (nothing to blur) or when not asked.
  private(set) var glassFrost: (image: CGImage, box: CGRect)? {
    didSet {
      guard glassFrost?.image !== oldValue?.image || glassFrost?.box != oldValue?.box else { return }
      searchHost?.needsLayout = true
      // The typing frost's blur is the same picture: it fades in under the wash once it lands while the frost is in.
      layOutTypingFrost(size: bounds.size, blurArrived: oldValue == nil && glassFrost != nil)
    }
  }
  /// The New Page's own search (`NewPageSearchHost`), over the picture, under the band (`searchTopInset`).
  private(set) var searchHost: NewPageSearchHost?
  /// The band's height over the page: the search's room starts under it.
  var searchTopInset: CGFloat = 0 { didSet { searchHost?.topInset = searchTopInset } }
  /// What the picture was drawn for: drawn again only when one of these changes.
  private var drawn: (look: NewPageBackdrop.Look, size: CGSize, scale: CGFloat, reach: CGFloat)?

  /// Bounded cache of frosted wallpaper images (max 2 entries) shared across `NewPage` instances so reopening an
  /// Dew Agent new-page tab skips a full `CIContext.createCGImage` Gaussian blur pass when art, box, scale and color space match.
  private struct FrostCacheEntry {
    let art: CGImage
    let boxWidthBits: UInt64
    let boxHeightBits: UInt64
    let width: Int
    let height: Int
    let scaleBits: UInt64
    let space: String
    let image: CGImage

    func matches(art: CGImage, boxWidthBits: UInt64, boxHeightBits: UInt64, width: Int, height: Int,
                 scaleBits: UInt64, space: String) -> Bool {
      self.art === art && self.boxWidthBits == boxWidthBits && self.boxHeightBits == boxHeightBits
        && self.width == width && self.height == height && self.scaleBits == scaleBits && self.space == space
    }
  }
  private static var frostImageCache: [FrostCacheEntry] = []

  /// The frosted picture's contexts (`frostedPicture`), one per window color space, each working in that space's own
  /// encoded values, not Core Image's default linear light: Core Animation's blur mixes the encoded values of the
  /// window's backing, so a light cloud spreads less into a dark sky. Blurred in linear light, a dark picture came out
  /// about 3-4 levels lighter all over (3.9M px a capture).
  private static var frostContexts: [String: CIContext] = [:]

  private static func frostContext(_ space: CGColorSpace) -> CIContext {
    let key = space.name.map { $0 as String } ?? "\(space)"
    if let known = frostContexts[key] { return known }
    let context = CIContext(options: [.workingColorSpace: space, .outputColorSpace: space])
    frostContexts[key] = context
    return context
  }
  /// The frost's blur, in points (`NewPageFrost.blurRadius`), and the veil's share (`NewPageFrost.veilOpacity`): both
  /// `NewPageBackdrop.Frost`'s, which the palette's frosted color takes too.
  static let frostBlurRadius: CGFloat = NewPageBackdrop.Frost.blurRadius
  /// The Gaussian's standard deviation that spreads as Core Animation's blur of `frostBlurRadius` does, in points. Core
  /// Animation's blur isn't an exact Gaussian: fitted to reference captures (macOS 27, 2x, the clouds light and dark),
  /// its 28 spreads like a 26.5 pt deviation (53 px; at 28 the clouds came out about 1 % flatter).
  static let frostBlurSigma: CGFloat = 26.5
  static func frostVeilOpacity(dark: Bool) -> CGFloat { CGFloat(NewPageBackdrop.Frost.veilOpacity(dark: dark)) }
  /// What it draws: read when it appears, on a theme change and when the day changes, never in layout or drawing.
  private var look: NewPageBackdrop.Look
  /// The day-changed observer (`NSCalendarDayChanged`), held while it shows: the picture is the day's.
  private var dayChange: NSObjectProtocol?
  private var observation: StateObservation?

  /// A stand-in for the backdrop in a swipe chain's cover (`PageCard.coverBackdrop`): drawn as the backdrop is, but not
  /// counted as one and writing nothing to the palette, which waits for the chain to settle as the page does. Its look is
  /// read each time it shows (no observation, no day-change observer: it shows only while a chain holds).
  private let standIn: Bool

  /// One blur at a time for a card, even across a quick release, reversal or resize. The cover
  /// and the page underneath can both be waiting. Redraw from the cache using each view's
  /// current picture, size and screen instead of installing a result that may be out of date.
  @MainActor final class SwipeFrost {
    private weak var cover: NewPage?
    private weak var page: NewPage?
    private(set) var running = false

    func request(_ view: NewPage, art: CGImage, smooth: Bool, box: CGSize, scale: CGFloat, space: CGColorSpace) {
      if view.standIn { cover = view } else { page = view }
      guard !running else { return }
      running = true
      NewPage.frostOffMain(art, smooth: smooth, box: box, scale: scale, space: space) { [weak self] image in
        guard let self else { return }
        running = false
        guard image != nil else { return }
        for case let view? in [cover, page] where view.waitingForSwipeFrost {
          view.drawn = nil
          view.needsLayout = true
        }
      }
    }
  }

  private let swipeFrost: SwipeFrost
  private var waitingForSwipeFrost = false

  init(app: AppState, swipeFrost: SwipeFrost, standIn: Bool = false) {
    self.swipeFrost = swipeFrost
    self.app = app
    self.standIn = standIn
    look = NewPageLook.look(app.palette, preferences: app.preferences)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    layer?.cornerCurve = .continuous
    gradient.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "contentsScale": NSNull()]
    if GradientPath.chosen == .public {
      // Never opaque, its picture pinned top-left (as the RenderBox layer). An opaque layer is composited differently
      // into a wide-gamut screen (1-level flips at 2x on a P3 display).
      gradient.isOpaque = false
      gradient.contentsGravity = .topLeft
      GradientMetal.warmUp()
    } else if !drawsWithRenderBox {
      gradient.contentsGravity = .resize
    }
    layer?.addSublayer(gradient)
    picture.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
    picture.contentsGravity = .resize
    picture.magnificationFilter = .nearest
    picture.minificationFilter = .nearest
    picture.masksToBounds = true
    picture.isHidden = true
    layer?.addSublayer(picture)
    typingFrost.actions = ["bounds": NSNull(), "position": NSNull(), "opacity": NSNull(), "hidden": NSNull()]
    typingFrost.opacity = 0
    typingFrost.isHidden = true
    typingFrost.masksToBounds = true
    typingBlur.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "hidden": NSNull()]
    typingBlur.contentsGravity = .resize
    typingBlur.magnificationFilter = .linear
    typingBlur.minificationFilter = .linear
    typingWash.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    typingFrost.addSublayer(typingBlur)
    typingFrost.addSublayer(typingWash)
    layer?.addSublayer(typingFrost)
    veil.isHidden = true
    layer?.addSublayer(veil)
    guard !standIn else { return }
    setAccessibilityIdentifier("content.newPageBackground")
    ViewAnchors.tag(self, "content.newPageBackground")
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.app.palette.setting
      _ = self.app.palette.systemIsDark
      _ = self.app.palette.customTheme
      _ = self.app.preferences.usesCustomHomepageBackground
      _ = self.app.preferences.customHomepageBackgroundFile
    }, changed: { [weak self] _ in self?.refresh() })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Shown (`onAppear`) or gone (`onDisappear`): the palette's wallpaper follows. Gone also when its card leaves the window
  /// or is hidden above it (the side card's new page while a split closes): it only heard its own `isHidden` and
  /// `removeFromSuperview`, so the wallpaper look stayed on and every page after it showed the light Magic look.
  private var shown = false

  private func updateShown() {
    let visible = window != nil && !isHiddenOrHasHiddenAncestor
    guard visible != shown else { return }
    shown = visible
    if visible { appeared() } else { disappeared() }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    updateShown()
  }

  override func viewDidHide() {
    super.viewDidHide()
    updateShown()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    updateShown()
  }

  override var isHidden: Bool {
    didSet { if isHidden != oldValue { updateShown() } }
  }

  override func removeFromSuperview() {
    if shown {
      shown = false
      disappeared()
    }
    super.removeFromSuperview()
  }

  /// What a New Page appearing writes to the palette (`NewPageBackgroundView.onAppear`: its look's wallpaper colors, then
  /// `showsWallpaper`). Also ahead of it, from the page card's update (`PageCard.updatePage`), so the palette changes in
  /// the update flush and not in the root's layout. A color already fed in changes nothing (`Palette.recompute` compares
  /// its inputs), and `showsWallpaper` is set only when off, so writing again as it appears wakes no reader.
  /// - Returns: whether it turned `showsWallpaper` on.
  @discardableResult
  static func writePalette(_ app: AppState) -> Bool {
    let look = NewPageLook.look(app.palette, preferences: app.preferences)
    let turnedOn = !app.palette.showsWallpaper
    app.palette.apply(wallpaper: look.wallpaperColors, showsWallpaper: true)
    return turnedOn
  }

  private func appeared() {
    look = NewPageLook.look(app.palette, preferences: app.preferences)
    guard !standIn else {
      needsLayout = true
      return
    }
    if frosted { app.palette.frostVeilDark = ColorMath.isDark(effectiveAppearance) }
    Self.writePalette(app)
    // Counted (`Palette.backdropAppeared`): two backdrops can show at once (a Dew Agent chat's tab and the
    // one replacing it, a page beside another), and one going away mustn't turn the wallpaper off under the other. By
    // kind: a plain one on screen keeps the frame on the picture's raw colors.
    countedFrosted = frosted
    app.palette.backdropAppeared(frosted: frosted)
    stopDayChange()
    dayChange = NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
    needsLayout = true
  }

  private func disappeared() {
    stopDayChange()
    guard !standIn else { return }
    // `NewPageBackgroundView.onDisappear`'s `backdropDisappeared`: off only when no other backdrop still shows.
    app.palette.backdropDisappeared(frosted: countedFrosted)
  }

  private func stopDayChange() {
    if let dayChange { NotificationCenter.default.removeObserver(dayChange) }
    dayChange = nil
  }

  private func refresh() {
    guard window != nil, !isHidden else { return }
    let look = NewPageLook.look(app.palette, preferences: app.preferences)
    guard look != self.look else { return }
    self.look = look
    report(look)
    needsLayout = true
  }

  /// Its picture's colors to the palette, and for a frosted one the veil's appearance (`NewPageBackgroundView.report`).
  private func report(_ look: NewPageBackdrop.Look) {
    if frosted { app.palette.frostVeilDark = ColorMath.isDark(effectiveAppearance) }
    app.palette.apply(wallpaper: look.wallpaperColors)
  }

  /// The picture's box: the card's, reaching up to the window's top as the backdrop does (`reachUp`).
  private func pictureBox(_ size: CGSize) -> CGRect {
    CGRect(x: 0, y: -reachUp, width: size.width, height: size.height + reachUp)
  }

  /// The picture layer's frame: the frost's blurred picture fills the box; the dithered one lands on device pixels
  /// (`filledFrame`).
  private func pictureFrame(_ size: CGSize) -> CGRect {
    let box = pictureBox(size)
    guard !frosted || waitingForSwipeFrost, let art = look.picture?.image else { return box }
    return Self.filledFrame(width: art.width, height: art.height, in: box, scale: window?.backingScaleFactor ?? 2)
  }

  /// The corner the card's clip has, and the frame, moved with the card (`LayerMotion`).
  func place(_ frame: CGRect, cornerRadius: CGFloat, animation: Animation?) {
    layer?.cornerRadius = cornerRadius
    LayerMotion.set(self, frame: frame, animation: animation)
    LayerMotion.set(gradient, frame: CGRect(origin: .zero, size: frame.size), animation: animation)
    if !picture.isHidden { LayerMotion.set(picture, frame: pictureFrame(frame.size), animation: animation) }
    LayerMotion.set(veil, frame: CGRect(origin: .zero, size: frame.size), animation: animation)
    LayerMotion.set(typingFrost, frame: CGRect(origin: .zero, size: frame.size), animation: animation)
    draw(in: frame.size)
    layOutTypingFrost(size: frame.size)
  }

  override func layout() {
    super.layout()
    draw(in: bounds.size)
    // The frost's veil, toward the window's appearance (`NewPageFrost`'s colorScheme), over the whole backdrop.
    veil.isHidden = !frosted
    if veil.frame.size == .zero { veil.frame = bounds }
    if frosted {
      let dark = ColorMath.isDark(effectiveAppearance)
      veil.backgroundColor = (dark ? NSColor.black : NSColor.white).withAlphaComponent(Self.frostVeilOpacity(dark: dark)).cgColor
    }
    if let searchHost { searchHost.frame = bounds }
    layOutTypingFrost(size: bounds.size)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    // The typing frost's wash is the picture's color for the appearance.
    if searchGlass { needsLayout = true }
    guard frosted else { return }
    needsLayout = true
    // The veil's appearance, for the palette's frosted color (`NewPageBackgroundView`'s `onChange(of: colorScheme)`).
    if !standIn, shown { app.palette.frostVeilDark = ColorMath.isDark(effectiveAppearance) }
  }

  /// The window's color space, the frost's blur is mixed in (`frostedPicture`); sRGB before it has a window.
  private var frostSpace: CGColorSpace {
    window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
  }

  /// A new screen's color space (or scale): the frosted picture (or the search glass's blur) is blurred again in it.
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    guard frosted || searchGlass else { return }
    drawn = nil
    needsLayout = true
  }

  /// `art` as the picture layer draws it in `box` (aspect fill, centered, no smoothing), blurred by the frost's radius
  /// with its edges kept (normalized: they don't fade toward clear), at `scale` / 4. Blurred and handed back in
  /// `space`, the window's: the picture is matched into the window's color space before its blur, and the result
  /// rounded once; an sRGB picture blurred, rounded, then matched by Core Animation came out about half a level darker.
  private func frostedPicture(_ art: CGImage, smooth: Bool, box: CGSize, scale: CGFloat, space window: CGColorSpace) -> CGImage? {
    if let hit = Self.cachedFrost(art, box: box, scale: scale, space: window) { return hit }
    if standIn || swipeFrost.running || waitingForSwipeFrost {
      // Keep the same full picture under the veil until its blur is ready.
      swipeFrost.request(self, art: art, smooth: smooth, box: box, scale: scale, space: window)
      return nil
    }
    guard let image = Self.renderFrost(art, smooth: smooth, box: box, scale: scale, space: window, context: Self.frostContext(window)) else { return nil }
    Self.storeFrost(image, art: art, box: box, scale: scale, space: window)
    return image
  }

  /// The frosted picture already worked out for these, if any (main actor: the cache is the view's).
  private static func cachedFrost(_ art: CGImage, box: CGSize, scale: CGFloat, space window: CGColorSpace) -> CGImage? {
    let work = max(0.5, scale / 4)
    let width = Int((box.width * work).rounded(.up)), height = Int((box.height * work).rounded(.up))
    let spaceKey = window.name.map { $0 as String } ?? "\(window)"
    return frostImageCache.first(where: {
      $0.matches(art: art, boxWidthBits: Double(box.width).bitPattern, boxHeightBits: Double(box.height).bitPattern, width: width,
                 height: height, scaleBits: Double(scale).bitPattern, space: spaceKey)
    })?.image
  }

  /// Keeps a frosted picture in the cache (main actor), two at most.
  private static func storeFrost(_ image: CGImage, art: CGImage, box: CGSize, scale: CGFloat, space window: CGColorSpace) {
    let work = max(0.5, scale / 4)
    let width = Int((box.width * work).rounded(.up)), height = Int((box.height * work).rounded(.up))
    let spaceKey = window.name.map { $0 as String } ?? "\(window)"
    let scaleBits = Double(scale).bitPattern, boxWidthBits = Double(box.width).bitPattern, boxHeightBits = Double(box.height).bitPattern
    frostImageCache.removeAll {
      $0.matches(art: art, boxWidthBits: boxWidthBits, boxHeightBits: boxHeightBits, width: width, height: height,
                 scaleBits: scaleBits, space: spaceKey)
    }
    frostImageCache.append(FrostCacheEntry(art: art, boxWidthBits: boxWidthBits, boxHeightBits: boxHeightBits, width: width,
                                           height: height, scaleBits: scaleBits, space: spaceKey, image: image))
    if frostImageCache.count > 2 { frostImageCache.removeFirst(frostImageCache.count - 2) }
  }

  /// `art` blurred as the frost draws it: pure, so it runs off the main thread too with its own `context`, never
  /// the shared `frostContexts` (that table is the main actor's).
  nonisolated private static func renderFrost(_ art: CGImage, smooth: Bool, box: CGSize, scale: CGFloat, space window: CGColorSpace,
                                              context ciContext: CIContext) -> CGImage? {
    let work = max(0.5, scale / 4)
    let width = Int((box.width * work).rounded(.up)), height = Int((box.height * work).rounded(.up))
    guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    let fill = max(CGFloat(width) / CGFloat(art.width), CGFloat(height) / CGFloat(art.height))
    let drawn = CGSize(width: CGFloat(art.width) * fill, height: CGFloat(art.height) * fill)
    context.interpolationQuality = smooth ? .high : .none
    context.draw(art, in: CGRect(x: (CGFloat(width) - drawn.width) / 2, y: (CGFloat(height) - drawn.height) / 2,
                                 width: drawn.width, height: drawn.height))
    guard let still = context.makeImage() else { return nil }
    let extent = CGRect(x: 0, y: 0, width: width, height: height)
    // Normalized at the edges, as an opaque blur is: nothing outside the box, and each point divided by the share of
    // the blur that fell inside it (premultiplied, then unpremultiplied, then opaque), so an edge keeps the picture's
    // color without the edge's dots weighing as if repeated beyond it (a clamp darkened the light clouds near the
    // right and top edges by up to 6 levels).
    let blurred = CIImage(cgImage: still).applyingGaussianBlur(sigma: Double(26.5 * work)).cropped(to: extent)
      .unpremultiplyingAlpha().settingAlphaOne(in: extent)
    return ciContext.createCGImage(blurred, from: extent, format: .RGBA8, colorSpace: window)
  }

  /// What crosses to the blur's queue and back (Core Graphics' and Core Image's objects are immutable or used by one job).
  private struct FrostWork: @unchecked Sendable {
    let art: CGImage
    let smooth: Bool
    let space: CGColorSpace
    let image: CGImage?
  }

  /// Works out `art`'s frost off the main thread and keeps it: `done` runs on the main actor with the picture, or
  /// nil. A blur already kept comes back at once.
  static func frostOffMain(_ art: CGImage, smooth: Bool = false, box: CGSize, scale: CGFloat, space: CGColorSpace,
                           done: @escaping @MainActor @Sendable (CGImage?) -> Void) {
    if let hit = cachedFrost(art, box: box, scale: scale, space: space) { return done(hit) }
    let work = FrostWork(art: art, smooth: smooth, space: space, image: nil)
    DispatchQueue.global(qos: .userInitiated).async {
      let context = CIContext(options: [.workingColorSpace: work.space, .outputColorSpace: work.space])
      let finished = FrostWork(art: work.art, smooth: work.smooth, space: work.space,
                               image: renderFrost(work.art, smooth: work.smooth, box: box, scale: scale, space: work.space, context: context))
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          if let image = finished.image { storeFrost(image, art: finished.art, box: box, scale: scale, space: finished.space) }
          done(finished.image)
        }
      }
    }
  }

  /// Prewarms the search's frost for the window's New Page (the search's glass shows the picture's blur from its first
  /// frame): `look`'s picture at the main card's box, off the main thread, so ⌘T finds it kept.
  static func prewarmSearchFrost(look: NewPageBackdrop.Look, box: CGSize, scale: CGFloat, space: CGColorSpace) {
    guard let art = look.picture, box.width > 0, box.height > 0 else { return }
    frostOffMain(art.image, smooth: art.smoothScaling, box: box, scale: scale, space: space) { _ in }
  }

  /// Where an aspect-filled image lands in `box`: the picture scaled to cover it (the larger of the two ratios),
  /// centered, then each edge put on the nearest device pixel, and the picture stretched to that rounded frame. So the
  /// axis that overflows by under a pixel is squashed a hair (a 1016 × 671 pt card: 3.6286 px a dot across, 3.6270
  /// down). Core Animation's aspect fill kept both ratios equal, its picture 0.9 px narrower, and its dots' columns
  /// fell on other pixels than the reference's every 10-30 px (~100k px in a light capture of the update-ready card).
  static func filledFrame(width: Int, height: Int, in box: CGRect, scale: CGFloat) -> CGRect {
    guard width > 0, height > 0, box.width > 0, box.height > 0, scale > 0 else { return box }
    let fill = max(box.width / CGFloat(width), box.height / CGFloat(height))
    let size = CGSize(width: CGFloat(width) * fill, height: CGFloat(height) * fill)
    let pixel = { (v: CGFloat) in (v * scale).rounded() / scale }
    let minX = pixel(box.midX - size.width / 2), maxX = pixel(box.midX + size.width / 2)
    let minY = pixel(box.midY - size.height / 2), maxY = pixel(box.midY + size.height / 2)
    return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
  }

  private func draw(in size: CGSize) {
    guard size.width > 0, size.height > 0 else { return }
    let look = self.look
    let scale = window?.backingScaleFactor ?? 2
    let reach = drawsExactGradient ? reachUp : 0
    if let drawn, drawn.look == look, drawn.size == size, drawn.scale == scale, drawn.reach == reach { return }
    if let art = look.picture {
      // The picture, nearest-neighbor and aspect-filled, in the box the backdrop reaches: up past the card as the
      // gradient does (clipped to the card).
      gradient.contents = nil
      let box = pictureBox(size)
      // The search glass's blur (`searchGlass`), shown inside the glass's shape over the sharp picture: a kept blur at
      // once; else worked out off the main thread and handed over only if the picture, box, scale and color space still
      // match.
      var searchBlur: CGImage?
      frostJob = nil
      let wantsBlur = searchGlass && !frosted
      if wantsBlur {
        searchBlur = Self.cachedFrost(art.image, box: box.size, scale: scale, space: frostSpace)
        if searchBlur == nil { startSearchFrost(art.image, smooth: art.smoothScaling, box: box.size, scale: scale) }
      }
      glassFrost = wantsBlur ? searchBlur.map { ($0, box) } : nil
      frostPending = wantsBlur && searchBlur == nil
      let frost = frosted ? frostedPicture(art.image, smooth: art.smoothScaling, box: box.size, scale: scale, space: frostSpace) : nil
      waitingForSwipeFrost = frosted && frost == nil && swipeFrost.running
      if let frost {
        picture.contents = frost
        picture.contentsGravity = .resize
        picture.magnificationFilter = .linear
        picture.minificationFilter = .linear
        picture.frame = box
      } else {
        picture.contents = art.image
        picture.contentsGravity = .resize
        let filter: CALayerContentsFilter = art.smoothScaling ? .linear : .nearest
        picture.magnificationFilter = filter
        picture.minificationFilter = filter
        picture.frame = Self.filledFrame(width: art.image.width, height: art.image.height, in: box, scale: scale)
      }
      picture.contentsScale = scale
      picture.isHidden = false
      drawn = (look, size, scale, reach)
      return
    }
    waitingForSwipeFrost = false
    picture.isHidden = true
    picture.contents = nil
    // A gradient has nothing a 28 pt blur changes: its frost is the veil alone (the search's glass: its tint over the gradient),
    // never pending.
    frostJob = nil
    frostPending = false
    glassFrost = nil
#if DEW_E2E
    E2EBackdropPath.current = drawsWithRenderBox ? "RenderBox" : SwiftUIGradient.pathName
#endif
    if drawsWithRenderBox {
      gradient.contentsScale = scale
      // The backdrop reaches up past the card to the window's top (through the title bar's safe area) and is clipped to
      // the card, so its gradient is laid out over that taller box and drawn moved up by `reach` (seen in RenderBox:
      // the display list's (0, -9) under a card 9 pt down).
      var fill = Self.fill(look, in: CGSize(width: size.width, height: size.height + reach))
      fill.origin = CGPoint(x: 0, y: -reach)
      SwiftUIGradient.set(fill, on: gradient)
      drawn = (look, size, scale, reach)
      return
    }
    if GradientPath.chosen == .public {
      let pixels = (width: Int((size.width * scale).rounded(.up)), height: Int((size.height * scale).rounded(.up)))
      let useCache = !GradientPath.timesDraws
      let cacheKey = NewPageGradientCacheKey(look: look, size: size, pixels: pixels, scale: scale, reach: reach)
      if useCache, let cached = NewPageGradientCache.shared.surface(for: cacheKey) {
        gradient.contents = cached
        gradient.contentsScale = scale
        drawn = (look, size, scale, reach)
        return
      }
      var fill = Self.fill(look, in: CGSize(width: size.width, height: size.height + reach))
      fill.origin = CGPoint(x: 0, y: -reach)
      GradientPath.draw(pixels) {
        if let out = GradientMetal.render(fill, pixels: pixels, scale: scale) {
          if useCache { NewPageGradientCache.shared.store(out.surface, for: cacheKey) }
          gradient.contents = out.surface
          return "metal"
        }
        // A shape the GPU route doesn't port (a rotated or tiny rect): the CPU, about 1 pixel in 100,000 off by 1.
        gradient.contents = PublicGradient.image(fill, pixels: pixels, scale: scale)
        return "cpu"
      }
      gradient.contentsScale = scale
      drawn = (look, size, scale, reach)
      return
    }
    let pixels = (width: Int((size.width * scale).rounded(.up)), height: Int((size.height * scale).rounded(.up)))
    // Without RenderBox: drawn at half-float precision in extended sRGB, then rounded once into 8-bit sRGB, the nearest
    // Core Graphics gets (68 % of pixels 1 level off, max 2: RenderBox dithers). Never a float picture on the layer
    // itself (Core Animation dithers those its own way).
    guard let space = CGColorSpace(name: CGColorSpace.sRGB), let wide = CGColorSpace(name: CGColorSpace.extendedSRGB),
          let context = CGContext(data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 16, bytesPerRow: 0, space: wide,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                    | CGBitmapInfo.byteOrder16Little.rawValue) else { return }
    // Top-left origin in points, as the Canvas draws.
    context.translateBy(x: 0, y: CGFloat(pixels.height))
    context.scaleBy(x: scale, y: -scale)
    // `NewPageBackdropView.gradient`'s 33 samples over the ray, mixed in sRGB.
    let count = 33
    let colors = (0..<count).map { index -> CGColor in
      let c = look.color(at: Double(index) / Double(count - 1))
      return CGColor(colorSpace: space, components: [CGFloat(c.r), CGFloat(c.g), CGFloat(c.b), CGFloat(c.a)]) ?? CGColor(gray: 0, alpha: 1)
    }
    let locations = (0..<count).map { CGFloat($0) / CGFloat(count - 1) }
    guard let cg = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations) else { return }
    let past: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    switch look.shape {
    case .linear(let degrees):
      let (ray, length) = NewPageBackdrop.Look.ray(degrees: degrees, in: size)
      let half = CGVector(dx: ray.dx * length / 2, dy: ray.dy * length / 2)
      let center = CGPoint(x: size.width / 2, y: size.height / 2)
      context.drawLinearGradient(cg, start: CGPoint(x: center.x - half.dx, y: center.y - half.dy),
                                 end: CGPoint(x: center.x + half.dx, y: center.y + half.dy), options: past)
    case let .radial(center, radii):
      // A circle of radius rx squashed to the ellipse, as the Canvas draws it.
      let rx = radii.width * size.width, ry = radii.height * size.height
      guard rx > 0, ry > 0 else { return }
      context.translateBy(x: center.x * size.width, y: center.y * size.height)
      context.scaleBy(x: 1, y: ry / rx)
      context.drawRadialGradient(cg, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: rx, options: past)
    }
    guard let float = context.makeImage(),
          let eight = CGContext(data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    eight.draw(float, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
    guard let image = eight.makeImage() else { return }
    gradient.contents = image
    gradient.contentsScale = scale
    drawn = (look, size, scale, 0)
  }

  /// The search frost's blur, off the main thread; applied only if what it's for still shows.
  private func startSearchFrost(_ art: CGImage, smooth: Bool, box: CGSize, scale: CGFloat) {
    let space = frostSpace
    let key = FrostKey(art: ObjectIdentifier(art), box: box, scale: scale, space: space.name.map { $0 as String } ?? "\(space)")
    frostJob = key
    Self.frostOffMain(art, smooth: smooth, box: box, scale: scale, space: space) { [weak self] image in
      guard let self, self.frostJob == key, self.searchGlass, let image else { return }
      self.frostJob = nil
      self.glassFrost = (image, self.pictureBox(self.bounds.size))
      self.frostPending = false
    }
  }

  /// The typing frost in or out (`NewPageSearchHost`, while the New Page's own search has something typed): on
  /// `animation` (slowSmooth; a 0.15 s crossfade under Reduce Motion), at once with none.
  func setTypingFrost(_ on: Bool, animation: Animation?) {
    guard on != typingFrostOn else { return }
    typingFrostOn = on
    layOutTypingFrost(size: bounds.size)
    LayerMotion.set(typingFrost, "opacity", to: on ? 1 : 0, animation: animation)
  }

  /// The typing frost's layers for the look shown at `size`: the wash in the picture's own color for the appearance
  /// (`NewPageSearchContrast.pictureWash`, the same color the glass's gate passes over) at `TypingFrost.washOpacity`, over
  /// the glass's own blur of the picture (`glassFrost`): the wash alone while that's pending (veil first), the blur fading
  /// in under it as it lands (`blurArrived`).
  private func layOutTypingFrost(size: CGSize, blurArrived: Bool = false) {
    guard searchGlass, !frosted, size.width > 0, size.height > 0 else {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      typingFrost.isHidden = true
      CATransaction.commit()
      return
    }
    let dark = ColorMath.isDark(effectiveAppearance)
    let wash = NewPageSearchContrast.pictureWash(on: look, dark: dark)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    typingFrost.isHidden = false
    if typingFrost.frame.size != size { typingFrost.frame = CGRect(origin: .zero, size: size) }
    typingWash.frame = typingFrost.bounds
    typingWash.backgroundColor = NSColor(red: wash.r, green: wash.g, blue: wash.b, alpha: TypingFrost.washOpacity).cgColor
    typingBlur.contentsScale = window?.backingScaleFactor ?? 2
    let blur = glassFrost
    if let blur { typingBlur.frame = blur.box }
    CATransaction.commit()
    guard let blur else {
      // A gradient (nothing a blur changes) or the blur pending: the wash alone.
      typingBlur.contents = nil
      typingBlur.isHidden = true
      return
    }
    guard (typingBlur.contents as AnyObject?) !== blur.image || typingBlur.isHidden else { return }
    let fade: Animation? = blurArrived && typingFrostOn ? (Motion.reduceMotion ? Animation.easeInOut(duration: 0.15) : Motion.slowSmooth) : nil
    LayerMotion.crossfade(typingBlur, animation: fade) {
      self.typingBlur.contents = blur.image
      self.typingBlur.isHidden = false
    }
  }

  /// The New Page's own search over this page (`NewPageSearchHost`), for `tab` in its pane; nil takes it away (another
  /// page, Dew's own page).
  func showSearch(for tab: BrowserTab?, inSide: Bool) {
    guard let tab else {
      searchHost?.tearDown()
      searchHost?.removeFromSuperview()
      searchHost = nil
      setTypingFrost(false, animation: nil)
      searchGlass = false
      return
    }
    let host = searchHost ?? {
      let host = NewPageSearchHost(app: app, inSide: inSide)
      host.topInset = searchTopInset
      host.glass = { [weak self] on in self?.searchGlass = on }
      host.glassFrost = { [weak self] in self?.glassFrost }
      host.backdropLook = { [weak self] in self?.look }
      host.frostPending = { [weak self] in self?.frostPending ?? false }
      host.typingFrost = { [weak self] on, animation in self?.setTypingFrost(on, animation: animation) }
      onFrostPendingChange = { [weak host] _ in host?.needsLayout = true }
      addSubview(host)
      searchHost = host
      return host
    }()
    host.frame = bounds
    host.show(tab: tab)
  }

  /// How far the backdrop reaches above this view: up to the window's top, within the title bar's height; 0 outside a
  /// window.
  private var reachUp: CGFloat {
    guard let window, let content = window.contentView else { return 0 }
    let rect = content.convert(bounds, from: self)
    let gap = content.isFlipped ? rect.minY : content.bounds.height - rect.maxY
    // `contentLayoutRect` is in the window's own space (y up), as the content view's bounds are under a full-size one.
    let titleBar = content.bounds.height - window.contentLayoutRect.maxY
    return max(0, min(gap, titleBar)).rounded()
  }

  /// `NewPageBackdropView`'s fill for `look` in a `size` box, as its `Canvas` records it: 33 samples over the ray, mixed in
  /// sRGB; linear between the ray's ends across the box, or radial: a circle of radius rx squashed to the ellipse by the
  /// drawing's transform, filling the box's rect in the squashed space.
  static func fill(_ look: NewPageBackdrop.Look, in size: CGSize) -> SwiftUIGradient.Fill {
    let count = 33
    let stops = (0..<count).map { index -> SwiftUIGradient.Stop in
      let t = Double(index) / Double(count - 1), c = look.color(at: t)
      return .init(location: t, r: c.r, g: c.g, b: c.b, a: c.a)
    }
    switch look.shape {
    case .linear(let degrees):
      let (ray, length) = NewPageBackdrop.Look.ray(degrees: degrees, in: size)
      let half = CGVector(dx: ray.dx * length / 2, dy: ray.dy * length / 2)
      let center = CGPoint(x: size.width / 2, y: size.height / 2)
      return .init(rect: CGRect(origin: .zero, size: size),
                   shading: .axial(start: CGPoint(x: center.x - half.dx, y: center.y - half.dy), end: CGPoint(x: center.x + half.dx, y: center.y + half.dy)),
                   stops: stops)
    case let .radial(center, radii):
      let rx = radii.width * size.width, ry = radii.height * size.height
      guard rx > 0, ry > 0 else { return .init(rect: .zero, shading: .radial(center: .zero, startRadius: 0, endRadius: 0), stops: []) }
      let cover = CGRect(x: -center.x * size.width, y: -center.y * size.height * rx / ry, width: size.width, height: size.height * rx / ry)
      return .init(rect: cover, transform: CGAffineTransform(translationX: center.x * size.width, y: center.y * size.height).scaledBy(x: 1, y: ry / rx),
                   shading: .radial(center: .zero, startRadius: 0, endRadius: rx), stops: stops)
    }
  }
}

