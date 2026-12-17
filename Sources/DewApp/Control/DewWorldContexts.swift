import AppKit
import DewCore

/// The contexts of Dew's own world on each page that Dew made or used (`DewCommands.dewWorld`): refs and what agents point
/// out live there, so a `dew cdp` client may not name one (`ScopedCDPPolicy.reachesDewsWorld`), whether or not it turned
/// `Runtime` on to see them, and on whichever of its sessions. A page's go when it starts a new document or closes.
@MainActor
final class DewWorldContexts {
  static let shared = DewWorldContexts()

  /// Which page a browser shows (set by the app).
  var pageOf: (@MainActor (any BrowserHandle) -> UUID?)?
  private(set) var pages: [UUID: Set<Int>] = [:]

  func note(_ context: Int, in browser: any BrowserHandle) {
    guard let page = pageOf?(browser) else { return }
    pages[page, default: []].insert(context)
  }

  func contexts(on page: UUID) -> Set<Int> { pages[page] ?? [] }

  /// A new document (its contexts are new), or the page closed.
  func forget(_ page: UUID) { pages[page] = nil }
}
