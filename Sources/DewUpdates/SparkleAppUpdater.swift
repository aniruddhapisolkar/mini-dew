import AppKit
import DewCore
import os
import Security
import ServiceManagement
import Sparkle

/// Automatic updates (Sparkle 2), housed inside the lazily loaded `DewUpdates.framework`.
/// Checks at every launch and every hour, downloads quietly, installs when the app quits, and reports a downloaded
/// update once (`onUpdateReady`) so the app can offer "Restart" right away.
@MainActor
final class SparkleAppUpdater: NSObject, AppUpdaterDriver {
  private static let log = Logger(subsystem: "com.dewbrowser.macos", category: "updates")

  /// The release gate's test copies (`--update-gate`; never honored by the real app's bundle id): quit as soon as an
  /// update is ready (it installs on quit) or a check ends without one, so the gate drives them without Apple Events.
  private static let gateMode = DevLaunch.updateGate

  /// Test copies only (`--update-check`): Check for updates at launch instead of the quiet check, to see its modals
  /// without clicking.
  private static let checkAtLaunch = DevLaunch.updateCheck

  /// How often the feed is read while an update waits for the restart (`watchForNewer`): hourly, like Sparkle's checks.
  /// Test copies take `--update-newer-every=<seconds>`, to see a newer build replace the ready one without waiting.
  private static let newerInterval: Duration = .seconds(DevLaunch.updateNewerEvery ?? 60 * 60)

  private var updater: SPUUpdater?
  /// Check for updates' answer is in the card: bring it into sight (`AppUpdaterDriver.revealCard`).
  var revealCard: () -> Void = {}
  private var installNow: (() -> Void)?
  /// Sparkle's way to send the quit again after Restart's was canceled (`showInstallingUpdate`).
  private var retryQuit: (() -> Void)?
  /// Watches the installer of an update prepared before this launch (`watchPreparedInstaller`).
  private var installerWatch: Task<Void, Never>?
  /// Builds of prepared updates dismissed although their installer's job was never seen (`watchPreparedInstaller`).
  private var dismissedUnseenBuilds: Set<String> = []
  /// The downloaded update waiting for a restart ("0.0.4"), if any.
  private(set) var readyVersion: String?
  /// Its build (`CFBundleVersion`), compared with the feed's newest (`replacedByNewer`).
  private var readyBuild: Int?
  /// Ends the session of an update prepared before this launch (`showUpdateFound` at the installing stage).
  private var dismissPrepared: (() -> Void)?
  /// Reads the feed every hour while an update waits (`watchForNewer`).
  private var newerWatch: Task<Void, Never>?
  /// The feed is being read (`replacedByNewer`).
  private var lookingForNewer = false
  /// Restart or Check for updates chosen while an update waits: answered once the feed has been read, including a read
  /// that was already under way (the hourly one), so no tap is lost.
  private typealias Asked = ReadyUpdateFlow.Asked
  private var asked: Asked?
  /// The card's answers to Restart and Check for updates: its state, and whether to restart once a newer build is ready.
  private var flow = ReadyUpdateFlow()
  /// The version the card was shown for while a newer build replacing it downloads (`ReadyUpdateFlow.keepsCard`).
  private var keptCardVersion: String?
  /// Takes the card back to Restart when the quit it sent didn't come (`ReadyUpdateFlow.quitDidNotCome`).
  private var quitWatch: Task<Void, Never>?
  /// How long after the quit was sent the card offers Restart again, with Dew still here.
  private static let quitGrace: Duration = .seconds(15)
  /// Called once per downloaded update with its version (the Update ready card under the pages, `UpdateReadyCard`).
  var onUpdateReady: ((String) -> Void)?
  /// The ready update can't be installed any more (its installer stopped): take back its Restart offer.
  var onUpdateLost: (() -> Void)?
  var onCardState: ((UpdateCardState) -> Void)?
  var cardState: UpdateCardState { flow.card }
  var cardVersion: String? { readyVersion ?? keptCardVersion }
  /// The app is about to be quit and reopened by the update (Restart on the card): the next launch isn't
  /// the person coming back (Tips' tour doesn't count it).
  var onRestartToUpdate: (() -> Void)?
  /// Someone chose Check for updates and waits for the answer: it comes in the card.
  private var userWaiting = false
  /// The update Sparkle found and is downloading or preparing (it can't start another check meanwhile).
  private var pendingItem: SUAppcastItem?
  private var retry = UpdateRetry()
  private var retryTask: Task<Void, Never>?
  private var wakeObserver: (any NSObjectProtocol)?
  /// The next retry is a check someone started (`retryNow`): Restart or Check for updates replaced the ready update
  /// with a build the feed read found while ignoring phasing, as Sparkle's own checks someone starts do.
  private var nextCheckUserInitiated = false
  /// Nightly updates changed while Sparkle was busy: read the other feed once its session ends (`nightlyChanged`).
  private var feedChanged = false
  /// Nightly updates was switched while the feed was being read: read the newly chosen feed once that read ends.
  private var rereadFeed = false
  private var nightlyObserver: (any NSObjectProtocol)?
  /// The floor a "no way up" was last noted for this launch (`didFinishLoading`), so hourly checks note it once.
  private var noWayUpNoted: Int?

