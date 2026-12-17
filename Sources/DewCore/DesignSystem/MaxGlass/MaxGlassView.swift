// Max glass's view: a free path is a closure
// giving a CGPath, and the view and the outline are public, for the app target.
import AppKit
import QuartzCore

/// How a glass is cut: a corner radius on the layer for the shapes Dew's glass uses (no extra pass).
///
/// There is no free-path cut: a glass cut by its own path mask had to work out which way was up from its layer chain,
/// and a glass laid out before its window took that chain in cut itself upside down for good (the + menu's popover,
/// 0.0.156). A tipped or free shape is a `.rect(radius: 0, continuous: false)` glass inside a flipped layer-backed host
/// whose `layer.mask` takes the shape's top-down path as it is (`DewPopoverFrameView`, `HintCardView`, the folder
/// peek). `make lint` keeps it so.
public enum MaxGlassOutline {
  case rect(radius: CGFloat, continuous: Bool)
  case capsule
  case circle

  /// Whether `other` cuts the same way.
  public func sameCut(as other: MaxGlassOutline) -> Bool {
    switch (self, other) {
    case let (.rect(a, c), .rect(b, d)): a == b && c == d
    case (.capsule, .capsule), (.circle, .circle): true
    default: false
    }
  }

  /// The corner radius and curve for a box of `size`.
  public func corner(in size: CGSize) -> (CGFloat, CALayerCornerCurve) {
    switch self {
    case let .rect(radius, continuous): (radius, continuous ? .continuous : .circular)
    case .capsule: (min(size.width, size.height) / 2, .continuous)
    case .circle: (min(size.width, size.height) / 2, .circular)
    }
  }
}

/// The opaque page above the glass, with continuous corners.
public struct MaxGlassCutout: Equatable {
  public let page: CGRect
  public let cornerRadius: CGFloat

  public init(page: CGRect, cornerRadius: CGFloat = 0) {
    self.page = page
    self.cornerRadius = cornerRadius
  }

  /// Minimum width and height of the opaque interior before splitting into strips; smaller cutouts stay on a single
  /// full-bounds backdrop.
  private static let minimumCutoutSide: CGFloat = 32

  /// Four edge strips and just the patches under the rounded corners. Nil keeps the full-bounds backdrop.
  func regions(in bounds: CGRect) -> [CGRect]? {
    guard bounds.width >= 1, bounds.height >= 1 else { return nil }
    let clipped = page.intersection(bounds)
    guard !clipped.isNull, !clipped.isEmpty else { return nil }
    // Snap inward to whole points so strips never leave sub-pixel gaps along the cutout boundary.
    let minX = ceil(clipped.minX)
    let minY = ceil(clipped.minY)
    let maxX = floor(clipped.maxX)
    let maxY = floor(clipped.maxY)
    let width = maxX - minX
    let height = maxY - minY
    guard width >= Self.minimumCutoutSide, height >= Self.minimumCutoutSide else { return nil }
    var result: [CGRect] = []
    result.reserveCapacity(cornerRadius > 0 ? 8 : 4)
    let topH = minY - bounds.minY
    if topH > 0 { result.append(CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: topH)) }
    let bottomH = bounds.maxY - maxY
    if bottomH > 0 { result.append(CGRect(x: bounds.minX, y: maxY, width: bounds.width, height: bottomH)) }
    let leftW = minX - bounds.minX
    if leftW > 0 { result.append(CGRect(x: bounds.minX, y: minY, width: leftW, height: height)) }
    let rightW = bounds.maxX - maxX
    if rightW > 0 { result.append(CGRect(x: maxX, y: minY, width: rightW, height: height)) }
    if cornerRadius > 0 {
      // A continuous corner reaches 1.53 radii along the edges. Only its square needs glass inside the page.
      let reach = ceil(1.53 * cornerRadius)
      let midX = min(maxX, max(minX, floor(page.midX)))
      let midY = min(maxY, max(minY, floor(page.midY)))
      let horizontal = [(minX, min(midX, ceil(page.minX + reach))), (max(midX, floor(page.maxX - reach)), maxX)]
      let vertical = [(minY, min(midY, ceil(page.minY + reach))), (max(midY, floor(page.maxY - reach)), maxY)]
      for (left, right) in horizontal where left < right {
        for (top, bottom) in vertical where top < bottom {
          result.append(CGRect(x: left, y: top, width: right - left, height: bottom - top))
        }
      }
    }
    return result
  }
}

