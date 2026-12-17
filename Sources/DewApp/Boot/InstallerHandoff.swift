import AppKit
import DewCore
import DiskArbitration

/// Dew opened from its installer: the mounted disk image (from its window, the Finder sidebar, Spotlight) or a copy macOS
/// runs from App Translocation. Sparkle can't update that copy, and it
/// opens the same data as the Dew in Applications. `InstallerLaunch.decide` says what happens:
/// - the same build in Applications: it opens, with this launch's links and files, and this copy quits. No prompt.
/// - a newer build there: "A newer Dew is in Applications", Open newer Dew or Use this one. When this copy can't open
///   the data (a newer Dew's engine or data format moved it on, `NewerEngineGuard`), the newer one opens without asking.
/// - an older build, or none: "Move Dew to Applications?", on every launch from there. Move copies this copy there
///   (replacing the older one), clears its quarantine and opens it; the disk image is ejected by the copy in
///   Applications.
/// - this copy is the one in Applications, translocated because its quarantine lacks the user-moved flag a Finder drag
///   and a Homebrew cask install set (put there by `ditto`, a script or the Finder's Duplicate): its quarantine is
///   cleared and it opens where it is, no prompt. A handoff to it would be translocated again, without end. When the
///   quarantine can't be cleared, it starts here, translocated.
///
/// Every copy it opens gets `--installer-opens=N`, how many opens in a row led to it. At the limit, a copy runs where
/// it is instead of opening another (`InstallerLaunch.withinOpenLimit`), so a loop nothing above foresaw still ends.
///
/// `checkBeforeStart` runs first thing in `main`, before the CEF read-ahead, the profile lock, `NewerEngineGuard` or
/// anything that opens the data folder, so a copy that hands off never touches it. Before a question it takes the
/// profile lock itself (`holdBeforeAsking`): a Dew opened while the question is up (the one in Applications, from the
/// Dock) then only brings the question forward, onto the desktop the person is on (`SecondCopy`). It lets go of the lock right before it opens another
/// copy, and keeps it for `main` when it starts here. The launch's own Apple Event (the
/// files or link it was opened with) is caught while the check runs: an alert shown before `NSApp.run()` would otherwise
/// swallow it. A copy that stays gets those back as launch URLs.
///
/// Only someone's own Dew, as `NewerEngineGuard` (`EngineDataMarker.guardApplies`): unattended runs and dev copies skip
/// it. `--installer-check=DIR` turns it on in a dev copy run from a disk image, with DIR standing in for Applications
/// (never the real one).
@MainActor
enum InstallerHandoff {
  /// `--installer-check=DIR`: on in a dev copy or test run, with DIR as the only Applications folder.
  static let forceSwitch = "installer-check"
  /// `--installer-opens=N`: this launch is the Nth copy the check opened in a row (`InstallerLaunch.withinOpenLimit`).
  static let opensSwitch = "installer-opens"
  /// Where earlier builds remembered a "Not now" (the build it was for). The move is offered on every launch now: removed.
  static let declinedMoveKey = "DewInstallerMoveDeclinedBuild"

  private struct Setup {
    /// Where Dew installs, in the order the decision prefers them.
    var applicationsFolders: [URL]
    var forced: Bool
  }