  func start() {
    // Stored before Sparkle's first check of the launch (on for a new install).
    if NightlyUpdates.isAvailable() { NightlyUpdates.isOn() }
    let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
    do {
      try updater.start()
      self.updater = updater
      Self.log.notice("updates on: \(updater.feedURL?.absoluteString ?? "?", privacy: .public)")
      nightlyObserver = NotificationCenter.default.addObserver(forName: NightlyUpdates.didChange, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.nightlyChanged() }
      }
      if Self.checkAtLaunch {
        checkForUpdates()
      } else if updater.automaticallyChecksForUpdates {
        // Every launch checks, not only when the hourly interval has passed (Sparkle: right after start, and only with
        // automatic checks on).
        updater.checkForUpdatesInBackground()
      }
    } catch {
      Self.log.error("updater didn't start: \(String(describing: error), privacy: .public)")
    }
  }

  /// Check for Updates…: answered in the card, brought into sight: "Checking…", then the downloaded update's Restart
  /// offer, the download under way, "You're up to date" or "Couldn't check".
  func checkForUpdates() {
    flow.checkAsked()
    publishCard()
    revealCard()
    if readyVersion != nil {
      if asked == nil { asked = .check }
      if !lookingForNewer { Task { await replacedByNewer(timeout: .seconds(10)) } }
      return
    }
    userWaiting = true
    if let pendingItem { flow.found(pendingItem.displayVersionString); publishCard(); return }
    guard let updater else {
      userWaiting = false
      _ = flow.cycleEnded(.failed, currentVersion: Self.currentVersion)
      publishCard()
      return
    }
    // While a quiet check is still reading the feed Sparkle ignores this; that check's end answers instead.
    updater.checkForUpdates()
  }

  private static var currentVersion: String {
    AppVersion.value("CFBundleShortVersionString", in: Bundle.main.infoDictionary) ?? ""
  }

  /// Installs the downloaded update and relaunches. A newer build in the feed replaces it first.
  func restartToUpdate() {
    guard installNow != nil else { return }
    // The quit was sent and the app didn't quit: send it again.
    if retryQuit != nil { installNow?(); return }
    asked = .restart
    flow.restartAsked()
    publishCard()
    if !lookingForNewer { Task { await replacedByNewer(timeout: .seconds(5)) } }
  }

  /// Try again on the card: "Couldn't download" downloads again (a check someone started; the restart once it's ready
  /// if it was for one), "Couldn't check" checks again.
  func tryAgain() {
    switch flow.tryAgain() {
    case .none:
      return
    case .download:
      publishCard()
      Self.log.notice("try again: downloading the newer build")
      userWaiting = true
      nextCheckUserInitiated = true
      retryNow()
    case .check:
      checkForUpdates()
    }
  }

  func answerSeen() {
    let was = flow.card
    flow.answerSeen()
    guard flow.card != was else { return }
    // Nothing ready behind it (Check for updates' download replaced the ready one and failed): the card goes, rather than
    // offering a Restart with no installer.
    if readyVersion == nil && !flow.keepsCard { dropCard() } else { publishCard() }
  }

  private func publishCard() { onCardState?(flow.card) }

  // MARK: Ready

  /// `prepared`: Sparkle had it downloaded before this check (`showUpdateFound` at the installing stage).
  private func ready(_ item: SUAppcastItem?, prepared: Bool = false, install: @escaping () -> Void) {
    var lastAttempt: ContinuousClock.Instant?
    installNow = { [weak self] in
      let now = ContinuousClock.now
      if let lastAttempt, now - lastAttempt < .seconds(3) { return }
      lastAttempt = now
      self?.quitSent()
      self?.stopWatchingInstaller()
      self?.newerWatch?.cancel()
      self?.newerWatch = nil
      self?.onRestartToUpdate?()
      if let retryQuit = self?.retryQuit {
        Self.log.notice("restart to update: sending the quit again")
        retryQuit()
      } else {
        install()
      }
    }
    retryQuit = nil
    let version = item?.displayVersionString ?? ""
    let isNew = cardVersion != version
    readyVersion = version
    keptCardVersion = nil
    readyBuild = item.flatMap { Int($0.versionString) }
    if !prepared { dismissPrepared = nil }
    pendingItem = nil
    retry.succeeded()
    cancelRetry()
    Self.log.notice("update \(version, privacy: .public) (\(item?.versionString ?? "?", privacy: .public)) ready")
    if isNew { onUpdateReady?(version) }
    let restart = flow.ready()
    publishCard()
    let asked = userWaiting
    userWaiting = false
    if Self.gateMode { DispatchQueue.main.async { NSApp.terminate(nil) }; return }
    if restart {
      Self.log.notice("restart to update: the newer build is ready")
      installNow?()
      return
    }
    // A download someone waited for: the card, Update ready, in sight.
    if asked { revealCard() }
    watchForNewer(checkNow: prepared || feedChanged)
    feedChanged = false
  }

  /// `keepCard`: a newer build replaces it for Restart, and the card stays to show that one downloading.
  private func forgetReady(keepCard: Bool = false) {
    Self.log.notice("update \(self.readyVersion ?? "", privacy: .public) no longer ready\(keepCard ? " (the card stays)" : "", privacy: .public)")
    let version = readyVersion
    readyVersion = nil
    readyBuild = nil
    installNow = nil
    retryQuit = nil
    dismissPrepared = nil
    newerWatch?.cancel()
    newerWatch = nil
    quitWatch?.cancel()
    quitWatch = nil
    stopWatchingInstaller()
    if keepCard {
      keptCardVersion = version
      return
    }
    dropCard()
  }

  /// The card goes: no update is ready, and none it shows is downloading.
  private func dropCard() {
    keptCardVersion = nil
    flow.forgotten()
    publishCard()
    onUpdateLost?()
  }

  /// The quit was sent: the card says it's restarting, and offers Restart again if Dew is still here a while later.
  private func quitSent() {
    flow.quitSent()
    publishCard()
    quitWatch?.cancel()
    quitWatch = Task { [weak self] in
      try? await Task.sleep(for: Self.quitGrace)
      guard !Task.isCancelled, let self else { return }
      Self.log.notice("restart to update: still here \(Self.quitGrace.components.seconds) s after the quit")
      self.flow.quitDidNotCome()
      self.publishCard()
    }
  }

  private func watchPreparedInstaller(build: String, dismiss: @escaping () -> Void) {
    stopWatchingInstaller()
    let bundleID = Bundle.main.bundleIdentifier ?? ""
    installerWatch = Task { [weak self] in
      var seenRunning = false
      var missing = 0
      while !Task.isCancelled {
        if Self.installerRunning(bundleID: bundleID) {
          if !seenRunning { Self.log.notice("watching the prepared update's installer") }
          seenRunning = true
          missing = 0
        } else {
          missing += 1
        }
        guard let self else { return }
        let unseen = !seenRunning && missing >= 2 && !self.dismissedUnseenBuilds.contains(build)
        if (seenRunning && missing > 0) || unseen {
          Self.log.notice("the prepared update's installer stopped\(unseen ? " (never seen)" : "", privacy: .public)")
          if unseen { self.dismissedUnseenBuilds.insert(build) }
          _ = self.flow.endingSession()
          self.forgetReady()
          dismiss()
          return
        }
        try? await Task.sleep(for: seenRunning || missing >= 2 ? .seconds(60) : .seconds(5))
      }
    }
  }

  private func stopWatchingInstaller() {
    installerWatch?.cancel()
    installerWatch = nil
  }

  // MARK: Newer while ready

  private func watchForNewer(checkNow: Bool) {
    newerWatch?.cancel()
    newerWatch = Task { [weak self] in
      var wait = checkNow ? Duration.zero : Self.newerInterval
      while !Task.isCancelled {
        try? await Task.sleep(for: wait)
        wait = Self.newerInterval
        guard !Task.isCancelled, let self else { return }
        if !self.lookingForNewer, await self.replacedByNewer(timeout: .seconds(30)) != nil { return }
      }
    }
  }

  @discardableResult
  private func replacedByNewer(timeout: Duration) async -> AppcastFeed.Release? {
    lookingForNewer = true
    let newer = await readFeedAndReplace(timeout: timeout)
    lookingForNewer = false
    let reread = rereadFeed && newer == nil && readyVersion != nil
    rereadFeed = false
    if reread {
      Task { await replacedByNewer(timeout: .seconds(30)) }
    } else {
      answerAsked(newer)
    }
    return newer
  }

  private func answerAsked(_ newer: AppcastFeed.Release?) {
    guard let asked else { return }
    self.asked = nil
    let effect = flow.readEnded(asked: asked, newer: newer?.version, stillReady: readyVersion != nil)
    // A newer build downloads for someone waiting: its end answers in the card (Update ready, or Couldn't download).
    if newer != nil { userWaiting = true }
    publishCard()
    switch effect {
    case .install: installNow?()
    case .check: checkForUpdates()
    case nil: break
    }
  }

  private func readFeedAndReplace(timeout: Duration) async -> AppcastFeed.Release? {
    guard let readyBuild, let feedURL = updater?.feedURL else { return nil }
    let request = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                             timeoutInterval: TimeInterval(timeout.components.seconds))
    let info = Bundle.main.infoDictionary
    guard let (data, response) = try? await Self.feedSession.data(for: request),
          (response as? HTTPURLResponse)?.statusCode == 200,
          updater?.feedURL == feedURL else { return nil }
    let userInitiated = asked != nil
    guard let newest = AppcastFeed.newestRelease(in: data, publicKey: AppVersion.value("SUPublicEDKey", in: info),
                                                 updateGroup: AppcastFeed.updateGroup(), userInitiated: userInitiated,
                                                 hostBuild: AppVersion.build(info: info)),
          newest.build > readyBuild, self.readyBuild == readyBuild else { return nil }
    // Restart's and Check for updates' replacement keeps the card to show the newer build downloading; the quiet hourly
    // read's takes it away until that one is ready.
    guard await replaceReady(with: newest, keepCard: asked != nil) else { return nil }
    if userInitiated { nextCheckUserInitiated = true }
    return newest
  }

  private func nightlyChanged() {
    Self.log.notice("nightly updates \(NightlyUpdates.isOn() ? "on" : "off", privacy: .public): \(self.updater?.feedURL?.absoluteString ?? "?", privacy: .public)")
    guard let updater else { return }
    if readyVersion != nil {
      if lookingForNewer { rereadFeed = true } else { Task { await replacedByNewer(timeout: .seconds(30)) } }
    } else if updater.sessionInProgress {
      feedChanged = true
    } else {
      updater.resetUpdateCycleAfterShortDelay()
    }
  }

  private static let feedSession = URLSession(configuration: .ephemeral)

  private func replaceReady(with newer: AppcastFeed.Release, keepCard: Bool) async -> Bool {
    Self.log.notice("build \(newer.build) (\(newer.version, privacy: .public)) replaces the ready update \(self.readyVersion ?? "", privacy: .public)")
    let bundleID = Bundle.main.bundleIdentifier ?? ""
    let setHere = flow.endingSession()
    let failure = await Task.detached { () -> String? in
      if let failure = Self.removeInstallerJob(bundleID: bundleID) { return failure }
      Self.removeInstallerFiles(bundleID: bundleID)
      return nil
    }.value
    if let failure {
      let ended = setHere && flow.sessionNotEnded()
      let what = ended ? "its session ended meanwhile" : "keeping it"
      Self.log.notice("the ready update's installer couldn't be stopped (\(failure, privacy: .public)); \(what, privacy: .public)")
      if ended, readyVersion != nil { forgetReady() }
      return false
    }
    let dismiss = dismissPrepared
    // (`asked` is read again: Restart may have come while the installer was being stopped.)
    if readyVersion != nil { forgetReady(keepCard: keepCard || asked != nil) }
    dismiss?()
    return true
  }

  /// A check's cycle ended with no update ready: the card answers (Couldn't download, You're up to date, Couldn't
  /// check), or goes (a download it showed found nothing).
  private func cycleEndedForCard(_ end: ReadyUpdateFlow.CycleEnd) {
    let was = flow.card
    let shows = flow.cycleEnded(end, currentVersion: Self.currentVersion)
    guard flow.card != was else { return }
    Self.log.notice("the card: \(String(describing: self.flow.card), privacy: .public)")
    if shows || readyVersion != nil {
      publishCard()
      // A download someone waited for failed: Couldn't download, in sight like its Update ready would be.
      if userWaiting, case .failed = flow.card { revealCard() }
    } else {
      dropCard()
    }
  }

  private nonisolated static func removeInstallerFiles(bundleID: String) {
    let files = FileManager.default
    guard let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
    let installation = caches.appending(path: "\(bundleID)/org.sparkle-project.Sparkle/Installation", directoryHint: .isDirectory)
    for folder in (try? files.contentsOfDirectory(at: installation, includingPropertiesForKeys: nil)) ?? [] {
      try? files.removeItem(at: folder)
    }
  }

  private nonisolated static func removeInstallerJob(bundleID: String) -> String? {
    var auth: AuthorizationRef?
    guard AuthorizationCreate(nil, nil, [], &auth) == errAuthorizationSuccess, let auth else { return "no authorization" }
    defer { AuthorizationFree(auth, []) }
    var error: Unmanaged<CFError>?
    if SMJobRemove(kSMDomainUserLaunchd, "\(bundleID)-sparkle-updater" as CFString, auth, true, &error) { return nil }
    return error.map { String(describing: $0.takeRetainedValue()) } ?? "not removed"
  }

  private nonisolated static func installerRunning(bundleID: String) -> Bool {
    let label = "\(bundleID)-sparkle-updater" as CFString
    return [kSMDomainUserLaunchd, kSMDomainSystemLaunchd].contains { domain in
      let job = SMJobCopyDictionary(domain, label)?.takeRetainedValue() as? [String: Any]
      return job?["PID"] != nil
    }
  }

  // MARK: Retry

  private func retryLater(after delay: Duration) {
    retryTask?.cancel()
    retryTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      self?.retryNow()
    }
    if wakeObserver == nil {
      wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                                       queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.retryLater(after: .seconds(30)) }
      }
    }
  }

  private func retryNow() {
    if updater?.sessionInProgress == true {
      retryLater(after: .seconds(5))
      return
    }
    let asked = nextCheckUserInitiated
    cancelRetry()
    if asked {
      Self.log.notice("checking for the newer build, as asked")
      updater?.checkForUpdates()
      return
    }
    Self.log.notice("retrying the update check")
    updater?.checkForUpdatesInBackground()
  }

  private func cancelRetry() {
    retryTask?.cancel()
    retryTask = nil
    nextCheckUserInitiated = false
    if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    wakeObserver = nil
  }
}