/// Our own glass: a WindowServer-aware backdrop layer (it sees the wallpaper, other apps' windows and our own layers
/// under it, with no permission) running our filter chain (`MaxGlassRecipe`), cut to a shape. Apple's Liquid Glass is
/// the same kind of layer with its `glassBackground` filter at half the window's resolution (probe, a
/// development Mac on macOS 27.0.1); ours is there to ask WindowServer for less.
///
/// With Reduce Transparency on, or on a macOS without the private classes, it draws no backdrop: our flat color
/// (`MaxGlassRecipe.reducedFill`) in its place, never Apple's glass.
///
/// Like Apple's, it changes color when its window stops being key (`MaxGlassKeyLook`; a child panel's glass follows its
/// owner window): the filter chain is set again then, and only then (no per-frame cost). Apple's thin edge line on the
/// small glass is drawn over the fill, by the surface (`MaxGlassRimOverlay`; the app: `MaxGlassRimView`), not here.
public final class MaxGlassView: NSView {
  /// The outline may be handed over on every update (each frame of a sidebar slide, for every tile): lay out again only
  /// when the cut really changed, so a glass that just moves costs no layer work.
  public var outline: MaxGlassOutline = .rect(radius: 0, continuous: false) {
    didSet { if !outline.sameCut(as: oldValue) { cutChanged = true; needsLayout = true } }
  }
  /// The opaque page in this view's flipped bounds. The glass captures the surrounding regions separately.
  public var opaqueCutout: MaxGlassCutout? {
    didSet { if opaqueCutout != oldValue { cutChanged = true; needsLayout = true } }
  }
  private var cutChanged = true
  private var laidOutSize: CGSize?
  public var dark = false { didSet { if dark != oldValue { applyRecipe() } } }
  /// The window's key look (`MaxGlassKeyLook`).
  private(set) var keyLook = true { didSet { if keyLook != oldValue { applyRecipe() } } }
  /// A child panel's top-level window, watched for its key and main changes (nil in a main window: its own are watched).
  private(set) weak var watchedOwner: NSWindow?
  /// The owner's observers, by token: removed when the owner changes, the view leaves its window, or the view goes.
  let ownerObservers = MaxGlassObservers()
  /// Parked off the window (`maxGlassParked`): the backdrop goes off half a second later, once any slide out has surely
  /// ended, and back on at once when it's unparked (the same update that starts the slide in).
  private var suppressingParkedDidSet = false
  public var parked = false {
    didSet {
      guard !suppressingParkedDidSet, parked != oldValue else { return }
      applyParked(immediately: false)
    }
  }

  /// Sets `parked`, turning the backdrop off immediately when the caller (`Sidebar`) has already waited out the
  /// slide-out animation instead of adding a second 0.5 s delay.
  public func setParked(_ parked: Bool, immediately: Bool) {
    if self.parked == parked {
      if parked, immediately, !backdropOff {
        applyParked(immediately: true)
      }
      return
    }
    suppressingParkedDidSet = true
    self.parked = parked
    suppressingParkedDidSet = false
    applyParked(immediately: parked && immediately)
  }

  private func applyParked(immediately: Bool) {
    parkWork?.cancel()
    parkWork = nil
    if parked {
      if immediately {
        backdropOff = true
        updateEnabled()
        return
      }
      let work = DispatchWorkItem { [weak self] in
        MainActor.assumeIsolated {
          guard let self, self.parked else { return }
          self.backdropOff = true
          self.updateEnabled()
        }
      }
      parkWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    } else {
      backdropOff = false
      updateEnabled()
    }
  }
  private var parkWork: DispatchWorkItem?
  private var backdropOff = false

