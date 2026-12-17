// Max glass's wallpaper, with its `MaxGlassFrameUnderlay`. `onBacked`,
// `frameFill` (with `FrameFill`'s init) and `followsMac` are public, for the app's root (`RootView`). The Increase
// Contrast veil and edge are `MaxGlassSurfaceView`'s (Glass.swift), from `MaxGlassDisplay` and `MaxGlassContrastLook`
// here; `maxGlassEdgeInset` is its `edgeInset`.
import AppKit
import AVFoundation
import Compression
import CoreImage
import CryptoKit
import ImageIO
import Observation
import os
import QuartzCore
import simd

/// The app's wallpaper glass (`--dew-glass-backdrop=wallpaper`, the default): the main window is opaque,
/// and under everything in it lies the desktop picture, blurred and colored once the way our glass colors what's
/// behind it, fixed to the screen. The frame's glass (and the sign-in card's and the incognito new page's: glass that
/// sits right on the desktop) is clear, so this picture shows through it under the theme's fill; glass over Dew's own
/// content stays a live backdrop inside the window. WindowServer then composites an opaque window: no backdrop is
/// redone when the page moves (measured: 9.31 W → 5.79 W on a moving page, as an opaque solid frame).
///
/// What it can't show: windows behind Dew, and a moving wallpaper past its first frame. A desktop it can't draw exactly
/// leaves the window see-through with live glass; the window's line says `backdrop=live (fallback, …)`.
///
/// The main thread doesn't wait for a picture: a picture not made yet is laid out and
/// glazed on a background queue, one glaze per picture at a time, and the window keeps what it shows until it lands
/// (`didGlaze`): the same desktop's picture in another look, else its stand-in color, the window opaque throughout.
/// Only a window's first show on screen waits, for the glaze `prewarm` started at launch, up to `firstShowWait`; never
/// for one it starts itself. Each glaze logs one `MaxGlass: glaze …` line with its time, its thread and any first-show
/// wait.
@MainActor
public enum MaxGlassWallpaper {
  /// Posted (object: the window) when a window turns opaque over the desktop picture or see-through with live glass:
  /// every `MaxGlassView` in it updates `windowServerAware` to match (`MaxGlassView.matchWindowOpacity`).
  public static let backingDidChange = Notification.Name("MaxGlassBackingDidChange")
  /// Pixels per point of the rendered picture: it's blurred by ~14 pt, so a half-resolution picture loses nothing.
  nonisolated static let resolution: CGFloat = 0.5

  /// Posted on the main thread when a picture a window wants has landed in the cache: windows waiting for one draw again.
  /// Its `landedBase` (`Base`) names the desktop it's of: only the windows that asked for that desktop on that screen
  /// refresh (`concerns`), not every window for every picture glazed ahead.
  public static let didGlaze = Notification.Name("MaxGlassWallpaperDidGlaze")
  nonisolated static let landedBase = "base"
  /// Its look (`Bool`, dark): a picture glazed ahead in one look wakes no window of the other.
  nonisolated static let landedDark = "dark"

  /// Whether a `didGlaze` for `landed` in look `landedDark` concerns a window that last asked for `wanted` in look
  /// `wantedDark` (pure, for tests): only a picture of the desktop it asked for, in its look (either key look); one with
  /// no base named, every window; no look named, any look.
  nonisolated static func concerns(landed: Base?, landedDark: Bool? = nil, wanted: Base?, wantedDark: Bool? = nil) -> Bool {
    guard let landed else { return true }
    guard landed == wanted else { return false }
    guard let landedDark, let wantedDark else { return true }
    return landedDark == wantedDark
  }

  private static func postGlazed(_ key: Key) {
    NotificationCenter.default.post(name: didGlaze, object: nil, userInfo: [landedBase: key.base, landedDark: key.dark])
  }

  /// What a screen's desktop picture is for a window now.
  enum Picture {
    /// Made: show it.
    case ready(CGImage)
    /// Being made off the main thread (`didGlaze` follows). `standIn` is the exact glazed color of a solid-color
    /// desktop, for a window that has nothing of this screen's to show meanwhile; nil for a picture.
    case glazing(standIn: CGColor?)
    /// The desktop can't be drawn exactly: the window shows live glass.
    case undrawable
  }

  /// The desktop for `screen` as `reading` gives it (`MaxGlassDesktop.read`), blurred and colored for light or dark
  /// glass in a key window or not (`MaxGlassKeyLook`), as `viewer` wants it now, and what it was made from. A picture
  /// not made yet is glazed off the main thread and comes back `.glazing`, and `didGlaze` is posted when it lands. No
  /// file or video is ever decoded on the main thread. Only a window's first show on screen waits for its glaze (`wait`,
  /// its share of `firstShowWait`), and only for one under way before it asked (`prewarm`'s): a glaze started now is
  /// never waited for (`budget`); past that it draws when the glaze lands. `ahead`: glazed
  /// for another Space (`prewarmSpaces`): kept while there's room (least recently used first beyond the cap), never
  /// pinned, and its laid-out desktop isn't kept over the window's own.
  ///
  /// Both key looks are kept per screen and appearance, so a window that stops or starts being key only swaps its
  /// layer's contents: the asked one is glazed first, the other right after from the same laid-out desktop. The second
  /// picture costs one more half-resolution RGBA8 bitmap per screen and appearance in use: points × 0.25 × 4 bytes,
  /// 1.5 MB on a 1512×982 pt screen, 5.1 MB on a 3008×1692 pt one.
  static func picture(for screen: NSScreen, dark: Bool, key: Bool = true, viewer: AnyHashable, wait: TimeInterval = 0,
                      reading: MaxGlassDesktop.Reading, ahead: Bool = false)
    -> (picture: Picture, source: MaxGlassDesktop.Source, waited: TimeInterval, base: Base?) {
    let source = reading.source
    if case .unreadable = source { book.unwant(viewer); return (.undrawable, source, 0, nil) }
    // A picture laid out as an unknown placement would be a guess: live glass.
    let placement: MaxGlassDesktop.Placement
    if !source.placed { placement = .fill }
    else if let known = reading.placement { placement = known }
    else { book.unwant(viewer); return (.undrawable, .unreadable("placement unknown: \(source)"), 0, nil) }
    let file = source.file.flatMap(MaxGlassDesktop.stamp)
    let space = screen.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
    // The screen's own backing scale (a Center picture's size depends on it), never the main screen's.
    let scale = screen.backingScaleFactor
    let wanted = Key(base: Base(screen: screen.displayID, source: source.placed ? "\(source) \(placement)" : "\(source)",
                                file: file, size: screen.frame.size, scale: scale, space: spaceID(space)),
                     dark: dark, key: key, color: MaxGlassColor.constants)
    book.cap = cap(screens: NSScreen.screens.count, looks: Set(screenLooks.values).count)
    book.want(wanted, by: viewer, ahead: ahead)
    watchScreens()
    var entry = book.value(wanted)
    guard let canvas = Canvas(source, size: screen.frame.size, backingScale: scale, placement: placement, space: space) else {
      for key in [wanted, wanted.otherLook] where !book.contains(key) { _ = book.land(key, .failed("unreadable color: \(source)")) }
      return (.undrawable, .unreadable("unreadable color: \(source)"), 0, nil)
    }
    // Read before `begin` puts it in flight: only a glaze already under way is worth waiting for.
    let underWay = book.inFlight.contains(wanted)
    // Glaze what isn't made or being made: the asked look first, then the other one from the same laid-out desktop.
    let jobs = [wanted, wanted.otherLook].filter { book.begin($0) }
    if !jobs.isEmpty { glaze(jobs, from: canvas, source: source, keepLaid: !ahead) }
    var waited: TimeInterval = 0
    let mayWait = budget(wait, underWay: underWay)
    if entry == nil, mayWait > 0 { (entry, waited) = awaitGlaze(wanted, for: mayWait) }
    switch entry {
    case let .picture(image)?: return (.ready(image), source, waited, wanted.base)
    case let .failed(why)?: return (.undrawable, .unreadable(why), waited, wanted.base)
    case nil:
      return (.glazing(standIn: standIn(source, dark: dark, key: key, color: wanted.color, space: space)), source, waited,
              wanted.base)
    }
  }

  /// How long a window's first show may wait in all for its picture's background glaze (a 6K HEIC lays out in 260-400
  /// ms on a test Mac, 2026-11-15; an Aerial's first frame in about as long). Past it the window shows the frame's own
  /// fill (`standInFill`; a color desktop's exact glazed color) and draws the picture when it lands: the main thread
  /// never hangs.
  static let firstShowWait: TimeInterval = 0.5

  /// The theme's frame fill (`ThemeFrameFill`): `Palette.background`, or the Custom theme's gradient stops. Dynamic
  /// colors, resolved in the window's look.
  public struct FrameFill: Equatable {
    let background: NSColor
    let gradient: [NSColor]?

    /// Made by the app's root from the palette.
    public init(background: NSColor, gradient: [NSColor]?) {
      self.background = background
      self.gradient = gradient
    }
  }

  /// The stand-in under a window whose desktop picture is being drawn (pure, for tests; resolved in the current drawing
  /// appearance): the frame's own fill, opaque, so the frame's glass, which composites that fill at 65 % (light) or
  /// 85 % (dark) over the layer (`Palette.frameGlassFillOpacity`), shows exactly the theme's solid frame, never AppKit's
  /// window gray under a colored frame. A gradient frame: its stops' mean, the one color nearest it all down
  /// the frame. A color desktop keeps its exact glazed color instead (`standIn`).
  static func standInFill(_ fill: FrameFill) -> CGColor {
    let extended = CGColorSpace(name: CGColorSpace.extendedSRGB)!
    let colors = (fill.gradient?.isEmpty == false ? fill.gradient! : [fill.background])
      .compactMap { $0.cgColor.converted(to: extended, intent: .defaultIntent, options: nil)?.components }
      .filter { $0.count >= 3 }
    guard !colors.isEmpty else { return CGColor(gray: 0.5, alpha: 1) }
    let mean = (0..<3).map { i in colors.map { $0[i] }.reduce(0, +) / CGFloat(colors.count) }
    return CGColor(colorSpace: extended, components: mean + [1]) ?? CGColor(gray: 0.5, alpha: 1)
  }

  /// How long a first show may wait on the main thread for its picture (pure, for tests): its share of
  /// `firstShowWait`, only for a glaze under way before it asked (the launch's `prewarm`). One it starts itself (a look
  /// nobody prewarmed) isn't waited for: the window shows its stand-in, and the picture as soon as it lands.
  static func budget(_ wait: TimeInterval, underWay: Bool) -> TimeInterval { underWay ? max(0, wait) : 0 }

  /// `key`'s background glaze waited for on the main thread, up to `seconds` (a first show only): what landed, and how
  /// long it waited. Nothing is decoded here.
  private static func awaitGlaze(_ key: Key, for seconds: TimeInterval) -> (Entry?, TimeInterval) {
    let start = DispatchTime.now()
    guard book.inFlight.contains(key), case let (entry, timing)? = mailbox.wait(for: key, until: Date() + seconds) else {
      return (nil, milliseconds(since: start) / 1000)
    }
    let waited = milliseconds(since: start)
    landed(key, entry, timing, waited: waited)
    return (book.value(key), waited / 1000)
  }

  /// The looks (dark or not) a launch's first window will show, most likely first, from the saved theme as `Palette`
  /// resolves it: Light, Dark, System and Custom give one; Magic follows the first page's color, so both, the Mac's
  /// first (no page color yet).
  public static func launchLooks(defaults: UserDefaults, systemIsDark: Bool) -> [Bool] {
    let setting = defaults.string(forKey: Preferences.Keys.colorScheme).flatMap(ColorSchemeSetting.init(rawValue:)) ?? .magic
    switch setting {
    case .light: return [false]
    case .dark: return [true]
    case .system: return [systemIsDark]
    case .custom:
      let theme = defaults.data(forKey: Preferences.Keys.customTheme).flatMap { try? JSONDecoder().decode(CustomTheme.self, from: $0) }
        ?? .default
      return [theme.appearance.isDark(systemIsDark: systemIsDark)]
    case .magic: return [systemIsDark, !systemIsDark]
    }
  }

  /// Windows pre-ordered before `CefInitialize()` as an early native splash frame: `MaxGlassWallpaperView` treats them
  /// as not yet shown until `clearFirstShowDeferral(for:)` is called in `MainWindowController.showAndRestoreFullScreen`,
  /// preserving `firstShow` budget and avoiding wrong-appearance blocking during `MainWindowController.init`.
  private static var deferredFirstShowWindows: Set<ObjectIdentifier> = []
  public static let earlyWindowDidShowNotification = Notification.Name("MaxGlassWallpaper.earlyWindowDidShow")

  public static func deferFirstShow(for window: NSWindow) {
    deferredFirstShowWindows.insert(ObjectIdentifier(window))
  }

  public static func clearFirstShowDeferral(for window: NSWindow) {
    let wasDeferred = deferredFirstShowWindows.remove(ObjectIdentifier(window)) != nil
    if wasDeferred {
      NotificationCenter.default.post(name: earlyWindowDidShowNotification, object: window)
    }
  }

  static func isFirstShowDeferred(for window: NSWindow) -> Bool {
    deferredFirstShowWindows.contains(ObjectIdentifier(window))
  }

  /// Starts glazing the picture of each screen a window is about to open on (`windowFrames`: the saved frames; none, the
  /// main screen, as `MainWindowController` places them) in each of `looks` (`launchLooks`; nil: the Mac's appearance)
  /// off the main thread, at launch before the first window is made, so its first show finds it made or nearly made.
  /// The non-key look first: a window's first show comes before the app is active (5 of 5 launches on a test Mac,
  /// 2026-11-15), then the key look; one serial queue, so a second look reuses the first one's laid-out desktop. Every
  /// screen's most likely look goes before any screen's second one. Kept
  /// for the launch's first 10 s whether a window wants it yet or not. A screen with no window gets none.
  /// Cached desktop readings from `prewarm` so the first window's `refresh` skips a redundant synchronous
  /// `MaxGlassDesktop.locate` + `read` on the main thread when display, store stamp, and Mac look still match.
  private static var prewarmedDesktops: [UInt32: (storeStamp: String, macIsDark: Bool, place: MaxGlassDesktop.Where,
                                                  reading: MaxGlassDesktop.Reading)] = [:]
  private static var prewarmSpaceObserver: NSObjectProtocol?

  static func takePrewarmedDesktop(displayID: UInt32, storeStamp: String, macIsDark: Bool)
    -> (place: MaxGlassDesktop.Where, reading: MaxGlassDesktop.Reading)? {
    guard let cached = prewarmedDesktops[displayID],
          cached.storeStamp == storeStamp, cached.macIsDark == macIsDark else { return nil }
    prewarmedDesktops.removeValue(forKey: displayID)
    return (cached.place, cached.reading)
  }

  public static func prewarm(windowFrames: [NSRect], looks: [Bool]? = nil) {
    guard MaxGlass.mode == .own, MaxGlassBackdrop.shared.backdrop == .wallpaper, !MaxGlassRecipe.drawsFlat else { return }
    let looks = looks ?? [NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua]
    var screens: [NSScreen] = []
    for frame in windowFrames.isEmpty ? [nil] : windowFrames.map(Optional.some) {
      let screen = frame.flatMap { f in NSScreen.screens.first { $0.visibleFrame.intersects(f) } } ?? NSScreen.main
      if let screen, !screens.contains(where: { $0.displayID == screen.displayID }) { screens.append(screen) }
    }
    let stamp = MaxGlassDesktop.storeStamp()
    let macDark = MaxGlassDesktop.macIsDark
    let places = screens.map { MaxGlassDesktop.locate($0) }
    let readings = zip(screens, places).map { MaxGlassDesktop.read($0, at: $1) }
    for (screen, (place, reading)) in zip(screens, zip(places, readings)) {
      prewarmedDesktops[screen.displayID] = (stamp, macDark, place, reading)
    }
    if prewarmSpaceObserver == nil {
      prewarmSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
      ) { _ in
        MainActor.assumeIsolated { prewarmedDesktops.removeAll() }
      }
    }
    let initialKey = NSApp.isActive
    // Only prewarm the active appearance look into RAM at launch; non-active looks load from the ~3 ms `.mgwp`
    // LZFSE disk cache on demand so idle single-window launches never pin 4–12 uncompressed RGBA8 bitmaps in RAM.
    let primaryLooks = looks.first.map { [$0] } ?? []
    let viewers = primaryLooks.flatMap { dark in
      zip(screens, readings).map { screen, reading -> AnyHashable in
        let viewer = AnyHashable("launch \(screen.displayID) \(dark)")
        _ = picture(for: screen, dark: dark, key: initialKey, viewer: viewer, reading: reading)
        return viewer
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
      MainActor.assumeIsolated {
        prewarmedDesktops.removeAll()
        for viewer in viewers { book.unwant(viewer) }
        book.dropOrphaned()
      }
    }
  }

