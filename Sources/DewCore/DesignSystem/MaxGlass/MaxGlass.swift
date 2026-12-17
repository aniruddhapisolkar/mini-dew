import AppKit
import Observation

/// Dew's glass: every glass surface in
/// Dew's own windows is drawn by our own backdrop layer (`MaxGlassView`, `MaxGlassMaterialView`), never Apple's Liquid
/// Glass. Where ours can't draw (Reduce Transparency, or a macOS without the private classes it needs,
/// `MaxGlassRecipe.isSupported`) it shows our flat color (`MaxGlassRecipe.drawsFlat`), never Apple's glass. Menus,
/// alerts and open/save panels stay the system's.
///
/// The lab (`make build GLASS=lab`, `DEW_MAX_GLASS_LAB`; developers only, never a build people get) also reads the
/// switches below, for benchmarks. Its arm is fixed at launch, so a view never switches between kinds of glass while
/// it's on screen:
/// - `--dew-glass=own` (the default): our glass.
/// - `--dew-glass=system`: Apple's Liquid Glass, as Dew drew it before it had its own (the A/A check).
/// - `--dew-glass=off`: the fills alone, no backdrop on any Liquid Glass surface (liquid-glass-off; the materials stay
///   Apple's);
/// - `--dew-glass=offall`: no backdrop anywhere Dew draws one (Liquid Glass and the materials): the all-backdrop floor.
/// Apple's glass in the lab (`system`, `off`, the `apple` backdrop and filter) is marked `APPLE-ARM` wherever it's
/// compiled, so it can be found in one sweep; it stays, for benchmarks only.
/// Our glass's knobs, for measuring one at a time:
/// - `--dew-glass-scale=<0.0625…1>`: the backdrop's sample scale (default 0.5, Apple's);
/// - `--dew-glass-filter=own|apple`: our filter chain, or Apple's `glassBackground` on our layer (calibration).
/// - `--dew-glass-backdrop=wallpaper|live|plain`: what the frame's glass shows, at launch:
///   the desktop picture, blurred once, in an opaque window (`MaxGlassWallpaper`, the default); our live backdrop in a
///   see-through window (arm C0); or Dew's plain theme frame in an opaque window. ⌃⌥⌘G cycles them while Dew runs
///   (`MaxGlassBackdrop`), so they can be compared by eye.
/// - `--dew-glass-fill=<α>` or `=<dark>,<light>`: how much of the theme's frame color fills the frame's glass, for every
///   style alike (Apple's, live and desktop picture), in place of Dew's 85 % dark / 65 % light (`Palette.glassFillOpacity`),
///   so a compare is glass against glass at one fill. Incognito keeps its Ink fill.
/// - `--dew-glass-color=c3|c2|c1|old`: the color constants the glass starts with (`MaxGlassColor.Constants`;
///   default `c3` (`c2` plus the desktop picture's two blurs); `old` also by `--dew-glass-test=oldcolor`). ⌃⌥⌘C
///   cycles them while Dew runs (`MaxGlassColorSet`), so they can be compared by eye in one copy.
/// Each is also read from the environment (`DEW_GLASS=system`, `DEW_GLASS_SCALE`, `DEW_GLASS_FILTER`, `DEW_GLASS_BACKDROP`,
/// `DEW_GLASS_FILL`, `DEW_GLASS_COLOR`; `open --env`), as the measuring rig sets its switches; a launch argument wins over
/// the environment.
///
/// Lab and product: every switch above, the keys, toasts, strict and proof are the lab's,
/// compiled only with `DEW_MAX_GLASS_LAB` (`GLASS=lab`). The product (plain `make build`) reads no argument or
/// environment variable here: our glass, the desktop picture, color set c3, all fixed. Lab-only too: ⌃⌥⌘G /
/// ⌃⌥⌘C's `MaxGlassBackdrop.next()` and `MaxGlassColorSet.next(window:)`, `MaxGlassCloseTrace`, the toast and `MaxGlassCensus`'s start. Still compiled into
/// the product, but unreachable there (each reads a switch that is off or empty): `MaxGlass.tests`' readers, `proofFile`'s
/// writer and `MaxGlassWallpaper.voids` (pure, kept for its tests). The product logs the kind of desktop only, never a
/// picture's path (`MaxGlassDesktop.Source.logged`). Debug builds of both (never Release) also have the E2E's
/// `MaxGlassBackdrop.showForTests` (`MaxGlassBackdrop+Tests.swift`), which switches the backdrop in-process for a test; it
/// reads no argument or environment variable.
public enum MaxGlass {
  /// The arm this launch draws: ours, always, in the product.
  public enum Mode: String, Sendable {
    case own
    #if DEW_MAX_GLASS_LAB
    case system, off   // APPLE-ARM: the lab's Apple's glass and its fills-only floor
    case offAll = "offall"
    #endif
  }
  public enum Filter: String, Sendable {
    case own
    #if DEW_MAX_GLASS_LAB
    case apple   // APPLE-ARM: Apple's `glassBackground` filter on our layer (calibration)
    #endif
  }
  /// What the glass shows. The lab's `apple` is Apple's own Liquid Glass in a see-through window, as Dew drew it before
  /// it had its own, so it can be compared with ours in one window and one build.
  public enum Backdrop: String, Sendable, CaseIterable {
    #if DEW_MAX_GLASS_LAB
    case apple   // APPLE-ARM
    #endif
    case wallpaper, live, plain
  }

