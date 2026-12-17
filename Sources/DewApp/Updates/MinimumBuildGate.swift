import AppKit
import DewCore

/// "Update Dew to keep using it": what this Dew does when the server's minimum build is above it (`MinimumBuild`).
/// Below it with no update downloaded, the update downloads as Check for updates
/// does (the card says Downloading…, then Update ready) and Dew stays usable. Once it's downloaded and can be installed
/// here, the system's app-modal alert blocks every window until Dew restarts into it (Update Dew) or quits (Quit; the
/// update installs on quit). A lower minimum while it's up closes it. One per app, across account switches.
@MainActor
final class MinimumBuildGate {
  enum Choice: Equatable {
    case update
    case quit
    /// Closed by the gate: the minimum went down, or the update can't be installed any more.
    case dismissed
  }

  /// How the alert is shown and taken away: the app-modal alert in the app, a recorder in E2E runs.
  struct Presenter {
    var show: @MainActor (NSAlert) async -> Choice
    var dismiss: @MainActor (NSAlert) -> Void

    /// `runModal`: every window waits, and so does the main actor (its tasks don't run in the modal loop), so a lower
    /// minimum reaches it through `watch` and a run-loop block, not a task.
    static let modal = Presenter(show: { alert in
      MinimumBuildGate.modalAlert = alert
      MinimumBuildGate.modalsShown += 1
      defer { MinimumBuildGate.modalAlert = nil }
      switch alert.runModal() {
      case .alertFirstButtonReturn: return .update
      case .abort, .stop: return .dismissed
      default: return .quit
      }
    }, dismiss: { alert in
      if MinimumBuildGate.modalAlert === alert { NSApp.abortModal() }
    })
  }

  /// The alert `runModal` is showing, and how many it has shown (E2E).
  static var modalAlert: NSAlert?
  static var modalsShown = 0

  /// After Update Dew, a Dew still here this long later (a quit confirmation canceled, the restart waiting on a newer
  /// build that failed) asks again.
  static let askAgainAfter: Duration = .seconds(30)
  /// While the alert is up, the server is asked this often (off the main actor, which the modal alert holds).
  var watchEvery: Duration = .seconds(60 * 60)

  let check: MinimumBuildCheck
  /// This copy's build; nil for a local build or test run (an E2E run sets one).
  var currentBuild: Int?
  let defaults: UserDefaults
  /// This launch follows a choice on the alert made on this same build: no alert this launch (`MinimumBuild`).
  var triedAtLaunch: Bool
  /// The client the watcher asks with while the alert is up: read on the main actor before it shows, as the modal loop
  /// holds the main actor after.
  var client: () -> DewAPIClient? = { nil }
  var readyVersion: () -> String? = { nil }
  var canInstall: () -> Bool = { false }
  var checkForUpdates: () -> Void = {}
  var restart: () -> Void = {}
  var quit: () -> Void = { NSApp.terminate(nil) }
  var presenter = Presenter.modal

  private(set) var shown: NSAlert?
  private var downloadAsked = false
  private var askAgain: Task<Void, Never>?
  private var watcher: Task<Void, Never>?

  init(check: MinimumBuildCheck, currentBuild: Int?, defaults: UserDefaults = .standard) {
    self.check = check
    self.currentBuild = currentBuild
    self.defaults = defaults
    self.triedAtLaunch = MinimumBuild.triedAtLaunch(currentBuild: currentBuild, defaults: defaults)
    if triedAtLaunch {
      AppUpdater.log.error("minimum build: still below it after Update Dew on build \(currentBuild ?? 0); no alert this launch")
      FlightJournal.shared.note(.updateFailed, note: "minBuild.stillBelow")
    }
    check.changed = { [weak self] in self?.evaluate() }
  }

  /// Published builds ask the server; local builds and test runs never do (an E2E run calls `check.refresh()` itself).
  func start() {
    guard currentBuild != nil else { return }
    check.start()
  }