  private let root = CALayer()
  private let backdrop: CALayer = MaxGlassRecipe.makeBackdrop()
  /// Non-overlapping edge and corner backdrops allocated lazily only when `opaqueCutout` is used.
  private var cutoutBackdrops: [CALayer] = []
  /// Whether `cutoutBackdrops` are currently active instead of the full-bounds `backdrop`.
  private var usingCutout = false
  /// The spatial trial's wide blur (`--dew-glass-test=spatial`, `MaxGlassSpatial.live`): a second backdrop in
  /// `backdrop`'s group (one capture, shared), above it at the tail's weight; nil without the switch (the default).
  /// Shown only with the key look while color set `c3` shows.
  private let tail: CALayer? = MaxGlassSpatial.liveTrial ? MaxGlassRecipe.makeBackdrop() : nil
  /// The light glass's milky veil over the blur (Apple's face fill color), clear in dark glass; with Reduce
  /// Transparency, the solid stand-in for the whole glass.
  private let tone = CALayer()
  /// Our flat color in place of the glass (`MaxGlassRecipe.drawsFlat`: Reduce Transparency, or no private classes).
  private var reduceTransparency = MaxGlassRecipe.drawsFlat

  public override init(frame: NSRect) {
    super.init(frame: frame)
    // A layer-hosting view: its layer is set before wantsLayer, and AppKit never draws into it.
    layer = root
    wantsLayer = true
    root.isGeometryFlipped = true   // the view is flipped; a hosted layer isn't by itself
    root.addSublayer(backdrop)
    if let tail {
      tail.setValue(backdrop.value(forKey: "groupName"), forKey: "groupName")
      root.addSublayer(tail)
    }
    root.addSublayer(tone)
    applyRecipe()
    // A selector observer: the notification center drops it when the view goes.
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged),
                                                      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    for name in MaxGlassKeyLook.appNotifications {
      NotificationCenter.default.addObserver(self, selector: #selector(keyStateChanged), name: name, object: nil)
    }
    // ⌃⌥⌘C (`MaxGlassColorSet`): the chain again in the new color set, once.
    NotificationCenter.default.addObserver(self, selector: #selector(colorSetChanged), name: MaxGlassColorSet.didChange,
                                           object: nil)
  }

  @available(*, unavailable) public required init?(coder: NSCoder) { fatalError() }

  @objc private func keyStateChanged() {
    watchOwner()
    keyLook = MaxGlassKeyLook.of(window)
  }

  /// Watches a child panel's owner for key and main changes; a no-op while it's the same one.
  private func watchOwner() {
    let top: NSWindow? = window.map { MaxGlassKeyLook.owner(of: $0) }
    let owner: NSWindow? = top === window ? nil : top
    guard owner !== watchedOwner else { return }
    watchedOwner = owner
    // By token, so the window's own observers (the same names, `object:` the window) are never touched.
    ownerObservers.replace(with: owner.map { owner in
      MaxGlassKeyLook.windowNotifications.map { name in
        NotificationCenter.default.addObserver(forName: name, object: owner, queue: nil) { [weak self] _ in
          MainActor.assumeIsolated { self?.keyStateChanged() }
        }
      }
    } ?? [])
  }

  @objc private func colorSetChanged() { applyRecipe() }

  @objc private func displayOptionsChanged() {
    reduceTransparency = MaxGlassRecipe.drawsFlat
    applyRecipe()
  }

