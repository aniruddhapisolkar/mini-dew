import Foundation
import os

/// A surface the app hasn't built yet (a same-named stub that says so, counted in the completeness meter,
/// never on a measured or proven route). Each call logs once per surface; `Stub.hits` lists the ones reached.
@MainActor
enum Stub {
  private static let log = Logger(subsystem: "com.dewbrowser.macos", category: "not-built")
  private(set) static var hits: Set<String> = []

  static func notBuilt(_ surface: String) {
    guard hits.insert(surface).inserted else { return }
    log.notice("not built in the app: \(surface, privacy: .public)")
  }
}
