import DewCore
import Foundation

/// The page in front's errors for a problem report (`ReportPageErrors`), read once when the report sheet opens: the
/// errors its current document's console already holds. A DevTools session of the sheet's own opens on the page and
/// turns on Runtime and Log, which hands it what the renderer kept (Chromium keeps a page's console messages and uncaught
/// errors for DevTools, open or not), then closes, which turns them off for it alone: what another session holds (a
/// running `dew console`, a local project's error watch) neither changes what it gets nor is changed. Only a website
/// (http or https) on Chromium that isn't private: a WebKit page has no DevTools, and a private page is read by nothing.
/// Kept in memory with the sheet; never written to a log, sent anywhere but the report, or counted.
@MainActor
enum ReportPageErrorsReading {
  struct Found: Equatable {
    let site: String
    /// Distinct errors (repeats counted once), as the row says.
    let count: Int
    let file: DewReportAttachment
  }

  /// How long the page has to answer both enables.
  static let timeout: Duration = .seconds(3)

  private final class Read {
    var entries: [ReportPageErrors.Entry] = []
    var answered: Set<Int> = []
    var done: CheckedContinuation<Void, Never>?

    func receive(_ data: Data) {
      guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
      if let id = object["id"] as? Int {
        // The held messages come before the enable's answer.
        answered.insert(id)
        if answered.isSuperset(of: [1, 2]) { finish() }
        return
      }
      guard let method = object["method"] as? String, let params = object["params"] as? [String: Any],
            let entry = ReportPageErrors.entry(method: method, params: params) else { return }
      entries.append(entry)
    }

    func finish() {
      done?.resume()
      done = nil
    }
  }

  static func read(app: AppState) async -> Found? {
    guard let tab = app.focusedTab, !app.runtime.dewAgentIsOff(on: tab), let browser = app.runtime.browser(for: tab),
          let url = browser.state.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
          let site = AgentSite.site(of: url) else { return nil }
    let read = Read()
    // Throws on an engine without DevTools (WebKit).
    guard let session = try? await browser.openDevToolsSession(receive: { [weak read] data in read?.receive(data) }) else { return nil }
    defer { session.close() }
    for (id, method) in [(1, "Runtime.enable"), (2, "Log.enable")] {
      guard let data = try? JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": [:], "sessionId": session.sessionID])
      else { return nil }
      session.send(data)
    }
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      read.done = done
      if read.answered.isSuperset(of: [1, 2]) { read.finish() }
      Task { @MainActor [weak read] in
        try? await Task.sleep(for: timeout)
        read?.finish()
      }
    }
    let errors = ReportPageErrors.collapse(read.entries)
    guard let file = ReportPageErrors.attachment(site: site, entries: errors) else { return nil }
    return Found(site: site, count: errors.count, file: file)
  }
}
