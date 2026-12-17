import AppKit

/// Dew's Dock tile while Dew is closed: the icon picked in Settings › General › Look.
///
/// The Dock loads this bundle (Contents/PlugIns, named by the app's `NSDockTilePlugIn`) into a helper process of its own
/// for a Dew kept in the Dock, once Dew has run on this Mac, and keeps it while the tile is there. A running Dew draws its
/// own tile (`AppIconController`); this takes over when it quits. It draws the pick as the running app does: the
/// alternate's Dark picture while the Mac is in Dark mode. For Dew's own icon it draws nothing, so the Dock shows the
/// bundle's icon, with the system's icon styles (Dark, Clear, Tinted).
///
/// It has none of the app's code and reads only the app's settings: the pick (`MachineSettings.appIconKey`, in the
/// app's own domain) and the pictures in the app's asset catalog (`AppIconChoice.image(dark:)`). It redraws when Dew
/// says the pick changed (`AppIconController.pickChangedName`) and when the Mac's mode changes.
@MainActor
@objc(DewDockTilePlugIn)
final class DewDockTilePlugIn: NSObject, NSDockTilePlugIn {
  private var tile: NSDockTile?
  private var observers: [NSObjectProtocol] = []
  private var appearanceObservation: NSKeyValueObservation?

  /// Dew.app, three folders up from Contents/PlugIns/DewDockTile.docktileplugin.
  private lazy var app: Bundle? = Bundle(url: Bundle(for: DewDockTilePlugIn.self).bundleURL
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())

  /// The Dock makes it on whatever thread it makes it: nothing here needs the main thread yet.
  nonisolated override init() {
    super.init()
  }

  /// The Dock's call, on whatever thread it makes it: the work is the main thread's, where AppKit's views live.
  nonisolated func setDockTile(_ dockTile: NSDockTile?) {
    nonisolated(unsafe) let dockTile = dockTile
    if Thread.isMainThread {
      MainActor.assumeIsolated { attach(dockTile) }
    } else {
      DispatchQueue.main.async { MainActor.assumeIsolated { self.attach(dockTile) } }
    }
  }

  private func attach(_ dockTile: NSDockTile?) {
    tile = dockTile
    let center = DistributedNotificationCenter.default()
    observers.forEach(center.removeObserver)
    observers = []
    appearanceObservation = nil
    guard dockTile != nil, let id = app?.bundleIdentifier else { return }
    // The Mac's mode reaches the Dock's helper as its own appearance, also where the system's notice doesn't.
    appearanceObservation = NSApp?.observe(\.effectiveAppearance) { [weak self] _, _ in
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.draw() } }
    }
    for name in ["\(id).appIconChanged", "AppleInterfaceThemeChangedNotification"] {
      observers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.draw() }
      })
    }
    draw()
  }

  private func draw() {
    guard let tile else { return }
    tile.contentView = pickView()
    tile.display()
  }

  /// The picked alternate's picture. For Dew's own (and a pick this build has no picture for): nil from macOS 26, so the
  /// Dock draws the bundle's icon with the system's icon styles; before 26 a tile with no view keeps its last picture,
  /// so the bundle's own icon is drawn here (there are no icon styles to keep there).
  private func pickView() -> NSView? {
    guard let app, let id = app.bundleIdentifier else { return nil }
    let pick = UserDefaults(suiteName: id)?.string(forKey: "appIcon") ?? "dew"
    if pick != "dew", let image = app.image(forResource: "appicon-\(pick)-\(macIsDark ? "dark" : "light")") {
      return imageView(image)
    }
    if #available(macOS 26, *) { return nil }
    // The bundle's own icon file, not Finder's picture of the bundle (which can be Dew's last pick until its next launch).
    let iconFile = app.object(forInfoDictionaryKey: "CFBundleIconFile") as? String ?? "AppIcon"
    return app.image(forResource: iconFile).map(imageView)
  }

  /// The Mac's Light or Dark mode, as `AppIconController` takes it: here the Dock helper's own appearance, which follows
  /// the Mac's wherever the Dock runs this (`AppleInterfaceStyle` is the fallback).
  private var macIsDark: Bool {
    if let app = NSApp { return app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
  }

  private func imageView(_ image: NSImage) -> NSView {
    let view = NSImageView(image: image)
    view.imageScaling = .scaleProportionallyUpOrDown
    return view
  }
}