  /// The desktops of the window's nearest other Spaces on `screen` glazed ahead (`MaxGlassDesktop.otherSpaces`: at most
  /// `aheadLimit` desktops, drawable, placement known), in `dark` and both key looks: a window moved to another Space
  /// (or that Space's own window shown again) then finds its picture made, and swaps it in the same refresh, with no
  /// picture from the Space it left and no live glass in between. Only desktops not glazed yet cost anything (one
  /// background glaze each); Spaces sharing a desktop share its picture. They're never pinned: beyond the book's cap
  /// they go least recently used first. Asked again on every Space, settings, screen or appearance change; every other
  /// want of this window's (another screen's, a Space gone or no longer drawable) is let go first.
  ///
  /// Also the window's own desktop's next changes, so they swap in at once instead of behind the stand-in:
  /// the Mac's other look (`MaxGlassDesktop.otherLook`: a light/dark picture's other image, else the same desktop)
  /// in the glass look the window will have then (`lookAfterFlip`: the theme's, flipped only when it follows the Mac),
  /// and a time-of-day picture's next image (`MaxGlassDesktop.nextImage`). The same rules: ahead, never pinned.
  static func prewarmSpaces(of screen: NSScreen, at place: MaxGlassDesktop.Where, dark: Bool, by window: AnyHashable,
                            reading: MaxGlassDesktop.Reading? = nil, followsMac: Bool? = nil) {
    var others = MaxGlassDesktop.otherSpaces(of: screen, at: place).map { (space: $0.space, reading: $0.reading, dark: dark) }
    if let reading {
      if let flipped = MaxGlassDesktop.otherLook(reading, at: place) {
        others.append((space: "look", reading: flipped,
                       dark: lookAfterFlip(dark: dark, macDark: MaxGlassDesktop.macIsDark, followsMac: followsMac)))
      }
      if let next = MaxGlassDesktop.nextImage(reading.source) {
        others.append((space: "next", reading: MaxGlassDesktop.Reading(source: next, placement: reading.placement,
                                                                         setting: reading.setting), dark: dark))
      }
    }
    let prefix = "space \(window) "
    let viewers = others.map { AnyHashable(prefix + "\(screen.displayID) " + $0.space) }
    for viewer in spaceViewers where (viewer.base as? String)?.hasPrefix(prefix) == true && !viewers.contains(viewer) {
      book.unwant(viewer)
      spaceViewers.remove(viewer)
    }
    for (viewer, other) in zip(viewers, others) {
      spaceViewers.insert(viewer)
      _ = picture(for: screen, dark: other.dark, key: false, viewer: viewer, reading: other.reading, ahead: true)
    }
    // After ahead Space/look/next-image glazes persist their compressed `.mgwp` files to disk (~3 ms decode on Space
    // or theme change), release only those Space viewers' RAM bitmaps while leaving live windows and `prewarmScreens`
    // (multi-display drag cache + `screenSignatures`) intact.
    spaceTrimGen &+= 1
    let gen = spaceTrimGen
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
      MainActor.assumeIsolated {
        guard spaceTrimGen == gen else { return }
        for viewer in viewers where spaceViewers.contains(viewer) {
          book.unwant(viewer)
          spaceViewers.remove(viewer)
        }
        book.dropOrphaned()
      }
    }
  }
  private static var spaceTrimGen: UInt64 = 0

  /// The glass look (dark or not) a window will have once the Mac's look flips (pure, for tests): the Mac's new look
  /// when the window's theme follows the Mac (`Palette.preferredColorScheme` nil: System, Magic with no page color,
  /// Custom on Auto), else the look it has now (Light, Dark, a Custom theme set to one, Magic on a page's color,
  /// incognito), which the flip doesn't change. `followsMac` unknown (no palette yet): guessed from the
  /// window's look matching the Mac's.
  nonisolated static func lookAfterFlip(dark: Bool, macDark: Bool, followsMac: Bool?) -> Bool {
    (followsMac ?? (dark == macDark)) ? !macDark : dark
  }

  /// Every window's Spaces' viewers (`prewarmSpaces`), to let go of when a Space or window goes.
  private static var spaceViewers: Set<AnyHashable> = []

  /// A window left, or its own desktop can't be drawn: its other Spaces' pictures aren't asked for it any more.
  static func unwantSpaces(of window: AnyHashable) {
    let prefix = "space \(window) "
    for viewer in spaceViewers where (viewer.base as? String)?.hasPrefix(prefix) == true { book.unwant(viewer); spaceViewers.remove(viewer) }
  }

  /// Each attached screen's showing desktop glazed ahead, with more than one screen: a window dragged to another
  /// display then finds that display's picture made and shows it at once, not the stand-in for one glaze (0.1-0.4 s; a
  /// 6K HEIC 260-400 ms). One viewer per screen and look in use (`screenViewer`; the looks of the windows that asked,
  /// `screenLooks`), shared by every window of that look, in both key looks (`picture` glazes the other key
  /// look too), ahead: never pinned, least recently used first beyond the book's cap. That fits the cap (`cap(screens:
  /// looks:)`): a screen with a window of that look shows this same desktop (no new picture), and the rest add one pair
  /// each. Each glaze goes through the glaze queue with its screen's color space, so each space keeps one renderer
  /// while its batches are pending (`MaxGlassRenderers`). Read again only when what it depends on changed (one
  /// signature per look, `screenSignatures`), or when a time-of-day desktop on one of the screens is due its next image
  /// (`screenChangeDue`); every screen located for one WindowServer call. With one screen, every one
  /// is let go and nothing is read. `window` asks in look `dark` (it replaces its last look).
  static func prewarmScreens(dark: Bool, by window: AnyHashable) {
    screenLooks[window] = dark
    prewarmScreens()
  }

  /// `window` stops asking (it left, or shows no desktop picture): a look no other window has is let go (no read).
  static func stopPrewarmingScreens(by window: AnyHashable) {
    guard screenLooks.removeValue(forKey: window) != nil else { return }
    let plan = screenPlan(attached: NSScreen.screens.map(\.displayID), looks: Set(screenLooks.values), held: screenViewers)
    for viewer in plan.release { book.unwant(viewer); screenViewers.remove(viewer) }
    screenSignatures = signatures(screenSignatures, keeping: Set(screenLooks.values))
  }

  private static func prewarmScreens() {
    let screens = NSScreen.screens
    let plan = screenPlan(attached: screens.map(\.displayID), looks: Set(screenLooks.values), held: screenViewers)
    for viewer in plan.release { book.unwant(viewer); screenViewers.remove(viewer) }
    // The last window of a look switched to the other: that look's viewers just went, so its signature goes too, and
    // a window back in it reads and glazes every screen again.
    screenSignatures = signatures(screenSignatures, keeping: Set(screenLooks.values))
    guard !plan.want.isEmpty else { screenSignatures = [:]; scheduleScreenChange(nil); return }
    // A time-of-day desktop's next image is due (its timer, or a wake past it): every screen is read again.
    if let due = screenChangeDue, Date() >= due { screenSignatures = [:] }
    let displays = MaxGlassDesktop.managedDisplaySpaces()
    var places: [UInt32: (screen: NSScreen, place: MaxGlassDesktop.Where)] = [:]
    for screen in screens where plan.want.contains(where: { $0.screen == screen.displayID }) {
      places[screen.displayID] = (screen, MaxGlassDesktop.locate(screen, in: displays))
    }
    let common = "\(MaxGlassColor.constants.rawValue) \(MaxGlassDesktop.macIsDark) \(MaxGlassDesktop.storeStamp()) "
      + places.values.sorted { $0.screen.displayID < $1.screen.displayID }.map { located in
        let screen = located.screen
        return "\(screen.displayID):\(located.place.current ?? "-"):\(screen.frame.size):\(screen.backingScaleFactor):"
          + spaceID(screen.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!)
      }.joined(separator: ",")
    let stale = staleLooks(plan.want.map(\.dark), signatures: screenSignatures, common: common)
    guard !stale.isEmpty else { return }
    var readings: [UInt32: MaxGlassDesktop.Reading] = [:]
    for (id, located) in places { readings[id] = MaxGlassDesktop.read(located.screen, at: located.place) }
    scheduleScreenChange(earliestChange(Array(readings.values.map(\.source))))
    for look in stale { screenSignatures[look] = screenSignature(look, common: common) }
    for want in plan.want where stale.contains(want.dark) {
      guard let located = places[want.screen], let reading = readings[want.screen] else { continue }
      screenViewers.insert(want.viewer)
      // An unreadable desktop lets the viewer go (`picture`): nothing to glaze ahead there.
      _ = picture(for: located.screen, dark: want.dark, key: false, viewer: want.viewer, reading: reading, ahead: true)
    }
  }

  /// Whether a wallpaper window's refresh glazes the other displays ahead (pure, for tests): once it's on screen (not
  /// queued ahead of its own first picture), whether or not its own desktop can be drawn (a shuffle on its own
  /// display falls back to live glass, and the display it may be dragged to still gets its picture made).
  nonisolated static func glazesScreensAhead(firstShow: Bool, ownDrawable: Bool, noPrewarm: Bool) -> Bool {
    !firstShow && !noPrewarm
  }

  /// The earliest time one of `sources` (time-of-day desktops) changes image; nil when none does (pure, for tests).
  nonisolated static func earliestChange(_ sources: [MaxGlassDesktop.Source], after date: Date = Date(),
                                         dynamic: (URL) -> MaxGlassDesktop.Dynamic? = { MaxGlassDesktop.facts($0).dynamic })
    -> Date? {
    sources.compactMap { MaxGlassDesktop.nextChange($0, after: date, dynamic: dynamic) }.min()
  }

  /// The screens are read again at `date` (a time-of-day desktop's next image, on any of them): one timer for all.
  private static func scheduleScreenChange(_ date: Date?) {
    guard date != screenChangeDue else { return }
    screenChangeDue = date
    screenChangeTimer?.cancel()
    screenChangeTimer = nil
    guard let date else { return }
    let work = DispatchWorkItem { MainActor.assumeIsolated { screenSignatures = [:]; prewarmScreens() } }
    screenChangeTimer = work
    // The wall clock, not uptime (which stops while the Mac sleeps); a wake past it reads again too (`prewarmScreens`).
    DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(1, date.timeIntervalSinceNow), execute: work)
  }

  /// Which screens' showing desktops to glaze ahead in which looks, and which viewers to let go (pure, for tests): with
  /// two or more screens attached, one viewer per screen and look in `looks` (`screenViewer`); with one, none. A held
  /// viewer whose screen went or whose look no window has (or every one, down to one screen) is let go.
  nonisolated static func screenPlan(attached: [UInt32], looks: Set<Bool>, held: Set<AnyHashable>)
    -> (want: [(screen: UInt32, dark: Bool, viewer: AnyHashable)], release: [AnyHashable]) {
    let want = attached.count > 1
      ? looks.sorted { !$0 && $1 }.flatMap { dark in attached.map { (screen: $0, dark: dark, viewer: screenViewer($0, dark: dark)) } }
      : []
    let keep = Set(want.map { $0.viewer })
    return (want, held.filter { !keep.contains($0) }.sorted { "\($0)" < "\($1)" })
  }

  /// The screen signatures of the looks in `looks` (pure, for tests): a look no window has any more has had its viewers
  /// let go (`screenPlan`), so its signature goes with them; else a window back in that look would find it current and
  /// glaze nothing.
  nonisolated static func signatures(_ signatures: [Bool: String], keeping looks: Set<Bool>) -> [Bool: String] {
    signatures.filter { looks.contains($0.key) }
  }

  /// The wanted looks whose screens must be read and glazed again (pure, for tests): those whose signature isn't
  /// `common` (what the screens show now) for that look.
  nonisolated static func staleLooks(_ wanted: [Bool], signatures: [Bool: String], common: String) -> Set<Bool> {
    Set(wanted).filter { signatures[$0] != screenSignature($0, common: common) }
  }

  /// A look's screen signature: the look and what every screen shows (`prewarmScreens`).
  nonisolated static func screenSignature(_ dark: Bool, common: String) -> String { "\(dark) " + common }

  /// The one viewer that glazes screen `id`'s showing desktop ahead in look `dark`.
  nonisolated static func screenViewer(_ id: UInt32, dark: Bool) -> AnyHashable {
    AnyHashable("screen ahead \(id) \(dark ? "dark" : "light")")
  }

  /// Every glazed-ahead screen let go (the desktop picture isn't the backdrop any more, or Reduce Transparency is on:
  /// both for every window); `window` asks no more.
  static func releaseScreens(by window: AnyHashable) {
    screenLooks[window] = nil
    for viewer in screenViewers { book.unwant(viewer) }
    screenViewers.removeAll()
    screenSignatures = [:]
    scheduleScreenChange(nil)
  }

  /// The other screens a window lies across (pure, for tests): with "Displays have separate Spaces" off a window
  /// can straddle two displays, and the part on the one that isn't `window.screen` needs that display's own picture
  /// under it (else the window's plain background shows there, a seam). With separate Spaces on (macOS's default) a
  /// window shows on one display only: none. Ordered as `screens`; touching an edge only doesn't count.
  nonisolated static func spanned(window: CGRect, own: UInt32, screens: [(id: UInt32, frame: CGRect)], separateSpaces: Bool)
    -> [(id: UInt32, frame: CGRect)] {
    guard !separateSpaces else { return [] }
    return screens.filter { screen in
      let shared = screen.frame.intersection(window)
      return screen.id != own && !shared.isNull && shared.width > 0 && shared.height > 0
    }
  }

  /// Where a screen's picture lies in a view whose bounds are at `onScreen` (screen coordinates; pure, for tests): the
  /// screen's frame, relative to the view.
  nonisolated static func layerFrame(screen: CGRect, viewOnScreen onScreen: CGRect) -> CGRect {
    CGRect(x: screen.minX - onScreen.minX, y: screen.minY - onScreen.minY, width: screen.width, height: screen.height)
  }

  /// The viewers `prewarmScreens` holds, what it last read them for (by look), and the look each asking window has.
  private static var screenViewers: Set<AnyHashable> = []
  private static var screenSignatures: [Bool: String] = [:]
  private static var screenLooks: [AnyHashable: Bool] = [:]
  /// When a time-of-day desktop on one of the screens next changes image, and its timer (`scheduleScreenChange`).
  private static var screenChangeDue: Date?
  private static var screenChangeTimer: DispatchWorkItem?

  /// The viewer of window `owner`'s picture of display `id`, one per other display it lies across: the view and
  /// its `deinit` name it the same way.
  nonisolated static func spanViewer(_ owner: ObjectIdentifier, _ id: UInt32) -> AnyHashable {
    AnyHashable("span \(owner) \(id)")
  }

  /// The span layers of displays not in `keeping` taken off their layer, and their viewers let go through `release`
  /// (pure but for the layers, for tests): what's left, in order. The view's `layOutSpans` and its leaving its window.
  static func dropSpans<Span>(_ spans: [Span], keeping: [UInt32], owner: ObjectIdentifier,
                              id: (Span) -> UInt32, layer: (Span) -> CALayer, release: (AnyHashable) -> Void) -> [Span] {
    spans.filter { span in
      guard !keeping.contains(id(span)) else { return true }
      release(spanViewer(owner, id(span)))
      layer(span).removeFromSuperlayer()
      return false
    }
  }

  /// What a window shows while the picture it wants now isn't made yet (pure, for tests). Never a picture of another
  /// desktop (or of the same picture laid out otherwise: the desktop is named with its placement): the old one stays up
  /// only for the same desktop on the same screen (another look: appearance, key), the right desktop a moment ago.
  /// Anything else (a first show, another screen, a desktop change: another Space not glazed ahead, a new desktop, a
  /// new look of a light/dark picture, the next image of a time-of-day one) waits behind the stand-in: the window's
  /// frame's own fill, drawn opaque (`standInFill`), or a color desktop's exact glazed color. The window stays opaque
  /// (backed) all along: no flip to live glass and back, which rebuilt every glass surface in the shell twice. Only a first show
  /// on screen (`visible`) may wait on the main thread, and only for a glaze under way before it asked (`budget`).
  struct DesktopChange: Equatable {
    enum Meanwhile: Equatable { case old, standIn }
    let meanwhile: Meanwhile
    /// The refresh may wait (bounded) for a background glaze already under way, as a first show on screen does.
    let waits: Bool

    init(meanwhile: Meanwhile, waits: Bool) { self.meanwhile = meanwhile; self.waits = waits }

    /// `inLayer`: the desktop of the picture in the layer. `visible`: the window is on screen (a hidden one, such as
    /// the first refresh before the theme's look is applied, never blocks the main thread).
    init(inLayer: String?, wanted: String, sameScreen: Bool, firstShow: Bool, visible: Bool) {
      meanwhile = sameScreen && inLayer == wanted ? .old : .standIn
      waits = firstShow && visible
    }
  }

  /// A wallpaper window's proof line (pure, for tests): `shows`, why, and the toast's words. A picture being drawn
  /// (`standsIn`) is still the desktop-picture backdrop, said so in the line: its stand-in, then the picture.
  static func line(drawable: Bool, standsIn: Bool, source: MaxGlassDesktop.Source, from: String)
    -> (shows: String, why: String, brief: String) {
    drawable
      ? ("wallpaper", (standsIn ? "stand-in until drawn: " : "") + "\(source)\(from)", source.brief)
      : ("live", "fallback, \(source)\(from)", source.brief)
  }

  /// A measured run (`--dew-glass-strict`) asked for `asked` and the window draws another backdrop: void.
  static func voids(shows: String, asked: MaxGlass.Backdrop) -> Bool { shows != asked.rawValue }

  /// The window lies over a picture (opaque) rather than see-through (live glass, Apple's).
  static func backed(shows: String) -> Bool { shows != "live" && shows != "apple" }

  /// Glass over the desktop is clear (the picture under it is the glass) only over the picture or the plain frame; over
  /// the flat color (`solid`: Reduce Transparency, unsupported) each glass draws our flat color, opaque, itself.
  static func clearsOverDesktop(shows: String) -> Bool { backed(shows: shows) && shows != "solid" }

  /// A window stopped wanting a picture (it shows another backdrop, or left its window): its pictures may be evicted.
  static func unwant(_ viewer: AnyHashable) { book.unwant(viewer) }

  /// What a picture is made from: the screen, its desktop (source, placement, file version), size, backing scale and
  /// color space. Every look of one base comes from the same laid-out desktop.
  struct Base: Hashable, Sendable {
    let screen: UInt32
    let source: String
    /// The picture file's version (`MaxGlassDesktop.stamp`): a file rewritten in place is a new base, glazed (and, after
    /// a failure, tried) again.
    let file: MaxGlassDesktop.FileStamp?
    let size: CGSize
    /// The screen's backing scale: a Center picture is laid out at its own pixels per screen pixel.
    let scale: CGFloat
    let space: String
  }

  struct Key: Hashable, Sendable, CustomStringConvertible {
    let base: Base
    let dark: Bool
    let key: Bool
    /// The color set it's glazed in (`MaxGlassColorSet`): a switch asks for new pictures, from the same laid-out desktop
    /// (c3 ↔ c2 reuses the non-key picture: `drawn`).
    let color: MaxGlassColor.Constants
    var otherLook: Key { Key(base: base, dark: dark, key: !key, color: color) }
    /// The set whose pixels it has: `c3` draws its non-key look as `c2` (byte for byte), so the two share one picture
    /// (and one glaze: a switch between them glazes only the key look again).
    nonisolated var drawn: MaxGlassColor.Constants { key || !color.twoBlurPicture ? color : color.maps }
    nonisolated static func == (a: Key, b: Key) -> Bool {
      a.base == b.base && a.dark == b.dark && a.key == b.key && a.drawn == b.drawn
    }
    nonisolated func hash(into hasher: inout Hasher) {
      hasher.combine(base); hasher.combine(dark); hasher.combine(key); hasher.combine(drawn)
    }
    var description: String {
      "screen \(base.screen) \(Int(base.size.width))×\(Int(base.size.height)) pt \(dark ? "dark" : "light") \(key ? "key" : "non-key") color=\(color.rawValue)"
    }
  }

  /// A color space, for `Base`: its name, or a deterministic SHA-256 of its ICC profile (a display's own profile has
  /// no name, and `Data.hashValue` is randomized per process).
  nonisolated static func spaceID(_ space: CGColorSpace) -> String {
    if let name = space.name { return name as String }
    guard let data = space.copyICCData() as Data? else { return "icc 0" }
    let digest = SHA256.hash(data: data)
    return "icc " + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  /// Persists glazed half-resolution wallpaper bitmaps (LZFSE-compressed raw RGBA8) under
  /// `~/Library/Caches/<bundleID>/MaxGlassWallpaper/` so cold launches reuse the exact blurred+colored picture in a
  /// few ms without decoding a 6K HEIC / Aerial video frame or loading Core Image's ~153 MiB Metal shader archives.
  /// Keyed by source + placement + file stamp (size/inode/mtime/ctime) + screen size + backing scale + color space +
  /// appearance + key look + color set, so any wallpaper, screen, profile or theme change invalidates automatically.
  final class DiskCache: @unchecked Sendable {
    private static let magic: [UInt8] = Array("MGWPCCH1".utf8)
    private static let headerSize = 24
    private static let maxDimension = 16_384
    private static let maxPixelBytes = 128 * 1024 * 1024

    let directory: URL
    let maxFiles: Int
    private let lock = NSLock()

    nonisolated init(directory: URL, maxFiles: Int = 16) {
      self.directory = directory
      self.maxFiles = max(1, maxFiles)
    }

    nonisolated static func cacheFilename(for key: Key) -> String {
      let filePart: String
      if let f = key.base.file {
        filePart = "\(f.size):\(f.inode):\(f.modified):\(f.changed)"
      } else {
        filePart = "none"
      }
      let descriptor = [
        "v1",
        String(format: "%.4f", Double(MaxGlassWallpaper.resolution)),
        key.base.source,
        filePart,
        "\(key.base.size.width.bitPattern):\(key.base.size.height.bitPattern)",
        "\(key.base.scale.bitPattern)",
        key.base.space,
        key.dark ? "1" : "0",
        key.key ? "1" : "0",
        key.drawn.rawValue,
      ].joined(separator: "\n")
      let digest = SHA256.hash(data: Data(descriptor.utf8))
      return digest.map { String(format: "%02x", $0) }.joined() + ".mgwp"
    }

    nonisolated func fileURL(for key: Key) -> URL {
      directory.appendingPathComponent(Self.cacheFilename(for: key), isDirectory: false)
    }

    nonisolated func load(for key: Key, colorSpace: CGColorSpace) -> CGImage? {
      let url = fileURL(for: key)
      guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
            data.count > Self.headerSize else { return nil }
      guard data.prefix(8).elementsEqual(Self.magic) else { return nil }
      func readUInt32(_ offset: Int) -> UInt32 {
        UInt32(data[offset])
          | (UInt32(data[offset + 1]) << 8)
          | (UInt32(data[offset + 2]) << 16)
          | (UInt32(data[offset + 3]) << 24)
      }
      let width = Int(readUInt32(8))
      let height = Int(readUInt32(12))
      let bytesPerRow = Int(readUInt32(16))
      let bitmapInfoRaw = readUInt32(20)
      guard width > 0, width <= Self.maxDimension,
            height > 0, height <= Self.maxDimension,
            bytesPerRow >= width * 4,
            CGImageAlphaInfo(rawValue: bitmapInfoRaw & CGBitmapInfo.alphaInfoMask.rawValue) != nil else { return nil }
      let (totalBytes, overflow) = bytesPerRow.multipliedReportingOverflow(by: height)
      guard !overflow, totalBytes > 0, totalBytes <= Self.maxPixelBytes else { return nil }
      let payloadCount = data.count - Self.headerSize
      var decoded = Data(count: totalBytes + 1)
      let decodedSize = data.withUnsafeBytes { src -> Int in
        guard let base = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        let srcPtr = base.advanced(by: Self.headerSize)
        return decoded.withUnsafeMutableBytes { dst -> Int in
          guard let dstPtr = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
          return compression_decode_buffer(dstPtr, totalBytes + 1, srcPtr, payloadCount, nil, COMPRESSION_LZFSE)
        }
      }
      guard decodedSize == totalBytes else { return nil }
      decoded.count = totalBytes
      guard let provider = CGDataProvider(data: decoded as CFData),
            let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                bytesPerRow: bytesPerRow, space: colorSpace,
                                bitmapInfo: CGBitmapInfo(rawValue: bitmapInfoRaw),
                                provider: provider, decode: nil, shouldInterpolate: true,
                                intent: .defaultIntent) else { return nil }
      let path = url.path
      let touchedAt = Date()
      DispatchQueue.global(qos: .background).async {
        self.lock.lock()
        if FileManager.default.fileExists(atPath: path) {
          try? FileManager.default.setAttributes([.modificationDate: touchedAt], ofItemAtPath: path)
        }
        self.lock.unlock()
      }
      return image
    }

    nonisolated func save(_ image: CGImage, for key: Key) {
      let width = image.width, height = image.height
      guard width > 0, width <= Self.maxDimension, height > 0, height <= Self.maxDimension else { return }
      let bytesPerRow: Int
      let bitmapInfoRaw: UInt32
      let rawBytes: Data
      if image.bitsPerComponent == 8, image.bitsPerPixel == 32,
         let providerData = image.dataProvider?.data as Data?,
         image.bytesPerRow >= width * 4 {
        let (needed, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: height)
        if !overflow, needed > 0, needed <= Self.maxPixelBytes, providerData.count >= needed {
          bytesPerRow = image.bytesPerRow
          bitmapInfoRaw = image.bitmapInfo.rawValue
          rawBytes = providerData.count == needed ? providerData : providerData.prefix(needed)
        } else {
          return
        }
      } else {
        let bpr = width * 4
        let (needed, overflow) = bpr.multipliedReportingOverflow(by: height)
        guard !overflow, needed > 0, needed <= Self.maxPixelBytes else { return }
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        var buf = Data(count: needed)
        let drew = buf.withUnsafeMutableBytes { ptr -> Bool in
          guard let base = ptr.baseAddress,
                let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: bpr, space: space, bitmapInfo: info) else { return false }
          ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
          return true
        }
        guard drew else { return }
        bytesPerRow = bpr
        bitmapInfoRaw = info
        rawBytes = buf
      }
      let dstCapacity = max(rawBytes.count + (rawBytes.count / 4096) + 128, 1024)
      var compressed = Data(count: dstCapacity)
      let compressedSize = rawBytes.withUnsafeBytes { src -> Int in
        guard let srcPtr = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        return compressed.withUnsafeMutableBytes { dst -> Int in
          guard let dstPtr = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
          return compression_encode_buffer(dstPtr, dstCapacity, srcPtr, rawBytes.count, nil, COMPRESSION_LZFSE)
        }
      }
      guard compressedSize > 0 else { return }
      compressed.count = compressedSize
      var out = Data(capacity: Self.headerSize + compressedSize)
      out.append(contentsOf: Self.magic)
      func appendUInt32(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
      }
      appendUInt32(UInt32(width))
      appendUInt32(UInt32(height))
      appendUInt32(UInt32(bytesPerRow))
      appendUInt32(bitmapInfoRaw)
      out.append(compressed)

      lock.lock()
      defer { lock.unlock() }
      let fm = FileManager.default
      try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
      let url = fileURL(for: key)
      guard (try? out.write(to: url, options: .atomic)) != nil else { return }
      pruneLocked(fm)
    }

    private nonisolated func pruneLocked(_ fm: FileManager) {
      guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
                                                    options: .skipsHiddenFiles) else { return }
      let entries = files.filter { $0.pathExtension == "mgwp" }
      guard entries.count > maxFiles else { return }
      let sorted = entries.sorted { a, b in
        let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return da < db
      }
      for old in sorted.prefix(entries.count - maxFiles) {
        try? fm.removeItem(at: old)
      }
    }
  }

  /// Shared on-disk wallpaper glaze cache (`DEW_MAX_GLASS_NO_DISK_CACHE=1` or `--dew-glass-test=nodiskcache` disables).
  nonisolated private static let diskCache: DiskCache? = {
    if ProcessInfo.processInfo.environment["DEW_MAX_GLASS_NO_DISK_CACHE"] == "1" || MaxGlass.tests.contains("nodiskcache") {
      return nil
    }
    guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
    let bundleID = Bundle.main.bundleIdentifier ?? "com.dewbrowser.macos"
    return DiskCache(directory: caches.appendingPathComponent(bundleID, isDirectory: true)
      .appendingPathComponent("MaxGlassWallpaper", isDirectory: true))
  }()

  /// The last laid-out desktop per screen (one half-resolution bitmap each, the size of one picture): a change of
  /// appearance or key look then only glazes (2-90 ms off the main thread), without decoding the file again (260-400 ms
  /// for a 6K HEIC on a test Mac, 2026-11-15).
  nonisolated private static let laid = LaidStore()

  private final class LaidStore: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [UInt32: (base: Base, image: CGImage, generation: UInt64)] = [:]
    private var nextGeneration: UInt64 = 0
    /// Idle TTL before a display's half-resolution laid-out desktop bitmap is released back to the OS.
    private static let idleTTLSeconds: TimeInterval = 3

    func get(_ base: Base) -> CGImage? {
      lock.lock(); defer { lock.unlock() }
      return latest[base.screen].flatMap { $0.base == base ? $0.image : nil }
    }
    func put(_ base: Base, _ image: CGImage) {
      lock.lock()
      nextGeneration &+= 1
      let gen = nextGeneration
      let screen = base.screen
      latest[screen] = (base, image, gen)
      lock.unlock()
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.idleTTLSeconds) { [weak self] in
        guard let self else { return }
        self.lock.lock()
        if self.latest[screen]?.generation == gen { self.latest.removeValue(forKey: screen) }
        self.lock.unlock()
      }
    }
    /// Forgets the displays no longer attached.
    func keep(screens: Set<UInt32>) {
      lock.lock(); defer { lock.unlock() }
      latest = latest.filter { screens.contains($0.key) }
    }
  }

  private static var screenWatch: NSObjectProtocol?

  /// Once: a display that goes away takes its laid-out desktop with it.
  private static func watchScreens() {
    guard screenWatch == nil else { return }
    screenWatch = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                         object: nil, queue: .main) { _ in
      MainActor.assumeIsolated {
        laid.keep(screens: Set(NSScreen.screens.map(\.displayID)))
        // A screen gone takes its glazed-ahead desktop with it (`prewarmScreens`); the windows' refreshes that follow
        // glaze the screens left again.
        let plan = screenPlan(attached: NSScreen.screens.map(\.displayID), looks: Set(screenLooks.values), held: screenViewers)
        for viewer in plan.release { book.unwant(viewer); screenViewers.remove(viewer) }
        screenSignatures = [:]
      }
    }
  }

  /// Measurement only (`--dew-glass-test=dumplaid` with `--dew-glass-proof=<file>`): every desktop laid out, before
  /// the blur and color, is written next to the proof file as `laid-<n>.png` and logged with what it was made from, so
  /// a screen capture of the bare desktop can be compared with it, pixel for pixel.
  nonisolated private static let dumpsLaid = MaxGlass.tests.contains("dumplaid") && MaxGlass.proofFile != nil
  nonisolated private static let dumpCount = DumpCount()
  private final class DumpCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
  }

  nonisolated private static func dump(_ image: CGImage, _ base: Base) {
    guard let proof = MaxGlass.proofFile else { return }
    let n = dumpCount.next()
    let url = URL(fileURLWithPath: proof).deletingLastPathComponent().appendingPathComponent("laid-\(n).png")
    guard let out = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(out, image, nil)
    let saved = CGImageDestinationFinalize(out)
    MaxGlass.log("laid \(n) \(image.width)×\(image.height) px \(saved ? "saved" : "NOT saved") screen \(base.screen) \(base.source)")
  }

  /// `base`'s desktop laid out: the one kept, or made now (and kept, unless `keep` is false: another Space's, glazed
  /// ahead, never replaces the window's own). Any thread but the main one.
  nonisolated private static func laidOut(_ base: Base, _ canvas: Canvas, keep: Bool = true) -> CGImage? {
    if let kept = laid.get(base) { return kept }
    let made = canvas.laidOut()
    if let made {
      if keep { laid.put(base, made) }
      if dumpsLaid { dump(made, base) }
    }
    return made
  }

  enum Entry {
    case picture(CGImage)
    /// The desktop's file couldn't be read or glazed: the reason, for the window's line.
    case failed(String)
  }

  /// The color around a Fit or Center picture (`Placement.surround`, extended sRGB, black when none) in the screen's
  /// space, as `layOut` fills it. Built in extended sRGB: a Display P3 color past sRGB keeps its components outside
  /// 0…1 and draws as itself, not clamped to the nearest sRGB color. Any thread.
  nonisolated static func surroundColor(_ around: [Double]?, in space: CGColorSpace) -> CGColor {
    let around = (around ?? [0, 0, 0, 1]).map { CGFloat($0) }
    guard around.count == 4, let extended = CGColorSpace(name: CGColorSpace.extendedSRGB),
          let color = CGColor(colorSpace: extended, components: around) else { return CGColor(gray: 0, alpha: 1) }
    return color.converted(to: space, intent: .defaultIntent, options: nil) ?? color
  }

  /// The pictures made, kept per screen, source, appearance, key look and color set (`c3` and `c2` share the non-key
  /// one): the ones a window shows (and their other key look) always, the rest least recently used first beyond
  /// `cap(screens:)`.
  private static var book = MaxGlassPictureBook<Key, Entry>(cap: cap(screens: 1), sibling: \.otherLook,
                                                            family: { AnyHashable($0.base) })

  /// How many pictures the book keeps before the least recently used go: 12 a screen, at least 16. One
  /// screen's window can want 12 at once: its own pair, up to 3 other Spaces' desktops ×2 key looks, and its desktop's
  /// other look and next image ×2 (`prewarmSpaces`). A flat 16 fitted one screen only: on two, each one's pictures
  /// glazed ahead pushed out the other's, and were glazed again on the next refresh. Each look windows have beyond the
  /// first adds a pair a screen (`looks`): every screen's showing desktop is glazed ahead in that look too
  /// (`prewarmScreens`). With one-image desktops that pair is mostly one a window holds already: a
  /// window that follows the Mac glazes its own desktop ahead in the other look (`prewarmSpaces`' "look"), the same pair
  /// as its display's glazed ahead in that look, and a window whose theme doesn't flip glazes its own showing pair
  /// there, one fewer; one window of each look, on one display or two, fits 12 a screen. A light/dark desktop's "look"
  /// is its other image, a different picture: then each window keeps 12 and the other-look showing desktops are new
  /// pairs, 28 on two displays (a Light and a Dark window, on one display or one each), which only the extra room keeps.
  nonisolated static func cap(screens: Int, looks: Int = 1) -> Int { max(16, 12 * screens + 2 * screens * max(0, looks - 1)) }

  /// What a glaze is made from, read on the main thread (the screen, the desktop's placement), used off it.
  struct Canvas: @unchecked Sendable {
    enum What { case picture(URL, index: Int?), video(URL), swatch(URL), color(CGColor) }
    let what: What
    let size: CGSize
    let space: CGColorSpace
    /// The desktop's placement (`MaxGlassDesktop.Placement`, for the window's Space).
    let scaling: NSImageScaling
    let clips: Bool
    let surround: CGColor
    /// The backing scale of the screen it's drawn for (`NSScreen.backingScaleFactor`), not the main screen's.
    let backingScale: CGFloat

    /// For tests: a canvas as given.
    init(what: What, size: CGSize, space: CGColorSpace, scaling: NSImageScaling, clips: Bool = false,
         surround: CGColor = CGColor(gray: 0, alpha: 1), backingScale: CGFloat) {
      self.what = what; self.size = size; self.space = space; self.scaling = scaling; self.clips = clips
      self.surround = surround; self.backingScale = backingScale
    }

    /// `size` and `backingScale`: the screen's (`frame.size`, `backingScaleFactor`).
    @MainActor init?(_ source: MaxGlassDesktop.Source, size: CGSize, backingScale: CGFloat, placement: MaxGlassDesktop.Placement,
          space: CGColorSpace) {
      switch source {
      case let .file(file): what = .picture(file, index: nil)
      case let .image(file, index, _): what = .picture(file, index: index)
      case let .aerial(file, _): what = .video(file)
      case let .swatch(file): what = .swatch(file)
      case let .color(r, g, b):
        let generic = NSColorSpace.genericRGB.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let color = CGColor(colorSpace: generic, components: [r, g, b, 1]) else { return nil }
        what = .color(color)
      case .unreadable:
        return nil
      }
      self.size = size
      self.space = space
      if case .video = what {
        // An Aerial fills the screen, cropped to it (the picture placement is for pictures).
        scaling = .scaleProportionallyUpOrDown
        clips = true
      } else {
        scaling = NSImageScaling(rawValue: placement.scaling) ?? .scaleProportionallyUpOrDown
        clips = placement.clips
      }
      surround = MaxGlassWallpaper.surroundColor(placement.surround, in: space)
      self.backingScale = backingScale
    }

    /// The desktop as the screen shows it, at `resolution`. Any thread.
    func laidOut() -> CGImage? {
      switch what {
      case let .picture(file, index):
        // Subsample large photos (e.g. 6K HEIC) during decode when scaled to fit/fill/stretch, matching `.video`'s
        // 2× headroom so transient decode memory stays ~10 MB instead of ~80+ MB. Center mode (`.scaleNone`) keeps
        // full native pixels; clipped aspect-fill accounts for panorama aspect ratios so neither axis upscales.
        let targetCanvas = scaling == .scaleNone ? nil
          : CGSize(width: max(64, ceil(size.width * MaxGlassWallpaper.resolution)),
                   height: max(64, ceil(size.height * MaxGlassWallpaper.resolution)))
        return CGImageSourceCreateWithURL(file as CFURL, nil)
          .flatMap {
            MaxGlassWallpaper.upright($0, at: index ?? CGImageSourceGetPrimaryImageIndex($0),
                                      targetCanvas: targetCanvas, clips: clips)
          }
          .flatMap { MaxGlassWallpaper.layOut($0, canvas: self) }
      case let .video(file):
        // Decoded no bigger than needed: twice the laid-out size's long side covers the screen at any aspect up to 2:1
        // (a 4K frame is 33 MB; this one about 5 MB on a 1512×982 pt screen).
        let side = 2 * max(size.width, size.height) * MaxGlassWallpaper.resolution
        return MaxGlassWallpaper.firstFrame(file, maximumSize: CGSize(width: side, height: side))
          .flatMap { MaxGlassWallpaper.layOut($0, canvas: self) }
      case let .swatch(file):
        // A solid color fills the whole screen, whatever the picture placement says.
        return MaxGlassWallpaper.swatchColor(file).flatMap { MaxGlassWallpaper.solid($0, on: size, space: space) }
      case let .color(color):
        return MaxGlassWallpaper.solid(color, on: size, space: space)
      }
    }
  }

  /// The background glazes, one at a time in the order asked: a second look of a desktop finds the first one's lay out.
  nonisolated private static let queue = DispatchQueue(label: "com.dewbrowser.macos.maxglass.glaze", qos: .userInitiated)

  nonisolated private static func deliver(_ key: Key, _ entry: Entry, _ timing: Timing) {
    // Into the mailbox first: a first show blocked on the main thread takes it from there (`awaitGlaze`).
    mailbox.put(key, entry, timing)
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        if case let (entry, timing)? = mailbox.take(key) { landed(key, entry, timing) }   // else a first show took it
      }
    }
  }

  /// Lays out and glazes `keys` (all one screen and source; the first the one a window waits for) on the background
  /// queue; each lands on the main thread as soon as it's made. Checks the on-disk cache first so repeat launches skip
  /// 6K HEIC / Aerial decode and Metal `CIContext` shader archive creation entirely.
  private static func glaze(_ keys: [Key], from canvas: Canvas, source: MaxGlassDesktop.Source, keepLaid: Bool) {
    let failed = "unreadable file: \(source)"
    // Counted here, on the main thread, before the batch is queued: a batch finishing meanwhile keeps the renderer.
    renderers.enqueue(space: canvas.space)
    queue.async {
      // The pictures are finished here: what Core Image left to autorelease drains with the batch, and with the last
      // pending batch of its color space the renderer too (`renderers`). The CGImages don't need it.
      autoreleasepool {
        // Solid color / swatch fast path: blurring a uniform solid produces the exact CPU `standIn` color. Handle
        // before disk-cache lookup / `noteCacheMiss` so frame 0 gets the 1×1 CGImage immediately with zero disk stat,
        // zero CIContext, zero half-res bitmap, and a single swatch read per batch.
        if !dumpsLaid {
          let baseSolidColor: CGColor?
          switch canvas.what {
          case let .color(c): baseSolidColor = c
          case let .swatch(file): baseSolidColor = swatchColor(file)
          default: baseSolidColor = nil
          }
          if case .color = canvas.what {
            renderers.batch(space: canvas.space, needed: false) { _, _ in }
            for key in keys {
              let began = DispatchTime.now()
              let made = baseSolidColor
                .flatMap { glazedSolidColor($0, dark: key.dark, key: key.key, color: key.color, space: canvas.space) }
                .flatMap { solidPixel($0, space: canvas.space) }
              let timing = Timing(layOut: 0, setup: 0, glaze: milliseconds(since: began), onMain: Thread.isMainThread)
              deliver(key, made.map(Entry.picture) ?? .failed(failed), timing)
            }
            return
          }
          if case .swatch = canvas.what {
            renderers.batch(space: canvas.space, needed: false) { _, _ in }
            for key in keys {
              let began = DispatchTime.now()
              let made = baseSolidColor
                .flatMap { glazedSolidColor($0, dark: key.dark, key: key.key, color: key.color, space: canvas.space) }
                .flatMap { solidPixel($0, space: canvas.space) }
              let timing = Timing(layOut: 0, setup: 0, glaze: milliseconds(since: began), onMain: Thread.isMainThread)
              deliver(key, made.map(Entry.picture) ?? .failed(failed), timing)
            }
            return
          }
        }
        let cache = dumpsLaid ? nil : diskCache
        var missed: [Key] = []
        if let cache {
          for key in keys {
            let began = DispatchTime.now()
            if let cached = cache.load(for: key, colorSpace: canvas.space) {
              let timing = Timing(layOut: 0, setup: 0, glaze: milliseconds(since: began), onMain: Thread.isMainThread)
              deliver(key, .picture(cached), timing)
            } else {
              mailbox.noteCacheMiss(key)
              missed.append(key)
            }
          }
        } else {
          for key in keys { mailbox.noteCacheMiss(key) }
          missed = keys
        }
        guard !missed.isEmpty else {
          // Every key hit disk cache: skip layout and Core Image setup while keeping `renderers`' count balanced.
          renderers.batch(space: canvas.space, needed: false) { _, _ in }
          return
        }
        let start = DispatchTime.now()
        let laid = laidOut(missed[0].base, canvas, keep: keepLaid)
        let layOutMs = milliseconds(since: start)
        var toCache: [(Key, CGImage)] = []
        // Set up after decoding (a renderer set up first raised the startup peak), and only with a desktop to glaze.
        renderers.batch(space: canvas.space, needed: laid != nil) { context, setupMs in
          for key in missed {
            let began = DispatchTime.now()
            let made = laid.flatMap { laid in
              context.flatMap { glaze(laid, dark: key.dark, key: key.key, color: key.color, space: canvas.space, context: $0) }
            }
            let first = key == missed[0]
            let timing = Timing(layOut: first ? layOutMs : 0, setup: first ? setupMs : 0, glaze: milliseconds(since: began),
                                onMain: Thread.isMainThread)
            deliver(key, made.map(Entry.picture) ?? .failed(failed), timing)
            if let made, cache != nil { toCache.append((key, made)) }
          }
        }
        // Persist after delivering to the mailbox and releasing the CIContext so cache misses don't delay `awaitGlaze`.
        if let cache, !toCache.isEmpty {
          for (key, image) in toCache { cache.save(image, for: key) }
        }
      }
    }
  }

  /// The glaze queue's renderers: one per color space while batches for it are queued (a Space change or a Light/Dark
  /// flip queues several in one turn; two screens alternate), cleared and released when its last one is done. Kept,
  /// Core Image's shader archives hold ~153 MiB.
  nonisolated private static let renderers = MaxGlassRenderers(make: { makeContext(for: $0) },
                                                                    release: { $0.clearCaches() })

  /// `setup`: the renderer set up for this batch (0 when one still set up served it).
  private struct Timing: Sendable { let layOut: Double; let setup: Double; let glaze: Double; let onMain: Bool }

  /// Glazes made, between the background queue and the main thread: handed over by the main queue, or taken at once by a
  /// first show waiting on the main thread.
  nonisolated private static let mailbox = Mailbox()

  private final class Mailbox: @unchecked Sendable {
    private let condition = NSCondition()
    private var made: [Key: (Entry, Timing)] = [:]
    private var misses: Set<Key> = []

    func noteCacheMiss(_ key: Key) {
      condition.lock()
      if made[key] == nil {
        misses.insert(key)
        condition.broadcast()
      }
      condition.unlock()
    }

    func put(_ key: Key, _ entry: Entry, _ timing: Timing) {
      condition.lock()
      misses.remove(key)
      made[key] = (entry, timing)
      condition.broadcast()
      condition.unlock()
    }

    func take(_ key: Key) -> (Entry, Timing)? {
      condition.lock()
      defer { condition.unlock() }
      return made.removeValue(forKey: key)
    }

    func wait(for key: Key, until deadline: Date) -> (Entry, Timing)? {
      condition.lock()
      defer { condition.unlock() }
      while made[key] == nil {
        if misses.contains(key) {
          // On any cold disk-cache miss (image, Aerial, or solid color): building Core Image's first CIContext takes
          // ~60 ms and heavy HEIC/Aerial glazes take 250-400 ms, while frame 0 already has an opaque stand-in (and
          // pixel-exact CPU stand-in for solid colors/swatches). Wake immediately so the first frame paints with
          // zero main-thread wait, then swap in the picture when `didGlaze` lands. Warm disk-cache hits never mark a
          // miss and land in ~3-12 ms.
          break
        }
        if !condition.wait(until: deadline) { break }
      }
      if let result = made.removeValue(forKey: key) {
        misses.remove(key)
        return result
      }
      return nil
    }
  }

  nonisolated private static func milliseconds(since start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
  }

  /// A glaze is done: kept while a window still wants its screen and desktop (any look), dropped when stale (the window
  /// moved to another screen or desktop meanwhile) or made already (a first show that stopped waiting glazed it
  /// itself), and logged either way; `waited` is how long a first show waited on the main thread.
  private static func landed(_ key: Key, _ entry: Entry, _ timing: Timing, waited: Double? = nil) {
    var dropped = book.contains(key) ? ", dropped (made already)" : ", dropped (stale)"
    let kept: Bool
    if case .failed = entry, !timing.onMain, retried.insert(key).inserted {
      // A background glaze that failed (the file being replaced, say) isn't stored the first time: the windows ask
      // again, and only a second failure makes the window fall back to live glass. A file written again later is a new
      // key (`Base.file`), tried afresh.
      book.cancel(key)
      kept = false
      dropped = ", not kept (tried again)"
      DispatchQueue.main.async { MainActor.assumeIsolated { postGlazed(key) } }
    } else {
      if case .picture = entry { retried.remove(key) }
      kept = book.land(key, entry)
    }
    let made: String
    switch entry {
    case let .picture(image): made = "\(image.width)×\(image.height) px"
    #if DEW_MAX_GLASS_LAB
    case let .failed(why): made = "failed (\(why))"
    #else
    case .failed: made = "failed"   // the product never logs the picture's path
    #endif
    }
    let wait = waited.map { String(format: ", first show waited %.1f ms", $0) } ?? ""
    MaxGlass.log(String(format: "glaze %@ %@ %.1f ms (lay out %.1f, setup %.1f, glaze %.1f) %@ the main thread%@%@", "\(key)",
                        made, timing.layOut + timing.setup + timing.glaze, timing.layOut, timing.setup, timing.glaze,
                        timing.onMain ? "ON" : "off", wait,
                        kept ? "" : dropped))
    guard kept else { return }
    if waited == nil {
      postGlazed(key)
    } else {
      // From inside a window's refresh: other windows hear of it after it, not re-entrantly.
      DispatchQueue.main.async { MainActor.assumeIsolated { postGlazed(key) } }
    }
  }

  /// Keys whose background glaze failed once (`landed`).
  private static var retried: Set<Key> = []

  /// A solid-color desktop's glazed color, worked out on the CPU (a blurred solid is the same solid): what a window
  /// with nothing to show yet fills with while its picture is made, so it doesn't change when the picture lands (within
  /// the cube's interpolation, under one 8-bit step). nil for a picture.
  nonisolated private static func standIn(_ source: MaxGlassDesktop.Source, dark: Bool, key: Bool, color set: MaxGlassColor.Constants,
                                          space: CGColorSpace) -> CGColor? {
    let color: CGColor?
    switch source {
    case let .swatch(file): color = swatchColor(file)
    case let .color(r, g, b):
      let generic = NSColorSpace.genericRGB.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
      color = CGColor(colorSpace: generic, components: [r, g, b, 1])
    default: color = nil
    }
    return color.flatMap { glazedSolidColor($0, dark: dark, key: key, color: set, space: space) }
  }

  /// Glazed color of a pre-read solid `color` in `space` (CPU-exact for uniform solids).
  nonisolated private static func glazedSolidColor(_ color: CGColor, dark: Bool, key: Bool, color set: MaxGlassColor.Constants,
                                                    space: CGColorSpace) -> CGColor? {
    guard let c = color.converted(to: space, intent: .defaultIntent, options: nil)?.components, c.count >= 3 else {
      return nil
    }
    let rgb = SIMD3(Double(c[0]), Double(c[1]), Double(c[2]))
    let out = MaxGlassSpatial.picture(dark: dark, key: key, set)?.flat(rgb) ?? MaxGlassColor.map(rgb, dark: dark, key: key, set)
    return CGColor(colorSpace: space, components: [CGFloat(out.x), CGFloat(out.y), CGFloat(out.z), 1])
  }

  /// A 1×1 CGImage of one color in `space`, for solid/swatch desktop glazes (`CALayer.contentsGravity = .resize`).
  nonisolated private static func solidPixel(_ color: CGColor, space: CGColorSpace) -> CGImage? {
    guard let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.setFillColor(color.converted(to: space, intent: .defaultIntent, options: nil) ?? color)
    ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
    return ctx.makeImage()
  }

  /// A named color's swatch file's color (its first pixel). Any thread.
  nonisolated private static func swatchColor(_ url: URL) -> CGColor? {
    guard let image = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    guard let p = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
    return CGColor(colorSpace: space, components: [CGFloat(p[0]) / 255, CGFloat(p[1]) / 255, CGFloat(p[2]) / 255, 1])
  }

  /// A screen-sized canvas of one color, at `resolution`. Any thread.
  nonisolated private static func solid(_ color: CGColor, on size: CGSize, space: CGColorSpace) -> CGImage? {
    let width = Int(size.width * resolution), height = Int(size.height * resolution)
    guard width > 0, height > 0,
          let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.setFillColor(color.converted(to: space, intent: .defaultIntent, options: nil) ?? color)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()
  }

  /// The color cubes, per color set, appearance and key look (`MaxGlassColor`'s fit sampled 17 steps a channel):
  /// [dark][key]. Each set's four are made the first time a glaze needs that set (⌃⌥⌘C, `MaxGlassColorSet`), once.
  nonisolated private static func cubes(_ set: MaxGlassColor.Constants) -> [Bool: [Bool: Data]] {
    switch set.maps {
    case .run4Spatial, .run4: cubesRun4
    case .run4Exact: cubesRun4Exact
    case .before: cubesBefore
    }
  }
  nonisolated private static let cubesRun4 = makeCubes(.run4)
  nonisolated private static let cubesRun4Exact = makeCubes(.run4Exact)
  nonisolated private static let cubesBefore = makeCubes(.before)
  nonisolated private static func makeCubes(_ set: MaxGlassColor.Constants) -> [Bool: [Bool: Data]] {
    [false: [true: MaxGlassColor.cube(size: 17, dark: false, key: true, set),
             false: MaxGlassColor.cube(size: 17, dark: false, key: false, set)],
     true: [true: MaxGlassColor.cube(size: 17, dark: true, key: true, set),
            false: MaxGlassColor.cube(size: 17, dark: true, key: false, set)]]
  }

  /// An Aerial's still: its video's first frame, exactly (no tolerance), upright, scaled to fit `maximumSize` (nil:
  /// full size). The wallpaper agent's own cached still of an Aerial is this frame, pixel for pixel (measured
  /// 2026-11-16: 0.0 mean difference of 255 against frame 0, 2.8 against the frame half a second in). Never on the main
  /// thread (it waits for AVFoundation): the glaze queue, a test. A decode that doesn't end within `timeout` (a
  /// half-written file, a stalled decoder) is canceled and fails: the window falls back to live glass.
  nonisolated static func firstFrame(_ url: URL, maximumSize: CGSize? = nil, timeout: TimeInterval = 4) -> CGImage? {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    generator.appliesPreferredTrackTransform = true
    if let maximumSize { generator.maximumSize = maximumSize }
    let made = Made()
    let done = DispatchSemaphore(value: 0)
    generator.generateCGImageAsynchronously(for: .zero) { image, _, _ in
      made.image = image
      done.signal()
    }
    guard done.wait(timeout: .now() + timeout) == .success else { generator.cancelAllCGImageGeneration(); return nil }
    return made.image
  }

  private final class Made: @unchecked Sendable { var image: CGImage? }

  /// Image `index` of `source`, upright: its EXIF / HEIF orientation applied, as macOS draws the desktop (a photo
  /// tagged rotated or mirrored was laid out sideways, and cropped to the wrong aspect). An image with no orientation, or
  /// the upright one, is decoded as it's stored. Any thread.
  nonisolated static func upright(_ source: CGImageSource, at index: Int, targetCanvas: CGSize? = nil, clips: Bool = false) -> CGImage? {
    let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
    let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    let pixelW = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
    let pixelH = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
    let maxPixelSize: Int?
    if let targetCanvas, pixelW > 0, pixelH > 0 {
      // Account for 90°/270° EXIF orientations and clipped aspect-fill panoramas so neither axis is under-sampled.
      let rotated = (5...8).contains(orientation)
      let orientedW = Double(rotated ? pixelH : pixelW)
      let orientedH = Double(rotated ? pixelW : pixelH)
      let sx = Double(targetCanvas.width) / orientedW
      let sy = Double(targetCanvas.height) / orientedH
      let neededScale = (clips ? max(sx, sy) : min(sx, sy)) * 2.0
      let longSide = max(orientedW, orientedH)
      maxPixelSize = neededScale < 1.0 ? max(64, Int(ceil(longSide * neededScale))) : nil
    } else {
      maxPixelSize = nil
    }
    let needsDownscale = maxPixelSize.map { max(pixelW, pixelH) > $0 } ?? false
    guard (2...8).contains(orientation) || needsDownscale else {
      return CGImageSourceCreateImageAtIndex(source, index, nil)
    }
    var options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: !needsDownscale,
    ]
    if needsDownscale, let maxPixelSize {
      options[kCGImageSourceThumbnailMaxPixelSize] = maxPixelSize
    }
    return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
  }

  /// The picture as the desktop shows it on the canvas's screen (fill, fit, stretch or center), at `resolution`. Any
  /// thread.
  nonisolated static func layOut(_ image: CGImage, canvas screen: Canvas) -> CGImage? {
    let width = Int(screen.size.width * resolution), height = Int(screen.size.height * resolution)
    guard width > 0, height > 0,
          let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: screen.space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    let canvas = CGRect(x: 0, y: 0, width: width, height: height)
    ctx.setFillColor(screen.surround)
    ctx.fill(canvas)
    ctx.interpolationQuality = .high
    let imageSize = CGSize(width: image.width, height: image.height)
    var rect: CGRect
    switch screen.scaling {
    case .scaleAxesIndependently:
      rect = canvas
    case .scaleNone:
      // Centered at its own size: its pixels are the screen's (backing scale), drawn at `resolution` pixels per point.
      let s = resolution / screen.backingScale
      rect = CGRect(x: 0, y: 0, width: imageSize.width * s, height: imageSize.height * s)
    default:
      let sx = canvas.width / imageSize.width, sy = canvas.height / imageSize.height
      let s = screen.clips ? max(sx, sy) : min(sx, sy)
      rect = CGRect(x: 0, y: 0, width: imageSize.width * s, height: imageSize.height * s)
    }
    rect.origin = CGPoint(x: (canvas.width - rect.width) / 2, y: (canvas.height - rect.height) / 2)
    ctx.draw(image, in: rect)
    return ctx.makeImage()
  }

  /// A Core Image renderer for `space`. Uses the CPU software renderer so one-shot wallpaper glazes never load Core
  /// Image's ~153 MiB Metal shader archives or leave permanent Metal/AGX driver allocations resident in the browser
  /// process; half-float steps stay pinned (`MaxGlassSpatial.cubeSpan`).
  nonisolated static func makeContext(for space: CGColorSpace) -> CIContext {
    CIContext(options: [.workingColorSpace: space, .outputColorSpace: space, .cacheIntermediates: false,
                        .workingFormat: CIFormat.RGBAh, .useSoftwareRenderer: true])
  }

  /// Our glass's blur and color, once, with Core Image, in the screen's own (gamma-encoded) color space, where the
  /// fit was made: the gaussian, then `MaxGlassColor`'s mapping as a color cube (in color set `c3` with the key
  /// look, `MaxGlassSpatial`'s two blurs and their cubes instead). Any thread; never called on the
  /// main one by the app (the color rig calls it directly). `context`: a renderer for `space` (`makeContext`; the app's
  /// is `renderers`'), safe to share between threads; the picture made doesn't need it afterwards.
  nonisolated static func glaze(_ image: CGImage, dark: Bool, key: Bool,
                                color set: MaxGlassColor.Constants = MaxGlassColor.constants,
                                space: CGColorSpace, context: CIContext) -> CGImage? {
    let input = CIImage(cgImage: image)
    if let spatial = MaxGlassSpatial.picture(dark: dark, key: key, set) {
      // c3: both blurs and their cubes, once, here.
      return context.createCGImage(spatial.glaze(input, resolution: resolution, space: space), from: input.extent,
                                   format: .RGBA8, colorSpace: space)
    }
    let sigma = (dark ? MaxGlassColor.darkBlur : MaxGlassColor.lightBlur) * resolution
    let blurred = input.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: sigma])
    let colored = blurred.applyingFilter("CIColorCubeWithColorSpace", parameters: [
      "inputCubeDimension": 17,
      "inputCubeData": cubes(set)[dark]![key]!,
      "inputColorSpace": space,
    ]).cropped(to: input.extent)
    return context.createCGImage(colored, from: input.extent, format: .RGBA8, colorSpace: space)
  }
}