extension SparkleAppUpdater: SPUUpdaterDelegate {
  func feedURLString(for updater: SPUUpdater) -> String? { NightlyUpdates.feedURL() }

  /// An Intel copy under Rosetta counts as older than the Apple silicon build of its own release, so it moves to it
  /// (`UpdateFeeds.translatedOrder`). Sparkle's installer still refuses only a lower build.
  func versionComparator(for updater: SPUUpdater) -> (any SUVersionComparison)? {
    guard UpdateFeeds.isTranslated, let host = Bundle.main.infoDictionary?["CFBundleVersion"] as? String else { return nil }
    return TranslatedVersionComparator(host: host)
  }

  func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
               immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
    FlightJournal.shared.note(.updateDownloaded, note: item.displayVersionString)
    ready(item, install: immediateInstallHandler)
    return true
  }

  /// A feed whose newer releases all skip this build (their floor is above it) with no in-between release listed:
  /// Sparkle finds nothing and Dew would look up to date. Noted for reports and counted, so a broken chain is seen.
  func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
    guard let build = AppVersion.build(info: Bundle.main.infoDictionary),
          let floor = AppcastFeed.floorInTheWay(items: appcast.items.map { ($0.versionString, $0.minimumUpdateVersion) },
                                                hostBuild: build), floor != noWayUpNoted else { return }
    noWayUpNoted = floor
    Self.log.error("no way up from build \(build): the feed's newer releases need build \(floor) or later first")
    FlightJournal.shared.note(.updateFailed, note: "No update this build can take: newer ones need build \(floor)")
    Analytics.capture(.updateNoWayUp(fromBuild: String(build), floor: floor))
  }

  func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
    pendingItem = item
    if userWaiting { flow.found(item.displayVersionString); publishCard() }
  }

  func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
    let code = (error as NSError).code
    guard code != Int(SUError.noUpdateError.rawValue) else { return }
    Self.log.error("update check stopped: \(String(describing: error), privacy: .public)")
  }

  func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
    Self.log.notice("update check finished: \(error.map { String(describing: $0) } ?? "no error", privacy: .public)")
    pendingItem = nil
    // Stopping the ready update's installer ends its session (Sparkle error 4005) while `replaceReady` is still waiting:
    // that code forgets it and keeps the card for Restart and Check for updates.
    let recovering = flow.sessionEnded() == .byDew
    if readyVersion != nil && !recovering { forgetReady() }
    let code = (error as NSError?)?.code
    let failed = error != nil && ![SUError.noUpdateError, .installationCanceledError, .installationAuthorizeLaterError]
      .contains { code == Int($0.rawValue) }
    if recovering {
      retry.succeeded()
      retryLater(after: .seconds(5))
    } else if failed {
      cycleEndedForCard(.failed)
      FlightJournal.shared.note(.updateFailed, note: code.map { "Sparkle \($0)" })
      let delay = retry.failed()
      Self.log.notice("update check failed \(self.retry.failures) time(s); next try in \(delay.components.seconds) s")
      retryLater(after: delay)
    } else {
      let cancelled = [SUError.installationCanceledError, .installationAuthorizeLaterError].contains { code == Int($0.rawValue) }
      cycleEndedForCard(cancelled ? .cancelled : .nothingNew)
      retry.succeeded()
      cancelRetry()
    }
    if feedChanged {
      feedChanged = false
      if retryTask == nil { retryLater(after: .seconds(5)) }
    }
    if !recovering { userWaiting = false }
    if Self.gateMode { DispatchQueue.main.async { NSApp.terminate(nil) } }
  }
}