  /// The arm this launch draws. Where this macOS lacks the private classes ours needs (`MaxGlassRecipe.isSupported`) it
  /// stays `own` and draws our flat color (`MaxGlassRecipe.drawsFlat`); `arm` says so (`flat=unsupported`), so such a
  /// run is never scored as our glass.
  #if DEW_MAX_GLASS_LAB
  public static let mode: Mode = value("--dew-glass=").flatMap(Mode.init(rawValue:)) ?? .own
  #else
  public static let mode: Mode = .own
  #endif
  public static let filter: Filter = value("--dew-glass-filter=").flatMap(Filter.init(rawValue:)) ?? .own
  /// The backdrop the app starts with (`MaxGlassBackdrop.shared` holds the one showing now).
  public static let initialBackdrop: Backdrop = value("--dew-glass-backdrop=").flatMap(Backdrop.init(rawValue:)) ?? .wallpaper

  /// The backdrop's sample scale: Apple's 0.5 unless a launch argument picks another.
  public static let scale: Double = value("--dew-glass-scale=").flatMap(Double.init).map { min(1, max(0.0625, $0)) } ?? 0.5

  /// The frame glass's fill for a dark and a light window, each 0…1 (`--dew-glass-fill=`, `DEW_GLASS_FILL`).
  public struct Fill: Sendable, Equatable {
    public let dark: Double
    public let light: Double
    public init(dark: Double, light: Double) { self.dark = min(1, max(0, dark)); self.light = min(1, max(0, light)) }
    public func opacity(dark isDark: Bool) -> Double { isDark ? dark : light }

    /// `0.6` (both appearances) or `0.6,0.45` (dark, light); nil for anything else.
    public static func parse(_ text: String) -> Fill? {
      let parts = text.split(separator: ",", omittingEmptySubsequences: false)
      let values = parts.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.filter(\.isFinite)
      guard (1...2).contains(parts.count), values.count == parts.count else { return nil }
      return Fill(dark: values[0], light: values[values.count - 1])
    }
  }

  /// Read once at launch: nil keeps Dew's own fill (`Palette.glassFillOpacity`).
  public static let fill: Fill? = fillAsked.flatMap(Fill.parse)
  private static let fillAsked: String? = value("--dew-glass-fill=")

  /// `--dew-glass-color=` (`DEW_GLASS_COLOR`), as given (`MaxGlassColor.launchConstants` reads it).
  static let colorAsked: String? = value("--dew-glass-color=")

  #if DEW_MAX_GLASS_LAB
  /// The lab's AppKit blur materials (`MaxGlassMaterial`) are ours in the `own` arm (unless it shows Apple's glass now: a
  /// material made after the switch is Apple's) and in the all-off floor, Apple's otherwise (APPLE-ARM). The product
  /// has no such choice: its materials are always ours.
  @MainActor public static var drawsOwnMaterials: Bool {
    (mode == .own && MaxGlassBackdrop.shared.backdrop != .apple) || mode == .offAll
  }
  #endif