  public override var isFlipped: Bool { true }
  public override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// In an opaque window (wallpaper glass) there's nothing behind the window to see: the backdrop samples only the
  /// window's own layers, without WindowServer's behind-window capture. In a see-through window it sees what's behind.
  public override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if let window {
      for name in MaxGlassKeyLook.windowNotifications + MaxGlassKeyLook.orderNotifications + [MaxGlassWallpaper.backingDidChange] {
        NotificationCenter.default.removeObserver(self, name: name, object: window)
      }
    }
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    MaxGlassPresence.note(self, window: window)
    matchWindowOpacity()
    if let window {
      for name in MaxGlassKeyLook.windowNotifications + MaxGlassKeyLook.orderNotifications {
        NotificationCenter.default.addObserver(self, selector: #selector(keyStateChanged), name: name, object: window)
      }
      NotificationCenter.default.addObserver(self, selector: #selector(windowBackingChanged), name: MaxGlassWallpaper.backingDidChange, object: window)
    }
    keyStateChanged()
  }

  @objc private func windowBackingChanged() { matchWindowOpacity() }

  // Hidden or shown, itself or an ancestor: what a mini-window counts of the glass in it (`MaxGlassPresence`).
  public override func viewDidHide() {
    super.viewDidHide()
    MaxGlassPresence.note(self, window: window)
  }

  public override func viewDidUnhide() {
    super.viewDidUnhide()
    MaxGlassPresence.note(self, window: window)
  }

  /// Also when the window turns opaque or see-through while this glass shows (its screen's picture became readable or
  /// not): its host calls it as the window's backing changes, after the window's opacity has changed.
  public func matchWindowOpacity() {
    guard let window, MaxGlassRecipe.isSupported else { return }
    let aware = !window.isOpaque
    for layer in [backdrop] + [tail].compactMap({ $0 }) + cutoutBackdrops
    where (layer.value(forKey: "windowServerAware") as? Bool) != aware {
      layer.setValue(aware, forKey: "windowServerAware")
    }
  }

  public override func layout() {
    super.layout()
    // A move alone (the same size and cut) leaves the layers as they are.
    guard cutChanged || laidOutSize != bounds.size else { return }
    cutChanged = false
    laidOutSize = bounds.size
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let bounds = self.bounds
    tone.frame = bounds
    if !reduceTransparency, tail == nil, let regions = opaqueCutout?.regions(in: bounds) {
      usingCutout = true
      backdrop.isHidden = true
      let aware = window.map { !$0.isOpaque } ?? true
      // A backdrop group captures its bounding rectangle. Sharing across strips would capture the page between them.
      while cutoutBackdrops.count < regions.count {
        let strip = MaxGlassRecipe.makeBackdrop(windowServerAware: aware)
        MaxGlassRecipe.applyBackdrop(strip, dark: dark, key: keyLook, reduceTransparency: reduceTransparency)
        root.insertSublayer(strip, below: tone)
        cutoutBackdrops.append(strip)
      }
      for (index, strip) in cutoutBackdrops.enumerated() {
        if index < regions.count {
          strip.isHidden = false
          strip.frame = regions[index]
        } else {
          strip.isHidden = true
        }
      }
    } else {
      usingCutout = false
      backdrop.isHidden = false
      backdrop.frame = bounds
      tail?.frame = bounds
      for strip in cutoutBackdrops { strip.isHidden = true }
    }
    switch outline {
    case let .rect(radius, continuous): cut(radius: radius, curve: continuous ? .continuous : .circular)
    case .capsule: cut(radius: min(bounds.width, bounds.height) / 2, curve: .continuous)
    case .circle: cut(radius: min(bounds.width, bounds.height) / 2, curve: .circular)
    }
    updateEnabled(transaction: false)
  }

  /// The backdrop on unless Reduce Transparency is on, the glass has no size or it's parked off the window.
  private func updateEnabled(transaction: Bool = true) {
    if transaction { CATransaction.begin(); CATransaction.setDisableActions(true) }
    let on = !reduceTransparency && !backdropOff && bounds.width >= 1 && bounds.height >= 1
    MaxGlassRecipe.setEnabled(backdrop, on && !usingCutout)
    if let tail { MaxGlassRecipe.setEnabled(tail, on && !usingCutout && !tail.isHidden) }
    for strip in cutoutBackdrops {
      MaxGlassRecipe.setEnabled(strip, on && usingCutout && !strip.isHidden)
    }
    if transaction { CATransaction.commit() }
  }

  private func cut(radius: CGFloat, curve: CALayerCornerCurve) {
    root.cornerRadius = radius
    root.cornerCurve = curve
    root.masksToBounds = true
  }

  private func applyRecipe() {
    MaxGlassRecipe.apply(to: backdrop, tail: tail, tone: tone, dark: dark, key: keyLook, reduceTransparency: reduceTransparency)
    for strip in cutoutBackdrops {
      MaxGlassRecipe.applyBackdrop(strip, dark: dark, key: keyLook, reduceTransparency: reduceTransparency)
    }
    cutChanged = true   // the backdrop's on/off follows Reduce Transparency, set in layout
    needsLayout = true
  }
}

/// Block observers held by token: removed when replaced, or when the holder (and so this) goes.
final class MaxGlassObservers {
  private(set) var tokens: [NSObjectProtocol] = []

  func replace(with new: [NSObjectProtocol]) {
    for token in tokens { NotificationCenter.default.removeObserver(token) }
    tokens = new
  }

  deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
}
