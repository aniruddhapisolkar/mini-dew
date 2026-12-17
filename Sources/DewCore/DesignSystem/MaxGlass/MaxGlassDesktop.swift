import AppKit
import ImageIO

/// What a screen's desktop really shows, for the app's wallpaper glass (`MaxGlassWallpaper`). `NSWorkspace`'s
/// `desktopImageURL` only knows picture files: for a solid-color wallpaper (System Settings › Wallpaper › Colors) and
/// for wallpapers macOS draws itself (dynamic, Aerials, Sequoia…) it hands back the stock
/// `/System/Library/CoreServices/DefaultDesktop.heic` instead (an Electric Blue desktop came out as the stock
/// coast photo). So the choice is read from the wallpaper's own settings file
/// (`~/Library/Application Support/com.apple.wallpaper/Store/Index.plist`, as macOS 27 writes it; private, read only),
/// for the Space the window is on. Only what can be drawn exactly becomes wallpaper glass:
/// - a solid color (a named one is its swatch in `Solid Colors`) or one still picture;
/// - one image of a dynamic or light/dark picture: the one macOS shows now (by the Mac's appearance, or by the time of
///   day for a picture that changes through the day), drawn again when that changes;
/// - an Aerial, including the macOS default (Golden Gate on macOS 27, Tahoe Day on macOS 26): the video's first frame,
///   the still the desktop rests on when it isn't moving (the wallpaper agent's own cached still of the video is that
///   frame, pixel for pixel: checked against a screen capture of the bare desktop on a test Mac);
/// - a downloadable macOS picture chosen but not downloaded: macOS draws its default instead (its wallpaper agent logs
///   the picture's file as missing and resolves the choice to the default Aerial; seen on macOS 26), so the
///   default is drawn.
/// Everything else (shuffle, several choices, a picture that follows the sun, a look set in a shape it can't read, the
/// light/dark Aerial pair, an Aerial not downloaded, any other system-drawn wallpaper, a file it can't read) is
/// `unreadable`, and that window falls back to live glass, which shows the real desktop: never a wrong picture.
public enum MaxGlassDesktop {
  public enum Source: Equatable, CustomStringConvertible, Sendable {
    /// One still picture, laid out as the desktop lays it out.
    case file(URL)
    /// One image of a dynamic or light/dark picture: the one macOS shows now (`look`: `dark`, `light`, `13:30`).
    case image(URL, index: Int, look: String)
    /// An Aerial: its video's first frame, the still the desktop rests on. `name`: the Aerial's, for the toast.
    case aerial(URL, name: String)
    /// A named solid color: its swatch file's color fills the screen.
    case swatch(URL)
    /// A custom solid color (generic RGB components), filling the screen.
    case color(red: Double, green: Double, blue: Double)
    case unreadable(String)

    public var description: String {
      switch self {
      case let .file(url): "picture \(url.path)"
      case let .image(url, index, look): "picture \(url.path) image \(index) (\(look))"
      case let .aerial(url, name): "aerial \(name) \(url.path) first frame"
      case let .swatch(url): "color \(url.deletingPathExtension().lastPathComponent)"
      case let .color(r, g, b): String(format: "color %.6f %.6f %.6f", r, g, b)
      case let .unreadable(why): "unreadable: \(why)"
      }
    }

    /// The kind of desktop alone (`picture`, `Aerial`, `color`, or `fallback: <why, in plain words>`): never a file's
    /// path, which holds the home folder.
    public var kind: String {
      switch self {
      case .file, .image: "picture"
      case .aerial: "Aerial"
      case .swatch, .color: "color"
      case let .unreadable(why): "fallback: " + MaxGlassDesktop.plainReason(why)
      }
    }

    /// What a log line says of it: everything in the lab (`description`), the kind alone in the product (plain `make build`).
    public var logged: String {
      #if DEW_MAX_GLASS_LAB
      description
      #else
      kind
      #endif
    }

    /// Short, for a toast: what it's drawn from (`Mac Purple`, `Sonoma, dark`, `the Golden Gate Aerial`), or for an
    /// unreadable desktop why, in plain words (`MaxGlassToast`).
    public var brief: String {
      switch self {
      case let .file(url): url.deletingPathExtension().lastPathComponent
      case let .image(url, _, look):
        url.deletingPathExtension().lastPathComponent + (look == "as set" ? "" : ", \(look)")
      case let .aerial(_, name): "the \(name) Aerial"
      case let .swatch(url): url.deletingPathExtension().lastPathComponent
      case .color: "a custom color"
      case let .unreadable(why): MaxGlassDesktop.plainReason(why)
      }
    }

    /// The file a picture is made from (nil for a color or an unreadable desktop).
    public var file: URL? {
      switch self {
      case let .file(url), let .image(url, _, _), let .aerial(url, _), let .swatch(url): url
      case .color, .unreadable: nil
      }
    }

    /// The desktop's picture placement (fill, fit, center…) applies: a picture. An Aerial always fills the screen and a
    /// color covers it, whatever the placement says.
    public var placed: Bool {
      switch self {
      case .file, .image: true
      case .aerial, .swatch, .color, .unreadable: false
      }
    }
  }

  /// How a picture is laid on the screen (System Settings › Wallpaper's fill, fit, stretch or center): what a picture's
  /// look depends on besides its file. Read from `NSWorkspace` for the Space showing; the fill color counts only where
  /// the picture may not cover the screen.
  public struct Placement: Equatable, Sendable, CustomStringConvertible {
    /// `NSImageScaling`'s raw value.
    public let scaling: UInt
    public let clips: Bool
    /// The color around the picture (sRGB red, green, blue, alpha), when some of the screen can show it.
    public let surround: [Double]?

    public init(scaling: UInt, clips: Bool, surround: [Double]?) {
      self.scaling = scaling
      self.clips = clips
      let covers = scaling == NSImageScaling.scaleAxesIndependently.rawValue
        || (scaling == NSImageScaling.scaleProportionallyUpOrDown.rawValue && clips)
      self.surround = covers ? nil : surround ?? [0, 0, 0, 1]
    }

    /// Fill Screen: what macOS draws a picture with no options set (`$null`; on a test Mac, Mac Purple laid
    /// out so matched the bare desktop, 0.33 of 255).
    public static let fill = Placement(scaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue, clips: true, surround: nil)

    @MainActor public init(_ options: [NSWorkspace.DesktopImageOptionKey: Any]) {
      // Extended sRGB: a Display P3 fill color keeps its components outside 0…1, not clamped.
      let rgb = (options[.fillColor] as? NSColor)?.usingColorSpace(.extendedSRGB)
      self.init(scaling: (options[.imageScaling] as? NSNumber)?.uintValue ?? NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                clips: (options[.allowClipping] as? NSNumber)?.boolValue ?? true,
                surround: rgb.map { [Double($0.redComponent), Double($0.greenComponent), Double($0.blueComponent), Double($0.alphaComponent)] })
    }

    public var description: String {
      "scaling=\(scaling) clips=\(clips)" + (surround.map { " around=" + $0.map { String(format: "%.4f", $0) }.joined(separator: ",") } ?? "")
    }
  }

