import AppKit
import DewCore

/// What agents point out to the person on pages (`dew point`, `dew ask-human --point`), drawn by `AgentPointOverlay` in
/// Dew's layer over the page. Which ones are up and until when is
/// `AgentPointingBook`'s; where each is on the page comes from the page (`DewCommands+Point`), in its CSS pixels, so the
/// overlay places it at whatever size and zoom the view has when it draws.
extension AgentPresence {
  struct Pointing: Equatable, Sendable {
    var style: AgentPointing.Style
    /// The tag's label, or the note.
    var text: String?
    /// Who drew it, in the session's color.
    var agent: String
    var color: AgentColor?
    /// The element's (or area's) box in the top document's CSS pixels; nil while it isn't on the page (removed, hidden).
    var rect: CGRect?
    /// Where what follows the element on its line ends (a heading's "[edit]"), CSS pixels like `rect`; nil when nothing does.
    var lineEnd: Double?
    /// The page's viewport then (`AgentCursorGeometry.PageFacts` without a rect).
    var innerWidth: Double
    var visualScale: Double = 1
    var visualOffset: CGPoint = .zero
    /// Where the note goes, CSS pixels in the viewport (`--at`); nil: Dew places it.
    var noteAt: CGPoint?
    /// From a question's banner (`ask-human --point`): an arrow from it.
    var fromQuestion = false
    /// Its id is taken while the page is asked where it is (`DewCommands.place`): nothing to draw or list yet.
    var pending = false
    /// The page's site, said on the note (`--site`).
    var site: String?
    /// Where the page itself is in its view while DevTools is docked beside it (`AgentPresence.pageFrame`, set as it's
    /// read); nil: the whole view.
    var pageFrame: CGRect?

    var facts: AgentCursorGeometry.PageFacts {
      AgentCursorGeometry.PageFacts(rect: rect, point: nil, innerWidth: innerWidth, visualScale: visualScale, visualOffset: visualOffset,
                                    pageFrame: pageFrame)
    }
  }

  typealias PointingBook = AgentPointingBook<AgentCallerKey, Pointing>

  /// What's up on a page, oldest first, placed for where the page is in its view now (`pageFrame`).
  func pointings(on tabID: UUID) -> [PointingBook.Entry] {
    let entries = pointingBook.entries(on: tabID)
    guard let frame = pageFrame?(tabID) else { return entries }
    return entries.map { var entry = $0; entry.item.pageFrame = frame; return entry }
  }

  /// `key` pointed something out on the page: its pointer there steps aside, so it isn't left on a control the
  /// person is told to press; it comes back with the agent's next input.
  func pointerStepsAside(on tabID: UUID, for key: AgentCallerKey) {
    guard cursors[tabID] != nil, marks[tabID]?.key == key else { return }
    cursors[tabID] = nil
  }

  func changePointings(_ change: (inout PointingBook) -> Void) {
    var book = pointingBook
    change(&book)
    guard book != pointingBook else { return }
    let before = Set(pointingBook.pages.keys)
    pointingBook = book
    // Apart from the book, which changes with every move: a question's banner reads only this.
    let questions = Set(book.pages.values.joined().compactMap(\.question))
    if questions != pointedQuestions { pointedQuestions = questions }
    keepPointingClockGoing()
    // A page with none left stops being watched.
    for page in before.subtracting(book.pages.keys) { pointingsEnded?(page) }
  }

  /// The page moved them (scrolled, zoomed, laid out again): their boxes now, by id.
  func pointingsMoved(on tabID: UUID, rects: [String: CGRect?], lineEnds: [String: Double?] = [:], innerWidth: Double,
                      visualScale: Double, visualOffset: CGPoint) {
    changePointings { book in
      for (id, rect) in rects {
        book.update(id, on: tabID) {
          $0.rect = rect; $0.lineEnd = lineEnds[id] ?? nil
          $0.innerWidth = innerWidth; $0.visualScale = visualScale; $0.visualOffset = visualOffset
        }
      }
    }
  }

  /// Takes them down as their time comes.
  private func keepPointingClockGoing() {
    pointingClock?.cancel()
    guard let next = pointingBook.nextExpiry else { pointingClock = nil; return }
    pointingClock = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(max(0.05, next.timeIntervalSinceNow)))
      guard !Task.isCancelled, let self else { return }
      self.changePointings { $0.expire(now: Date()) }
    }
  }
}
