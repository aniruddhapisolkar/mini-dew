import Foundation
import Observation

/// The pages that have a media session now (`TabLiveState.mediaSession`), for whoever lists them (each window's player
/// card): observable, so a page starting or ending one is seen without watching every page.
@MainActor
@Observable
public final class MediaSessionPages {
  public private(set) var tabIDs: [UUID] = []

  public init() {}

  func set(_ id: UUID, hasSession: Bool) {
    if hasSession {
      if !tabIDs.contains(id) { tabIDs.append(id) }
    } else if let index = tabIDs.firstIndex(of: id) {
      tabIDs.remove(at: index)
    }
  }
}

/// Which page a window's player card is for (the card at the bottom of the sidebar), as plain values.
///
/// A page gets the card when it plays while this window isn't showing it: left playing, or started in the background.
/// It keeps it through a pause, for `pausedLife`; a page paused before it was left never gets one. The card goes when
/// the window shows the page again, when its media ends or leaves (after `endGrace`: between two tracks the card
/// stays), when the page closes, and when it's hidden with the card's ✕ (until the page is played again). Of several,
/// the page that started playing last.
public struct NowPlayingBoard: Equatable, Sendable {
  /// A page with a browser, as the window sees it now.
  public struct Page: Equatable, Sendable {
    public var id: UUID
    /// nil: no session now (the board still tracks the page through `endGrace`).
    public var session: PageMediaSession?
    /// When its session last started playing.
    public var startedAt: Date?
    /// Since when it's paused; nil while it plays.
    public var pausedAt: Date?
    /// On screen for this window: in one of its panes, in a mini-window that can be seen or a Peek, in its own
    /// full-screen window.
    public var isShownHere: Bool
    /// May show in this window at all (a private page only in its own workspace's window; never an archived one).
    public var isAllowedHere: Bool
    /// Hidden with the card's ✕.
    public var isDismissed: Bool
    public init(id: UUID, session: PageMediaSession?, startedAt: Date? = nil, pausedAt: Date? = nil, isShownHere: Bool = false,
                isAllowedHere: Bool = true, isDismissed: Bool = false) {
      self.id = id; self.session = session; self.startedAt = startedAt; self.pausedAt = pausedAt
      self.isShownHere = isShownHere; self.isAllowedHere = isAllowedHere; self.isDismissed = isDismissed
    }
  }

  /// What the card shows.
  public struct Card: Equatable, Sendable {
    public var id: UUID
    public var session: PageMediaSession
    public init(id: UUID, session: PageMediaSession) {
      self.id = id
      self.session = session
    }
  }

  /// Leaving a playing page: the card comes after this (a quick hop through pages shows none).
  public static let showDelay: TimeInterval = 0.4
  /// The session ended or left with the page still there: the card stays this long (the next track starts one again),
  /// shown paused meanwhile. Only for a page that says nothing in between: a player loading what comes next (YouTube
  /// from an ad to the video, 6 to 8 s) keeps its session, not playing, for as long as it loads (`kMediaObserver`).
  public static let endGrace: TimeInterval = 1.5
  /// A paused page's card, and the page itself (`SuspensionPolicy.pausedMediaKeep`), last this long.
  public static let pausedLife: TimeInterval = 30 * 60

  private struct Entry: Equatable, Sendable {
    /// Playing while not shown here, since then; the card comes `showDelay` later.
    var hiddenPlayingSince: Date?
    var hasCard = false
    /// The last session seen (shown through `endGrace`).
    var session: PageMediaSession
    var startedAt: Date
    /// The session went away, then.
    var endedAt: Date?
    var isDismissed = false
  }
  private var entries: [UUID: Entry] = [:]

  public init() {}

  /// The card after this update, and when to update again though nothing changed (a delay or a life running out).
  public mutating func update(_ pages: [Page], now: Date) -> (card: Card?, next: Date?) {
    var next: Date?
    func wake(_ date: Date) { next = min(next ?? date, date) }
    var seen: Set<UUID> = []
    for page in pages {
      seen.insert(page.id)
      guard page.isAllowedHere, !page.isShownHere else { entries[page.id] = nil; continue }
      guard let session = page.session else {
        // No session: a page with the card keeps it for a moment.
        guard var entry = entries[page.id], entry.hasCard else { entries[page.id] = nil; continue }
        let ended = entry.endedAt ?? now
        guard now.timeIntervalSince(ended) < Self.endGrace else { entries[page.id] = nil; continue }
        entry.endedAt = ended
        // Nothing plays: the card says so (its play button and notes follow it).
        entry.session.isPlaying = false
        entry.isDismissed = page.isDismissed
        entries[page.id] = entry
        wake(ended.addingTimeInterval(Self.endGrace))
        continue
      }
      var entry = entries[page.id] ?? Entry(session: session, startedAt: page.startedAt ?? now)
      entry.session = session
      entry.startedAt = page.startedAt ?? entry.startedAt
      entry.endedAt = nil
      entry.isDismissed = page.isDismissed
      if session.isPlaying {
        if !entry.hasCard {
          let since = entry.hiddenPlayingSince ?? now
          entry.hiddenPlayingSince = since
          if now.timeIntervalSince(since) >= Self.showDelay { entry.hasCard = true } else { wake(since.addingTimeInterval(Self.showDelay)) }
        }
      } else {
        entry.hiddenPlayingSince = nil
        // Paused without ever having the card (paused, then left): none. With it: for `pausedLife`.
        guard entry.hasCard else { entries[page.id] = nil; continue }
        if let pausedAt = page.pausedAt {
          let end = pausedAt.addingTimeInterval(Self.pausedLife)
          guard now < end else { entries[page.id] = nil; continue }
          wake(end)
        }
      }
      entries[page.id] = entry
    }
    // Closed, freed, crashed: gone at once.
    for id in entries.keys where !seen.contains(id) { entries[id] = nil }
    let best = entries.filter { $0.value.hasCard && !$0.value.isDismissed }
      .max { ($0.value.startedAt, $0.key.uuidString) < ($1.value.startedAt, $1.key.uuidString) }
    return (best.map { Card(id: $0.key, session: $0.value.session) }, next)
  }

  /// The pages the board follows (a page it follows is passed to `update` even without a session).
  public var trackedIDs: Set<UUID> { Set(entries.keys) }
}
