import Foundation

/// Publishes a download's `Progress` for the system to show (`FinderDownloadProgress`); a test's records instead.
@MainActor public protocol FinderProgressPublisher {
  func publish(_ progress: Progress)
  func unpublish(_ progress: Progress)
}

/// The system's: Finder draws the bar on the file's icon (and its ✕ cancels).
public struct SystemFinderProgressPublisher: FinderProgressPublisher {
  public init() {}
  public func publish(_ progress: Progress) { progress.publish() }
  public func unpublish(_ progress: Progress) { progress.unpublish() }
}

/// Finder's progress bar on a file being downloaded, as Chrome's download status updater (`download_status_updater_mac.mm`)
/// shows one: a published file `Progress` (downloading, the file's URL, received of total bytes) while the download writes
/// the file, cancellable (Finder's ✕ on the icon cancels the download), not pausable. Taken down once (`end`) and never
/// shown again: at any end, when Safe Browsing flags the file, and before any rename (Finder can keep the bar on a renamed
/// file, crbug.com/40217637; Dew's downloads keep their name). Each engine's download drives one (`CEFDownloadItem`,
/// `WebKitDownload`).
@MainActor public final class FinderDownloadProgress {
  private let publisher: any FinderProgressPublisher
  private let cancel: @MainActor @Sendable () -> Void
  /// The published progress, while shown.
  public private(set) var progress: Progress?
  /// Taken down: later updates show nothing.
  public private(set) var ended = false

  public init(publisher: any FinderProgressPublisher = SystemFinderProgressPublisher(), cancel: @escaping @MainActor @Sendable () -> Void) {
    self.publisher = publisher
    self.cancel = cancel
  }

  /// Shows the bar on `file` (published the first time), or moves it on: `received` of `total` bytes (-1: unknown).
  public func update(file: URL, received: Int64, total: Int64) {
    guard !ended else { return }
    let progress: Progress
    if let shown = self.progress {
      progress = shown
      if progress.fileURL != file { progress.fileURL = file }
    } else {
      // No parent: `Progress(totalUnitCount:)` would join whatever progress is current (Chrome's has none either).
      progress = Progress.discreteProgress(totalUnitCount: total > 0 ? total : -1)
      progress.kind = .file
      progress.fileOperationKind = .downloading
      progress.fileURL = file
      progress.isPausable = false
      progress.isCancellable = true
      let cancel = self.cancel
      // The system calls it on a queue of its own.
      progress.cancellationHandler = { Task { @MainActor in cancel() } }
      self.progress = progress
      publisher.publish(progress)
    }
    progress.totalUnitCount = total > 0 ? total : -1
    progress.completedUnitCount = max(0, received)
  }

  /// Takes the bar down, once; nothing shows it again.
  public func end() {
    guard !ended else { return }
    ended = true
    guard let progress else { return }
    progress.cancellationHandler = nil
    publisher.unpublish(progress)
    self.progress = nil
  }
}
