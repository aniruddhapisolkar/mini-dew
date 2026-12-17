import Foundation

/// A WebKit page's media sessions (the sidebar's player card), one per document that reported one: what the WebKit page's
/// watcher (`WebKitPageScripts`, `dewSession`) says, chosen the way a Chromium page's are (`DewBrowser
/// -recomputeMediaSession`). The page's session is the one playing (the latest to start when several do), else the one
/// that played last. Only a session of the main frame's document can offer Picture in Picture (where the toggle looks).
/// The page's own action handlers can't be seen from Dew's content world, so next and previous are never offered.
public struct WebKitMediaSessions: Equatable, Sendable {
  /// One document's report: `{"d": its id, "s": null | {"p": playing 1/0, "t": title, "a": artist, "c": a video that
  /// may go to Picture in Picture 1/0}}`.
  struct Report: Decodable {
    struct Session: Decodable {
      var p: Int
      var t: String?
      var a: String?
      var c: Int?
    }
    var d: String
    var s: Session?
  }

  struct Entry: Equatable, Sendable {
    var session: PageMediaSession
    var started: Int
  }

  private var entries: [String: Entry] = [:]
  private var starts = 0

  public init() {}

  /// The document whose session is the page's, and that session.
  public var current: (document: String, session: PageMediaSession)? {
    var best: (String, Entry)?
    for (id, entry) in entries {
      guard let b = best else { best = (id, entry); continue }
      let playing = entry.session.isPlaying, bestPlaying = b.1.session.isPlaying
      if playing != bestPlaying ? playing : entry.started > b.1.started { best = (id, entry) }
    }
    return best.map { ($0.0, $0.1.session) }
  }

  /// The reporting document's id, when `json` is a report.
  public static func document(in json: String) -> String? {
    guard json.utf8.count < 4096, let report = try? JSONDecoder().decode(Report.self, from: Data(json.utf8)), !report.d.isEmpty else { return nil }
    return report.d
  }

  /// A document's report (JSON, as the watcher posts it). False when it isn't one, or changed nothing.
  @discardableResult
  public mutating func apply(_ json: String, isMainFrame: Bool) -> Bool {
    guard json.utf8.count < 4096, let report = try? JSONDecoder().decode(Report.self, from: Data(json.utf8)),
          !report.d.isEmpty else { return false }
    guard let s = report.s else { return entries.removeValue(forKey: report.d) != nil }
    let session = PageMediaSession(isPlaying: s.p == 1, title: String((s.t ?? "").prefix(200)), artist: String((s.a ?? "").prefix(200)),
                                   hasVideo: isMainFrame && s.c == 1)
    var entry = entries[report.d] ?? Entry(session: session, started: 0)
    if session.isPlaying, !(entries[report.d]?.session.isPlaying ?? false) {
      starts += 1
      entry.started = starts
    }
    entry.session = session
    guard entries[report.d] != entry else { return false }
    entries[report.d] = entry
    return true
  }

  /// The main frame has a new document: its frames' sessions went with the old one.
  public mutating func reset() {
    entries.removeAll()
  }
}
