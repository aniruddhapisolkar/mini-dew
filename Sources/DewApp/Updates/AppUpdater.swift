import AppKit
import DewCore
import Foundation
import os

/// Facade over the lazily loaded `DewUpdates.framework` (`SparkleAppUpdater` + `LatestDewUpdate`).
/// Keeps `Sparkle.framework` and `ServiceManagement.framework` out of `Dew`'s pre-main dyld graph; on local/test builds
/// (`disabledReason() != nil`) neither framework is ever mapped into memory.
@MainActor
final class AppUpdater {
  static let log = Logger(subsystem: "com.dewbrowser.macos", category: "updates")

  /// Why this launch doesn't update, or nil when it does.
  static func disabledReason(info: [String: Any]? = Bundle.main.infoDictionary,
                             arguments: [String] = ProcessInfo.processInfo.arguments) -> String? {
    if AppVersion.value("SUFeedURL", in: info) == nil || AppVersion.value("SUPublicEDKey", in: info) == nil { return "local build" }
    // The release gate smoke-tests the exact candidate with updating off.
    if arguments.contains("--disable-updates") { return "--disable-updates" }
    if runsTestSuite(arguments: arguments) { return "test run" }
    return nil
  }

  /// An E2E suite or UI scenario. Background mode alone (`--e2e-background`, `--e2e-space=`) is not one: the release
  /// gate runs its test copies that way, with updates and What's new on.
  static func runsTestSuite(arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
    TestLaunch.runsSuite(arguments)
  }

  /// The release gate's test copies (`--update-gate`; never honored by the real app's bundle id).
  static let gateMode = DevLaunch.updateGate

  /// Runs Sparkle's standard update window from the newer-engine alert (`NewerEngineGuard`), loading `DewUpdates.framework`
  /// on demand. Never returns.
  static func runLatestUpdateAndExit() -> Never {
    if let factory = DewUpdatesLoader.loadFactory() {
      factory.runLatestUpdateAndExit()
    }
    NSLog("Dew: DewUpdates.framework unavailable; cannot run update")
    exit(0)
  }

  private let driver: (any AppUpdaterDriver)?

  /// Check for updates' answer is in the Update ready card: bring it into sight (`UpdateCardReveal`).
  var revealCard: () -> Void = {} {
    didSet { driver?.revealCard = revealCard }
  }
  /// The downloaded update waiting for a restart ("0.0.4"), if any.
  var readyVersion: String? { driver?.readyVersion }
  /// The version the Update ready card is shown for: the ready update's, or while a newer build downloads after Restart,
  /// the one it replaced.
  var cardVersion: String? { driver?.cardVersion }
  /// What the card shows (`ReadyUpdateFlow`).
  var cardState: UpdateCardState { driver?.cardState ?? fallbackCard }
  var onCardState: ((UpdateCardState) -> Void)? {
    didSet { driver?.onCardState = onCardState }
  }
  /// The card with no `DewUpdates.framework`: Check for updates can only say "Couldn't check".
  private var fallbackCard = UpdateCardState.ready
  /// Called once per downloaded update with its version (the Update ready card under the pages, `UpdateReadyCard`).
  var onUpdateReady: ((String) -> Void)? {
    didSet { driver?.onUpdateReady = onUpdateReady }
  }
  /// The ready update can't be installed any more (its installer stopped): take back its Restart offer.
  var onUpdateLost: (() -> Void)? {
    didSet { driver?.onUpdateLost = onUpdateLost }
  }
  /// The app is about to be quit and reopened by the update (Restart on the card or the toast): the next launch isn't
  /// the person coming back (Tips' tour doesn't count it).
  var onRestartToUpdate: (() -> Void)? {
    didSet { driver?.onRestartToUpdate = onRestartToUpdate }
  }

  init() {
    self.driver = DewUpdatesLoader.loadFactory()?.makeUpdater()
    driver?.revealCard = revealCard
  }

  func start() {
    guard let driver else {
      Self.log.error("DewUpdates.framework unavailable; updater didn't start")
      if Self.gateMode { DispatchQueue.main.async { NSApp.terminate(nil) } }
      return
    }
    driver.start()
  }

  /// Check for Updates…, answered in the card (`ReadyUpdateFlow`). With no `DewUpdates.framework`: "Couldn't check".
  func checkForUpdates() {
    guard let driver else {
      Self.log.error("DewUpdates.framework unavailable; couldn't check")
      fallbackCard = .checkFailed
      onCardState?(fallbackCard)
      revealCard()
      return
    }
    driver.checkForUpdates()
  }

  func restartToUpdate() { driver?.restartToUpdate() }

  /// Try again on the card's "Couldn't download" or "Couldn't check".
  func tryAgain() {
    guard driver != nil else { checkForUpdates(); return }
    driver?.tryAgain()
  }

  /// "You're up to date" or "Couldn't check" had its time: the card goes back to what it showed.
  func answerSeen() {
    guard let driver else {
      fallbackCard = .ready
      onCardState?(fallbackCard)
      return
    }
    driver.answerSeen()
  }
}
