import Foundation

/// The test harness's launch switches: the E2E runner's (`--e2e…`) and the UI scenarios' (`--ui-…`). Product code asks
/// here, never the arguments themselves (`make lint`: no such switch outside Sources/DewApp/Testing and this file). In a
/// build without the harness (Release: no `DEW_E2E`) every member is a constant (false or nil), so the branches that ask
/// fold away and name nothing of it.
public enum TestLaunch {
#if DEW_E2E
  /// The harness is compiled in: the switches below are read.
  public static let isCompiled = true
  public static let arguments = ProcessInfo.processInfo.arguments

  /// An E2E run or a UI scenario: any `--e2e…` or `--ui-…` switch.
  public static func isAutomated(_ arguments: [String] = TestLaunch.arguments) -> Bool {
    arguments.contains { $0.hasPrefix("--e2e") || $0.hasPrefix("--ui-") }
  }

  /// Any `--e2e…` switch: a suite, background mode, a perf run.
  public static func isE2E(_ arguments: [String] = TestLaunch.arguments) -> Bool {
    arguments.contains { $0.hasPrefix("--e2e") }
  }

  /// An E2E suite or UI scenario. Background mode alone (`--e2e-background`, `--e2e-space=`) is not one: the release
  /// gate runs its test copies that way, with updates and What's new on.
  public static func runsSuite(_ arguments: [String] = TestLaunch.arguments) -> Bool {
    arguments.contains { arg in
      (arg.hasPrefix("--e2e") && arg != "--e2e-background" && !arg.hasPrefix("--e2e-space=")) || arg.hasPrefix("--ui-")
    }
  }

  /// A test run that lets agents in without asking (`LaunchOptions.letsAgentsInUnasked`): in a profile of its own
  /// (`ownProfile`), an E2E suite or UI scenario, or a dev copy launched with `--agent-permissions=off`
  /// (scripts/dev-app.sh). Never a launch on the default profile, and never by the bundle id.
  public static func letsAgentsIn(ownProfile: Bool, _ arguments: [String] = TestLaunch.arguments) -> Bool {
    ownProfile && (runsSuite(arguments) || value("agent-permissions", in: arguments) == "off")
  }

  /// `--<name>` exactly, e.g. `has("e2e")` for a bare `--e2e`.
  public static func has(_ name: String, in arguments: [String] = TestLaunch.arguments) -> Bool {
    arguments.contains("--" + name)
  }

  /// The value of the first `--<name>=<value>`; nil for an empty one, as `LaunchOptions.parse` reads it.
  public static func value(_ name: String, in arguments: [String] = TestLaunch.arguments) -> String? {
    let prefix = "--\(name)="
    return arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.flatMap { $0.isEmpty ? nil : $0 }
  }

  /// Background mode (`--e2e-background`): the run never activates Dew and keeps its windows off the person's desktop.
  public static let isBackground = has("e2e-background")
  /// The desktop background mode keeps every window on (`--e2e-space=<ManagedSpaceID>`).
  public static let backgroundSpace: UInt64? = value("e2e-space").flatMap { UInt64($0) }
  /// `--dev-space=<ManagedSpaceID>` (scripts/dev-app.sh): a dev copy's windows open on that desktop and stay there, and
  /// nothing else of background mode: not an automated run (`isAutomated` reads `--e2e…` and `--ui-…`), no private
  /// clipboard, no muted audio.
  public static let devSpace: UInt64? = value("dev-space").flatMap { UInt64($0) }
  /// Windows kept on a desktop of their own: background mode, or a dev copy's `--dev-space`. What assumes its windows
  /// move between Spaces (no pointer styles, no "show on every desktop" panels, no `.moveToActiveSpace`) asks this, not
  /// `isBackground`, which also means the rest of background mode.
  public static let keepsOwnDesktop = isBackground || devSpace != nil
  /// A perf run (`--e2e-frames=off`): no `.e2eFrame`s and no `.uiAnchor`s.
  public static let framesOff = has("e2e-frames=off")
  /// `--e2e-drm-routes=<host>,<host>`: fixture hosts added to the DRM list for this run (`DRMRouteMatcher`): any port,
  /// any path, http too. The WebKit routing E2E runs (`webkit-routing`) use the fixture server's `127.0.0.1` or `localhost`.
  public static let drmRouteHosts: [String] = value("e2e-drm-routes").map {
    $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  } ?? []
#else
  @inlinable public static var isCompiled: Bool { false }
  @inlinable public static var arguments: [String] { [] }
  @inlinable public static func isAutomated(_ arguments: [String] = []) -> Bool { false }
  @inlinable public static func isE2E(_ arguments: [String] = []) -> Bool { false }
  @inlinable public static func runsSuite(_ arguments: [String] = []) -> Bool { false }
  @inlinable public static func letsAgentsIn(ownProfile: Bool, _ arguments: [String] = []) -> Bool { false }
  @inlinable public static func has(_ name: String, in arguments: [String] = []) -> Bool { false }
  @inlinable public static func value(_ name: String, in arguments: [String] = []) -> String? { nil }
  @inlinable public static var isBackground: Bool { false }
  @inlinable public static var backgroundSpace: UInt64? { nil }
  @inlinable public static var devSpace: UInt64? { nil }
  @inlinable public static var keepsOwnDesktop: Bool { false }
  @inlinable public static var framesOff: Bool { false }
  @inlinable public static var drmRouteHosts: [String] { [] }
#endif