/// The renderers a queue of batches shares (`MaxGlassWallpaper.renderers`; tests): `enqueue` counts a batch for its
/// color space before it's queued, `batch` runs it with the renderer for that space, set up on its first need, and once
/// no batch for that space is left pending clears and releases it, so none is held idle. One per color space: two
/// screens with their own profiles (a MacBook and an external display) queue A, B, A, B, and each keeps its own while
/// its batches are pending, rather than one set up again at every switch. A batch with nothing to render (`needed`
/// false: the desktop couldn't be read) sets none up. Batches run one at a time (one serial queue).
/// Launch on one screen makes two setups (~60 ms each, on the glaze queue): the light pair's batch, the one a first show
/// waits for, then the dark pair's, queued only once the light pair has landed, by when the first was released. Left
/// so: the second is off the main thread and off the waited path, and holding the first longer (a grace) would keep
/// ~153 MiB for every later burst too.
final class MaxGlassRenderers<Renderer: AnyObject>: @unchecked Sendable {
  private let make: @Sendable (CGColorSpace) -> Renderer
  private let release: @Sendable (Renderer) -> Void
  private let lock = NSLock()
  /// Under `lock`. Per color space with a batch pending: how many, and its renderer once one is set up (by `batch`
  /// only, one at a time).
  private var spaces: [(space: CGColorSpace, pending: Int, renderer: Renderer?)] = []

