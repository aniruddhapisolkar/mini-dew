import Foundation

/// Where Dew's own code says what the person just did (`HintEvent`), at the place it succeeded: `BrowserActions`, the
/// command environment, Lazy Search and Tidy hold one, and the app's `HintSystem` listens (`sink`).
///
/// Only the person's own actions count. What a script, an agent, the `dew` tool, a restore, an import or Undo does goes
/// through the same code: those wrap their work in `automated`, or the app says so through `isAutomatedElsewhere`, and
/// nothing they do is reported.
@MainActor
public final class HintReporter {
  /// The app's `HintSystem`. Nil: nobody listens (tests, previews, Tips off for this launch).
  public var sink: (@MainActor (HintEvent) -> Void)?
  /// A link from another app that landed in Junk drawer before anyone listened (a link that launched Dew): the app's
  /// `HintSystem` is told it after its launch (`releaseHeldLinkArrival`), so its tip isn't lost.
  private var heldLinkArrival = false
  /// A page of the person's own picking in Lazy Search, by id (the tour's first step is about one page).
  public var onLazySearchPick: (@MainActor (UUID) -> Void)?
  /// A page the person marked done, by id and its workspace's id (the tour's Done step credits any page in the stage).
  public var onPageDone: (@MainActor (UUID, UUID) -> Void)?
  /// A page the person sent to the side, by id (the tour's split step is about a practice page, in its own window).
  public var onSideOpened: (@MainActor (UUID) -> Void)?
  /// A page came to the front by the person's own doing (the app counts the pages they keep coming back to).
  public var onPageSwitch: (@MainActor (UUID, HintVia) -> Void)?
  /// The app's own ways of knowing someone else is acting (a `dew` command's task, keys it posted).
  public var isAutomatedElsewhere: (@MainActor () -> Bool)?
  /// Whether the most recent audible video playback started in the Side pane (so Pop-out picks the Side shortcut even if Main also plays).
  public var lastVideoStartedInSide = false

  private var automatedDepth = 0

  public init() {}

  /// Someone other than the person is acting right now: nothing is reported.
  public var isAutomated: Bool { automatedDepth > 0 || isAutomatedElsewhere?() == true }

  /// Runs `body` as not the person's doing (Undo, a restore, an import, the tour's own "Show me").
  public func automated<T>(_ body: () throws -> T) rethrows -> T {
    automatedDepth += 1
    defer { automatedDepth -= 1 }
    return try body()
  }

  /// For work that waits (`await`) in the middle: every `beginAutomated` gets its `endAutomated`.
  public func beginAutomated() { automatedDepth += 1 }
  public func endAutomated() { automatedDepth = max(0, automatedDepth - 1) }

  public func report(_ event: HintEvent) {
    guard !isAutomated else { return }
    guard let sink else {
      if case .signal(.linkArrivedInJunkDrawer) = event { heldLinkArrival = true }
      return
    }
    sink(event)
  }

  public func signal(_ signal: HintSignal) { report(.signal(signal)) }

  /// Tells the listener a link arrival held from before it listened (`heldLinkArrival`), once. The `HintSystem` calls it
  /// right after its launch event, so the arrival counts in this launch's session.
  public func releaseHeldLinkArrival() {
    guard heldLinkArrival, let sink else { return }
    heldLinkArrival = false
    sink(.signal(.linkArrivedInJunkDrawer))
  }

  /// An agent-side event that teaches a workflow to the person (e.g. an agent thread opening a page or asking a question):
  /// bypasses `isAutomatedElsewhere` (the agent's own `dew` call), while still respecting explicit `automated` scopes.
  public func agentSignal(_ signal: HintSignal) {
    guard let sink, automatedDepth == 0 else { return }
    sink(.signal(signal))
  }

  /// Another page is in front and the person put it there (`via`: a sidebar click, a key, Lazy Search).
  public func pageSwitched(_ tabID: UUID, via: HintVia) {
    guard sink != nil, !isAutomated else { return }
    onPageSwitch?(tabID, via)
    report(.pageSwitched(page: tabID.hashValue, via: via))
  }

  /// A page was marked done and left its workspace (its ✓, its key, a menu, Clear).
  public func pageDone(_ tabID: UUID, workspaceID: UUID) {
    guard sink != nil, !isAutomated else { return }
    onPageDone?(tabID, workspaceID)
  }

  /// A page went to the side and the split is open (its key, a drag onto the page, a menu, a page opened there).
  public func sideOpened(_ tabID: UUID) {
    guard sink != nil, !isAutomated else { return }
    onSideOpened?(tabID)
    report(.signal(.sideOpened))
  }

  /// An open page was picked in Lazy Search and is in front now.
  public func lazySearchPicked(_ tabID: UUID) {
    guard sink != nil, !isAutomated else { return }
    onLazySearchPick?(tabID)
    report(.signal(.foundPageInLazySearch))
    pageSwitched(tabID, via: .lazySearch)
  }
}