  /// Every knob of this launch in one line, for the launch log and each perf result.
  @MainActor public static var arm: String {
    let flat = MaxGlassRecipe.isSupported ? "" : " flat=unsupported"
    return "DewMaxGlass=1 build=\(build) glass=\(mode.rawValue)\(flat) scale=\(scale) filter=\(filter.rawValue)" + backdropLabel
      + fillLabel + colorLabel + (strict ? " strict=1" : "")
      + (tests.isEmpty ? "" : " test=" + tests.sorted().joined(separator: ","))
  }

  /// Which build this is, in `arm`: `lab` (`GLASS=lab`, every switch read) or `product` (plain `make build`, none), so a
  /// measurement can never score a product build as a lab arm.
  #if DEW_MAX_GLASS_LAB
  public static let build = "lab"
  #else
  public static let build = "product"
  #endif

  /// The fill part of `arm`: `fill=<dark>,<light>`, or the value given and ignored when it doesn't parse.
  private static var fillLabel: String {
    if let fill { return " fill=\(fill.dark),\(fill.light)" }
    return fillAsked.map { " fill=\"\($0)\"(ignored)" } ?? ""
  }

  /// The color part of `arm`: `color=<set showing now>`, and the value given when it doesn't parse.
  private static var colorLabel: String {
    let ignored = colorAsked.flatMap { MaxGlassColor.Constants.parse($0) == nil ? "(\"\($0)\" ignored)" : nil } ?? ""
    return " color=\(MaxGlassColor.constants.rawValue)" + ignored
  }

  /// The backdrop part of `arm`: the one asked for and (in lab builds) the main screen's desktop (each window then logs
  /// what it shows, `MaxGlassWallpaperView`). Product builds skip the extra synchronous WindowServer IPC + plist read.
  @MainActor private static var backdropLabel: String {
    guard mode == .own else { return "" }
    #if DEW_MAX_GLASS_LAB
    let desktop = NSScreen.main.map { " desktop=\"\(MaxGlassDesktop.source(for: $0).logged)\"" } ?? ""
    return " backdrop=\(initialBackdrop.rawValue)" + desktop
    #else
    return " backdrop=\(initialBackdrop.rawValue)"
    #endif
  }

  /// Measurement only (`--dew-glass-strict`, `DEW_GLASS_STRICT=1`): a window that can't draw the backdrop asked for (the
  /// desktop picture falling back to live glass, the flat color of Reduce Transparency or an unsupported macOS) ends the
  /// run, exit code 78, after a `MaxGlass: VOID …` line, so a fallen-back arm can never pass as a result.
  #if DEW_MAX_GLASS_LAB
  public static let strict = ProcessInfo.processInfo.arguments.contains("--dew-glass-strict")
    || ProcessInfo.processInfo.environment["DEW_GLASS_STRICT"] == "1"
  #else
  public static let strict = false
  #endif

  /// Measurement only (`--dew-glass-proof=<file>`, `DEW_GLASS_PROOF`): every `MaxGlass:` line is appended there too,
  /// for runners that don't keep the app's output.
  public static let proofFile: String? = value("--dew-glass-proof=")