  init(make: @escaping @Sendable (CGColorSpace) -> Renderer, release: @escaping @Sendable (Renderer) -> Void) {
    self.make = make
    self.release = release
  }

  /// Batches counted and not finished, all color spaces.
  var count: Int { lock.lock(); defer { lock.unlock() }; return spaces.reduce(0) { $0 + $1.pending } }
  /// Renderers held now.
  var held: Int { lock.lock(); defer { lock.unlock() }; return spaces.filter { $0.renderer != nil }.count }
  /// Whether a renderer is held now.
  var holds: Bool { held > 0 }

  func enqueue(space: CGColorSpace) {
    lock.lock()
    defer { lock.unlock() }
    if let i = index(space) { spaces[i].pending += 1 } else { spaces.append((space, 1, nil)) }
  }

  /// Runs one counted batch: `work` gets the renderer (nil when not `needed`) and the ms spent setting it up (0 when
  /// one already set up served).
  func batch(space: CGColorSpace, needed: Bool, _ work: (Renderer?, Double) -> Void) {
    var unkept: Renderer?   // set up for a batch that wasn't counted (a bug: `finish` asserts), released after it
    defer { finish(space, unkept) }
    guard needed else { work(nil, 0); return }
    lock.lock()
    let held = index(space).flatMap { spaces[$0].renderer }
    lock.unlock()
    if let held { work(held, 0); return }
    let start = DispatchTime.now()
    let renderer = make(space)
    lock.lock()
    if let i = index(space) { spaces[i].renderer = renderer } else { unkept = renderer }
    lock.unlock()
    work(renderer, Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
  }

  private func finish(_ space: CGColorSpace, _ unkept: Renderer?) {
    lock.lock()
    var done = unkept
    if let i = index(space) {
      assert(spaces[i].pending > 0, "a batch without its enqueue")
      spaces[i].pending -= 1
      if spaces[i].pending <= 0 { done = spaces.remove(at: i).renderer ?? done }
    } else {
      assertionFailure("a batch without its enqueue")
    }
    lock.unlock()
    if let done { release(done) }
  }

  /// Under `lock`.
  private func index(_ space: CGColorSpace) -> Int? { spaces.firstIndex { CFEqual($0.space, space) } }
}

/// The wallpaper pictures' bookkeeping, apart from Core Image and the screens (tests): what's made, what's being made,
/// and what each window wants. One glaze per key at a time (`begin`); a result is stored while its `family` (screen,
/// desktop, size, color space) is one a window wants, whatever the look, and dropped once none does (`land`): a window
/// whose appearance flickers (dark → light → dark as the theme is applied) keeps the glaze it started. Beyond `cap`,
/// the least recently used go first, never one a window wants or its `sibling` (its other key look), so the pair a
/// window shows survives any number of other screens and appearances.
struct MaxGlassPictureBook<Key: Hashable, Value> {
  /// Beyond it the least recently used go (at the next `land`).
  var cap: Int
  let sibling: (Key) -> Key
  let family: (Key) -> AnyHashable
  private var entries: [Key: Value] = [:]
  private var lastUse: [Key: UInt64] = [:]
  private var clock: UInt64 = 0
  private(set) var inFlight: Set<Key> = []
  private var wants: [AnyHashable: Key] = [:]
  /// Viewers that want a picture only ahead of need (another Space's): what they want is stored, never pinned.
  private var ahead: Set<AnyHashable> = []

