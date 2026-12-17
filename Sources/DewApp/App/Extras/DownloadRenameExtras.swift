import AppKit
import DewCore

extension AppExtras {
  static var downloadRename: (any DownloadRenameExtras)? { object as? any DownloadRenameExtras }
}

/// Settings › AI › "Rename downloads": Dew Agent gives a finished download a clear name,
/// with Undo (`AppEffects.showTidied`). Without it a download keeps the name it came with.
@MainActor
protocol DownloadRenameExtras: AnyObject {
  /// A download started from `tab`, a page Dew Agent may see: what it'll be named from is read now (the link clicked).
  func downloadStarted(_ entry: DownloadEntry, item: any DownloadItem, from tab: BrowserTab, in app: AppState)
  /// The download finished: renamed, maybe (`DownloadEntry.tidied`, and its toast).
  func downloadFinished(_ entry: DownloadEntry, in app: AppState)
  /// Rename downloads is there for this window's account (signed in to a backend that has it).
  func renames(in app: AppState) -> Bool
  /// Undo: the file's first name back, where it is now; nil when it has moved.
  func undoRename(_ rename: DownloadRename, in app: AppState) -> URL?
}