  /// A screen's desktop as read for one window: what it shows, how a picture is laid (nil: not known, for a Space not
  /// showing whose placement wasn't seen), and which setting it came from (the proof line).
  public struct Reading: Equatable, Sendable {
    public let source: Source
    public let placement: Placement?
    public let setting: String
    public init(source: Source, placement: Placement?, setting: String = "") {
      self.source = source; self.placement = placement; self.setting = setting
    }
    /// The desktop as drawn: its source, and for a picture its placement (the same file laid out by Fill or Fit is
    /// another desktop).
    public var desktop: String {
      source.placed ? "\(source) \(placement?.description ?? "placement unknown")" : "\(source)"
    }
  }

  /// The reasons that mean the desktop changes by itself (a shuffle or several pictures): never drawn as one picture.
  static func rotates(_ why: String) -> Bool { why == "shuffle" || why == "several choices" || why == "several pictures" }

  /// Why a desktop can't be drawn, in words for the toast ("your desktop …").
  public static func plainReason(_ why: String) -> String {
    if rotates(why) {
      return "your desktop changes by itself (shuffle)"
    }
    if why == "default" { return "your desktop is macOS's default, and Dew can't find its video" }
    if why.hasPrefix("picture not downloaded") {
      return "your desktop picture isn't downloaded, and Dew can't find the default macOS shows instead"
    }
    if why.hasPrefix("another Space") { return "Dew hasn't seen this Space's desktop yet" }
    if why.hasPrefix("placement unknown") { return "Dew can't tell how this Space lays out its picture" }
    if why.hasPrefix("picture look unreadable") { return "Dew can't tell which look of your desktop picture macOS shows" }
    if why.hasPrefix("unreadable file: aerial") { return "Dew couldn't read the Aerial's video" }
    if why.hasPrefix("unreadable file") { return "Dew couldn't read your desktop picture" }
    if why.hasPrefix("unreadable color") || why.hasPrefix("color") || why == "custom color" {
      return "Dew couldn't read your desktop color"
    }
    if why.hasPrefix("aerial follows light and dark") { return "your desktop is an Aerial that changes with light and dark" }
    if why.hasPrefix("aerial not downloaded") { return "your desktop is an Aerial macOS hasn't downloaded yet" }
    if why.hasPrefix("aerial") || why.contains("aerials") {
      return "your desktop is an Aerial Dew can't find"
    }
    if why.hasPrefix("dynamic picture") && why.hasSuffix("follows the sun") { return "your desktop picture follows the sun" }
    if why.hasPrefix("dynamic picture") { return "your desktop picture changes by itself" }
    if why.hasPrefix("the system shows") { return "macOS shows another picture than its settings say" }
    if why.contains("wallpaper.choice.") { return "your desktop is one macOS draws itself" }
    return "Dew can't read your desktop (\(why))"
  }

  public static let stockPicture = "/System/Library/CoreServices/DefaultDesktop.heic"
  public static let solidColors = "/System/Library/Desktop Pictures/Solid Colors"
  public static let storeURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
  /// Where macOS keeps the desktop pictures it downloads on demand (System Settings › Wallpaper's pictures with a
  /// download badge: a `.madesktop` stub in Desktop Pictures names one). Watched, so a picture that lands is read.
  public static let downloadablePictures = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/com.apple.mobileAssetDesktop").path

  /// `url` is a downloadable macOS picture that isn't on this Mac: macOS shows its default desktop in its place.
  static func notDownloaded(_ url: URL, mac: Mac) -> Bool {
    let path = url.standardizedFileURL.path
    return path.hasPrefix(downloadablePictures + "/") && !mac.fileExists(path)
  }

  /// Where macOS 27 keeps the Aerials: the user's downloads and list, then the system's shared idle assets.
  public static let aerialFolders = [
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.wallpaper/aerials/videos").path,
    "/Library/Application Support/com.apple.idleassetsd/Customer/4KSDR240FPS",
  ]
  public static let aerialManifests = [
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.wallpaper/aerials/manifest/entries.json").path,
    "/Library/Application Support/com.apple.idleassetsd/Customer/entries.json",
  ]

  /// One Aerial in macOS's list (`entries.json`).
  public struct Aerial: Equatable, Sendable {
    public let id: String
    public let name: String
    /// `light` or `dark` for one of a dynamic Aerial's pair (the macOS default), else nil.
    public let appearance: String?
    public let orientation: String?
    /// The pair it belongs to (one name, orientation and category), for a dynamic Aerial.
    public let group: String
    public init(id: String, name: String, appearance: String? = nil, orientation: String? = nil, group: String = "") {
      self.id = id; self.name = name; self.appearance = appearance; self.orientation = orientation; self.group = group
    }
  }

  /// A dynamic or light/dark picture's own list of which image shows when (its `apple_desktop` metadata).
  public struct Dynamic: Equatable, Sendable {
    /// The images for a light and a dark Mac (`apr`, or a time or sun picture's `ap`).
    public var light: Int?
    public var dark: Int?
    /// A picture that changes through the day (`h24`): from each time of day (0…1 of a day), its image.
    public var times: [Double]
    public var timeImages: [Int]
    /// A picture that follows the sun (`solar`): its image needs the Mac's place, never guessed.
    public var solar: Bool
    public init(light: Int? = nil, dark: Int? = nil, times: [Double] = [], timeImages: [Int] = [], solar: Bool = false) {
      self.light = light; self.dark = dark; self.times = times; self.timeImages = timeImages; self.solar = solar
    }
  }

  /// What `resolve` reads from the Mac besides the settings file; fakes in tests.
  public struct Mac {
    public var fileExists: (String) -> Bool
    public var imageCount: (URL) -> Int
    public var dynamic: (URL) -> Dynamic?
    public var aerials: () -> [Aerial]
    /// The Mac's appearance (the desktop's light or dark picture follows it, not Dew's theme).
    public var dark: Bool
    public var now: Date
    /// Where the stock picture (`stockPicture`, a link) points: macOS 27's is the default Aerial's still.
    public var stockTarget: String?
    /// A picture file's primary image (what macOS shows when no look is set).
    public var primaryImage: (URL) -> Int = { _ in 0 }
    /// The macOS major version (its default desktop differs by version).
    public var system: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    public init(fileExists: @escaping (String) -> Bool, imageCount: @escaping (URL) -> Int,
                dynamic: @escaping (URL) -> Dynamic? = { _ in nil }, aerials: @escaping () -> [Aerial] = { [] },
                dark: Bool = false, now: Date = Date(), stockTarget: String? = nil) {
      self.fileExists = fileExists; self.imageCount = imageCount; self.dynamic = dynamic; self.aerials = aerials
      self.dark = dark; self.now = now; self.stockTarget = stockTarget
    }

    /// The real Mac. A picture's image count, primary image and desktop metadata come from `facts` (read once per file
    /// version, not on every refresh).
    @MainActor public static var live: Mac {
      Mac(fileExists: { FileManager.default.fileExists(atPath: $0) }, imageCount: { MaxGlassDesktop.facts($0).count },
          dynamic: { MaxGlassDesktop.facts($0).dynamic }, aerials: MaxGlassDesktop.loadAerials, dark: macIsDark,
          stockTarget: try? FileManager.default.destinationOfSymbolicLink(atPath: stockPicture))
        .with { $0.primaryImage = { MaxGlassDesktop.facts($0).primary } }
    }