  init(cap: Int, sibling: @escaping (Key) -> Key, family: @escaping (Key) -> AnyHashable) {
    self.cap = cap
    self.sibling = sibling
    self.family = family
  }

  var count: Int { entries.count }
  func contains(_ key: Key) -> Bool { entries[key] != nil }

  /// What `viewer` shows or waits for now (it replaces what it wanted before); `ahead`: only ahead of need (another
  /// Space's desktop), so it's stored but may be evicted like any picture no one shows.
  mutating func want(_ key: Key, by viewer: AnyHashable, ahead: Bool = false) {
    wants[viewer] = key
    if ahead { self.ahead.insert(viewer) } else { self.ahead.remove(viewer) }
  }
  mutating func unwant(_ viewer: AnyHashable) { wants[viewer] = nil; ahead.remove(viewer) }

  /// The keys never evicted: each one a window shows or waits for, and its sibling (not those wanted only ahead).
  var kept: Set<Key> { Set(wants.filter { !ahead.contains($0.key) }.values.flatMap { [$0, sibling($0)] }) }

  /// A finished glaze of a family some window wants is stored, whatever its look.
  func isWanted(_ key: Key) -> Bool { wants.values.contains { family($0) == family(key) } }

  /// The value made for `key`, marked as just used.
  mutating func value(_ key: Key) -> Value? {
    guard let value = entries[key] else { return nil }
    touch(key)
    return value
  }

  /// Claims `key`'s glaze: false when it's made already or being made.
  mutating func begin(_ key: Key) -> Bool {
    guard entries[key] == nil, !inFlight.contains(key) else { return false }
    inFlight.insert(key)
    return true
  }

  /// `key`'s glaze ended with nothing to store: it can be asked for again.
  mutating func cancel(_ key: Key) { inFlight.remove(key) }

  /// `key`'s glaze is done: stored (true) while a window wants its family, else dropped (false) as stale or as made
  /// already (the first one made stays: the layer may show it).
  mutating func land(_ key: Key, _ value: Value) -> Bool {
    inFlight.remove(key)
    guard isWanted(key), entries[key] == nil else { return false }
    entries[key] = value
    touch(key)
    evict()
    return true
  }

  private mutating func touch(_ key: Key) {
    clock += 1
    lastUse[key] = clock
  }

  /// Drops stored bitmaps whose family is no longer wanted by any active window or active prewarm viewer (e.g.
  /// `screenViewers`), freeing orphaned launch/Space bitmaps while leaving their `.mgwp` LZFSE disk cache warm.
  mutating func dropOrphaned() {
    for key in entries.keys where !isWanted(key) {
      entries[key] = nil
      lastUse[key] = nil
    }
  }

  private mutating func evict() {
    guard entries.count > cap else { return }
    let keep = kept
    let oldest = entries.keys.filter { !keep.contains($0) }.sorted { lastUse[$0, default: 0] < lastUse[$1, default: 0] }
    for key in oldest.prefix(entries.count - cap) {
      entries[key] = nil
      lastUse[key] = nil
    }
  }
}

/// The picture under a window, fixed to the screen: one layer, moved only when the window moves or the screen, the
/// Space, the picture or the appearance changes.
public final class MaxGlassWallpaperView: NSView {
  private let picture = CALayer()
  /// Its notification observers, in three centers; removed when replaced and when the view goes (`Observers`).
  private let observers = Observers()
  /// Told whether glass over the desktop may be clear: the window lies over the picture (or the plain frame). On false
  /// its glass draws itself: live in a see-through window, our flat color in a solid one (`clearsOverDesktop`).
  public var onBacked: (@MainActor (Bool) -> Void)?
  /// Taken out of its window, the window goes back to see-through with AppKit's titlebar backdrop on: a mini-window
  /// that lies on the picture only while a video plays under it (`MiniWindowVideoGlass`). The main window keeps its
  /// view for its life.
  public var restoresSeeThroughOnLeave = false
  /// Its first show may hold the main thread for a picture already being glazed (`firstShowWait`), as a window
  /// opening does. A view put in a window that's already up says no: it shows its stand-in and takes the picture when it
  /// lands (`didGlaze`), never stalling the main thread. Set before it's in a window.
  public var waitsForFirstPicture = true { didSet { if !waitsForFirstPicture { firstShowBudget = 0 } } }
  /// `onBacked` is told within the refresh that changed it, so the window's opacity and its glass change together in one
  /// transaction; else on the next turn (the main window's root writes its state then).
  public var tellsBackingAtOnce = false
  private var backed: Bool?
  private var toldClear: Bool?
  /// The last proof line logged for this window (logged again only when what it shows, or why, changes).
  private var proof: String?
  /// What a main window shows now and why, short: the backdrop toast reads it (the proof line is built from it too).
  public struct Shown: Sendable {
    /// `wallpaper`, `live`, `plain` or `solid`.
    public let shows: String
    /// Why, for the log (a picture's full path).
    public let why: String
    /// Why, for the toast (a picture's file name).
    public let brief: String
  }
  /// Whether `window` itself lies opaque over its own desktop picture (or plain frame): a main window with this view whose
  /// backdrop is backed, and which is opaque (not `seethrough`). The command bar's host then reports itself opaque, so a
  /// close's redraw stops at it (measured 2026-11-14: ⌘K's late closes 8 of 36 → 1 of 36). Asked per window, never of
  /// the last window to change: a see-through window beside an opaque one keeps its own answer.
  public static func liesOpaque(_ window: NSWindow?) -> Bool {
    guard let window, let shows = shown[window.windowNumber]?.shows else { return false }
    return MaxGlassWallpaper.backed(shows: shows) && window.isOpaque
  }

  /// What each main window shows now, by window number (set by tests too).
  public internal(set) static var shown: [Int: Shown] = [:]
  /// The window number this view last wrote `shown` for (cleared on leaving; `deinit`'s fallback).
  nonisolated(unsafe) private var shownNumber: Int?
  /// The wallpaper settings file's folder, watched while the window shows: a change in System Settings › Wallpaper
  /// reaches the glass at once.
  /// (`nonisolated(unsafe)`: `deinit` cancels it; otherwise only the main thread touches it.)
  nonisolated(unsafe) private var storeWatch: DispatchSourceFileSystemObject?
  /// The downloadable pictures' folder, watched beside it: a chosen picture that lands there is drawn in place of the
  /// default macOS showed while it was missing (`MaxGlassDesktop.notDownloaded`). Same rules as `storeWatch`.
  nonisolated(unsafe) private var pictureWatch: DispatchSourceFileSystemObject?
  /// The product's backdrop line in the unified log (`log show --predicate 'subsystem == "com.dewbrowser.macos" AND
  /// category == "glass"'`).
  private static let glassLog = Logger(subsystem: "com.dewbrowser.macos", category: "glass")

  public override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = true
    picture.contentsGravity = .resize
    picture.minificationFilter = .linear
    picture.magnificationFilter = .linear
    layer?.addSublayer(picture)
  }

  @available(*, unavailable) public required init?(coder: NSCoder) { fatalError() }

  public override func hitTest(_ point: NSPoint) -> NSView? { nil }

  // Hidden (itself or an ancestor) or shown again: the frame stops or starts showing the picture, so an underlay mirroring
  // it hides or shows with it (`MaxGlassFrameUnderlay.canShow`).
  public override func viewDidHide() {
    super.viewDidHide()
    tellPictures()
  }

  public override func viewDidUnhide() {
    super.viewDidUnhide()
    tellPictures()
  }

