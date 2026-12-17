import Foundation

/// A Dew Agent report shown over a page ("Summarize page"): what Dew's own code reads of one, kept with its tab and
/// saved with it (`SessionStore`). The report itself is the private repository's (made through
/// `DewExtras.core`); a public build has none, so no page has a report.
@MainActor
public protocol PageReport: AnyObject {
  var title: String? { get }
  var emoji: String { get }
  /// Still being written.
  var isGenerating: Bool { get }
  /// Whether the report is about the page at `url` (a commit to another page drops it).
  func isAbout(_ url: URL) -> Bool
  /// Stops what it's writing.
  func cancelAll()
  /// What SessionStore saves of it; nil when it can't be saved.
  func persistenceJSON() -> String?
  /// Called when something saved of it changes.
  var onPersistenceChange: (() -> Void)? { get set }
}