  var step: MinimumBuild.Step {
    MinimumBuild.step(currentBuild: currentBuild, minBuild: check.minBuild, updateReady: readyVersion() != nil,
                      canInstall: canInstall(), triedAtLaunch: triedAtLaunch)
  }

  /// After every answer from the server and every change to the downloaded update.
  func evaluate() {
    switch step {
    case .none:
      downloadAsked = false
      if let shown { presenter.dismiss(shown) }
    case .download:
      if let shown { presenter.dismiss(shown) }
      // Once per launch: the updater's own retries carry on after that (5 minutes, then 10…).
      guard !downloadAsked, readyVersion() == nil else { return }
      downloadAsked = true
      AppUpdater.log.notice("minimum build \(self.check.minBuild ?? 0) is above this build: downloading the update")
      checkForUpdates()
    case .block:
      guard shown == nil else { return }
      present()
    }
  }

  private func present() {
    let alert = Self.alert(version: readyVersion())
    shown = alert
    askAgain?.cancel()
    AppUpdater.log.notice("minimum build \(self.check.minBuild ?? 0) is above this build: asking to update")
    watcher = watch()
    Task { @MainActor [weak self] in
      guard let self else { return }
      let choice = await presenter.show(alert)
      shown = nil
      watcher?.cancel()
      watcher = nil
      switch choice {
      case .update:
        defaults.set(currentBuild, forKey: MinimumBuild.triedKey)
        restart()
        askAgain = Task { @MainActor [weak self] in
          try? await Task.sleep(for: Self.askAgainAfter)
          guard !Task.isCancelled else { return }
          self?.evaluate()
        }
      case .quit:
        defaults.set(currentBuild, forKey: MinimumBuild.triedKey)
        quit()
      case .dismissed:
        evaluate()
      }
    }
  }

  /// Asks the server while the alert is up, from a detached task; an answer comes back to the main thread in a run-loop
  /// block, which runs in the modal loop too, and closes the alert when it no longer holds this build back.
  private func watch() -> Task<Void, Never> {
    let check = self.check
    let every = watchEvery
    let api = client()
    return Task.detached {
      guard let api else { return }
      while !Task.isCancelled {
        do { try await Task.sleep(for: every) } catch { return }
        // Not `try?`: the server's null (no minimum) is an answer.
        let answer: Int?
        do { answer = try await api.minimumBuild() } catch { continue }
        Self.onMainRunLoop { check.take(answer) }
      }
    }
  }

  /// Runs `body` on the main thread in the default and modal run-loop modes, waking the run loop (an idle modal loop
  /// sleeps until an event), so it runs while `runModal` holds the main actor.
  nonisolated static func onMainRunLoop(_ body: @escaping @MainActor @Sendable () -> Void) {
    RunLoop.main.perform(inModes: [.common, .modalPanel]) { MainActor.assumeIsolated { body() } }
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  /// The alert, as the app shows it (E2E captures build it here too). `version`: the downloaded update's.
  static func alert(version: String?) -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "Update Dew to keep using it"
    alert.informativeText = "This version of Dew is no longer supported. "
      + (version.map { "Version \($0) is ready to install." } ?? "The update is ready to install.")
    // First is the default (Return); Quit takes Esc, as the data guard's alert (design rule K8: a dialog's Esc
    // cancels).
    alert.addButton(withTitle: "Update Dew")
    alert.addButton(withTitle: "Quit")
    alert.buttons.last?.keyEquivalent = "\u{1b}"
    return alert
  }

  /// Whether a downloaded update can be installed here without an administrator: updates on, a copy Sparkle can replace
  /// (not the disk image or App Translocation), in a folder this user can write.
  static func canInstallHere(bundle: URL = Bundle.main.bundleURL) -> Bool {
    guard AppUpdater.disabledReason() == nil else { return false }
    let readOnly = (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
    guard EngineDataMarker.canUpdateInPlace(appPath: bundle.path, onReadOnlyVolume: readOnly) else { return false }
    let files = FileManager.default
    return files.isWritableFile(atPath: bundle.deletingLastPathComponent().path) && files.isWritableFile(atPath: bundle.path)
  }
}