    func with(_ change: (inout Mac) -> Void) -> Mac { var copy = self; change(&copy); return copy }
  }

  /// The Mac's own appearance (the global `AppleInterfaceStyle`), whatever Dew's theme.
  public static var macIsDark: Bool { UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" }

  /// Where a window is, read from WindowServer once per refresh (one call for the display's Spaces, one for the window's):
  /// the display, the Space showing on it, the window's own Space, and the display's Spaces in order.
  public struct Where: Equatable, Sendable {
    public var display: String?
    /// The Space showing on the display now.
    public var current: String?
    /// The window's own Space (the one showing when it's on several, on none, or SkyLight is missing).
    public var space: String?
    /// The display's Spaces, in Mission Control's order (the first, main Space's id is "", as the settings file keys it).
    public var spaces: [String]
    public init(display: String?, current: String?, space: String?, spaces: [String]) {
      self.display = display; self.current = current; self.space = space; self.spaces = spaces
    }
    /// The window's Space is the one showing: `NSWorkspace` can check what the settings file says.
    public var showing: Bool { space == current }
    /// The window's Space, short, for the proof line.
    public var label: String? { space.map { $0.isEmpty ? "main" : String($0.prefix(8)) } }
  }

  /// Where window `window` (a window number; nil: none, the Space showing) is on `screen`.
  @MainActor public static func locate(_ screen: NSScreen, window: Int? = nil) -> Where {
    locate(screen, window: window, in: managedDisplaySpaces())
  }

  /// `locate` in `displays` (`managedDisplaySpaces`, fetched once): several screens located for one WindowServer call
  /// (`MaxGlassWallpaper.prewarmScreens`).
  @MainActor static func locate(_ screen: NSScreen, window: Int? = nil, in displays: [[String: Any]]?) -> Where {
    let display = displayUUID(screen)
    let entry = display.flatMap { id in displays.flatMap { displaySpaces(id, in: $0) } }
    let current = (entry?["Current Space"] as? [String: Any])?["uuid"] as? String
    let own = window.flatMap { number in entry.flatMap { spaceOf(window: number, in: $0) } }
    let list = ((entry?["Spaces"] as? [[String: Any]]) ?? []).compactMap { $0["uuid"] as? String }
    return Where(display: display, current: current, space: own ?? current, spaces: list)
  }

  /// The desktop for `screen` now, for the Space showing.
  @MainActor public static func source(for screen: NSScreen) -> Source { read(screen, at: locate(screen)).source }

  /// The desktop under a window at `place` on `screen`. On the Space showing, the settings file's choice is checked
  /// against `NSWorkspace` (which names the real picture and its placement), and what was found is kept for that Space
  /// (`SpaceMemo`). A window on another Space keeps that Space's desktop as last seen while the settings file still says
  /// the same for it: the file can hold an older or "default" entry newer than what shows (seen on a
  /// test machine), and a Space not showing can't be checked, so its newest entry is never trusted over what was seen.
  @MainActor public static func read(_ screen: NSScreen, at place: Where) -> Reading {
    #if DEW_E2E
    if let reading = readingForTests { return reading }   // a test's desktop (`showForTests`)
    #endif
    let store = loadStore(), mac = Mac.live
    let storeOnly = resolve(store: store, display: place.display, space: place.space, workspaceURL: nil, mac: mac)
    guard place.showing else {
      let options = place.display.flatMap { d in place.space.flatMap { s in placementByStore(store: store, display: d, space: s) } }
      let entry = entryStamp(store: store, display: place.display, space: place.space)
      let (source, placement, seen) = place.display.flatMap { d in place.space.map { s in
        memo.hidden(display: d, space: s, storeOnly: storeOnly, storePlacement: options, entry: entry)
      } } ?? (storeOnly, options, false)
      let setting = store.flatMap { s -> String? in
        guard case let .chosen(_, label) = choose(store: s, display: place.display, space: place.space) else { return nil }
        return label
      } ?? ""
      return Reading(source: source, placement: placement,
                     setting: setting + " (the window's Space, not showing" + (seen ? ", as last seen)" : ")"))
    }
    let named = NSWorkspace.shared.desktopImageURL(for: screen)
    let source = resolve(store: store, display: place.display, space: place.space, workspaceURL: named, mac: mac)
    let placement = Placement(NSWorkspace.shared.desktopImageOptions(for: screen) ?? [:])
    if let d = place.display, let s = place.space {
      memo.showing(display: d, space: s, source: source, storeOnly: storeOnly, placement: placement,
                   entry: entryStamp(store: store, display: d, space: s))
      memo.keep(display: d, spaces: place.spaces)
    }
    var setting = ""
    let drawsNamed: Bool
    switch source { case .file, .swatch: drawsNamed = true; default: drawsNamed = false }
    if drawsNamed, let shown = named?.standardizedFileURL, shown.path != stockPicture, mac.imageCount(shown) == 1 {
      setting = "named by the system"
    } else if let store, case let .chosen(_, label) = choose(store: store, display: place.display, space: place.space) {
      setting = label
    }
    return Reading(source: source, placement: placement, setting: setting)
  }

  /// What each Space's desktop was when it last showed (`read`), on the main thread.
  @MainActor static var memo = SpaceMemo()

  /// What each Space's desktop was the last time it showed, checked against `NSWorkspace` (pure, for tests). A Space not
  /// showing gets what was seen there while the settings file says the same for it as then (the same source from the
  /// same entry, options and all: `entryStamp`); else the file's choice, unless the file was out of step with what the
  /// display's showing Space really shows the last time it was checked (its entries can't be trusted for a Space not
  /// seen): live glass then, never a guess. So a placement changed for the same file (Fill → Fit) while the Space is
  /// hidden is the file's placement (Fill: `$null`) or unknown (live), never the layout seen before.
  struct SpaceMemo {
    struct Seen: Equatable {
      let source: Source
      let storeOnly: Source
      let placement: Placement?
      /// The settings entry it was read from (`entryStamp`).
      let entry: String?
    }
    private(set) var seen: [String: Seen] = [:]
    /// Displays whose showing Space's settings disagreed with what the system shows, at its last check.
    private(set) var behind: Set<String> = []

    /// Two readings name the same desktop (by what they draw, not how the file's URL is spelled).
    static func same(_ a: Source, _ b: Source) -> Bool { a.description == b.description }

    mutating func showing(display: String, space: String, source: Source, storeOnly: Source, placement: Placement?,
                          entry: String? = nil) {
      seen["\(display) \(space)"] = Seen(source: source, storeOnly: storeOnly, placement: placement, entry: entry)
      if Self.same(source, storeOnly) { behind.remove(display) } else { behind.insert(display) }
    }

    /// The desktop of `space` (not showing): what was seen there, the settings file's choice, or unreadable. `seen`:
    /// what was seen there.
    func hidden(display: String, space: String, storeOnly: Source, storePlacement: Placement?,
                entry: String? = nil) -> (Source, Placement?, Bool) {
      if let last = seen["\(display) \(space)"], Self.same(last.storeOnly, storeOnly), last.entry == entry {
        return (last.source, last.placement, true)
      }
      if behind.contains(display) { return (.unreadable("another Space, not seen yet; the settings were behind"), nil, false) }
      return (storeOnly, storePlacement, false)
    }

    /// Forgets the Spaces gone from `display`.
    mutating func keep(display: String, spaces: [String]) {
      let prefix = display + " "
      seen = seen.filter { !$0.key.hasPrefix(prefix) || spaces.contains(String($0.key.dropFirst(prefix.count))) }
    }
  }

  /// A Space's picture placement from the settings file alone: Fill Screen when its desktop entry sets no options
  /// (`$null`, what the test Mac draws as Fill); nil for any option set (its shape isn't read: never a guess).
  static func placementByStore(store: [String: Any]?, display: String, space: String) -> Placement? {
    guard let store, case let .chosen(part, _) = choose(store: store, display: display, space: space),
          let content = part["Content"] as? [String: Any] else { return nil }
    switch content["EncodedOptionValues"] {
    case nil: return .fill
    case let s as String where s == "$null": return .fill
    case let d as Data where d.isEmpty: return .fill
    default: return nil
    }
  }

  /// The settings entry a Space's desktop comes from, as a stamp: which setting won (`choose`), its options as written
  /// (placement, look) and its choices. Another stamp for the same source means the entry changed under it (a
  /// placement changed for the same file, or another entry now resolving to the same Aerial). Not its date: the
  /// wallpaper agent re-dates entries it didn't change. nil when no entry is chosen.
  static func entryStamp(store: [String: Any]?, display: String?, space: String?) -> String? {
    guard let store, case let .chosen(part, label) = choose(store: store, display: display, space: space) else { return nil }
    let content = part["Content"] as? [String: Any] ?? [:]
    let options: String
    switch content["EncodedOptionValues"] {
    case let data as Data: options = data.base64EncodedString()
    case let other?: options = "\(other)"
    case nil: options = "-"
    }
    let winner = label.split(separator: " ").first.map(String.init) ?? label
    let choices = strings(in: content["Choices"] ?? ([] as [Any]), under: nil).joined(separator: "|")
    return "\(winner) \(options) \(choices)"
  }

  /// The Mac's other look of a desktop: a light/dark picture's other image when the settings file's choice for the
  /// Space is what was read, else the same desktop (one that doesn't change with the look, or a file out of step: no
  /// guess); nil when the other look can't be drawn. Only to glaze ahead: what a window shows is always read
  /// again, so a wrong guess here costs a glaze, never a wrong picture.
  @MainActor public static func otherLook(_ reading: Reading, at place: Where) -> Reading? {
    if case .unreadable = reading.source { return nil }
    let store = loadStore(), mac = Mac.live
    let now = resolve(store: store, display: place.display, space: place.space, workspaceURL: nil, mac: mac)
    guard SpaceMemo.same(now, reading.source) else { return reading }
    let flipped = resolve(store: store, display: place.display, space: place.space, workspaceURL: nil,
                          mac: mac.with { $0.dark.toggle() })
    if case .unreadable = flipped { return nil }
    return Reading(source: flipped, placement: reading.placement, setting: reading.setting)
  }

  /// A time-of-day picture's next image (nil for any other desktop): glazed ahead, so the window swaps it in on time.
  public static func nextImage(_ source: Source, after date: Date = Date(),
                               dynamic: (URL) -> Dynamic? = { MaxGlassDesktop.facts($0).dynamic }) -> Source? {
    guard case let .image(url, index, _) = source, let when = nextChange(source, after: date, dynamic: dynamic),
          let info = dynamic(url), let (next, time) = timeImage(info, at: when), next != index else { return nil }
    return .image(url, index: next, look: time)
  }

  /// The settings file's size and date (what `loadStore` reads again on).
  public static func storeStamp() -> String {
    let attributes = try? FileManager.default.attributesOfItem(atPath: storeURL.path)
    return "\(attributes?[.size] ?? 0) \((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
  }

  /// How many other Spaces' desktops a window glazes ahead (the nearest first): a window can move there in one swipe.
  public static let aheadLimit = 3

  /// The desktops of `screen`'s other Spaces (`place`: where the window is), nearest Space first, for glazing ahead: the
  /// window's picture is then made before it moves there. Only drawable ones whose placement is known (`read`'s rules
  /// for a Space not showing), at most `aheadLimit` different desktops.
  @MainActor public static func otherSpaces(of screen: NSScreen, at place: Where) -> [(space: String, reading: Reading)] {
    guard place.display != nil else { return [] }
    let at = place.spaces.firstIndex(of: place.space ?? "") ?? 0
    let order = place.spaces.enumerated().filter { $0.element != place.space }
      .sorted { abs($0.offset - at) != abs($1.offset - at) ? abs($0.offset - at) < abs($1.offset - at) : $0.offset < $1.offset }
    var found: [(space: String, reading: Reading)] = []
    var desktops: Set<String> = []
    for (_, other) in order {
      var there = place
      there.space = other
      let reading = read(screen, at: there)
      if case .unreadable = reading.source { continue }
      if reading.source.placed, reading.placement == nil { continue }
      let desktop = "\(reading.source) \(reading.source.placed ? reading.placement?.description ?? "" : "")"
      if !desktops.contains(desktop) {
        guard desktops.count < aheadLimit else { continue }
        desktops.insert(desktop)
      }
      found.append((other, reading))
    }
    return found
  }

  /// The decision, from the settings file, the screen's display and Space ids and what `NSWorkspace` says; pure, for
  /// tests. Every setting that applies (one for every screen and Space, this Space on this screen, this Space, this
  /// screen, the system's) keeps the date it was made, and the newest is what the desktop shows: a color picked for
  /// the screen in 2025 shows over a Space's own color from 2024, which macOS keeps but no longer draws (on one
  /// Mac). Equal dates go to the most specific. "Newest wins" is read from that one Mac, not from Apple: so the pick is
  /// checked against `NSWorkspace`, which names the real file for a picture (and only the stock picture for a color
  /// or a system-drawn wallpaper), and any disagreement is unreadable. A setting shared with the screen saver
  /// ("linked", a guess at the test Mac's shape until its file is read) counts as the desktop's; one only for the
  /// screen saver doesn't count; a missing one is `$null`; anything else is unreadable.
  public static func resolve(store: [String: Any]?, display: String?, space: String?, workspaceURL: URL?,
                             fileExists: @escaping (String) -> Bool, imageCount: @escaping (URL) -> Int) -> Source {
    resolve(store: store, display: display, space: space, workspaceURL: workspaceURL,
            mac: Mac(fileExists: fileExists, imageCount: imageCount))
  }

  public static func resolve(store: [String: Any]?, display: String?, space: String?, workspaceURL: URL?, mac: Mac) -> Source {
    // The system names a real, still picture: that's what the desktop shows, whatever the settings file holds (macOS can
    // leave an older or "default" entry newer in it: seen on a test machine). The file is needed only when the
    // system names its stock stand-in (a color, a system-drawn wallpaper).
    if let named = workspaceURL?.standardizedFileURL, named.path != stockPicture, mac.imageCount(named) == 1 {
      // A shuffle also names a still picture: the one showing until its next change, which nothing tells Dew about
      // It stays live glass, as any rotating desktop.
      if let store, case let .unreadable(why) = pick(store: store, display: display, space: space, workspaceURL: nil, mac: mac),
         rotates(why) { return .unreadable(why) }
      return named.path.hasPrefix(solidColors + "/") ? .swatch(named) : .file(named)
    }
    let source = pick(store: store, display: display, space: space, workspaceURL: workspaceURL, mac: mac)
    // What the system says it shows: a real picture file, or nothing it names (the stock stand-in, or none).
    guard let shown = workspaceURL?.standardizedFileURL, shown.path != stockPicture else { return source }
    // A downloadable picture not on this Mac: macOS draws its default in its place, so only that default agrees.
    if notDownloaded(shown, mac: mac) {
      if case .unreadable = source { return source }
      return source == defaultAerial(mac) ? source : .unreadable("the system shows \(shown.lastPathComponent)")
    }
    switch source {
    case let .file(url) where url.standardizedFileURL.path != shown.path,
         let .image(url, _, _) where url.standardizedFileURL.path != shown.path:
      return .unreadable("the system shows \(shown.lastPathComponent)")
    case .swatch, .color:
      // A color shows as the stock stand-in or its own swatch, never as another picture.
      if !shown.path.hasPrefix(solidColors) { return .unreadable("the system shows \(shown.lastPathComponent)") }
      return source
    case .aerial:
      // An Aerial shows as the stock stand-in; a real picture named means the settings are behind.
      return .unreadable("the system shows \(shown.lastPathComponent)")
    default:
      return source
    }
  }

  private static func pick(store: [String: Any]?, display: String?, space: String?, workspaceURL: URL?, mac: Mac) -> Source {
    guard let store else {
      // No settings to read (another macOS's format): only a real, still picture file.
      if let url = workspaceURL, url.path != stockPicture, mac.imageCount(url) == 1 { return .file(url) }
      return .unreadable("no wallpaper settings")
    }
    let present: [String: Any]
    switch choose(store: store, display: display, space: space) {
    case let .chosen(part, _): present = part
    case let .none(why): return .unreadable(why)
    }
    guard let content = present["Content"] as? [String: Any],
          let choices = content["Choices"] as? [[String: Any]], let first = choices.first,
          let provider = first["Provider"] as? String else {
      return .unreadable("unknown entry \(present.keys.sorted().joined(separator: ","))")
    }
    // A rotating wallpaper changes by itself: no fixed picture is right for long.
    if choices.count != 1 { return .unreadable("several choices") }
    if let shuffle = content["Shuffle"], (shuffle as? String) != "$null" { return .unreadable("shuffle") }
    let config = plist(first["Configuration"]), options = plist(content["EncodedOptionValues"])
    // The options as set: nil when none are (`$null`, missing or empty), else what they hold ([:] for a shape it can't
    // read, which no look can be read from).
    let optionsSet: [String: Any]? = {
      switch content["EncodedOptionValues"] {
      case nil: return nil
      case let s as String where s == "$null": return nil
      case let d as Data where d.isEmpty: return nil
      default: return options
      }
    }()
    let files = first["Files"] as? [Any] ?? []
    switch provider {
    case "com.apple.wallpaper.choice.color":
      if let name = (config["systemColor"] as? [String: Any])?.keys.first {
        let path = "\(solidColors)/\(title(name)).png"
        return mac.fileExists(path) ? .swatch(URL(fileURLWithPath: path)) : .unreadable("color \(name)")
      }
      if let rgb = customColor(options) { return .color(red: rgb.0, green: rgb.1, blue: rgb.2) }
      return .unreadable("custom color")
    case "com.apple.wallpaper.choice.image":
      if files.count > 1 { return .unreadable("several pictures") }
      // The file is in the choice's files, or in its configuration's `url` (a stock picture set through System Events).
      guard let url = files.first.flatMap(fileURL) ?? config["url"].flatMap(fileURL)
              ?? workspaceURL.flatMap({ $0.path == stockPicture ? nil : $0 })
      else { return .unreadable("picture with no file") }
      // A downloadable macOS picture never downloaded: macOS draws its default desktop instead.
      if notDownloaded(url, mac: mac) {
        return defaultAerial(mac) ?? .unreadable("picture not downloaded \(url.lastPathComponent)")
      }
      let count = mac.imageCount(url)
      if count == 1 { return .file(url) }
      // A dynamic or light/dark picture holds several images that macOS picks between: the one it shows now.
      return dynamicImage(url, count: count, mode: appearanceMode(optionsSet), mac: mac)
    case "com.apple.wallpaper.choice.aerials":
      return aerial(choice: first, config: config, options: options, mac: mac) ?? .unreadable(provider)
    case "default":
      // macOS's own default desktop: an Aerial on macOS 27 (Golden Gate), named by the entry's `SystemWallpaperURL`
      // when there is one, else the system's own default Aerial.
      return aerial(choice: first, config: config, options: options, mac: mac) ?? defaultAerial(mac) ?? .unreadable("default")
    default:
      return .unreadable(provider)
    }
  }

  // MARK: Dynamic pictures

  /// The looks a dynamic picture can be set to (System Settings › Wallpaper's menu): `automatic` (light or dark with the
  /// Mac), `light`, `dark` (each one still image) or `dynamic` (through the day).
  static let looks = ["automatic", "light", "dark", "dynamic"]

  /// How a dynamic picture is set to show, from its options as set (`EncodedOptionValues`; nil: none set). None set:
  /// `primary`: macOS shows the file's primary image whatever the Mac's look (a test Mac, 2026-11-16: Sonoma.heic, no
  /// option, Dark: image 0, mean difference 0.26 of 255; image 1 57.2). Set: the one look word found under an
  /// `appearance` key, as a string or as the key of a Swift-encoded enum (`{automatic: {}}`, the shape the same file
  /// gives its colors: `systemColor: {electricBlue: {}}`), at any depth. Options with no such word, or two different
  /// ones, are `unknown`: never a guess.
  static func appearanceMode(_ options: [String: Any]?) -> String {
    guard let options else { return "primary" }
    var found: Set<String> = []
    func words(_ value: Any) {
      switch value {
      case let string as String: found.insert(string.lowercased())
      case let data as Data:
        if let nested = try? PropertyListSerialization.propertyList(from: data, format: nil) { words(nested) }
      case let dict as [String: Any]:
        for (k, v) in dict { found.insert(k.lowercased()); words(v) }
      case let array as [Any]: array.forEach(words)
      default: break
      }
    }
    func walk(_ value: Any) {
      switch value {
      case let data as Data:
        if let nested = try? PropertyListSerialization.propertyList(from: data, format: nil) { walk(nested) }
      case let dict as [String: Any]:
        for (k, v) in dict { if k.lowercased().contains("appearance") { words(v) } else { walk(v) } }
      case let array as [Any]: array.forEach(walk)
      default: break
      }
    }
    walk(options)
    let set = found.intersection(looks)
    return set.count == 1 ? set.first! : "unknown"
  }

  /// The image of `url` (`count` images) macOS shows now: by appearance, by time of day, or unreadable (the sun, a look
  /// it can't read, anything not proven).
  static func dynamicImage(_ url: URL, count: Int, mode: String, mac: Mac) -> Source {
    let name = url.lastPathComponent
    guard count > 1, let info = mac.dynamic(url) else { return .unreadable("dynamic picture \(name)") }
    func valid(_ i: Int?) -> Int? { i.flatMap { (0..<count).contains($0) ? $0 : nil } }
    switch mode {
    case "primary":
      // Proven only for a light/dark picture (no times, no sun): its primary image. Anything else: never a guess.
      let i = mac.primaryImage(url)
      guard info.times.isEmpty, !info.solar, (0..<count).contains(i) else {
        return .unreadable("dynamic picture \(name)" + (info.solar ? " follows the sun" : ""))
      }
      return .image(url, index: i, look: "as set")
    case "light": if let i = valid(info.light) { return .image(url, index: i, look: "light") }
    case "dark": if let i = valid(info.dark) { return .image(url, index: i, look: "dark") }
    case "automatic":
      // Light or dark with the Mac's look, whatever else the picture can do.
      if let i = valid(mac.dark ? info.dark : info.light) { return .image(url, index: i, look: mac.dark ? "dark" : "light") }
    case "dynamic":
      // Through the day: a picture that also follows the sun does so where Location Services are on, so its image
      // isn't the one for the clock: never a guess.
      if info.solar { return .unreadable("dynamic picture \(name) follows the sun") }
      if let (i, time) = timeImage(info, at: mac.now), let i = valid(i) { return .image(url, index: i, look: time) }
    default:
      return .unreadable("picture look unreadable \(name)")
    }
    return .unreadable("dynamic picture \(name)")
  }

  /// A time-of-day picture's image now: the last whose time has come (the day's last before the first), and that time.
  static func timeImage(_ info: Dynamic, at date: Date) -> (Int, String)? {
    guard !info.times.isEmpty, info.times.count == info.timeImages.count else { return nil }
    let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
    let day = (Double(parts.hour ?? 0) * 3600 + Double(parts.minute ?? 0) * 60 + Double(parts.second ?? 0)) / 86400
    let order = zip(info.times, info.timeImages).sorted { $0.0 < $1.0 }
    let now = order.last { $0.0 <= day } ?? order[order.count - 1]
    let minutes = Int((now.0 * 1440).rounded())
    return (now.1, String(format: "from %02d:%02d", minutes / 60 % 24, minutes % 60))
  }

  /// When a time-of-day picture next changes image (nil for any other desktop): the window draws again then.
  public static func nextChange(_ source: Source, after date: Date = Date(),
                                dynamic: (URL) -> Dynamic? = { MaxGlassDesktop.facts($0).dynamic }) -> Date? {
    guard case let .image(url, _, look) = source, look.hasPrefix("from "), let info = dynamic(url), !info.times.isEmpty
    else { return nil }
    let start = Calendar.current.startOfDay(for: date)
    let seconds = date.timeIntervalSince(start) / 86400
    let next = info.times.sorted().first { $0 > seconds + 1e-6 } ?? (info.times.min()! + 1)
    return start.addingTimeInterval(next * 86400 + 1)
  }

  /// A picture's `apple_desktop` metadata (`apr`, `h24`, `solar`: base64 property lists). nil when it has none.
  nonisolated public static func dynamic(_ url: URL) -> Dynamic? {
    CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(dynamic)
  }

  nonisolated private static func dynamic(_ source: CGImageSource) -> Dynamic? {
    guard let meta = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return nil }
    func tag(_ name: String) -> [String: Any]? {
      guard let value = CGImageMetadataCopyStringValueWithPath(meta, nil, "apple_desktop:\(name)" as CFString) as String?,
            let data = Data(base64Encoded: value) else { return nil }
      return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
    return dynamic(apr: tag("apr"), h24: tag("h24"), solar: tag("solar"))
  }

  /// The metadata's property lists read (tests): `apr` {l, d}; `h24` {ti: [{t, i}], ap: {l, d}}; `solar` {si, ap}.
  public static func dynamic(apr: [String: Any]?, h24: [String: Any]?, solar: [String: Any]?) -> Dynamic? {
    guard apr != nil || h24 != nil || solar != nil else { return nil }
    let ap = apr ?? (h24?["ap"] as? [String: Any]) ?? (solar?["ap"] as? [String: Any])
    var info = Dynamic(light: (ap?["l"] as? NSNumber)?.intValue, dark: (ap?["d"] as? NSNumber)?.intValue)
    for item in h24?["ti"] as? [[String: Any]] ?? [] {
      guard let t = (item["t"] as? NSNumber)?.doubleValue, let i = (item["i"] as? NSNumber)?.intValue else { continue }
      info.times.append(t); info.timeImages.append(i)
    }
    info.solar = solar != nil
    return info
  }

  // MARK: Aerials

  /// An Aerial choice's still: its video named by the entry (`SystemWallpaperURL`, any `.mov` URL) or by its asset id
  /// (`entries.json`), the pair's light or dark one for the Mac's appearance. nil when the entry names none (the caller
  /// says why); `unreadable` when it names one that isn't on this Mac.
  static func aerial(choice: [String: Any], config: [String: Any], options: [String: Any], mac: Mac) -> Source? {
    let everything: [String: Any] = ["choice": choice, "config": config, "options": options]
    let list = mac.aerials()
    // The video file it names, else the asset it names.
    var asset: Aerial?
    var video: String?
    for value in strings(in: everything, under: nil) {
      // A plain path (spaces and all, as macOS's own default video's), or a file URL.
      let path: String? = value.hasPrefix("/") ? value : URL(string: value).flatMap { $0.isFileURL ? $0.path : nil }
      if let path, (path as NSString).pathExtension.lowercased() == "mov" {
        video = path
        let id = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        asset = list.first { $0.id == id }
        break
      }
      if asset == nil, let found = list.first(where: { $0.id.caseInsensitiveCompare(value) == .orderedSame }) { asset = found }
    }
    // A light/dark Aerial pair ("macOS"), picked by its asset id or named by one of its videos: which of the two macOS
    // draws for a look, and whether it changes the named video with the look, isn't proven (a test Mac, 2026-11-16,
    // never downloaded the pair and kept drawing Golden Gate Sunset): live glass.
    if let chosen = asset, chosen.appearance != nil { return .unreadable("aerial follows light and dark \(chosen.name)") }
    if video == nil, let asset {
      video = aerialFolders.map { "\($0)/\(asset.id).mov" }.first(where: mac.fileExists)
      if video == nil { return .unreadable("aerial not downloaded \(asset.name)") }
    }
    guard let video else { return nil }
    guard mac.fileExists(video) else { return .unreadable("aerial not downloaded \(asset?.name ?? video)") }
    let url = URL(fileURLWithPath: video)
    return .aerial(url, name: asset?.name ?? url.deletingPathExtension().lastPathComponent)
  }

  /// The system's default Aerial (macOS 27): the stock picture points at `.default/DefaultAerial.heic`, and the video
  /// beside it is what a "default" desktop draws. On a test Mac (a bare "default" entry, light
  /// and dark alike) the bare desktop was its first frame: mean difference 0.22 of 255, 0 % of pixels off by more than
  /// 24 (the frame one second in: 4.69). The downloaded Golden Gate Sunset Aerial starts on the same frame.
  public static let defaultAerialVideo = "/System/Library/Wallpapers/.default/Golden Gate.mov"

  /// macOS 26's default Aerial, Tahoe Day (its wallpaper agent names this asset as the system default): no video sits
  /// beside the stock still there, so it's found by its asset id in the Aerial folders. Checked on a macOS 26 Mac
  /// (Dark): a screen showing the default was this video's first frame, mean difference 0.2 of 255.
  public static let tahoeDefaultAerial = "4C108785-A7BA-422E-9C79-B0129F1D5550"

  static func defaultAerial(_ mac: Mac) -> Source? {
    guard let target = mac.stockTarget, target.hasSuffix("DefaultAerial.heic") else { return nil }
    if mac.fileExists(defaultAerialVideo) { return .aerial(URL(fileURLWithPath: defaultAerialVideo), name: "Golden Gate") }
    guard mac.system == 26,
          let video = aerialFolders.map({ "\($0)/\(tahoeDefaultAerial).mov" }).first(where: mac.fileExists) else { return nil }
    let name = mac.aerials().first { $0.id == tahoeDefaultAerial }?.name ?? "Tahoe Day"
    return .aerial(URL(fileURLWithPath: video), name: name)
  }

  /// macOS's list of Aerials (`entries.json`), read again only when it changes.
  nonisolated(unsafe) private static var aerialCache: (stamp: String, list: [Aerial])?
  private static let aerialLock = NSLock()
  nonisolated(unsafe) private static var aerialTrimWork: DispatchWorkItem?
  nonisolated(unsafe) private static var aerialTrimGen: UInt64 = 0

  public static func loadAerials() -> [Aerial] {
    aerialLock.lock(); defer { aerialLock.unlock() }
    var stamp = ""
    for path in aerialManifests {
      let attributes = try? FileManager.default.attributesOfItem(atPath: path)
      stamp += "\(attributes?[.size] ?? 0) \((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0);"
    }
    if let aerialCache, aerialCache.stamp == stamp { return aerialCache.list }
    var list: [Aerial] = []
    for path in aerialManifests {
      guard let data = FileManager.default.contents(atPath: path) else { continue }
      list += aerials(json: data).filter { new in !list.contains { $0.id == new.id } }
    }
    aerialCache = (stamp, list)
    aerialTrimWork?.cancel()
    aerialTrimGen &+= 1
    let gen = aerialTrimGen
    let work = DispatchWorkItem {
      aerialLock.lock(); defer { aerialLock.unlock() }
      guard aerialTrimGen == gen else { return }
      aerialCache = nil
    }
    aerialTrimWork = work
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: work)
    return list
  }