  /// Measurement only (`--dew-glass-test=a,b`, `DEW_GLASS_TEST`): switches that take one piece out, or put one in, for an
  /// A/B. Every switch the code reads, and only those:
  /// - `seethrough`: the desktop picture drawn, the window left see-through (not opaque). The candidate default under
  ///   study (chosen on its capture-free timing and Speedometer, MotionMark and power against the opaque window);
  /// - `nopicture`: the window opaque, its desktop layer empty (the plain window color under the clear glass);
  /// - `nobackdrop`: every one of our backdrop layers off, fills and tones kept (what the backdrops cost in a move);
  /// - `keeptitlebar`: AppKit's filterless titlebar backdrop left on in the opaque window (`MaxGlassWallpaperView`), as before;
  /// - `noaware`: no AppKit material samples behind the window (its backdrop sees only Dew's own layers);
  /// - `modalopaque`: the command bar's host view reports itself opaque in every window (a close's redraw stops there);
  /// - `nomodalopaque`: it doesn't, even in a window lying opaque over its picture (where it does by default);
  /// - `closetrace`: one `MaxGlass: close` line per command-bar close, key → handler → layout → commit (`MaxGlassCloseTrace`);
  /// - `liveframe`: the desktop picture and the opaque window kept, but the frame's and sidebar's glass drawn live (as in
  ///   the real-glass arm), so the shell's view tree is the same as there;
  /// - `dumplaid`: every desktop laid out (before blur and color) saved next to the proof file (`MaxGlassWallpaper`);
  /// - `allspaces`: main windows show on every Space (they follow a Space switch, as a window carried along does);
  /// - `noprewarm`: other Spaces' desktops aren't glazed ahead (`MaxGlassWallpaperView.prewarmSpaces`; the A/B);
  /// - `oldcolor`: the glass starts in the color set `old` (as `--dew-glass-color=old`);
  /// - `spatial`: live glass's second backdrop while `c3` shows (trial only, `MaxGlassSpatial.liveTrial`);
  /// - `unsupported`: the run behaves as on a macOS without the private classes (`MaxGlassRecipe.isSupported` false):
  ///   our flat color everywhere, for the fallback's proof;
  /// - `reducetransparency`: the run behaves as with Reduce Transparency on (`MaxGlass.reducesTransparency`), without
  ///   changing the shared test Mac's setting, for the same proof;
  /// - `increasecontrast`: the same for Increase Contrast (`MaxGlass.increasesContrast`).
  /// Never set in normal use; the arm line names them.
  public static let tests: Set<String> = Set((value("--dew-glass-test=") ?? "").split(separator: ",").map(String.init))

  /// Whether this macOS can draw our glass (`MaxGlassRecipe.isSupported`); where it can't, our flat color shows.
  public static var isSupported: Bool { MaxGlassRecipe.isSupported }

  /// Our flat color in place of every glass now (`MaxGlassRecipe.drawsFlat`): Reduce Transparency, or unsupported.
  public static var drawsFlat: Bool { MaxGlassRecipe.drawsFlat }

  /// The flat color itself (`MaxGlassRecipe.reducedFill`): gray 0.17 in a dark window, 0.93 in a light one.
  public static func flatColor(dark: Bool) -> CGColor { MaxGlassRecipe.reducedFill(dark: dark) }

  /// Reduce Transparency (Accessibility › Display), as our glass reads it; the lab's `reducetransparency` test switch
  /// turns it on for this run alone.
  public static var reducesTransparency: Bool {
    #if DEW_E2E
    if let forced = displayOptionsForTests?.reduceTransparency { return forced }   // a test's (`showDisplayOptionsForTests`)
    #endif
    return NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency || tests.contains("reducetransparency")
  }

  /// Increase Contrast's veil over our glass (`MaxGlassRecipe.contrast`): the flat gray at the veil's share.
  public static func contrastVeil(dark: Bool) -> CGColor {
    MaxGlassRecipe.reducedFill(dark: dark).copy(alpha: MaxGlassRecipe.contrastVeilAlpha) ?? MaxGlassRecipe.reducedFill(dark: dark)
  }

  /// Increase Contrast (Accessibility › Display), as our glass reads it; the lab's `increasecontrast` test switch turns
  /// it on for this run alone.
  public static var increasesContrast: Bool {
    #if DEW_E2E
    if let forced = displayOptionsForTests?.increaseContrast { return forced }   // a test's (`showDisplayOptionsForTests`)
    #endif
    return NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast || tests.contains("increasecontrast")
  }

  /// Logs a `MaxGlass:` line, and appends it to the proof file when one is asked for.
  public static func log(_ line: String) {
    NSLog("MaxGlass: %@", line)
    guard let proofFile, let data = "\(Date().ISO8601Format()) MaxGlass: \(line)\n".data(using: .utf8) else { return }
    do {
      if !FileManager.default.fileExists(atPath: proofFile),
         !FileManager.default.createFile(atPath: proofFile, contents: nil) {
        throw CocoaError(.fileWriteUnknown)
      }
      let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: proofFile))
      defer { try? handle.close() }
      try handle.seekToEnd()
      try handle.write(contentsOf: data)
    } catch {
      NSLog("MaxGlass: can't write the proof file %@: %@", proofFile, "\(error)")
    }
  }

  /// `--dew-glass-scale=` → the argument, else `DEW_GLASS_SCALE`. The product build (no `DEW_MAX_GLASS_LAB`) reads
  /// neither, not even as a default argument, so every switch keeps its default.
  #if DEW_MAX_GLASS_LAB
  static func value(_ prefix: String, arguments: [String] = ProcessInfo.processInfo.arguments,
                    environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    if let arg = arguments.last(where: { $0.hasPrefix(prefix) }) { return String(arg.dropFirst(prefix.count)) }
    let name = prefix.dropFirst(2).dropLast().replacingOccurrences(of: "-", with: "_").uppercased()
    return environment[name].flatMap { $0.isEmpty ? nil : $0 }
  }
  #else
  static func value(_ prefix: String, arguments: [String] = [], environment: [String: String] = [:]) -> String? { nil }
  #endif
}

