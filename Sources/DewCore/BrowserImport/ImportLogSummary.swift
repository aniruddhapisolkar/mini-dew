import Foundation

/// An import's last line in Dew's import log (subsystem `com.dewbrowser.macos`, category `import`): one shape for every
/// source, the browsers' and SigmaOS's, counts only (never a name, address, path or error's text).
/// - `found`: what the source had of the kinds asked for, as counted before the import;
/// - `brought`: what came into Dew (the result's counts: what Dew already had isn't counted again);
/// - `skipped`: what the kinds that didn't come over had (refused, unreadable, canceled).
public struct ImportLogSummary: Equatable, Sendable {
  public var source: String
  public var found: Int
  public var brought: Int
  public var skipped: Int

  public init(source: String, found: Int, brought: Int, skipped: Int) {
    self.source = source
    self.found = found
    self.brought = brought
    self.skipped = skipped
  }

  /// A browser's import (SigmaOS's too): the kinds it asked for are the ones that came in or failed; `counts`, each
  /// kind's count before the import (a kind with none: 0).
  public init(_ summary: BrowserImportSummary, counts: [ImportDataType: Int]) {
    let asked = summary.succeeded.union(summary.failures.keys)
    let failed = summary.failedTypes.subtracting(summary.succeeded)
    self.init(source: summary.browser.rawValue,
              found: asked.reduce(0) { $0 + (counts[$1] ?? 0) },
              brought: summary.succeeded.reduce(0) { $0 + summary.broughtCount(for: $1) },
              skipped: failed.reduce(0) { $0 + (counts[$1] ?? 0) })
  }

  public var line: String { "import finished: source=\(source) found=\(found) brought=\(brought) skipped=\(skipped)" }

  /// An error as the import log names it: its domain and code, never its text (which can hold a path or an address).
  public static func errorCode(_ error: any Error) -> String {
    let error = error as NSError
    return "\(error.domain) \(error.code)"
  }
}

extension BrowserImportSummary {
  /// What came into Dew of `type`, in the unit its count before the import used: SigmaOS's workspaces with their pages
  /// (`SigmaOSImportCounts.kinds`), else `appliedCount`.
  public func broughtCount(for type: ImportDataType) -> Int {
    if type == .session, browser.family == .sigmaOS { return workspaces + tabs }
    return appliedCount(for: type)
  }
}