extension SparkleAppUpdater: SPUUserDriver {
  func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
    reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
  }

  func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}

  func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
    if appcastItem.isInformationOnlyUpdate { reply(.dismiss); return }
    if state.stage == .installing {
      dismissPrepared = { reply(.dismiss) }
      ready(appcastItem, prepared: true, install: { reply(.install) })
      watchPreparedInstaller(build: appcastItem.versionString, dismiss: { reply(.dismiss) })
      return
    }
    pendingItem = appcastItem
    if userWaiting { flow.found(appcastItem.displayVersionString); publishCard() }
    reply(.install)
  }

  func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

  func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

  func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) { acknowledgement() }

  func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) { acknowledgement() }

  func showDownloadInitiated(cancellation: @escaping () -> Void) {}

  func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}

  func showDownloadDidReceiveData(ofLength length: UInt64) {}

  func showDownloadDidStartExtractingUpdate() {}

  func showExtractionReceivedProgress(_ progress: Double) {}

  func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
    ready(pendingItem, install: { reply(.install) })
  }

  func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
    retryQuit = applicationTerminated ? nil : retryTerminatingApplication
  }

  func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }

  func showUpdateInFocus() {
    if readyVersion != nil {
      revealCard()
    } else if let pendingItem {
      userWaiting = true
      flow.found(pendingItem.displayVersionString)
      publishCard()
      revealCard()
    }
  }

  func dismissUpdateInstallation() {}
}

/// Sparkle's standard order, with the running build before a release of the same build (`UpdateFeeds.translatedOrder`).
private final class TranslatedVersionComparator: NSObject, SUVersionComparison {
  let host: String

  init(host: String) { self.host = host }

  func compareVersion(_ versionA: String, toVersion versionB: String) -> ComparisonResult {
    UpdateFeeds.translatedOrder(versionA, versionB, host: host,
                                standard: SUStandardVersionComparator().compareVersion(versionA, toVersion: versionB))
  }
}