  /// The harness switches `LaunchOptions.parse` reads by name, without the leading `--`. A build without the harness
  /// still parses them, but `LaunchOptions` answers nil or false for them (`isCompiled`).
  public enum Parsed {
    /// `--e2e[=<suite>]`: the suite to run (`LaunchOptions.e2eSuite`).
    public static let suite = "e2e"
    /// `--e2e-output=<dir>`: where the run writes its results and markers (`LaunchOptions.e2eOutput`).
    public static let output = "e2e-output"
    /// `--engine-harness`: the bare engine window (`LaunchOptions.engineHarness`).
    public static let engineHarness = "engine-harness"
  }

  /// Whether `folder` (a launch's `--user-data-dir`) is a profile of its own: not one of `defaults`, the folders Dew
  /// keeps its data in when none is given (this copy's and the released app's), nor inside one. Compared after links
  /// resolve and without case, as the Mac's disk usually compares names: a default folder spelled another way isn't one
  /// of its own.
  public static func isProfileOfItsOwn(_ folder: URL, defaults: [URL]) -> Bool {
    func key(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() }
    let path = key(folder)
    return !defaults.map(key).contains { path == $0 || path.hasPrefix($0 + "/") }
  }
}

/// Which windows the harness holds back (invisible and click-through) until they're on the desktop it keeps them on
/// (`E2EBackground`): background mode's `--e2e-space`, or a dev copy's `--dev-space`.
public enum DesktopHold {
  /// The pop-up menu window level (`NSWindow.Level.popUpMenu`): menus and their submenus.
  public static let menuLevel = 101

  /// Background mode holds every window: nothing may show on the person's desktop. A dev copy holds a window only while
  /// the person is on another desktop (`active` isn't `desktop`): what opens as they use the copy (submenus, popovers,
  /// tooltips, panels) lands on its desktop anyway and shows at once. Nor does it hold a menu (`level` at `menuLevel` or
  /// above) while the copy is the active app (`appActive`): the person's own, from its menu bar, opens where they are.
  /// An agent's menu in a copy that isn't active (`dew ui click` on a `<select>`) stays held. A window on every desktop
  /// (`joinsAllSpaces`: Picture in Picture) is never on the dev desktop alone, so it's never held: it shows on every
  /// desktop, the person's too, as it's made to.
  public static func holds(devCopy: Bool, level: Int, joinsAllSpaces: Bool = false, desktop: UInt64, active: UInt64?,
                           appActive: Bool) -> Bool {
    guard devCopy else { return true }
    return !joinsAllSpaces && active != desktop && !(level >= menuLevel && appActive)
  }
}

/// The switches dev copies and the release gate's test copies launch with: in every build. Each says which bundle ids
/// honor it; the update ones only a copy with another id than the real app's (the gate's `…updatetest`, a dev copy).
public enum DevLaunch {
  public static let arguments = ProcessInfo.processInfo.arguments
  /// The real app's bundle id is running (`LaunchOptions.isProductionIdentity`).
  public static var isProductionIdentity: Bool { Bundle.main.bundleIdentifier == DewWire.productionBundleIdentifier }

  /// `--skip-onboarding`: no onboarding and no account gate (a dev copy, the gate's foreground copies). Another id only:
  /// the real app always shows its onboarding.
  public static func skipsOnboarding(_ arguments: [String] = DevLaunch.arguments,
                                     isProduction: Bool = DevLaunch.isProductionIdentity) -> Bool {
    !isProduction && arguments.contains("--skip-onboarding")
  }

  /// `--skip-intro`: no first-launch intro. Any id.
  public static func skipsIntro(_ arguments: [String] = DevLaunch.arguments) -> Bool {
    arguments.contains("--skip-intro")
  }

  /// `--no-activate` (scripts/dev-app.sh, an agent's dev instance): Dew never makes itself the active app. Any id.
  public static let noActivate = arguments.contains("--no-activate")
  /// `--ui-anchors=off`: no `.uiAnchor`s (Help's guides find nothing). Any id.
  public static let anchorsOff = arguments.contains("--ui-anchors=off")

  /// `--update-gate`: quit as soon as an update is ready or a check ends without one (`AppUpdater.gateMode`). Another id
  /// only.
  public static let updateGate = !isProductionIdentity && arguments.contains("--update-gate")
  /// `--update-check`: Check for updates at launch instead of the quiet check. Another id only.
  public static let updateCheck = !isProductionIdentity && arguments.contains("--update-check")
  /// `--update-newer-every=<seconds>`: how often the feed is read while an update waits for the restart. Another id only.
  public static let updateNewerEvery: Int? = {
    let prefix = "--update-newer-every="
    guard !isProductionIdentity, let arg = arguments.first(where: { $0.hasPrefix(prefix) }),
          let seconds = Int(arg.dropFirst(prefix.count)), seconds > 0 else { return nil }
    return seconds
  }()
}