  private static func setup(_ options: LaunchOptions) -> Setup? {
    if let forced = options.passthroughSwitches[forceSwitch] {
      guard let folder = forced, !folder.isEmpty else {
        NSLog("Dew: --%@ needs a folder standing in for Applications (--%@=DIR): ignored", forceSwitch, forceSwitch)
        return nil
      }
      let url = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true)
      return Setup(applicationsFolders: [url], forced: true)
    }
    let automated = options.e2eSuite != nil || options.engineHarness || options.e2eOutput != nil
      || AppDelegate.isAutomatedRun
    guard EngineDataMarker.guardApplies(productionIdentity: LaunchOptions.isProductionIdentity, automated: automated,
                                        forced: false) else { return nil }
    let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
    return Setup(applicationsFolders: [URL(fileURLWithPath: "/Applications", isDirectory: true), home], forced: false)
  }

  // MARK: The launch from the installer

  /// Before anything else in `main`: returns when this copy starts here (with any files or link its launch was opened
  /// with added to `options.launchURLs`); exits when it handed off or moved.
  static func checkBeforeStart(_ options: inout LaunchOptions) {
    guard let setup = setup(options), let bundleID = Bundle.main.bundleIdentifier else { return }
    forced = setup.forced
    UserDefaults.standard.removeObject(forKey: declinedMoveKey)
    let app = Bundle.main.bundleURL
    let readOnly = (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
    guard InstallerLaunch.isInstallerCopy(appPath: app.path, onReadOnlyVolume: readOnly) else { return }

    let installed = installedCopies(in: setup.applicationsFolders, bundleID: bundleID, name: app.lastPathComponent)
    let build = AppVersion.build()
    // The bundle macOS translocated, as the installed copy reached through a symlink is listed when it's one of them.
    let original = AppLocation.originalPath(of: app).map { original in
      installed.first { resolved($0.path) == resolved(original) }?.path ?? original
    }
    let decided = InstallerLaunch.decide(
      appPath: app.path, onReadOnlyVolume: readOnly, bundleID: bundleID, build: build, installed: installed,
      moveDestination: moveDestination(setup, name: app.lastPathComponent)?.path, originalPath: original)
    // A newer copy is offered only while this one could open the data: reads the two markers (`NewerEngineGuard`), and
    // only for that question.
    let launch = options
    opensBefore = options.passthroughSwitches[opensSwitch].flatMap { $0 }.flatMap { Int($0) } ?? 0
    let outcome = InstallerLaunch.withinOpenLimit(
      InstallerLaunch.withoutChoice(decided) { !NewerEngineGuard.refusal(launch).refuses }, opensBefore: opensBefore)
    NSLog("Dew: opened from the installer (%@, build %ld, opened by %ld before it): %@", app.path, build ?? -1,
          opensBefore, String(describing: outcome))
    guard outcome != .runHere else { return }

    _ = DewApplication.shared  // Dew's own NSApplication, before anything (an alert, the event pump) makes AppKit's
    let events = LaunchEvents()
    // A copy that stays opens what its launch was opened with.
    defer {
      events.pump()
      let urls = events.finish()
      NSLog("Dew: starting from the installer, with %ld links and files from the launch", urls.count)
      options.launchURLs += urls
    }
    switch outcome {
    case .runHere:
      return
    case let .handOff(path, running):
      events.pump()
      open(URL(fileURLWithPath: path), running: running, urls: options.launchURLs + events.urls)
    case let .reopenInstalled(path):
      // The bundle itself, not a symlink to it: the quarantine LaunchServices reads is the bundle's.
      let installed = URL(fileURLWithPath: path).resolvingSymlinksInPath()
      let removal = clearQuarantine(installed)
      // Still quarantined, LaunchServices would translocate it again and this check would send it back here, forever.
      if let error = quarantineError(installed) {
        NSLog("Dew: %@ keeps its quarantine (%@; removing it: %@): starting here, from App Translocation", path, error,
              removal == 0 ? "done" : String(cString: strerror(removal)))
        return
      }
      NSLog("Dew: cleared the quarantine on %@, the copy macOS translocated: opening it there", path)
      events.pump()
      open(installed, running: false, urls: options.launchURLs + events.urls)
    case let .askNewer(path):
      holdBeforeAsking(options, events: events)
      guard askOpenNewer() else { return }
      events.pump()
      open(URL(fileURLWithPath: path), running: false, urls: options.launchURLs + events.urls)
    case let .offerMove(path, replacing):
      holdBeforeAsking(options, events: events)
      guard offerMove(replacing: replacing) else { return }
      let destination = URL(fileURLWithPath: path)
      do {
        try moveShowingProgress(to: destination, replacing: replacing)
      } catch {
        NSLog("Dew: couldn't move to %@: %@", path, String(describing: error))
        moveFailed(error)
        return
      }
      events.pump()
      open(destination, running: false, urls: options.launchURLs + events.urls)
    }
  }

  /// A forced check (`--installer-check`): the copy it opens gets this launch's switches, so it runs the check too.
  private static var forced = false

  /// This launch's `--installer-opens` (0 without one).
  private static var opensBefore = 0

  /// The data folder whose lock this copy took before its question (`holdBeforeAsking`).
  private static var heldFolder: URL?

  /// Before a question: takes the data folder's lock, so a Dew opened while the question is up shows it and quits instead
  /// of starting beside it. Held elsewhere: another Dew is open on this data, so this copy doesn't ask; it hands off to
  /// that one with this launch's files and link (`SecondCopy` when it can't) and quits. A lock that can't be taken at
  /// all isn't another copy: the question shows without it, as `main` runs without it.
  private static func holdBeforeAsking(_ options: LaunchOptions, events: LaunchEvents) {
    let folder = options.resolvedUserDataDirectory
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    switch ProfileLock.holdForLifetime(in: folder) {
    case .owned:
      heldFolder = folder
    case .unavailable(let code):
      NSLog("Dew: the profile lock couldn't be taken before the question (errno %d): asking without it", code)
    case .heldElsewhere(let pid):
      NSLog("Dew: this profile is open in Dew (pid %d): showing it instead of asking", pid ?? -1)
      if let pid, let owner = NSRunningApplication(processIdentifier: pid),
         owner.bundleIdentifier == Bundle.main.bundleIdentifier, let ownerURL = owner.bundleURL {
        events.pump()
        open(ownerURL, running: true, urls: options.launchURLs + events.urls)
      }
      SecondCopy.showOwnerAndQuit(ownerPID: pid)
    }
  }

  /// Opens the copy at `target` (brings it forward when it's `running`) with `urls` and quits. Returns only when macOS
  /// couldn't open it: this copy then starts here.
  private static func open(_ target: URL, running: Bool, urls: [URL]) {
    // The copy it opens takes the data folder's lock: one still held here would make it show this copy and quit.
    if let folder = heldFolder {
      ProfileLock.release(in: folder)
      heldFolder = nil
    }
    if running, let open = runningCopy(at: target) {
      NSApp.yieldActivation(to: open)
      if !TestLaunch.isBackground { open.activate(from: .current, options: [.activateAllWindows]) }
      if urls.isEmpty { exit(0) }
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = !TestLaunch.isBackground
    // Not open: a new instance at that path, so macOS can't take this copy (the same bundle id) for it. Open: the links
    // go to that copy, which LaunchServices knows by its path.
    configuration.createsNewApplicationInstance = !running
    let given = forced ? CommandLine.arguments.dropFirst().filter { $0.hasPrefix("--") } : []
    // How many opens in a row led to the copy it opens (`withinOpenLimit`); a forced check's own count is replaced.
    configuration.arguments = given.filter { !$0.hasPrefix("--\(opensSwitch)=") }
      + ["--\(opensSwitch)=\(opensBefore + 1)"]
    let done = Completion()
    if urls.isEmpty {
      NSWorkspace.shared.openApplication(at: target, configuration: configuration) { app, error in
        done.finish(error, pid: app?.processIdentifier)
      }
    } else {
      NSWorkspace.shared.open(urls, withApplicationAt: target, configuration: configuration) { app, error in
        done.finish(error, pid: app?.processIdentifier)
      }
    }
    // No answer yet is LaunchServices still opening it (macOS checking a large app, its "downloaded from the Internet"
    // question): this copy quits all the same. Starting here would take the data folder first, and the copy in
    // Applications would then only show this one. Only an open that failed starts this copy.
    let error = done.wait(seconds: 20)
    guard done.isFinished, let error else {
      NSLog("Dew: opened %@ (pid %d, %@) with %ld links and files; quitting", target.path, done.pid ?? -1,
            done.isFinished ? "answered" : "still opening", urls.count)
      exit(0)
    }
    NSLog("Dew: couldn't open %@: %@; starting here", target.path, String(describing: error))
  }

  // MARK: Prompts

  private static func prepareForAlert() {
    NSApp.setActivationPolicy(.regular)
    if !TestLaunch.isBackground { NSApp.activate(ignoringOtherApps: true) }
  }

  /// A window shown while this copy holds the data folder's lock (a question, the move's progress, its failure): brought
  /// forward while the person is on another desktop (a Dew opened from the Dock meanwhile, `SecondCopy`), it comes to
  /// that desktop. macOS doesn't switch desktops for an app whose only window is an alert.
  private static func showsOnActiveDesktop(_ window: NSWindow) {
    window.collectionBehavior.insert(.moveToActiveSpace)
  }

  /// True: open the newer copy.
  private static func askOpenNewer() -> Bool {
    prepareForAlert()
    return answer(newerAlert())
  }

  /// True: move.
  private static func offerMove(replacing: Bool) -> Bool {
    prepareForAlert()
    return answer(moveAlert(replacing: replacing))
  }

  /// True: the first button. A forced check in a build with the test harness takes `--installer-check-answer=first`
  /// or `=second` instead of a click (the live check on a test Mac, where nothing can click).
  private static func answer(_ alert: NSAlert) -> Bool {
#if DEW_E2E
    if forced, let given = TestLaunch.value("installer-check-answer") {
      NSLog("Dew: installer prompt \"%@\" answered %@", alert.messageText, given)
      return given == "first"
    }
#endif
    showsOnActiveDesktop(alert.window)
    return alert.runModal() == .alertFirstButtonReturn
  }

  /// The prompts as shown (`installer-prompts`, the E2E suite that captures them, builds them here too).
  static func newerAlert() -> NSAlert {
    let alert = NSAlert()
    alert.messageText = "A newer Dew is in Applications"
    alert.addButton(withTitle: "Open newer Dew")
    alert.addButton(withTitle: "Use this one")
    // Esc answers no (design rule K8: a dialog's Esc cancels); NSAlert gives it only to a button titled "Cancel".
    alert.buttons[1].keyEquivalent = "\u{1b}"
    return alert
  }

  static func moveAlert(replacing: Bool) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = "Move Dew to Applications?"
    alert.informativeText = "Dew can't receive updates from here."
      + (replacing ? " The move replaces the older Dew there." : "")
    alert.addButton(withTitle: "Move to Applications")
    alert.addButton(withTitle: "Not now")
    alert.buttons[1].keyEquivalent = "\u{1b}"  // Esc, as in `newerAlert`
    return alert
  }

  private static func moveFailed(_ error: Error) {
    prepareForAlert()
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Dew couldn't move to Applications"
    alert.informativeText = "\(error.localizedDescription) Dew opens from here this time."
    alert.addButton(withTitle: "OK")
    showsOnActiveDesktop(alert.window)
    alert.runModal()
  }

  // MARK: The move

  private static func moveShowingProgress(to destination: URL, replacing: Bool) throws {
    if replacing, runningCopy(at: destination) != nil {
      throw CocoaError(.fileWriteNoPermission, userInfo: [
        NSLocalizedDescriptionKey: "The Dew in Applications is open. Quit it, then open this one again.",
      ])
    }
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 56), styleMask: [.titled],
                        backing: .buffered, defer: false)
    panel.title = "Dew"
    let label = NSTextField(labelWithString: "Moving Dew to Applications…")
    // An unknown wait: the system's small spinner (design rule K26).
    let spinner = NSProgressIndicator()
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isIndeterminate = true
    spinner.startAnimation(nil)
    let stack = NSStackView(views: [spinner, label])
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = 8
    stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
    panel.contentView = stack
    panel.center()
    showsOnActiveDesktop(panel)
    panel.makeKeyAndOrderFront(nil)
    defer { panel.close() }
    let source = Bundle.main.bundleURL
    let done = Completion()
    DispatchQueue.global(qos: .userInitiated).async {
      do { try copyApp(from: source, to: destination, replacing: replacing); done.finish(nil) } catch { done.finish(error) }
    }
    if let error = done.wait(seconds: 600) { throw error }
  }

  /// Copies the app beside `destination` first, then swaps it in, so a copy that stops halfway never leaves a broken Dew
  /// in Applications: the older one goes to the Trash only once the new one is whole, and comes back if the swap fails.
  nonisolated private static func copyApp(from source: URL, to destination: URL, replacing: Bool) throws {
    let files = FileManager.default
    let folder = destination.deletingLastPathComponent()
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    let staging = folder.appendingPathComponent(".\(destination.lastPathComponent).\(getpid()).moving")
    try? files.removeItem(at: staging)
    do {
      try files.copyItem(at: source, to: staging)
      clearQuarantine(staging)
      var trashed: NSURL?
      if replacing, files.fileExists(atPath: destination.path) {
        try files.trashItem(at: destination, resultingItemURL: &trashed)
      }
      do {
        try files.moveItem(at: staging, to: destination)
      } catch {
        if let trashed = trashed as URL? { try? files.moveItem(at: trashed, to: destination) }
        throw error
      }
    } catch {
      try? files.removeItem(at: staging)
      throw error
    }
  }

  /// The copy came from a download: without its quarantine, macOS doesn't ask about it again when it opens from
  /// Applications, and doesn't translocate it (this copy already passed that check).
  /// Returns the bundle's own removal's errno (0: removed, or it had none).
  @discardableResult
  nonisolated private static func clearQuarantine(_ app: URL) -> Int32 {
    let removal = removexattr(app.path, quarantine, XATTR_NOFOLLOW) == 0 || errno == ENOATTR ? 0 : errno
    let items = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)
    while let item = items?.nextObject() as? URL { removexattr(item.path, quarantine, XATTR_NOFOLLOW) }
    return removal
  }

  nonisolated private static let quarantine = "com.apple.quarantine"

  /// Nil when the bundle has no quarantine (the attribute LaunchServices translocates by); else why it's still there
  /// or can't be read.
  nonisolated private static func quarantineError(_ app: URL) -> String? {
    if getxattr(app.path, quarantine, nil, 0, 0, XATTR_NOFOLLOW) >= 0 { return "still set" }
    let code = errno
    return code == ENOATTR ? nil : String(cString: strerror(code))
  }

  // MARK: What's installed

  /// The apps at `<folder>/<this app's name>` and the copies LaunchServices knows with this bundle id, in those folders
  /// (folder by folder, in order).
  private static func installedCopies(in folders: [URL], bundleID: String, name: String) -> [InstallerLaunch.Copy] {
    let registered = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID)
    var seen = Set<String>()
    var copies: [InstallerLaunch.Copy] = []
    for folder in folders {
      let folderPath = folder.standardizedFileURL.path
      let candidates = [folder.appendingPathComponent(name, isDirectory: true)]
        + registered.filter { $0.deletingLastPathComponent().standardizedFileURL.path == folderPath }
      for url in candidates {
        let path = url.standardizedFileURL.path
        guard !seen.contains(path), FileManager.default.fileExists(atPath: path) else { continue }
        seen.insert(path)
        // Read fresh: `Bundle(url:)` caches by path, and a copy there may have been replaced since.
        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        copies.append(InstallerLaunch.Copy(path: path, bundleID: info?["CFBundleIdentifier"] as? String,
                                           build: AppVersion.build(info: info), running: runningCopy(at: url) != nil))
      }
    }
    return copies
  }

  /// Where a move puts this copy when no older one is installed: `/Applications` when Dew can write there, else
  /// `~/Applications`.
  private static func moveDestination(_ setup: Setup, name: String) -> URL? {
    let files = FileManager.default
    for folder in setup.applicationsFolders {
      var isFolder: ObjCBool = false
      let exists = files.fileExists(atPath: folder.path, isDirectory: &isFolder)
      if exists ? (isFolder.boolValue && files.isWritableFile(atPath: folder.path)) : folder.path.hasPrefix(NSHomeDirectory()) {
        return folder.appendingPathComponent(name, isDirectory: true)
      }
    }
    return nil
  }

  private static func resolved(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
  }

  private static func runningCopy(at app: URL) -> NSRunningApplication? {
    let path = app.resolvingSymlinksInPath().standardizedFileURL.path
    return NSWorkspace.shared.runningApplications.first {
      $0.processIdentifier != getpid() && $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == path
    }
  }

  // MARK: Ejecting the installer

  /// A Dew running from Applications ejects Dew's installer images nothing runs from (`InstallerLaunch.ejectable`): after
  /// a handoff or a move (the copy on the image quits right after it opens this one), or a drag to Applications with
  /// the image still mounted. Off the launch's path: a few seconds in, then again whenever a copy of this app from a
  /// volume quits (one still quitting at the first check, or one that handed off to this Dew while it was open).
  static func ejectInstallerImagesLater(_ options: LaunchOptions) {
    guard let setup = setup(options), let bundleID = Bundle.main.bundleIdentifier else { return }
    let folder = Bundle.main.bundleURL.deletingLastPathComponent().standardizedFileURL.path
    guard setup.applicationsFolders.contains(where: { $0.standardizedFileURL.path == folder }) else { return }
    scheduleEject(bundleID: bundleID, after: 3)
    _ = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                          object: nil, queue: .main) { note in
      let quit = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      guard quit?.bundleIdentifier == bundleID, quit?.bundleURL?.path.hasPrefix("/Volumes/") == true else { return }
      MainActor.assumeIsolated { scheduleEject(bundleID: bundleID, after: 1) }
    }
  }

  /// `busyTries`: an eject the volume refuses as busy (a copy that quit a second ago still lets go of its files) runs
  /// the check again 3 seconds later, this many more times.
  private static func scheduleEject(bundleID: String, after delay: TimeInterval, busyTries: Int = 2) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
      // A copy that just quit can still be listed for a moment: it doesn't hold its volume.
      let running = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        .compactMap { $0.bundleURL?.standardizedFileURL.path }
      DispatchQueue.global(qos: .utility).async {
        for path in InstallerLaunch.ejectable(volumes: mountedVolumes(), bundleID: bundleID, runningAppPaths: running) {
          do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: path, isDirectory: true))
            NSLog("Dew: ejected the installer at %@", path)
          } catch {
            NSLog("Dew: couldn't eject the installer at %@: %@", path, String(describing: error))
            if busyTries > 0, (error as NSError).code == fBsyErr {
              DispatchQueue.main.async { scheduleEject(bundleID: bundleID, after: 3, busyTries: busyTries - 1) }
              return
            }
          }
        }
      }
    }
  }

  /// The read-only volumes under /Volumes, with whether each is a disk image and the apps at its top level. Writable
  /// volumes and network shares are never listed into.
  nonisolated private static func mountedVolumes() -> [InstallerLaunch.Volume] {
    let files = FileManager.default
    let urls = files.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsReadOnlyKey], options: [.skipHiddenVolumes])
    let session = DASessionCreate(kCFAllocatorDefault)
    return (urls ?? []).compactMap { url in
      guard url.path.hasPrefix("/Volumes/"),
            (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true else { return nil }
      var diskImage = false
      if let session, let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
         let description = DADiskCopyDescription(disk) as? [String: Any] {
        diskImage = (description[kDADiskDescriptionDeviceModelKey as String] as? String) == "Disk Image"
      }
      guard diskImage else { return InstallerLaunch.Volume(path: url.path, readOnly: true, diskImage: false, appBundleIDs: []) }
      let apps = ((try? files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.pathExtension == "app" }
        .compactMap { (NSDictionary(contentsOf: $0.appendingPathComponent("Contents/Info.plist"))?["CFBundleIdentifier"]) as? String }
      return InstallerLaunch.Volume(path: url.path, readOnly: true, diskImage: true, appBundleIDs: apps)
    }
  }
}

