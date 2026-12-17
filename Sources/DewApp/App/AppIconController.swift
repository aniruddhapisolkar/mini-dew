import AppKit
import CryptoKit
import DewCore
import Observation

/// The Dock's Dew icon: Dew's own (the bundle's `AppIcon.icon`, which follows Light and Dark
/// by itself) or one of the icon set's alternates, picked in Settings › General › Look. Kept per Mac.
///
/// Three places show it. A running Dew's Dock tile (`NSApp.applicationIconImage`). The Dock tile while Dew is closed:
/// the Dock tile plug-in (Sources/DewDockTile) reads the pick from these settings and redraws when Dew says it changed
/// (`pickChangedName`). Finder and Spotlight: the pick is put on Dew's own bundle, as Get Info does, when the bundle is
/// this person's to write (`AppIconBundleIcon`); an update brings a clean bundle and the next launch puts it back.
/// An alternate follows the Mac's Light or Dark mode as Dew's own does: its Dark picture while the Mac is dark (not
/// Dew's theme, which only colors Dew's windows), swapped when that changes. The Dew logo in Dew's own windows and
/// pages (`DewLogoImage`) shows the same pick, the same way.
@MainActor @Observable
final class AppIconController {
  static let shared = AppIconController()

  /// The icons (DewCore's, so `dew settings app-icon` and Dew Agent's cards know them); their pictures are the app's.
  typealias Choice = AppIconChoice

  /// In the Mac's settings (`MachineSettings.isMachineKey`).
  static let defaultsKey = MachineSettings.appIconKey
  /// Scenarios: the Mac's mode, whatever it is.
  static var macIsDarkOverride: Bool?
  static var macIsDark: Bool { macIsDarkOverride ?? (UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark") }

  /// Told to the Dock tile plug-in when the pick changes (a distributed notification, the plug-in's own name for it).
  static var pickChangedName: Notification.Name { Notification.Name("\(Bundle.main.bundleIdentifier ?? "").appIconChanged") }
  /// The bundle whose Finder picture follows the pick: Dew's own; a scenario's folder of its own.
  static var bundleURL = Bundle.main.bundleURL
  /// Whether the pick goes on the bundle for Finder: off in a test run, so a test's pick doesn't change the app under
  /// test, and in a launch on a profile of its own (`--user-data-dir`: dev copies, which tooling copies and signs
  /// again, and codesign takes no picture on a bundle). A scenario turns it on with `bundleURL` its own.
  var writesBundleIcon = true

  private(set) var choice: Choice = .dew
  /// The Mac's mode as last applied (`macIsDark`), for the logo's Light or Dark.
  private(set) var macDark = false
  @ObservationIgnored private var defaults: UserDefaults?
  @ObservationIgnored private var appearanceObserver: NSObjectProtocol?
  /// The bundle's picture is decided and changed here, one change at a time, in order: each sees what the one before
  /// did (`bundleIconRecord`), however quickly the picks come.
  @ObservationIgnored private let bundleIconQueue = DispatchQueue(label: "AppIconController.bundleIcon", qos: .utility)
  /// What Dew put on each bundle (`AppIconBundleIcon.Remembered`, by path): the queue's, kept in the Mac's settings.
  @ObservationIgnored private let bundleIconRecord = BundleIconRecord()

  private init() { macDark = Self.macIsDark }

  /// At launch: the Mac's stored pick on the Dock, and from then on follows the Mac's Light or Dark mode. The in-app logo
  /// takes the pick at once (it can be in the window's first picture); the Dock's picture and the mode watch go through
  /// `dockLater` (at a launch, after the first frame: `LaunchAfterShow.service`).
  func start(defaults: UserDefaults, dockLater: @MainActor (@escaping () -> Void) -> Void = { $0() }) {
    self.defaults = defaults
    let record = bundleIconRecord, stored = defaults.dictionary(forKey: MachineSettings.appIconOnBundleKey) as? [String: String] ?? [:]
    bundleIconQueue.async { record.byPath = stored }
    choice = defaults.string(forKey: Self.defaultsKey).flatMap(Choice.init) ?? .dew
    macDark = Self.macIsDark
    DewImage.logoChoice = choice.rawValue
    tellDockTile()
    dockLater { [weak self] in
      guard let self else { return }
      if appearanceObserver == nil {
        appearanceObserver = DistributedNotificationCenter.default().addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
                                                                                 object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.apply() }
        }
      }
      apply()
    }
  }

  /// Whether the Dock has the pick and follows the Mac's mode (E2E: after the launch's first frame).
  var followsMacMode: Bool { appearanceObserver != nil }

  func select(_ choice: Choice) {
    self.choice = choice
    defaults?.set(choice.rawValue, forKey: Self.defaultsKey)
    tellDockTile()
    apply()
  }