/// The backdrop showing now, switchable while the app runs (⌃⌥⌘G, `next()`): every main window follows it at once
/// (`MaxGlassWallpaperView`), and the app's frame turns plain for `.plain`.
@MainActor @Observable
public final class MaxGlassBackdrop {
  public static let shared = MaxGlassBackdrop()
  public static let didChange = Notification.Name("MaxGlassBackdropDidChange")

  public internal(set) var backdrop: MaxGlass.Backdrop = MaxGlass.initialBackdrop   // set by tests too (+Tests)

  #if DEW_MAX_GLASS_LAB   // the lab's ⌃⌥⌘G; the product's backdrop is fixed
  /// What ⌃⌥⌘G steps through: Apple's glass (APPLE-ARM), then ours (the plain frame is a fallback, by launch argument
  /// only).
  public static let cycle: [MaxGlass.Backdrop] = [.apple, .wallpaper, .live]

  public func next() {
    let cycle = Self.cycle
    backdrop = cycle[((cycle.firstIndex(of: backdrop) ?? -1) + 1) % cycle.count]
    MaxGlass.log("backdrop switched to \(backdrop.rawValue)")
    NotificationCenter.default.post(name: Self.didChange, object: nil)
  }
  #endif
}

#if DEW_MAX_GLASS_LAB
/// The ⌃⌥⌘G toast, in plain words: the title says what the window shows, the line under it where the picture is drawn
/// from (or, after a fall back, why) and the style's speed. Two lines (the title is one line in the toast).
public enum MaxGlassToast {
  /// Speedometer 3.1, M2, page scripts off (provisional): what each style scored. The bare engine: 48.4.
  public static func speedometer(_ backdrop: MaxGlass.Backdrop) -> Double? {
    switch backdrop {
    case .wallpaper: 48.2
    case .live: 47.2
    case .apple: 46.4
    case .plain: nil
    }
  }

  /// `shows`: what the active window draws (`MaxGlassWallpaperView.Shown.shows`: `wallpaper`, `live`, `apple`, `plain`,
  /// `solid`); `asked`: the style chosen; `brief`: the window's `Shown.brief` (the desktop's name, or why it can't be
  /// drawn).
  public static func text(shows: String, asked: MaxGlass.Backdrop, brief: String) -> (title: String, detail: String) {
    func speed(_ backdrop: MaxGlass.Backdrop) -> String {
      guard let score = speedometer(backdrop) else { return "" }
      let apple = speedometer(.apple)!
      return backdrop == .apple ? String(format: "Speedometer %.1f", score)
        : String(format: "Speedometer %.1f (Apple's %.1f)", score, apple)
    }
    func line(_ parts: String...) -> String { parts.filter { !$0.isEmpty }.joined(separator: " · ") }
    switch shows {
    case "wallpaper":
      return ("Glass: desktop picture (fastest)", line(brief.isEmpty ? "" : "Drawn from \(brief)", speed(.wallpaper)))
    case "apple":
      return ("Glass: Apple's", line("As in the release", speed(.apple)))
    case "plain":
      return ("Glass: plain frame", "No glass: Dew's own frame color")
    case "solid":
      return ("Glass: solid", "Because Reduce Transparency is on")
    default:
      if asked == .wallpaper {
        // The desktop picture was chosen and can't be drawn: say so, and why.
        let why = brief.isEmpty ? "the desktop can't be drawn as a picture" : brief
        return ("Glass: live, not the desktop picture", "Because \(why)")
      }
      return ("Glass: live", line("Shows windows behind", speed(.live)))
    }
  }
}
#endif