/// A file, link or launch of this copy (the Apple Event macOS sends at launch: open application, open documents or get
/// URL), caught while the installer check runs (and while the data guard's alert is up, `NewerEngineGuard.refuse`).
/// Before `NSApp.run()` AppKit has no handler for it yet, so a modal alert would swallow it; `finish` removes these
/// handlers and AppKit's own take over again.
@MainActor
final class LaunchEvents: NSObject {
  private(set) var urls: [URL] = []
  private var received = false
  private let started = Date()
  private static let events: [(AEEventClass, AEEventID)] = [
    (AEEventClass(kCoreEventClass), AEEventID(kAEOpenApplication)),
    (AEEventClass(kCoreEventClass), AEEventID(kAEOpenDocuments)),
    (AEEventClass(kInternetEventClass), AEEventID(kAEGetURL)),
  ]

  override init() {
    super.init()
    for (eventClass, eventID) in Self.events {
      NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handle(_:withReply:)),
                                                   forEventClass: eventClass, andEventID: eventID)
    }
  }

  @objc private func handle(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
    received = true
    guard let object = event.paramDescriptor(forKeyword: keyDirectObject) else { return }
    if event.eventID == AEEventID(kAEGetURL) {
      if let string = object.stringValue, let url = URL(string: string) { urls.append(url) }
    } else if event.eventID == AEEventID(kAEOpenDocuments) {
      let count = object.numberOfItems
      let items = count == 0 ? [object] : (1...count).compactMap { object.atIndex($0) }
      urls += items.compactMap(\.fileURLValue)
    }
  }

  /// Turns the event loop until the launch's own event has come (about 20 ms after the start), at most a second from
  /// the start.
  func pump() {
    let deadline = started.addingTimeInterval(1)
    while !received, Date() < deadline {
      if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default,
                                     dequeue: true) {
        NSApp.sendEvent(event)
      }
    }
  }

  /// Removes the handlers and returns what came.
  func finish() -> [URL] {
    for (eventClass, eventID) in Self.events {
      NSAppleEventManager.shared().removeEventHandler(forEventClass: eventClass, andEventID: eventID)
    }
    defer { urls = [] }
    return urls
  }
}

/// A completion from another queue, waited for on the main thread with its run loop turning (an alert's or a panel's
/// drawing, LaunchServices' answers).
private final class Completion: @unchecked Sendable {
  private let lock = NSLock()
  private var done = false
  private var error: Error?
  private var finishedPid: pid_t?
  /// Whether the answer came (`wait` gave up otherwise).
  var isFinished: Bool { lock.withLock { done } }
  /// The app LaunchServices opened or gave the links to.
  var pid: pid_t? { lock.withLock { finishedPid } }

  func finish(_ error: Error?, pid: pid_t? = nil) {
    lock.withLock { self.error = error; finishedPid = pid; done = true }
  }

  /// Nil when it finished without an error; the error, or a timeout.
  @MainActor func wait(seconds: TimeInterval) -> Error? {
    let deadline = Date().addingTimeInterval(seconds)
    while !lock.withLock({ done }), Date() < deadline {
      RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    return lock.withLock { done ? error : CocoaError(.userCancelled) }
  }
}
