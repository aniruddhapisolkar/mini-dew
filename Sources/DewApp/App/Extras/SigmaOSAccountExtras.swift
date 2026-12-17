import AppKit
import DewCore

extension AppExtras {
  static var sigmaOSAccount: (any SigmaOSAccountExtras)? { object as? any SigmaOSAccountExtras }
}

/// Setup's "SigmaOS account" source (`ImportBrowser.sigmaOSAccount`), which Dew's own build adds. Without it (nil) setup
/// never lists the source.
@MainActor
protocol SigmaOSAccountExtras: AnyObject {
  /// The importer was made: the source setup's import step lists (`ImportSystem.sigmaOSAccount`).
  func importerMade(_ importer: ImportSystem, app: AppState)
  /// The account was refreshed: just signed in, or a check-in.
  func accountRefreshed(_ backend: DewBackend, app: AppState)
}

/// Setup's "SigmaOS account" source (`ImportSystem.sigmaOSAccount`).
@MainActor
protocol SigmaOSAccountSource: AnyObject {
  /// The account to list, or nil for none (yet).
  var listing: SigmaOSAccountListing? { get }
  /// Brings it over: its last session, read; nil when it has none (setup then says `nothingToBring`). Throws
  /// `CancellationError` when nothing is to be merged any more (another account's data opened).
  func bringOver() async throws -> SigmaOSCloudSnapshot?
  /// What setup says when `bringOver` found no session.
  var nothingToBring: String { get }
  /// What a failed `bringOver` says.
  func message(for error: any Error) -> String
}