  public override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil {
      if restoresSeeThroughOnLeave, let window, backed != nil {
        backed = nil
        toldClear = nil
        window.isOpaque = false
        window.backgroundColor = .clear
        matchTitlebar()   // see-through again: AppKit's titlebar backdrop back on
      }
      refreshGeneration &+= 1
      if let window, Self.byWindow.object(forKey: window) === self { Self.byWindow.removeObject(forKey: window) }
      storeWatch?.cancel(); storeWatch = nil
      pictureWatch?.cancel(); pictureWatch = nil
      if let window { Self.shown[window.windowNumber] = nil }
      shownNumber = nil
      MaxGlassWallpaper.unwant(ObjectIdentifier(self))
      MaxGlassWallpaper.unwantSpaces(of: ObjectIdentifier(self))
      spans = MaxGlassWallpaper.dropSpans(spans, keeping: [], owner: ObjectIdentifier(self), id: { $0.id },
                                          layer: { $0.layer }, release: MaxGlassWallpaper.unwant)
      MaxGlassWallpaper.stopPrewarmingScreens(by: ObjectIdentifier(self))
      nextChange?.cancel(); nextChange = nil
    }
  }

  /// `viewWillMove(toWindow: nil)`'s cleanup for a view torn down without it: the settings folder's watch (and
  /// its file descriptor), the time-of-day timer, its pictures' pins and its window's line. The observers go with
  /// `observers`.
  deinit {
    storeWatch?.cancel()
    pictureWatch?.cancel()
    nextChange?.cancel()
    let viewer = ObjectIdentifier(self), number = shownNumber
    let spanViewers = spans.map { MaxGlassWallpaper.spanViewer(viewer, $0.id) }
    let release: @MainActor @Sendable () -> Void = {
      MaxGlassWallpaper.unwant(viewer)
      MaxGlassWallpaper.unwantSpaces(of: viewer)
      MaxGlassWallpaper.stopPrewarmingScreens(by: viewer)
      for spanViewer in spanViewers { MaxGlassWallpaper.unwant(spanViewer) }
      // Only a window that's gone: a window still up has a new view (or none) to say what it shows.
      if let number, NSApp?.window(withWindowNumber: number) == nil { MaxGlassWallpaperView.shown[number] = nil }
    }
    if Thread.isMainThread { MainActor.assumeIsolated { release() } } else { DispatchQueue.main.async { MainActor.assumeIsolated { release() } } }
  }

  /// Block observers by center: removed by `removeAll` (a new window) and when the holder goes.
  private final class Observers {
    private var tokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    func add(_ token: NSObjectProtocol, in center: NotificationCenter = .default) { tokens.append((center, token)) }
    func removeAll() {
      for (center, token) in tokens { center.removeObserver(token) }
      tokens.removeAll()
    }
    deinit { for (center, token) in tokens { center.removeObserver(token) } }
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    observers.removeAll()
    storeWatch?.cancel()
    storeWatch = nil
    pictureWatch?.cancel()
    pictureWatch = nil
    guard let window else { return }
    Self.byWindow.setObject(self, forKey: window)
    // Measurement only (`--dew-glass-test=allspaces`): the window shows on every Space, so it follows a Space switch as
    // a window carried to another Space does (the proof of a Space change on a test Mac, with no hand to drag it).
    if MaxGlass.tests.contains("allspaces") { window.collectionBehavior.insert(.canJoinAllSpaces) }
    let center = NotificationCenter.default
    for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                 NSWindow.didChangeBackingPropertiesNotification] {
      observers.add(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.place() }
      })
    }
    // What can rebuild AppKit's titlebar (`matchTitlebar`); a live resize only at its end, never per frame.
    for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                 NSWindow.didEndLiveResizeNotification] {
      observers.add(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.matchTitlebar() }
      })
    }
    for name in [NSApplication.didChangeScreenParametersNotification, NSApplication.didBecomeActiveNotification,
                 MaxGlassBackdrop.didChange, MaxGlassColorSet.didChange] {
      observers.add(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.refresh() }
      })
    }
    // `didGlaze`: a picture made off the main thread has landed. Only a window that asked for that desktop on that
    // screen draws again; the pictures glazed ahead for other Spaces and looks wake no one.
    observers.add(center.addObserver(forName: MaxGlassWallpaper.didGlaze, object: nil, queue: .main) { [weak self] note in
      let landed = note.userInfo?[MaxGlassWallpaper.landedBase] as? MaxGlassWallpaper.Base
      let landedDark = note.userInfo?[MaxGlassWallpaper.landedDark] as? Bool
      MainActor.assumeIsolated {
        guard let self else { return }
        // In its look only: another window's look glazed ahead for this screen wakes it not.
        let look = self.wantedDark
        let concerns = { (wanted: MaxGlassWallpaper.Base?) in
          MaxGlassWallpaper.concerns(landed: landed, landedDark: landedDark, wanted: wanted, wantedDark: look)
        }
        guard concerns(self.wantedBase) || self.spans.contains(where: { concerns($0.base) }) else { return }
        self.refresh()
      }
    })
    // First time on screen: stop waiting for the first show's picture (`occlusionChanged`).
    observers.add(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.occlusionChanged() }
    })
    // The key look (`MaxGlassKeyLook`): a window that stops or starts being key swaps to the other cached picture.
    for name in MaxGlassKeyLook.windowNotifications {
      observers.add(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.keyStateChanged() }
      })
    }
    observers.add(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.keyStateChanged() }
    })
    for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification] {
      observers.add(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.refresh() }
      }, in: NSWorkspace.shared.notificationCenter)
    }
    // A Mac that slept past a time-of-day picture's change (its timer counts the wall clock, but fires only when the
    // Mac is up) draws the image for now.
    observers.add(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                                   queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }, in: NSWorkspace.shared.notificationCenter)
    observers.add(center.addObserver(forName: MaxGlassWallpaper.earlyWindowDidShowNotification, object: window,
                                     queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.occlusionChanged() }
    })
    // The Mac's own appearance (a light/dark desktop picture or Aerial follows it, whatever Dew's theme); the screen saver
    // ending and the screen unlocking (the desktop shown again: read again, as on any change); and the wallpaper folder
    // watch (`open(O_EVTONLY)`). Deferred off the first-frame path so `viewDidMoveToWindow` avoids synchronous `distnoted`
    // XPC and file-descriptor setup before frame 0.
    attachGeneration &+= 1
    let gen = attachGeneration
    watchDeferred = true
    lastWatchTry = CACurrentMediaTime()
    DispatchQueue.main.async { [weak self, weak window] in
      MainActor.assumeIsolated {
        guard let self, let window, self.window === window, self.attachGeneration == gen else { return }
        self.watchDeferred = false
        for name in ["AppleInterfaceThemeChangedNotification", "com.apple.screensaver.didstop", "com.apple.screenIsUnlocked"] {
          self.observers.add(DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil,
                                                                                 queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
          }, in: DistributedNotificationCenter.default())
        }
        self.watchStore()
      }
    }
    refresh()
  }

  /// Refreshes when the wallpaper settings file is written (it's replaced whole, so the folder is watched), or when a
  /// downloadable picture lands.
  private func watchStore() {
    storeWatch?.cancel()
    storeWatch = nil
    pictureWatch?.cancel()
    pictureWatch = nil
    lastWatchTry = CACurrentMediaTime()
    storeWatch = watch(MaxGlassDesktop.storeURL.deletingLastPathComponent().path)
    pictureWatch = watch(MaxGlassDesktop.downloadablePictures)
  }

  /// A watch on `folder` that refreshes on any change; nil when it can't be opened (tried again: `retryWatch`).
  private func watch(_ folder: String) -> DispatchSourceFileSystemObject? {
    let fd = open(folder, O_EVTONLY)
    guard fd >= 0 else { return nil }
    let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
    source.setEventHandler { [weak self, weak source] in
      MainActor.assumeIsolated {
        // The folder itself replaced or gone: watch the new one (or none, tried again at a refresh: `retryWatch`).
        if let events = source?.data, !events.intersection([.rename, .delete]).isEmpty { self?.watchStore() }
        self?.refresh()
      }
    }
    source.setCancelHandler { close(fd) }
    source.resume()
    return source
  }

  /// When `watchStore` last tried to open the folder.
  private var lastWatchTry: CFTimeInterval = 0
  private var attachGeneration: UInt64 = 0
  private var watchDeferred = false

  /// A settings or downloadable-pictures folder missing or being replaced is watched again from a refresh, at most once a
  /// second: not from every layout pass, and not in a style that draws no picture. Each is opened on its own, so a
  /// pictures folder that doesn't exist yet doesn't reopen the settings watch.
  private func retryWatch() {
    guard !watchDeferred, storeWatch == nil || pictureWatch == nil, drawnBackdrop == .wallpaper,
          CACurrentMediaTime() - lastWatchTry >= 1 else { return }
    lastWatchTry = CACurrentMediaTime()
    if storeWatch == nil { storeWatch = watch(MaxGlassDesktop.storeURL.deletingLastPathComponent().path) }
    if pictureWatch == nil { pictureWatch = watch(MaxGlassDesktop.downloadablePictures) }
  }

  public override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    // The appearance is set again as the shell changes (a workspace switch): redraw only when light or dark changed.
    let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    if shownKey?.dark != dark { refresh(lookOnly: true) }
  }

  private func keyStateChanged() {
    if shownKey?.key != MaxGlassKeyLook.of(window) { refresh(lookOnly: true) }
  }

  public override func layout() {
    super.layout()
    place()
  }

  /// What the window shows or waits for (a picture being made counts as asked: it's not asked again meanwhile).
  private var shownKey: (screen: UInt32, dark: Bool, key: Bool)?
  /// The desktop (`MaxGlassDesktop.Reading.desktop`: source and placement) the picture in the layer was made from: a
  /// picture of another desktop, or laid out otherwise, is never kept up while the new one is made.
  private var pictureSource: String?
  /// What `prewarmSpaces` last glazed ahead for (screen, look, desktop, settings file, Spaces): asked again only when
  /// it changes.
  private var prewarmed: String?
  /// The Space the window's desktop was last read for: a window moved to another Space without a switch (Mission
  /// Control, Dock › Options › Assign To) is read again as it leaves the screen (`occlusionChanged`).
  private var readSpace: String??
  /// What the first show may still wait on the main thread for its picture (`MaxGlassWallpaper.firstShowWait`).
  private(set) var firstShowBudget = MaxGlassWallpaper.firstShowWait
  /// The time a time-of-day picture next changes image: the window draws again then.
  nonisolated(unsafe) private var nextChange: DispatchWorkItem?
  /// The screen the picture in the layer was made for: while a new one is made, a picture of the same screen stays up
  /// (an appearance, key look or wallpaper change: the right desktop a moment ago), another screen's never does.
  private var pictureScreen: UInt32?
  /// Not on screen yet: only a visible refresh of it may wait, and only for a glaze under way before it asked
  /// (`MaxGlassWallpaper.budget`); a hidden one never blocks the main thread. The first refresh comes from
  /// `viewDidMoveToWindow`, before the theme's look is applied (`preferredColorScheme`), which can differ from the
  /// Mac's. Cleared at the first visible refresh, when the window first comes on screen, or 2 s after the first
  /// refresh.
  private var firstShow = true
  private var firstRefresh: CFTimeInterval?

  /// The window came on screen (an app opened in the background, a login item: no refresh need follow): it stops
  /// waiting, and draws whatever has landed meanwhile. Later, a window that went to another Space without a Space switch
  /// (dragged in Mission Control, Dock › Options › Assign To) goes off screen as it leaves: its new Space's desktop is
  /// read then (one WindowServer call), and drawn before that Space shows.
  private func occlusionChanged() {
    guard let window else { return }
    if firstShow {
      guard window.occlusionState.contains(.visible), !MaxGlassWallpaper.isFirstShowDeferred(for: window) else { return }
      firstShow = false
      return refresh()
    }
    guard drawnBackdrop == .wallpaper, let screen = window.screen, let readSpace,
          MaxGlassDesktop.locate(screen, window: window.windowNumber).space != readSpace else { return }
    refresh()
  }
  /// When the window first asked for a picture still being made (for the `shows … after asking` line).
  private var waitingSince: CFTimeInterval?
  /// The desktop (screen, source, file, size) the window last asked a picture of: a `didGlaze` of another wakes it not.
  private var wantedBase: MaxGlassWallpaper.Base?
  /// The look (dark) it last asked its pictures in, its own and its spans' (`concerns`).
  private var wantedDark: Bool?
  /// The backdrop last drawn (a window off its screen during a switch catches up at its next move).
  private var drawnBackdrop: MaxGlass.Backdrop?
  /// Last desktop reading on this screen (reused on pure dark↔light or key flips so Magic re-themes skip WindowServer IPC).
  private var cachedDesktop: (displayID: UInt32, storeStamp: String, macIsDark: Bool,
                              place: MaxGlassDesktop.Where, reading: MaxGlassDesktop.Reading)?
  /// Monotonic generation bumped on every refresh/detach so deferred `prewarmSpaces` tasks skip stale work.
  private var refreshGeneration: UInt64 = 0

  /// Draws the backdrop showing now (`MaxGlassBackdrop`) for the window's screen and appearance: the desktop picture
  /// (opaque window; live glass instead when the desktop can't be drawn exactly), live glass (see-through window), or the
  /// plain frame (opaque window, Dew's solid frame over it). With Reduce Transparency, a solid color, as the system's
  /// glass goes solid.
  private func refresh(lookOnly: Bool = false) {
    refreshGeneration &+= 1
    let gen = refreshGeneration
    guard let window, let screen = window.screen else { return }
    let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    let key = MaxGlassKeyLook.of(window)
    // Our flat color: Reduce Transparency, or a macOS without the private classes (`MaxGlassRecipe.drawsFlat`).
    let reduce = MaxGlassRecipe.drawsFlat
    let backdrop = MaxGlassBackdrop.shared.backdrop
    drawnBackdrop = backdrop
    retryWatch()   // its folder was missing or being replaced: try again
    if firstRefresh == nil { firstRefresh = CACurrentMediaTime() }
    // Past the cap, a still-hidden window stops waiting before this refresh, not after it.
    if CACurrentMediaTime() - (firstRefresh ?? 0) > 2 { firstShow = false }
    let windowVisible = window.isVisible && !MaxGlassWallpaper.isFirstShowDeferred(for: window)
    defer { if windowVisible { firstShow = false } }
    var image: CGImage?
    /// The desktop the picture in the layer is of, once it's drawn (`pictureSource`).
    var shownSource: String?
    /// The layer's color while a picture is made and the window has none of this screen's to keep up.
    var standIn: CGColor?
    let shows: String, why: String, brief: String
    #if !DEW_MAX_GLASS_LAB
    var loggedWhy: String?   // the product's log: the kind of desktop, never its path
    #endif
    if reduce || backdrop != .wallpaper {
      wantedBase = nil
      MaxGlassWallpaper.unwant(ObjectIdentifier(self))
      MaxGlassWallpaper.unwantSpaces(of: ObjectIdentifier(self))
      prewarmed = nil
      readSpace = nil
      cachedDesktop = nil
      MaxGlassWallpaper.releaseScreens(by: ObjectIdentifier(self))
    }
    /// The time-of-day desktops it draws (its own, then its spans'): it draws again at the first one's next image.
    var timed: [MaxGlassDesktop.Source] = []
    if reduce {
      (shows, why, brief) = MaxGlass.reducesTransparency ? ("solid", "Reduce Transparency", "Reduce Transparency is on")
        : ("solid", "unsupported", "this macOS can't draw our glass")
    } else {
      switch backdrop {
      case .plain:
        (shows, why, brief) = ("plain", "chosen", "")
      case .live:
        (shows, why, brief) = ("live", "chosen", "")
      #if DEW_MAX_GLASS_LAB   // APPLE-ARM
      case .apple:
        (shows, why, brief) = ("apple", "chosen", "")
      #endif
      case .wallpaper:
        // The desktop of the Space this window is on (`MaxGlassDesktop.read`), not the one showing; where the window is,
        // asked of WindowServer once for this refresh (reused on pure dark↔light or key flips when screen, store stamp
        // and Mac appearance are unchanged).
        let stamp = MaxGlassDesktop.storeStamp()
        let macDark = MaxGlassDesktop.macIsDark
        let place: MaxGlassDesktop.Where
        let reading: MaxGlassDesktop.Reading
        if lookOnly, let cached = cachedDesktop,
           cached.displayID == screen.displayID, cached.storeStamp == stamp, cached.macIsDark == macDark {
          place = cached.place
          reading = cached.reading
        } else if cachedDesktop == nil, (!window.isVisible || window.isOnActiveSpace),
                  let prewarmed = MaxGlassWallpaper.takePrewarmedDesktop(displayID: screen.displayID,
                                                                         storeStamp: stamp, macIsDark: macDark) {
          place = prewarmed.place
          readSpace = .some(place.space)
          reading = prewarmed.reading
          cachedDesktop = (screen.displayID, stamp, macDark, place, reading)
        } else {
          place = MaxGlassDesktop.locate(screen, window: window.windowNumber)
          readSpace = .some(place.space)
          reading = MaxGlassDesktop.read(screen, at: place)
          cachedDesktop = (screen.displayID, stamp, macDark, place, reading)
        }
        let source = reading.source
        // Another desktop than the one in the layer (the window moved to another Space, the desktop or its placement
        // changed): the old picture is never kept up while the new one is made (`DesktopChange`). Glazed ahead
        // (`prewarmSpaces`), it's there at once.
        let change = MaxGlassWallpaper.DesktopChange(inLayer: pictureSource, wanted: reading.desktop,
                                                     sameScreen: pictureScreen == screen.displayID, firstShow: firstShow,
                                                     visible: windowVisible)
        let drawn = MaxGlassWallpaper.picture(for: screen, dark: dark, key: key, viewer: ObjectIdentifier(self),
                                              wait: change.waits ? firstShowBudget : 0, reading: reading)
        firstShowBudget = max(0, firstShowBudget - drawn.waited)
        wantedBase = drawn.base
        wantedDark = dark
        timed.append(source)
        shownSource = reading.desktop
        var drawable = true
        var standsIn = false
        switch drawn.picture {
        case let .ready(made):
          image = made
          if let asked = waitingSince {
            // The picture it waited for: how long the window kept its old one (or a stand-in, or live glass) up.
            waitingSince = nil
            MaxGlass.log(String(format: "window %d shows the %@ %@ picture %.1f ms after asking", window.windowNumber,
                                dark ? "dark" : "light", key ? "key" : "non-key", (CACurrentMediaTime() - asked) * 1000))
          }
        case let .glazing(solid):
          if waitingSince == nil { waitingSince = CACurrentMediaTime() }
          // Being made off the main thread (`didGlaze` draws it). Meanwhile: this desktop's picture in another look;
          // else the stand-in, a color desktop's exact glazed color or the frame's own fill, opaque (`standInFill`:
          // the frame's fill over it then shows as the solid frame), with the window still opaque. Never another
          // desktop's picture, and never a flip to live glass and back: it's still the desktop-picture
          // backdrop, so a strict run isn't voided by it either.
          switch change.meanwhile {
          case .old where picture.contents != nil: image = (picture.contents as! CGImage)
          default: standIn = solid ?? frameStandIn(); standsIn = true
          }
        case .undrawable:
          drawable = false
        }
        let from = (reading.setting.isEmpty ? "" : " [\(reading.setting)]") + (place.label.map { " space=\($0)" } ?? "")
        (shows, why, brief) = MaxGlassWallpaper.line(drawable: drawable, standsIn: standsIn, source: drawn.source, from: from)
        #if !DEW_MAX_GLASS_LAB
        loggedWhy = (drawable ? (standsIn ? "stand-in until drawn: " : "") : "fallback, ") + drawn.source.kind
        #endif
        if drawable {
          if lookOnly || firstShow {
            // Keep synchronous other-Spaces plist reads off the Magic appearance flip and first-show frames.
            Task { @MainActor [weak self] in
              guard let self, self.refreshGeneration == gen, let screen = self.window?.screen, !MaxGlassRecipe.drawsFlat,
                    self.drawnBackdrop == .wallpaper, self.shownKey?.dark == dark,
                    self.shownKey?.screen == screen.displayID else { return }
              self.prewarmSpaces(screen: screen, place: place, dark: dark, reading: reading)
            }
          } else {
            prewarmSpaces(screen: screen, place: place, dark: dark, reading: reading)
          }
        } else {
          // Its own desktop can't be drawn: nothing glazed ahead for its own screen either.
          MaxGlassWallpaper.unwantSpaces(of: ObjectIdentifier(self))
          prewarmed = nil
        }
        // The other displays' showing desktops, once on screen: not queued ahead of its own first picture. Even
        // when its own can't be drawn: a window on a shuffling desktop dragged to a display with a picture finds
        // it made. An unreadable display lets its own viewer go (`picture`).
        if MaxGlassWallpaper.glazesScreensAhead(firstShow: firstShow, ownDrawable: drawable,
                                                 noPrewarm: MaxGlass.tests.contains("noprewarm")) {
          MaxGlassWallpaper.prewarmScreens(dark: dark, by: ObjectIdentifier(self))
        }
      }
    }
    // Touch the layer only when what it shows changed: the store watcher fires on every write macOS makes to the
    // wallpaper folder, and an idle window must not commit a frame for each one.
    let contents: CGImage? = MaxGlass.tests.contains("nopicture") ? nil : image
    let fill = reduce ? MaxGlassRecipe.reducedFill(dark: dark)
      : MaxGlass.tests.contains("nopicture") ? nil : standIn
    if (picture.contents as! CGImage?) !== contents || picture.backgroundColor != fill {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      picture.contents = contents
      picture.backgroundColor = fill
      CATransaction.commit()
    }
    pictureScreen = contents == nil ? nil : screen.displayID   // a picture shown is this screen's (made or kept)
    pictureSource = contents == nil ? nil : shownSource
    shownKey = (screen.displayID, dark, key)
    // The proof line for this window: what its frame shows, and why (again whenever either changes).
    #if DEW_MAX_GLASS_LAB
    let line = "backdrop=\(shows) (\(why))"
    #else
    let line = "backdrop=\(shows) (\(loggedWhy ?? why))"
    #endif
    Self.shown[window.windowNumber] = Shown(shows: shows, why: why, brief: brief)
    shownNumber = window.windowNumber
    if line != proof {
      proof = line
      MaxGlass.log("window \(window.windowNumber) \(line)")
      #if !DEW_MAX_GLASS_LAB
      // The released app's NSLog lines don't reach `log show`: this one does, so a report of glass showing windows
      // behind is settled from the Mac's log. The kind of desktop only, never its path (`loggedWhy`).
      Self.glassLog.notice("window \(window.windowNumber, privacy: .public) \(line, privacy: .public)")
      #endif
    }
    #if DEW_MAX_GLASS_LAB
    if MaxGlass.strict, MaxGlassWallpaper.voids(shows: shows, asked: backdrop) {
      // A measured run asked for one backdrop and this window draws another: void, loudly (`MaxGlass.strict`).
      MaxGlass.log("VOID window \(window.windowNumber): asked backdrop=\(backdrop.rawValue), drew \(line)")
      fflush(stderr)
      _exit(78)   // not exit(): no teardown while WebKit, Metal and Core Animation threads still run
    }
    #endif
    let nowBacked = MaxGlassWallpaper.backed(shows: shows)
    if nowBacked != backed {
      backed = nowBacked
      // `seethrough`: the picture drawn, the window left see-through; the candidate default under study, so kept
      // while it's measured.
      let opaque = nowBacked && !MaxGlass.tests.contains("seethrough")
      window.isOpaque = opaque
      // The system's window color: with it WindowServer treats the window as opaque and stops blending it with what's
      // behind, the whole of the desktop picture's saving (measured 2026-11-14: WindowServer GPU on a workspace switch
      // 8/15 ms against 164/258 with a clear color; Speedometer +1.1 to +1.8 at 60 Hz).
      window.backgroundColor = opaque ? .windowBackgroundColor : .clear
    }
    // What the glass is told (by the root view, `MaxGlassWindows.backingDidChange`): glass over the desktop may go
    // clear only over the picture (or the plain frame), never over our flat color: there every glass draws the flat
    // color itself, opaque, so nothing under it reads through.
    let nowClear = MaxGlassWallpaper.clearsOverDesktop(shows: shows)
    if nowClear != toldClear {
      toldClear = nowClear
      let tell = onBacked
      if tellsBackingAtOnce { tell?(nowClear) } else { DispatchQueue.main.async { tell?(nowClear) } }   // the root view's state write, after this update
    }
    // The other displays the window lies across, each with its own picture (separate Spaces off; none otherwise); with
    // Reduce Transparency, the main layer's solid fill.
    let spanning: SpanFill = reduce ? .fill(MaxGlassRecipe.reducedFill(dark: dark))
      : backdrop == .wallpaper && nowBacked && !MaxGlass.tests.contains("nopicture") ? .pictures : .off
    timed += layOutSpans(window: window, screen: screen, dark: dark, key: key, fill: spanning)
    scheduleNextChange(timed)
    matchTitlebar()
    placedState = nil
    place()
    tellPictures()
  }

  // MARK: What the frame shows, for glass over Dew's content (`MaxGlassFrameUnderlay`)

  /// Posted (object: the window) when what this view lays under the window changed: a picture, a stand-in or Reduce
  /// Transparency color, the window's opacity, or where the pictures lie in it (the window moved or resized).
  public static let picturesDidChange = Notification.Name("MaxGlassWallpaperView.picturesDidChange")
  /// Each window's view, weakly (set while the view is in it).
  private static let byWindow = NSMapTable<NSWindow, MaxGlassWallpaperView>.weakToWeakObjects()
  /// The view laying the desktop picture (or plain frame) under `window`, if it has one.
  static func of(_ window: NSWindow) -> MaxGlassWallpaperView? { byWindow.object(forKey: window) }
  /// The layers it lays under the window (the picture, and a straddled display's): what an underlay mirrors.
  var pictureLayers: [CALayer] { layer?.sublayers ?? [] }
  /// Whether the frame's glass is clear over this view now: the very answer the frame's clear glass takes through
  /// `onBacked` (`toldClear`: over the picture or the plain frame, never over our flat color, where every glass draws
  /// the gray itself), not the window's opacity (`liesOpaque`).
  var frameIsClear: Bool { toldClear == true }
  /// Whether the frame shows these layers now: clear, and this view on screen. A welcome card that hides it
  /// leaves the frame the window's plain color, and an underlay mirroring the pictures then showed the desktop beside it.
  var frameShowsPictures: Bool { frameIsClear && !isHiddenOrHasHiddenAncestor && alphaValue > 0 }

  private func tellPictures() {
    guard let window else { return }
    NotificationCenter.default.post(name: Self.picturesDidChange, object: window)
  }

  /// Glazes the desktops of the screen's other Spaces ahead (`MaxGlassWallpaper.prewarmSpaces`), when the screen, the
  /// look, the color set, the settings file or the list of Spaces changed since the last time.
  private func prewarmSpaces(screen: NSScreen, place: MaxGlassDesktop.Where, dark: Bool, reading: MaxGlassDesktop.Reading) {
    guard !MaxGlass.tests.contains("noprewarm") else { return }
    let signature = "\(screen.displayID) \(dark) \(MaxGlassColor.constants.rawValue) \(MaxGlassDesktop.macIsDark) "
      + "\(followsMac.map(String.init) ?? "-") "
      + "\(reading.desktop) \(firstShow) \(MaxGlassDesktop.storeStamp()) \(place.space ?? "-") \(place.current ?? "-") "
      + place.spaces.joined(separator: ",")
    guard signature != prewarmed else { return }
    prewarmed = signature
    lastPrewarm = (screen, place, dark, reading)
    // The desktop's own next looks only once on screen: before that they'd queue ahead of the look the theme gives it.
    MaxGlassWallpaper.prewarmSpaces(of: screen, at: place, dark: dark, by: ObjectIdentifier(self),
                                    reading: firstShow ? nil : reading, followsMac: followsMac)
  }

  /// A time-of-day picture, its own or another display's it lies across: draw again when the first next image
  /// is due (one timer per window, replaced on every refresh).
  private func scheduleNextChange(_ sources: [MaxGlassDesktop.Source]) {
    nextChange?.cancel()
    nextChange = nil
    guard let date = MaxGlassWallpaper.earliestChange(sources) else { return }
    let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
    nextChange = work
    // The wall clock, not uptime (which stops while the Mac sleeps); a wake refreshes too.
    DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(1, date.timeIntervalSinceNow), execute: work)
  }

  private let titlebarBackdrop = MaxGlassTitlebarBackdrop()

  private func matchTitlebar() {
    guard let window else { return }
    titlebarBackdrop.update(in: window, suppress: backed == true && window.isOpaque)
  }

  /// The frame's fill, opaque, in the window's look (`MaxGlassWallpaper.standInFill`): the stand-in for a picture being
  /// drawn. Before the root hands the theme over (`frameFill` nil), the window's plain color.
  private func frameStandIn() -> CGColor {
    var color = CGColor(gray: 0.5, alpha: 1)
    effectiveAppearance.performAsCurrentDrawingAppearance {
      color = frameFill.map { MaxGlassWallpaper.standInFill($0) } ?? NSColor.windowBackgroundColor.cgColor
    }
    return color
  }

  /// The theme's frame fill (`Palette.background`, the Custom theme's gradient), from the app's root (`RootView`). A
  /// stand-in showing takes the new one at once.
  public var frameFill: MaxGlassWallpaper.FrameFill? {
    didSet {
      // The stand-in is the frame's fill: redrawn where one shows, on the main picture or on another display's part.
      guard frameFill != oldValue else { return }
      let standIn = { (l: CALayer) in l.contents == nil && l.backgroundColor != nil }
      if standIn(picture) || spans.contains(where: { standIn($0.layer) }) { refresh() }
    }
  }
  /// The window's theme follows the Mac's look (`Palette.preferredColorScheme` nil): its glass look flips with the
  /// Mac's (`MaxGlassWallpaper.lookAfterFlip`). nil until the root says. A change glazes ahead again for the desktop
  /// last read (no new read, no redraw: a Magic page color can change it on a page switch).
  public var followsMac: Bool? {
    didSet {
      guard followsMac != oldValue, prewarmed != nil, let last = lastPrewarm else { return }
      prewarmSpaces(screen: last.screen, place: last.place, dark: last.dark, reading: last.reading)
    }
  }
  /// What `prewarmSpaces` last glazed ahead for.
  private var lastPrewarm: (screen: NSScreen, place: MaxGlassDesktop.Where, dark: Bool, reading: MaxGlassDesktop.Reading)?

  private struct PlacedState: Equatable {
    struct SpanSnapshot: Equatable {
      var id: UInt32
      var screenFrame: CGRect?
    }
    var windowFrame: CGRect
    var screenFrame: CGRect
    var bounds: CGRect
    var inWindowOrigin: CGPoint
    var screenID: UInt32
    var backdrop: MaxGlass.Backdrop
    var screenCount: Int
    var spanSnapshots: [SpanSnapshot]
  }
  private var placedState: PlacedState?

  /// Puts the picture where the screen is, relative to the window.
  private func place() {
    guard let window, let screen = window.screen else { return }
    let screenID = screen.displayID
    let backdrop = MaxGlassBackdrop.shared.backdrop
    if shownKey?.screen != screenID || drawnBackdrop != backdrop {
      placedState = nil
      return refresh()
    }
    let screens = NSScreen.screens
    // A window moved onto or off another display (separate Spaces off): its pictures again (`spans`).
    if (screens.count > 1 || !spans.isEmpty), spannedIDs(window: window, screen: screen) != spans.map({ $0.id }) {
      placedState = nil
      return refresh()
    }
    let inWindow = convert(bounds, to: nil)
    let spanSnapshots: [PlacedState.SpanSnapshot] = spans.isEmpty ? [] : spans.map { span in
      PlacedState.SpanSnapshot(id: span.id, screenFrame: screens.first { $0.displayID == span.id }?.frame)
    }
    let current = PlacedState(windowFrame: window.frame, screenFrame: screen.frame, bounds: bounds,
                              inWindowOrigin: inWindow.origin, screenID: screenID, backdrop: backdrop,
                              screenCount: screens.count, spanSnapshots: spanSnapshots)
    if placedState == current { return }
    placedState = current
    let onScreen = window.convertToScreen(inWindow)
    let frame = MaxGlassWallpaper.layerFrame(screen: screen.frame, viewOnScreen: onScreen)
    let spanFrames = spans.map { span in
      screens.first { $0.displayID == span.id }.map { MaxGlassWallpaper.layerFrame(screen: $0.frame, viewOnScreen: onScreen) }
        ?? span.layer.frame
    }
    // A layout pass that didn't move the window changes nothing.
    guard picture.frame != frame || zip(spans, spanFrames).contains(where: { $0.layer.frame != $1 }) else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    picture.frame = frame
    for (span, spanFrame) in zip(spans, spanFrames) { span.layer.frame = spanFrame }
    CATransaction.commit()
    tellPictures()
  }

  // MARK: A window across displays

  /// The picture of another display the window lies across: its layer, the desktop (screen, source, look-free) it asked
  /// for, and the desktop the picture in its layer is of (`MaxGlassDesktop.Reading.desktop`; nil for a fill).
  struct Span {
    let id: UInt32
    let layer: CALayer
    let base: MaxGlassWallpaper.Base?
    let desktop: String?
  }

  /// The pictures of the other displays the window lies across (separate Spaces off), one layer each beside `picture`:
  /// each its own display's desktop, placed where that display is. None in the usual case.
  /// (`nonisolated(unsafe)`: `deinit` reads it; otherwise only the main thread touches it.)
  nonisolated(unsafe) private var spans: [Span] = []

  /// The other displays `window` lies across now, in `NSScreen.screens`' order.
  private func spannedIDs(window: NSWindow, screen: NSScreen) -> [UInt32] {
    guard spansWanted, !NSScreen.screensHaveSeparateSpaces else { return [] }
    return MaxGlassWallpaper.spanned(window: window.frame, own: screen.displayID,
                                     screens: NSScreen.screens.map { (id: $0.displayID, frame: $0.frame) },
                                     separateSpaces: false).map { $0.id }
  }

  /// The window lays layers for the other displays (set by each refresh): pictures or the Reduce Transparency fill.
  private var spansWanted = false

  /// What a refresh lays under the window's part on another display (`layOutSpans`).
  enum SpanFill {
    /// That display's desktop picture: the window draws its own screen's.
    case pictures
    /// One solid color, as the window's own layer (Reduce Transparency: `MaxGlassRecipe.reducedFill`).
    case fill(CGColor)
    /// None: another backdrop.
    case off
  }

  /// Lays a picture of each other display the window lies across (`spannedIDs`) beside its own screen's, in the same
  /// look: made; while it's made, the picture of that same desktop already in the layer (another look: an appearance
  /// or key change, as the window's own layer keeps it, `DesktopChange`), else the stand-in (`didGlaze` draws
  /// it). Displays it left lose theirs, and their pictures' pins. `.fill`: each one that color, no picture wanted;
  /// `.off` lets every one go. The time-of-day desktops it draws, for the window's timer.
  private func layOutSpans(window: NSWindow, screen: NSScreen, dark: Bool, key: Bool, fill mode: SpanFill)
    -> [MaxGlassDesktop.Source] {
    if case .off = mode { spansWanted = false } else { spansWanted = true }
    let ids = spannedIDs(window: window, screen: screen)
    let owner = ObjectIdentifier(self)
    let kept = MaxGlassWallpaper.dropSpans(spans, keeping: ids, owner: owner, id: { $0.id }, layer: { $0.layer },
                                           release: MaxGlassWallpaper.unwant)
    var next: [Span] = [], timed: [MaxGlassDesktop.Source] = []
    for id in ids {
      guard let other = NSScreen.screens.first(where: { $0.displayID == id }) else { continue }
      let old = kept.first { $0.id == id }
      let layer = old?.layer ?? {
        let made = CALayer()
        made.contentsGravity = .resize
        made.minificationFilter = .linear
        made.magnificationFilter = .linear
        self.layer?.insertSublayer(made, above: self.picture)
        return made
      }()
      var image: CGImage?, fill: CGColor?, base: MaxGlassWallpaper.Base?, desktop: String?
      switch mode {
      case .off:
        continue   // no ids: `spannedIDs` is empty
      case let .fill(solid):
        MaxGlassWallpaper.unwant(MaxGlassWallpaper.spanViewer(owner, id))
        fill = solid
      case .pictures:
        let reading = MaxGlassDesktop.read(other, at: MaxGlassDesktop.locate(other, window: window.windowNumber))
        let drawn = MaxGlassWallpaper.picture(for: other, dark: dark, key: key, viewer: MaxGlassWallpaper.spanViewer(owner, id),
                                              reading: reading)
        base = drawn.base
        timed.append(reading.source)
        switch drawn.picture {
        case let .ready(made): image = made
        case let .glazing(solid):
          let change = MaxGlassWallpaper.DesktopChange(inLayer: old?.desktop, wanted: reading.desktop, sameScreen: true,
                                                       firstShow: false, visible: true)
          if change.meanwhile == .old, let shown = layer.contents { image = (shown as! CGImage) }
          else { fill = solid ?? frameStandIn() }
        case .undrawable: fill = frameStandIn()   // the frame's own fill: never another display's picture
        }
        desktop = image == nil ? nil : reading.desktop
      }
      if (layer.contents as! CGImage?) !== image || layer.backgroundColor != fill {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = image
        layer.backgroundColor = fill
        CATransaction.commit()
      }
      next.append(Span(id: id, layer: layer, base: base, desktop: desktop))
    }
    spans = next
    return timed
  }
}