  /// `entries.json`'s assets.
  public static func aerials(json: Data) -> [Aerial] {
    guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
          let assets = root["assets"] as? [[String: Any]] else { return [] }
    return assets.compactMap { a in
      guard let id = a["id"] as? String else { return nil }
      let name = a["accessibilityLabel"] as? String ?? id
      let variant = a["variant"] as? [String: Any]
      let categories = (a["categories"] as? [String] ?? []).joined(separator: ",")
      return Aerial(id: id, name: name, appearance: variant?["appearance"] as? String,
                    orientation: variant?["orientation"] as? String, group: "\(name)|\(categories)")
    }
  }

  /// Every string in a property list, depth first; with `under`, only those below a key containing it.
  static func strings(in value: Any, under key: String?) -> [String] {
    var found: [String] = []
    func walk(_ value: Any, _ inside: Bool) {
      switch value {
      case let string as String: if inside { found.append(string) }
      case let data as Data:
        if let nested = try? PropertyListSerialization.propertyList(from: data, format: nil) { walk(nested, inside) }
      case let dict as [String: Any]:
        for k in dict.keys.sorted() {
          walk(dict[k]!, inside || key.map { k.lowercased().contains($0) } ?? true)
        }
      case let array as [Any]: for item in array { walk(item, inside) }
      default: break
      }
    }
    walk(value, key == nil)
    return found
  }

