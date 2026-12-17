import Foundation

/// When a page has been read: the time each page spends in front of
/// the person (the page shown in the key window while Dew is the active app), summed per page and address. A page is
/// kept once it reaches `HindsightRules.readAfter`, again at most every `keepEvery` while it stays in front, and once
/// more when it leaves the front if it was read on since (what was read after the first keep: a long article, a page
/// that grows). Pure and clock-driven, so it's tested without a browser.
public struct HindsightReading: Sendable {
  public struct Due: Equatable, Sendable {
    public var tabID: UUID
    public var url: URL
    public init(tabID: UUID, url: URL) { self.tabID = tabID; self.url = url }
  }

  struct Page {
    var url: URL
    var read: TimeInterval = 0
    var keptAt: TimeInterval?
  }

  /// Per page: its address now and the time read there.
  private var pages: [UUID: Page] = [:]
  /// The page in front and since when.
  private var front: (tabID: UUID, since: Date)?

  public init() {}

  /// The page in front changed (nil: none, Dew isn't the active app, its window isn't key, a sheet covers it...).
  /// Returns what's due: the page that left, when it was read on since its last keep.
  /// `paused` (Hindsight paused): no page counts as in front, so what's read meanwhile doesn't add up toward a keep after
  /// the pause either.
  public mutating func setFront(_ tabID: UUID?, url: URL?, at now: Date, paused: Bool = false) -> [Due] {
    if paused { return setFront(nil, url: nil, at: now) }
    if let front, front.tabID == tabID, pages[front.tabID]?.url == url { return tick(at: now) }
    var due = settle(at: now, leaving: true)
    front = nil
    if let tabID, let url {
      if pages[tabID]?.url != url { pages[tabID] = Page(url: url) }
      front = (tabID, now)
      due += tick(at: now)
    }
    return due
  }

  /// A page moved to another address (a link, a single-page app's route): what was read at the old one may be due, and
  /// the time starts again.
  public mutating func navigated(_ tabID: UUID, to url: URL, at now: Date) -> [Due] {
    guard pages[tabID]?.url != url else { return [] }
    if front?.tabID == tabID {
      let due = settle(at: now, leaving: true)
      pages[tabID] = Page(url: url)
      front = (tabID, now)
      return due
    }
    pages[tabID] = Page(url: url)
    return []
  }

  /// The page closed: nothing more of it.
  public mutating func closed(_ tabID: UUID) {
    pages[tabID] = nil
    if front?.tabID == tabID { front = nil }
  }

  /// Time passed: the page in front, when it reaches the read mark or has been read on for `keepEvery` since its keep.
  public mutating func tick(at now: Date) -> [Due] {
    settle(at: now, leaving: false)
  }

  /// A keep that couldn't happen now (the page was loading, or covered): asked again at the next tick.
  public mutating func postpone(_ tabID: UUID) {
    guard var page = pages[tabID], page.keptAt != nil else { return }
    page.keptAt = nil
    pages[tabID] = page
  }

  /// Adds the front period so far to its page and says what's due.
  private mutating func settle(at now: Date, leaving: Bool) -> [Due] {
    guard let front, var page = pages[front.tabID] else { return [] }
    page.read += max(0, now.timeIntervalSince(front.since))
    self.front = (front.tabID, now)
    var due: [Due] = []
    let mark = HindsightRules.readAfter
    if page.read >= mark {
      if let keptAt = page.keptAt {
        let since = page.read - keptAt
        if since >= HindsightRules.keepEvery || (leaving && since >= mark) {
          page.keptAt = page.read
          due.append(Due(tabID: front.tabID, url: page.url))
        }
      } else {
        page.keptAt = page.read
        due.append(Due(tabID: front.tabID, url: page.url))
      }
    }
    pages[front.tabID] = page
    return due
  }
}