// MARK: - Glass over Dew's own content that reads as the frame

/// What the frame shows, laid under a surface that floats over Dew's own rows or pages yet is one sheet with the frame
/// (the open workspace row, at rest and while it pours out, `WorkspaceRowView`): the window's own glazed desktop picture
/// (`MaxGlassWallpaperView`'s layers, the same contents at the same place in the window, no second glaze and no live
/// backdrop), over the window's opaque color, so with Reduce Transparency it's the solid color and with the plain
/// backdrop the plain frame. The surface's clear glass (`maxGlassOverDesktop`) and its frame fill go over it, so it looks
/// exactly like the frame next to it and nothing under it reads through: glass on glass has a design of its own.
///
/// Shown only while `active` and `canShow`: the frame's glass is clear (`MaxGlassWallpaperView.frameIsClear`, the same
/// `backed` the frame's clear glass follows), the window lies opaque over its picture, and the picture view is there, not
/// hidden and not faded out. Otherwise it hides itself (`isShowing` false) and the surface keeps its own live glass:
/// `canShow` is what the owner's clear glass asks too, so the two never disagree. The pictures are kept at their place
/// in the window: synced when they change (`picturesDidChange`), on
/// layout, and whenever this view or any view above it moves or resizes while active (a row moved by the favorites above it
/// without a resize, a sidebar that slides); each sync writes only what changed.
/// Cut by its owner: `shape` (the surface's outline, top-left coordinates like the owner's) and `hole` (a part left
/// uncovered, as the row's drip leaves the title icon's circle).
public final class MaxGlassFrameUnderlay: NSView {
  private let root = CALayer()
  /// The window's color, then the mirrored pictures; cut by `hole`.
  private let inner = CALayer()
  private let shapeMask = CAShapeLayer()
  private let holeMask = CAShapeLayer()
  private var mirrors: [CALayer] = []
  /// The owner's fill over the pictures (its `backgroundColor` and `opacity`; none by default), inside the same cut so
  /// the two share one edge: a fill the owner drew over this view, each cut by the same path on its own,
  /// let the picture through where both are half drawn (a light rim in dark).
  public let tint = CALayer()
  /// The window's picture notice, while active (removed with the view).
  private let observers = MaxGlassObservers()