  // MARK: The settings file

  private enum Choice {
    /// The desktop's part of the winning setting, and which setting it was (for the proof line).
    case chosen([String: Any], String)
    case none(String)
  }

  /// Which setting the desktop shows. Each one that's there, as the desktop's part of it; a shape it doesn't know makes
  /// the screen unreadable (never a guess). The system's default counts only when nothing else applies (a macOS update
  /// may re-date it). Among the rest, the newest; the most specific of equal dates. Dates on some but not all is
  /// unreadable, never a silent fall back to "most specific".
  private static func choose(store: [String: Any], display: String?, space: String?) -> Choice {
    let spaceEntry = space.flatMap { (store["Spaces"] as? [String: Any])?[$0] as? [String: Any] }
    let candidates: [(name: String, value: Any?)] = [
      ("AllSpacesAndDisplays", store["AllSpacesAndDisplays"]),
      ("Spaces/Displays", display.flatMap { (spaceEntry?["Displays"] as? [String: Any])?[$0] }),
      ("Spaces/Default", spaceEntry?["Default"]),
      ("Displays", display.flatMap { (store["Displays"] as? [String: Any])?[$0] }),
      ("SystemDefault", store["SystemDefault"]),
    ]
    var settings: [(name: String, set: Date?, part: [String: Any])] = []
    for (name, value) in candidates {
      guard let value, (value as? String) != "$null" else { continue }   // no setting at this level
      guard let entry = value as? [String: Any] else { return .none("unknown entry \(type(of: value))") }
      if let raw = entry["Desktop"] ?? entry["Linked"] {
        guard let part = raw as? [String: Any] else { return .none("unknown entry \(type(of: raw))") }
        settings.append((name, part["LastSet"] as? Date, part))
      } else if entry["Idle"] == nil {
        return .none("unknown entry \(entry.keys.sorted().joined(separator: ","))")
      }   // else the screen saver's alone
    }
    let contest = settings.count > 1 ? settings.filter { $0.name != "SystemDefault" } : settings
    guard !contest.isEmpty else { return .none("no desktop choice") }
    let dated = contest.filter { $0.set != nil }
    if !dated.isEmpty, dated.count != contest.count { return .none("setting dates missing") }
    let order = contest.enumerated().sorted { a, b in
      (a.element.set ?? .distantPast) != (b.element.set ?? .distantPast)
        ? (a.element.set ?? .distantPast) > (b.element.set ?? .distantPast) : a.offset < b.offset
    }.map(\.element)
    func label(_ s: (name: String, set: Date?, part: [String: Any])) -> String {
      s.name + (s.set.map { " " + $0.formatted(.iso8601.year().month().day()) } ?? "")
    }
    var setting = label(order[0]) + (dated.isEmpty ? " (no dates)" : "")
    if order.count > 1 { setting += " over " + label(order[1]) }
    return .chosen(order[0].part, setting)
  }