/// The color constants showing now, switchable while the app runs (⌃⌥⌘C, `next()`): c3 → c2 → c1 → old → c3
/// (`MaxGlassColor.Constants`). Every live glass re-applies its chain (`MaxGlassView`) and every desktop picture is
/// glazed again off the main thread in the new set (`MaxGlassWallpaper`: the window keeps its picture until the new one
/// lands, and the laid-out desktop is reused; c3 ↔ c2 reuses the non-key picture, `Key.drawn`). Nothing runs per frame.
@MainActor
public enum MaxGlassColorSet {
  public static let didChange = Notification.Name("MaxGlassColorSetDidChange")

  /// `c3`, `c2`, `c1` or `old`.
  public static var code: String { MaxGlassColor.constants.rawValue }
  /// "1 new", "2 flat fit", "3 first fit" or "4 old"; c3 where main window `window` (the active one) doesn't
  /// show the desktop picture: "1 new: same as 2 in this style". What it shows is its proof line's (a desktop that
  /// can't be drawn falls back to live glass); no line yet (no window, or it hasn't drawn), the style asked for.
  public static func title(window: Int?) -> String {
    let shown = window.flatMap { MaxGlassWallpaperView.shown[$0]?.shows }
    return title(MaxGlassColor.constants, shows: shown ?? MaxGlassBackdrop.shared.backdrop.rawValue)
  }

  /// A set's toast name for what a window shows (`MaxGlassWallpaperView.Shown.shows`): c3 differs from c2 only on the
  /// desktop picture, so over live, Apple's, plain or solid glass its toast says it looks the same as 2.
  static func title(_ set: MaxGlassColor.Constants, shows: String) -> String {
    set == .run4Spatial && shows != MaxGlass.Backdrop.wallpaper.rawValue ? "1 new: same as 2 in this style" : set.title
  }

  #if DEW_MAX_GLASS_LAB   // the lab's ⌃⌥⌘C; the product's color set is fixed (c3)
  /// The next set; `window`: the active main window, for the log line's name (`title(window:)`).
  public static func next(window: Int? = nil) {
    MaxGlassColor.use(MaxGlassColor.constants.next)
    MaxGlass.log("color=\(code) (\(title(window: window)), switched)")
    NotificationCenter.default.post(name: didChange, object: nil)
  }
  #endif
}

#if DEW_MAX_GLASS_LAB
/// Measurement only (`--dew-glass-test=closetrace`): times each command-bar close from the key to Core Animation's
/// commit, and counts the shell's root layouts in between, as one `MaxGlass: close …` line (ms after the key event's own
/// timestamp). It splits the opaque window's 15-20 ms late close: when the handler ran and every root layout
/// (end time:ms); the first changed frame comes from the screen capture.
@MainActor public enum MaxGlassCloseTrace {
  public static var enabled: Bool { MaxGlass.tests.contains("closetrace") }
  private static var keyAt: TimeInterval?
  private static var zero: TimeInterval = 0
  private static var open = false
  private static var handler = 0.0
  private static var layouts: [(at: Double, ms: Double)] = []

  /// A key went down: kept as the zero of the next close's line if the close can't see its own event.
  public static func key(_ event: NSEvent) { if enabled { keyAt = event.timestamp } }

  /// The bar's modal is being dismissed (`ModalCenter`): from the key that caused it, log every root layout for 400 ms.
  public static func closing() {
    guard enabled, !open else { return }
    let now = CACurrentMediaTime()
    // The event being handled now is the Esc (or the click) that closes the bar; its timestamp shares the clock.
    zero = NSApp.currentEvent.map(\.timestamp) ?? keyAt ?? now
    open = true
    handler = (now - zero) * 1000
    layouts = []
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { MainActor.assumeIsolated { finish() } }
  }

  /// A root layout pass (`RootHostingView.layout`): when it ended and how long it took, while a close is traced.
  public static func layout(ms: Double) {
    guard open else { return }
    layouts.append(((CACurrentMediaTime() - zero) * 1000, ms))
  }

  private static func finish() {
    guard open else { return }
    open = false
    let list = layouts.map { String(format: "%.1f:%.1f", $0.at, $0.ms) }.joined(separator: ",")
    MaxGlass.log(String(format: "close handler=+%.1f layouts=%d layoutMs=%.1f at=[%@]", handler, layouts.count,
                        layouts.reduce(0) { $0 + $1.ms }, list))
  }
}
#endif
