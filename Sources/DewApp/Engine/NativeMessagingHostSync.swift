import AppKit
import OSLog
import DewCore

/// Keeps Dew's Chromium native messaging hosts in step with other browsers' registrations
/// (`NativeMessagingHostRegistry`): once after the engine starts, and again whenever Dew becomes active, so a
/// password manager installed while Dew runs connects without a relaunch. File work runs off the main thread.
@MainActor
final class NativeMessagingHostSync {
  private static let log = Logger(subsystem: "com.dewbrowser.macos", category: "native-messaging")
  /// Activation re-syncs at most this often.
  private static let minimumInterval: TimeInterval = 2

  /// What to sync (E2E tests point the sources at fixture folders).
  var registry: NativeMessagingHostRegistry
  /// Activation syncs (E2E tests turn them off while they drive `sync()` themselves).
  var syncsOnActivation = true
  private(set) var lastReport: NativeMessagingHostRegistry.Report?
  private let queue = DispatchQueue(label: "com.dewbrowser.macos.native-messaging-hosts", qos: .utility)
  private var lastSync = Date.distantPast
  private var activeObserver: NSObjectProtocol?

  init(chromiumUserDataDirectory: URL) {
    registry = .standard(chromiumUserDataDirectory: chromiumUserDataDirectory,
                         homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
  }

  func start() {
    Task { await sync() }
    activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.syncsOnActivation, Date().timeIntervalSince(self.lastSync) >= Self.minimumInterval else { return }
        Task { await self.sync() }
      }
    }
  }

  @discardableResult
  func sync() async -> NativeMessagingHostRegistry.Report {
    lastSync = Date()
    let registry = self.registry
    let report = await withCheckedContinuation { (c: CheckedContinuation<NativeMessagingHostRegistry.Report, Never>) in
      queue.async { c.resume(returning: registry.sync()) }
    }
    lastReport = report
    // Counts only; host names and paths stay out of the log.
    Self.log.info("native messaging hosts: \(report.registered.count) registered, \(report.written.count) written, \(report.removed.count) removed, \(report.userOwned.count) user-owned, \(report.skipped.count) skipped, \(report.errors.count) errors")
    return report
  }
}
