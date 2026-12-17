import Foundation

/// A page whose server sends nothing back: a main-frame navigation that started and has committed nothing for
/// `threshold` says "Still waiting for <host>…" with Try Again and Stop; stopped, "Stopped loading <host>" with Try
/// Again.
/// - In the empty page area of a page that shows nothing yet: big type and big buttons. The area stays empty (the
///   pre-paint cover's color) until a document commits, also after Stop and Try Again.
/// - Over a page that's still showing (a link clicked on a loaded page): the glass toast, so the page isn't covered.
///
/// It goes the moment a document commits (`TabLiveState.documentGeneration`). Additive: the load state, the page's pill
/// and the top bar don't change for it. The state lives in `TabLiveState.slowPage`; the view that shows it
/// (`SlowPageOverlay`) records the wait once it's due (`showSlowPageIfDue`).
public enum SlowPage {
  /// How long a navigation waits with nothing committed before the page says so.
  public static let threshold: TimeInterval = 20

  /// The wait the page shows, for the document that was current then (any commit, or a new browser, makes it stale).
  public struct Record: Equatable, Sendable {
    /// The pending navigation's start (`navigationPendingSince`) it was shown for.
    public var since: Date
    /// The address waited for.
    public var url: URL?
    /// Shown in the empty page area (else the toast over the page that's still showing).
    public var inPage: Bool
    /// Stop was pressed (any Stop: the page's, the toast's, the top bar's).
    public var stopped = false
    /// `TabLiveState.documentGeneration` and `browserGeneration` when it was recorded.
    public var documentGeneration: Int
    public var browserGeneration: Int

    public init(since: Date, url: URL?, inPage: Bool, stopped: Bool = false, documentGeneration: Int, browserGeneration: Int) {
      self.since = since
      self.url = url
      self.inPage = inPage
      self.stopped = stopped
      self.documentGeneration = documentGeneration
      self.browserGeneration = browserGeneration
    }
  }

  public enum Phase: Equatable, Sendable {
    case none
    /// "Still waiting for <host>…": Try Again, Stop.
    case waiting(Record)
    /// "Stopped loading <host>": Try Again.
    case stopped(Record)

    public var record: Record? {
      switch self {
      case .none: return nil
      case .waiting(let r), .stopped(let r): return r
      }
    }
  }

  /// When the wait for a navigation pending since `since` is due.
  public static func dueDate(pendingSince since: Date?) -> Date? {
    since.map { $0.addingTimeInterval(threshold) }
  }

  /// The host as the page says it ("github.com" for www.github.com); "the page" without one.
  public static func host(of url: URL?) -> String {
    guard var host = url?.host(percentEncoded: false), !host.isEmpty else { return "the page" }
    if host.hasPrefix("www."), host.count > 4 { host.removeFirst(4) }
    return host
  }

  public static func waitingTitle(_ url: URL?) -> String { "Still waiting for \(host(of: url))…" }
  public static func stoppedTitle(_ url: URL?) -> String { "Stopped loading \(host(of: url))" }

  public static let tryAgainTitle = "Try Again"
  public static let stopTitle = "Stop"
}

public extension TabLiveState {
  /// The wait the page shows now (`SlowPage`). Nothing over a load error (its card shows) or once a document committed.
  var slowPagePhase: SlowPage.Phase {
    // The record first: a page that never waited reads nothing else (its view doesn't re-render with every progress).
    guard let record = currentSlowPage, loadError == nil else { return .none }
    if let since = navigationPendingSince, since != record.since { return .none }  // a newer navigation, not due yet
    if record.stopped { return .stopped(record) }
    return navigationPendingSince != nil ? .waiting(record) : .none
  }

  /// `slowPage` while it belongs to the current document and browser.
  var currentSlowPage: SlowPage.Record? {
    guard let record = slowPage, record.documentGeneration == documentGeneration,
          record.browserGeneration == browserGeneration else { return nil }
    return record
  }

  /// The page area shows the slow page's empty look: it waited in the empty page area and nothing committed since (Stop
  /// and Try Again keep it: the browser has no page to show).
  var slowPageKeepsAreaEmpty: Bool { currentSlowPage?.inPage == true && loadError == nil }

  /// At `now`, records the wait for the pending navigation if it's due (pending for `SlowPage.threshold`, no error):
  /// where it shows (the empty page area, or a toast over the page still showing) and the address (`pendingURL`, the
  /// engine's, after redirects). True if the page shows it now.
  @discardableResult
  func showSlowPageIfDue(now: Date, pendingURL: URL?) -> Bool {
    guard loadError == nil, let since = navigationPendingSince, let due = SlowPage.dueDate(pendingSince: since), now >= due else {
      return false
    }
    if let record = currentSlowPage, record.since == since { return true }  // already showing (or stopping)
    // Nothing shown yet (the pre-paint cover), or the page area kept empty by an earlier wait: in the page; else a toast.
    let inPage = !startedFirstLoad || currentSlowPage?.inPage == true
    slowPage = SlowPage.Record(since: since, url: pendingURL, inPage: inPage, documentGeneration: documentGeneration,
                               browserGeneration: browserGeneration)
    return true
  }

  /// The page was stopped (`TabRuntime.stop`; `pendingURL`: where its pending navigation was going): a wait it shows
  /// turns into "Stopped loading".
  func slowPageStopped(pendingURL: URL?) {
    guard var record = currentSlowPage else { return }
    if let since = navigationPendingSince, since != record.since {
      // A newer navigation (Try Again, another address, also after an earlier Stop), stopped before its wait was due:
      // in the page area kept empty it reads stopped, for its own address; over a page still showing, nothing (its wait
      // never showed).
      guard record.inPage else { return }
      record.since = since
      record.url = pendingURL ?? record.url
    } else if record.stopped {
      return
    }
    record.stopped = true
    slowPage = record
  }

  /// Try Again: the stopped message goes while the page loads again (the area stays empty if it was).
  func slowPageRetried() {
    guard var record = currentSlowPage, record.stopped else { return }
    record.stopped = false
    slowPage = record
  }
}
