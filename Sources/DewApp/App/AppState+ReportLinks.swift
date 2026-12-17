import AppKit
import DewCore

/// A report's link (`<api>/reports/<code>`, or `dew://report/<code>`; `DewOwnLink.report`): Your reports opens on that
/// report, over the window in front. Signed out, in the sign-in card or in setup, the link waits until the person is in (a while: a sign-in
/// they walk away from doesn't open the report hours later).
extension AppState {
  /// `url` is a report's link: Your reports opens on it (the navigation, or the link from another app, goes no further).
  func handleReportLink(_ url: URL) -> Bool {
    guard let backend, case .report(let code)? = DewOwnLink.parse(url, apiBase: backend.config.apiBase) else { return false }
    // Out of the engine's navigation callback or the Apple Event: the card comes on the next turn.
    DispatchQueue.main.async { [weak self] in self?.openReportLink(code) }
    return true
  }

  /// The person can see their reports: signed in, past the sign-in card and setup.
  var isFreeForReportLink: Bool {
    backend?.account.isSignedIn == true && !requiresSignIn && onboarding == nil
  }

  func openReportLink(_ code: String) {
    guard let backend else { return }
    guard isFreeForReportLink else {
      ReportLinkWaiting.waiting = ReportLinkWaiting(code: code, at: Date())
      if !backend.account.isSignedIn, !requiresSignIn { backend.askToSignIn(for: nil) }
      resumeReportLinkOnceFree()
      return
    }
    commandSystem?.env.modals.present(.reports(code: code))
  }

  /// A report's link that waited for the sign-in or setup goes on once the person is in.
  func resumeReportLink() {
    guard isFreeForReportLink, let pending = ReportLinkWaiting.take() else { return }
    openReportLink(pending.code)
  }

  private func resumeReportLinkOnceFree() {
    withObservationTracking {
      _ = isFreeForReportLink
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, ReportLinkWaiting.waiting != nil else { return }
          if self.isFreeForReportLink { self.resumeReportLink() } else { self.resumeReportLinkOnceFree() }
        }
      }
    }
  }
}

/// The report's link waiting for the person to be in. Kept for `life`: past it, signing in opens nothing.
struct ReportLinkWaiting: Equatable {
  var code: String
  var at: Date

  static let life: TimeInterval = 30 * 60
  @MainActor static var waiting: ReportLinkWaiting?

  @MainActor static func take(now: Date = Date()) -> ReportLinkWaiting? {
    defer { waiting = nil }
    guard let waiting, now.timeIntervalSince(waiting.at) < life else { return nil }
    return waiting
  }
}