  /// Whether the owner shows its surface now (the row is out): the pictures are followed only then.
  public var active = false { didSet { if active != oldValue { follow() } } }
  /// Whether it lies under the surface now (active, in a window lying opaque over its picture).
  public private(set) var isShowing = false
  /// Told when `isShowing` changes (the owner's fill goes opaque without it).
  public var onShowingChange: (@MainActor (Bool) -> Void)?

  /// Whether the frame of `window` shows its desktop picture (or plain frame) so an underlay can lie one sheet with it: the
  /// frame's glass is clear (`frameIsClear`), the window lies opaque over it (`liesOpaque`: not live, not Apple's, not
  /// `seethrough`), and its picture view is in it and drawn (not hidden, itself or by an ancestor, not faded out). A clear
  /// glass that floats over Dew's content asks this too: clear only where its underlay can show, live glass otherwise.
  public static func canShow(in window: NSWindow?) -> Bool {
    guard let window, MaxGlassWallpaperView.liesOpaque(window), let wall = MaxGlassWallpaperView.of(window), wall.window === window,
          wall.layer != nil, wall.frameIsClear, !wall.isHiddenOrHasHiddenAncestor, wall.alphaValue > 0 else { return false }
    return true
  }

  public override init(frame: NSRect) {
    super.init(frame: frame)
    layer = root   // layer-hosting: AppKit never draws into it or moves its sublayers
    wantsLayer = true
    root.isGeometryFlipped = true   // the view is flipped (as the row is): top-left, like the owner's paths
    root.addSublayer(inner)
    inner.addSublayer(tint)
    root.mask = shapeMask
    // No hole until one is given (`setHole`): the hole's mask without a path showed nothing of the picture, so an owner
    // that never cuts one (the top strip's revealed panel) was left see-through to the page under it.
    holeMask.fillRule = .evenOdd
    isHidden = true
  }

  @available(*, unavailable) public required init?(coder: NSCoder) { fatalError() }

  public override var isFlipped: Bool { true }
  public override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// The surface's outline now (each frame while it moves), in this view's coordinates.
  public func setShape(_ path: CGPath?) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shapeMask.path = path
    CATransaction.commit()
  }

  /// A part left uncovered (nil: none), in this view's coordinates.
  public func setHole(_ path: CGPath?) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let path {
      let cut = CGMutablePath()
      cut.addRect(CGRect(x: -10_000, y: -10_000, width: 20_000, height: 20_000))
      cut.addPath(path)
      holeMask.path = cut
      inner.mask = holeMask
    } else {
      inner.mask = nil
    }
    CATransaction.commit()
  }

  public override func layout() {
    super.layout()
    sync()
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    follow()
  }

  public override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    if active { follow() }   // another chain of ancestors to follow
  }

  /// While active: the window's picture notice, and the frame notice of this view and of each view above it (a move of
  /// any of them moves this view in the window without a layout here).
  private func follow() {
    observers.replace(with: [])
    if active, let window {
      let center = NotificationCenter.default
      var tokens = [center.addObserver(forName: MaxGlassWallpaperView.picturesDidChange, object: window, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.sync() }
      }]
      var view: NSView? = self
      while let v = view {
        tokens.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: v, queue: nil) { [weak self] _ in
          MainActor.assumeIsolated { self?.sync() }   // posted on the main thread, in the frame change
        })
        view = v.superview
      }
      observers.replace(with: tokens)
    }
    sync()
  }

  /// The window's pictures, mirrored at their place under this view (same contents: no copy, no second glaze).
  public func sync() {
    // What the frame shows, from the frame's own source (`canShow`: its `backed`, the window's opacity, the picture view
    // drawn), the same question the owner's clear glass asks.
    guard active, let window, Self.canShow(in: window), let wall = MaxGlassWallpaperView.of(window) else {
      setShowing(false)
      return
    }
    // Only what changed is written, so this can run on every move of the row or a view above it.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if inner.frame != root.bounds { inner.frame = root.bounds }
    // Past the view on every side: the owner's shape goes beyond it (the row's drop pours from the title above it and
    // spreads a touch past it), and the cut alone bounds the tint.
    let tintFrame = inner.bounds.insetBy(dx: -200, dy: -200)
    if tint.frame != tintFrame { tint.frame = tintFrame }
    // The window's own color (its opaque base: the plain frame shows it under the frame's fill), in its appearance.
    var base: CGColor?
    effectiveAppearance.performAsCurrentDrawingAppearance { base = (window.backgroundColor ?? .windowBackgroundColor).cgColor }
    if inner.backgroundColor != base { inner.backgroundColor = base }
    let sources = wall.frameShowsPictures ? wall.pictureLayers : []
    while mirrors.count < sources.count {
      let m = CALayer()
      m.contentsGravity = .resize
      m.minificationFilter = .linear
      m.magnificationFilter = .linear
      inner.insertSublayer(m, below: tint)
      mirrors.append(m)
    }
    for (i, m) in mirrors.enumerated() {
      guard i < sources.count else {
        if !m.isHidden { m.isHidden = true }
        continue
      }
      let s = sources[i]
      if m.isHidden != s.isHidden { m.isHidden = s.isHidden }
      if (m.contents as AnyObject?) !== (s.contents as AnyObject?) { m.contents = s.contents }
      if m.contentsGravity != s.contentsGravity { m.contentsGravity = s.contentsGravity }
      if m.contentsRect != s.contentsRect { m.contentsRect = s.contentsRect }
      if m.backgroundColor != s.backgroundColor { m.backgroundColor = s.backgroundColor }
      // Its place through the views, not the layers: a view's frame is current the moment it changes, when its frame
      // notice reaches here, while AppKit may move its backing layer later in the turn. The picture lies in the wall view's
      // own coordinates (`place`), and this view's root layer is in its flipped coordinates (`isGeometryFlipped`).
      let frame = wall.convert(s.frame, to: self)
      if m.frame != frame { m.frame = frame }
    }
    CATransaction.commit()
    setShowing(true)
  }

  private func setShowing(_ showing: Bool) {
    if isHidden == showing { isHidden = !showing }
    guard showing != isShowing else { return }
    isShowing = showing
    onShowingChange?(showing)
  }
}

/// Increase Contrast and Reduce Transparency for the glass, live: read again on every change of the display options, so
/// a glass on screen takes the setting at once, with no relaunch. Public for the app's glass (`MaxGlassSurfaceView`, in
/// the app's module), which observes it.
@MainActor @Observable
public final class MaxGlassDisplay {
  public static let shared = MaxGlassDisplay()
  public private(set) var increaseContrast = false
  public private(set) var reduceTransparency = false
  private let read: () -> (increaseContrast: Bool, reduceTransparency: Bool)

  /// `center` and `read` for the tests; the app's is NSWorkspace's. The observer lives as long as the app (`shared`).
  init(center: NotificationCenter = NSWorkspace.shared.notificationCenter,
       read: @escaping () -> (increaseContrast: Bool, reduceTransparency: Bool) = {
         // Reduce Transparency as our glass takes it: flat also where ours can't draw (`MaxGlassRecipe.drawsFlat`).
         (MaxGlass.increasesContrast, MaxGlassRecipe.drawsFlat)
       }) {
    self.read = read
    refresh()
    _ = center.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
  }

  private func refresh() {
    let now = read()
    if increaseContrast != now.increaseContrast { increaseContrast = now.increaseContrast }
    if reduceTransparency != now.reduceTransparency { reduceTransparency = now.reduceTransparency }
  }
}

/// The app's face on `MaxGlassRecipe.contrast` (internal to DewCore) for its AppKit glass (`MaxGlassSurfaceView`, in the
/// app's module): what `MaxGlassModifier` draws with Increase Contrast, from the shared recipe's numbers. `veil` goes
/// over the glass and under the surface's fill (nil with Reduce Transparency: the glass is that flat color already);
/// `edge` is the `edgeWidth` line just inside the glass's shape, over the fill. Nil without Increase Contrast.
public struct MaxGlassContrastLook: Equatable {
  public let veil: CGColor?
  public let edge: CGColor
  public let edgeWidth: CGFloat

  public static func make(increase: Bool, dark: Bool, reduceTransparency: Bool) -> MaxGlassContrastLook? {
    guard let c = MaxGlassRecipe.contrast(increase: increase, dark: dark, reduceTransparency: reduceTransparency) else {
      return nil
    }
    return MaxGlassContrastLook(veil: c.veil, edge: CGColor(gray: c.edgeWhite, alpha: c.edgeAlpha), edgeWidth: c.edgeWidth)
  }
}

/// AppKit's titlebar backdrop (`NSTitlebarView`'s, the window's full width, 32 pt, sampled at full scale, no filter: it
/// shows exactly what lies under it) is off while any owner asks: Dew draws its own titlebar under it. One record per
/// window, so owners never undo each other: the desktop picture's view turns it off in an opaque window
/// (`MaxGlassWallpaperView`), a windowed mini-window's controller may too, and the picture leaving a mini-window turns it
/// back on only when no other owner still wants it off. Checked on what can rebuild the titlebar, never per frame;
/// a titlebar backdrop with a filter of its own, and the window buttons, are left alone; `keeptitlebar` keeps it (the A/B).
@MainActor
public final class MaxGlassTitlebarBackdrop {
  /// A window's owners asking for it off, and the layers / background frame materials suppressed for them.
  private final class Record {
    let owners = NSHashTable<MaxGlassTitlebarBackdrop>.weakObjects()
    let disabled = NSHashTable<CALayer>.weakObjects()
    let hiddenFrameMaterials = NSHashTable<NSView>.weakObjects()
  }
  private static let records = NSMapTable<NSWindow, Record>.weakToStrongObjects()
  /// The windows this owner asks it off in (`nonisolated(unsafe)`: `deinit` reads it; otherwise only the main thread).
  nonisolated(unsafe) private let windows = NSHashTable<NSWindow>.weakObjects()

  public init() {}

  /// This owner's wish for `window`; the layer is off while any owner wishes so. Rechecked on each call (AppKit may have
  /// made a new titlebar).
  public func update(in window: NSWindow, suppress: Bool) {
    let record = Self.records.object(forKey: window) ?? {
      let record = Record()
      Self.records.setObject(record, forKey: window)
      return record
    }()
    if suppress {
      record.owners.add(self)
      windows.add(window)
    } else {
      record.owners.remove(self)
      windows.remove(window)
    }
    Self.apply(record, in: window)
  }

  /// Whether some owner asks AppKit's titlebar backdrop off in `window`.
  public static func isSuppressed(in window: NSWindow) -> Bool {
    (records.object(forKey: window)?.owners.allObjects.isEmpty == false) && !MaxGlass.tests.contains("keeptitlebar")
  }

  /// Re-applies the window's suppression state after a direct `window.isOpaque` change outside `update`.
  public static func reapply(in window: NSWindow) {
    guard let record = records.object(forKey: window) else { return }
    apply(record, in: window)
  }

  private static func apply(_ record: Record, in window: NSWindow) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let restoreFrameMaterials = {
      for view in record.hiddenFrameMaterials.allObjects { view.isHidden = false }
      record.hiddenFrameMaterials.removeAllObjects()
    }
    if record.owners.allObjects.isEmpty || MaxGlass.tests.contains("keeptitlebar") {
      for backdrop in record.disabled.allObjects { backdrop.setValue(true, forKey: "enabled") }
      record.disabled.removeAllObjects()
      restoreFrameMaterials()
      return
    }
    guard let contentView = window.contentView, let frameView = contentView.superview else {
      restoreFrameMaterials()
      return
    }
    for view in titlebarViews(in: frameView) {
      guard let layer = view.layer else { continue }
      for backdrop in ownBackdrops(of: layer, view: view) where (backdrop.filters ?? []).isEmpty
        && (backdrop.value(forKey: "enabled") as? Bool) != false {
        backdrop.setValue(false, forKey: "enabled")
        record.disabled.add(backdrop)
      }
    }
    // When the window's content lies opaque over the desktop picture, hide AppKit's full-window background material
    // subview in NSThemeFrame (behind contentView) so WindowServer does not keep compositing its chameleon layer.
    if window.isOpaque {
      var belowContent: [NSView] = []
      var belowIDs: Set<ObjectIdentifier> = []
      for subview in frameView.subviews {
        if subview === contentView { break }
        if subview is NSVisualEffectView {
          belowContent.append(subview)
          belowIDs.insert(ObjectIdentifier(subview))
        }
      }
      for view in record.hiddenFrameMaterials.allObjects where !belowIDs.contains(ObjectIdentifier(view)) {
        view.isHidden = false
        record.hiddenFrameMaterials.remove(view)
      }
      for subview in belowContent where !subview.isHidden {
        subview.isHidden = true
        record.hiddenFrameMaterials.add(subview)
      }
    } else {
      restoreFrameMaterials()
    }
  }

  /// An owner gone (its view or controller freed) asks nothing any more.
  deinit {
    nonisolated(unsafe) let windows = windows.allObjects
    let release: @MainActor @Sendable () -> Void = {
      for window in windows {
        guard let record = Self.records.object(forKey: window) else { continue }
        Self.apply(record, in: window)   // the weak table has dropped this owner already
      }
    }
    if Thread.isMainThread { MainActor.assumeIsolated { release() } } else { DispatchQueue.main.async { MainActor.assumeIsolated { release() } } }
  }

  private static func titlebarViews(in view: NSView) -> [NSView] {
    if NSStringFromClass(type(of: view)) == "NSTitlebarView" { return [view] }
    return view.subviews.flatMap { titlebarViews(in: $0) }
  }

  /// The backdrop layers in `layer`'s tree that `view` draws itself (not its subviews').
  private static func ownBackdrops(of layer: CALayer, view: NSView) -> [CALayer] {
    var found: [CALayer] = []
    for sublayer in layer.sublayers ?? [] {
      if let other = sublayer.delegate as? NSView, other !== view { continue }
      if sublayer.responds(to: NSSelectorFromString("setWindowServerAware:")) { found.append(sublayer) }
      found += ownBackdrops(of: sublayer, view: view)
    }
    return found
  }
}

private extension NSScreen {
  var displayID: UInt32 { (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0 }
}