  /// The settings file, read again only when it changes (by size and date): it runs to hundreds of KB on a Mac with
  /// many Spaces (one seen: 328 KB), and a window redraws its backdrop on every appearance or screen change.
  nonisolated(unsafe) private static var storeCache: (stamp: String, store: [String: Any]?)?
  private static let storeLock = NSLock()
  nonisolated(unsafe) private static var storeTrimWork: DispatchWorkItem?
  nonisolated(unsafe) private static var storeTrimGen: UInt64 = 0

  nonisolated static func loadStore() -> [String: Any]? {
    storeLock.lock(); defer { storeLock.unlock() }
    let stamp = storeStamp()
    if let storeCache, storeCache.stamp == stamp { return storeCache.store }
    let store = (try? Data(contentsOf: storeURL))
      .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
    storeCache = (stamp, store)
    storeTrimWork?.cancel()
    storeTrimGen &+= 1
    let gen = storeTrimGen
    let work = DispatchWorkItem {
      storeLock.lock(); defer { storeLock.unlock() }
      guard storeTrimGen == gen else { return }
      storeCache = nil
    }
    storeTrimWork = work
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: work)
    return store
  }

  /// Warms the wallpaper settings plist, Aerial manifest JSON, and ImageIO stock-picture facts on a background thread
  /// during launch (overlapping `CefInitialize`), so `MaxGlassWallpaper.prewarm` hits warm caches on the main thread.
  nonisolated public static func prefetchForLaunch() {
    _ = loadStore()
    _ = loadAerials()
    _ = facts(URL(fileURLWithPath: stockPicture))
  }

  private static func plist(_ value: Any?) -> [String: Any] {
    guard let data = value as? Data, !data.isEmpty,
          let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [:] }
    return dict
  }

  /// `values.customColor.color._0.color.components`: red, green, blue (generic RGB).
  private static func customColor(_ options: [String: Any]) -> (Double, Double, Double)? {
    var node: Any? = options
    for key in ["values", "customColor", "color", "_0", "color"] { node = (node as? [String: Any])?[key] }
    guard let c = ((node as? [String: Any])?["components"] as? [NSNumber])?.map(\.doubleValue), c.count >= 3 else { return nil }
    return (c[0], c[1], c[2])
  }

  /// A picture choice's file: a URL string under `relative`, or the entry itself.
  private static func fileURL(_ file: Any) -> URL? {
    guard let string = (file as? [String: Any])?["relative"] as? String ?? file as? String,
          let url = URL(string: string) else { return nil }
    return url.isFileURL ? url : URL(fileURLWithPath: string)
  }

  /// "electricBlue" → "Electric Blue".
  public static func title(_ name: String) -> String {
    var words: [String] = []
    var word = ""
    for ch in name {
      if ch.isUppercase, !word.isEmpty { words.append(word); word = "" }
      word.append(ch)
    }
    if !word.isEmpty { words.append(word) }
    return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
  }

  // MARK: The Mac

  nonisolated static func imageCount(_ url: URL) -> Int { facts(url).count }

  /// A file's version: its size, inode and both dates (`stat`). The status-change date moves on any rewrite, even one
  /// that keeps the modification date (`cp -p`, a wallpaper app writing to the same path), and a file replaced whole
  /// has a new inode: a new version is never taken for the old one. nil when the file can't be read.
  public struct FileStamp: Hashable, Sendable {
    let size: Int64
    let inode: UInt64
    let modified: Int64
    let changed: Int64
  }

  nonisolated public static func stamp(_ url: URL) -> FileStamp? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    func ns(_ t: timespec) -> Int64 { Int64(t.tv_sec) * 1_000_000_000 + Int64(t.tv_nsec) }
    return FileStamp(size: Int64(info.st_size), inode: UInt64(info.st_ino), modified: ns(info.st_mtimespec),
                     changed: ns(info.st_ctimespec))
  }

  /// What a picture file says about itself (ImageIO): how many images, the primary one, the desktop metadata.
  public struct Facts: Sendable, Equatable {
    public var count: Int
    public var primary: Int
    public var dynamic: Dynamic?
  }

  /// `url`'s facts, read once per file version (`stamp`) and kept: a window's refresh asks for them up to five times
  /// (the resolver's image count, a dynamic picture's metadata three times, the primary image), and every window
  /// refreshes on every glaze landing, so each ask is one `stat`, not the file opened on the main thread.
  /// Any thread.
  nonisolated public static func facts(_ url: URL) -> Facts {
    guard let stamp = stamp(url) else { return Facts(count: 0, primary: 0, dynamic: nil) }
    let path = url.standardizedFileURL.path
    factsLock.lock()
    if let kept = factsCache[path], kept.stamp == stamp { factsLock.unlock(); return kept.facts }
    factsLock.unlock()
    let facts = readFacts(url)
    factsLock.lock()
    if factsCache.count >= 64 { factsCache.removeAll() }   // a handful of desktops in use: never grows
    factsCache[path] = (stamp, facts)
    factsReads += 1
    factsLock.unlock()
    return facts
  }

  nonisolated private static func readFacts(_ url: URL) -> Facts {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return Facts(count: 0, primary: 0, dynamic: nil) }
    return Facts(count: CGImageSourceGetCount(source), primary: CGImageSourceGetPrimaryImageIndex(source),
                 dynamic: dynamic(source))
  }

  nonisolated(unsafe) private static var factsCache: [String: (stamp: FileStamp, facts: Facts)] = [:]
  /// How many times a file's facts were read from the file (tests).
  nonisolated(unsafe) static var factsReads = 0
  private static let factsLock = NSLock()

  @MainActor static func displayUUID(_ screen: NSScreen) -> String? {
    guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
          let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
    return CFUUIDCreateString(nil, uuid) as String
  }

  /// The Space window `number` is on, among a display's Spaces (`entry`, from `displaySpaces`): nil when it's on none,
  /// on several (all Spaces) or SkyLight is missing, and then the Space showing decides. A window's Space can differ
  /// from the one showing: a window left on another Space keeps that Space's desktop under it.
  static func spaceOf(window number: Int, in entry: [String: Any]) -> String? {
    let handle = UnsafeMutableRawPointer(bitPattern: -2)   // RTLD_DEFAULT
    guard number > 0, let c = dlsym(handle, "CGSMainConnectionID"), let f = dlsym(handle, "CGSCopySpacesForWindows")
    else { return nil }
    let connection = unsafeBitCast(c, to: ConnectionFn.self)()
    let ids = unsafeBitCast(f, to: WindowSpacesFn.self)(connection, 0x7, [NSNumber(value: number)] as CFArray)?
      .takeRetainedValue() as? [NSNumber] ?? []
    guard ids.count == 1 else { return nil }
    let spaces = entry["Spaces"] as? [[String: Any]] ?? []
    let match = spaces.first { (($0["ManagedSpaceID"] ?? $0["id64"]) as? NSNumber)?.int64Value == ids[0].int64Value }
    return match?["uuid"] as? String
  }

  private typealias ConnectionFn = @convention(c) () -> Int32
  private typealias SpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
  private typealias WindowSpacesFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?

  /// SkyLight's list of Spaces, every display's entry: one WindowServer call. nil when SkyLight is missing.
  static func managedDisplaySpaces() -> [[String: Any]]? {
    let handle = UnsafeMutableRawPointer(bitPattern: -2)   // RTLD_DEFAULT
    guard let c = dlsym(handle, "CGSMainConnectionID"), let s = dlsym(handle, "CGSCopyManagedDisplaySpaces") else { return nil }
    return unsafeBitCast(s, to: SpacesFn.self)(unsafeBitCast(c, to: ConnectionFn.self)())?.takeRetainedValue()
      as? [[String: Any]]
  }

  /// `display`'s entry in `displays` (`managedDisplaySpaces`; the main display's, for a screen with no Spaces of its own).
  private static func displaySpaces(_ display: String, in displays: [[String: Any]]) -> [String: Any]? {
    displays.first { ($0["Display Identifier"] as? String) == display }
      ?? displays.first { ($0["Display Identifier"] as? String) == "Main" }
  }
}