  /// The Dock tile plug-in reads the pick from the app's own domain: the Mac's settings in a normal launch. A launch on a
  /// profile of its own (`--user-data-dir`: dev copies) keeps them elsewhere, so the pick is copied there for it. Written
  /// through before the plug-in is told, since it reads from its own process.
  private func tellDockTile() {
    if let defaults, defaults !== UserDefaults.standard {
      UserDefaults.standard.set(choice.rawValue, forKey: Self.defaultsKey)
    }
    UserDefaults.standard.synchronize()
    DistributedNotificationCenter.default().postNotificationName(Self.pickChangedName, object: nil, userInfo: nil,
                                                                 deliverImmediately: true)
  }

  /// Puts the pick on the Dock (nil gives the Dock the bundle's icon back), on the logo and on the bundle for Finder.
  func apply() {
    macDark = Self.macIsDark
    DewImage.logoChoice = choice.rawValue
    NSApp.applicationIconImage = choice == .dew ? nil : choice.image(dark: Self.macIsDark)
    applyBundleIcon()
  }

  /// Finder's and Spotlight's picture: puts the pick on the bundle, or takes Dew's off it (`AppIconBundleIcon`), on
  /// `bundleIconQueue` (it writes the picture's file into the bundle). Remembered, with the written file's fingerprint,
  /// once done.
  private func applyBundleIcon() {
    guard writesBundleIcon else { return }
    let url = Self.bundleURL, want = AppIconBundleIcon.name(choice, dark: macDark)
    let image = choice == .dew ? nil : choice.image(dark: macDark), record = bundleIconRecord
    bundleIconQueue.async { [weak self] in
      let fingerprint = Self.pictureFingerprint(url), before = record.byPath
      let (remembered, tidied) = AppIconBundleIcon.remembered(at: url.path, fingerprint: fingerprint, in: before,
                                                              exists: { FileManager.default.fileExists(atPath: $0) })
      record.byPath = tidied
      let step = AppIconBundleIcon.step(want: want, remembered: remembered?.name,
                                        picture: AppIconBundleIcon.picture(fingerprint: fingerprint, remembered: remembered),
                                        writable: Self.isOwnedAndWritable(url))
      switch step {
      case .none: if tidied == before { return }
      case .forget: record.byPath[url.path] = nil
      case .set(let name):
        guard let image, NSWorkspace.shared.setIcon(image, forFile: url.path, options: []),
              let fingerprint = Self.pictureFingerprint(url) else { return }
        record.byPath[url.path] = AppIconBundleIcon.Remembered(name: name, fingerprint: fingerprint).stored
      case .clear:
        guard NSWorkspace.shared.setIcon(nil, forFile: url.path, options: []) else { return }
        record.byPath[url.path] = nil
      }
      let byPath = record.byPath
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.defaults?.set(byPath, forKey: MachineSettings.appIconOnBundleKey) } }
    }
  }

  /// Runs `done` on the main thread once every change to the bundle's picture asked for so far is made and kept.
  func whenBundleIconSettled(_ done: @escaping @MainActor @Sendable () -> Void) {
    bundleIconQueue.async { DispatchQueue.main.async { MainActor.assumeIsolated { done() } } }
  }

  /// The bundle's picture (its `Icon\r` file, the picture in its resource fork) as a fingerprint, nil when it has none.
  nonisolated static func pictureFingerprint(_ url: URL) -> String? {
    let path = url.appendingPathComponent("Icon\r").path
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    let size = getxattr(path, "com.apple.ResourceFork", nil, 0, 0, 0)
    var bytes = [UInt8](repeating: 0, count: max(size, 0))
    if size > 0 { _ = getxattr(path, "com.apple.ResourceFork", &bytes, size, 0, 0) }
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }

  /// This person's bundle, which they can write: not one another account or an installer put there for everyone.
  nonisolated static func isOwnedAndWritable(_ url: URL) -> Bool {
    guard let owner = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.ownerAccountID] as? NSNumber
    else { return false }
    return owner.uint32Value == getuid() && FileManager.default.isWritableFile(atPath: url.path)
  }

  /// Settings' App icon cards.
  var choices: AppIconChoices {
    AppIconChoices(options: Choice.allCases.map { c in
      AppIconChoices.Option(id: c.rawValue, title: c.title, detail: c.detail, light: c.image(dark: false), dark: c.image(dark: true))
    }, selected: { [weak self] in self?.choice.rawValue ?? Choice.dew.rawValue },
       select: { [weak self] id in if let choice = Choice(rawValue: id) { self?.select(choice) } })
  }
}

/// `AppIconController.bundleIconRecord`: read and written only on `bundleIconQueue`.
private final class BundleIconRecord: @unchecked Sendable {
  var byPath: [String: String] = [:]
}

extension AppIconChoice {
  /// Its Dock picture: the icon's 1024 grid (art, margin and shadow) at 512 px, in `App icons` in the asset catalog.
  func image(dark: Bool) -> NSImage? { NSImage(named: "appicon-\(rawValue)-\(dark ? "dark" : "light")") }
}
