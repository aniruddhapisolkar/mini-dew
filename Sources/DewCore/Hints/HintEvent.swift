import Foundation

// Tips (the setting's name; "hints" in code): the tour after setup and the hints that follow it.
//
// Both are one engine (`HintEngine`): what the person does comes in as events, what to show comes out as effects, and
// what it learned about them is the ledger (`HintLedger`, `<user data>/hints.json`). Nothing here knows AppKit or the
// clock: the app (`HintSystem`) passes the time in and does what the effects say.

/// How an action was done: the key teaches nothing to someone who pressed it.
public enum HintVia: String, Codable, Sendable {
  case key, pointer, lazySearch, menu, other
  /// A classic shortcut used where Dew has its own key (⌘Z for Z): a key, but not the one "the Dew way" teaches.
  case classicKey
}

/// Something the person did that a hint counts, or that retires one. Successful actions of the person's own only: not
/// an import's, a restored session's, an agent's or the tour's.
public enum HintSignal: String, Codable, Sendable, CaseIterable {
  /// A page marked done with its ✓ or a menu.
  case doneByPointer
  /// A page marked done with its key.
  case doneByKey
  /// Another page picked in the sidebar by a click (the engine counts it from `HintEvent.pageSwitched`).
  case switchByPointer
  /// Went back and forth between the same two pages (the engine works it out from page switches).
  case flipBetweenTwoPages
  /// An open page picked in Lazy Search.
  case foundPageInLazySearch
  /// A page opened (new page, a link in a new page, from another app).
  case pageOpened
  /// A New Page opened by the person (⌘T, the New Page button): they are about to look for something.
  case newPageOpened
  case pagePinned = "pageLocked"  // its saved name
  case sideOpened
  case workspaceSwitched
  case workspaceCreated
  case tidyUsed
  case cheatSheetOpened
  /// A command run by its key (which one is `HintEvent.command`'s).
  case commandByKey
  /// Looked for something and left without it: Help closed with nothing picked, or Lazy Search closed on three words
  /// or more with nothing picked. (What was typed is never kept: only that it happened.)
  case lookedLost
  /// A question of the person's own sent to Dew Agent (typed, an example, or said).
  case dewAgentAsked
  // What sets off a hint the moment it happens (the person's own actions that lead to showing it), and what
  // retires it:
  /// Dew came back to the front after another app had it.
  case cameBackToDew
  /// Lazy Search opened from another app with its system-wide key.
  case searchedFromAnyApp
  /// A link the person clicked opened as a page of its own (⌘-click, a link that opens a new page). The engine says
  /// so as it makes the page: nothing watches the page for it.
  case linkOpenedPage
  /// A link opened over its page with ⌘⌥-click (not the Peeks a favorite or a pinned page open by themselves).
  case peekOpened
  /// A page in front began playing video with sound.
  case videoStarted
  /// A page moved to another workspace by hand (a drag, "Move to", the mini-window's "Open in").
  case pageMovedToWorkspace
  /// A link rule saved (the mini-window's "Open in" with Remember, Settings).
  case linkRuleSaved
  /// A folder made by hand (not Tidy's).
  case folderMade
  /// Clear ("Clean up") run on a workspace.
  case workspaceCleared
  /// Sidebar actively hidden by the person (top-bar button or shortcut, never showing or docking).
  case sidebarHidden
  /// Focus mode turned on (top-bar button or shortcut).
  case focusModeEntered
  /// A web page opened and marked Done shortly after in a regular workspace (a one-off lookup).
  case quickLookupDone
  /// Quick workspace opened by the person (shortcut, tile click, or ⌘-number).
  case quickOpened
  /// A page saved to Shelves (freshly inserted into Unsorted).
  case pageSavedToShelves
  /// Shelves opened or searched.
  case shelvesOpened
  /// A page opened from another app moved by hand into another regular workspace.
  case externalPageMovedToWorkspace
  /// A page popped out into a mini-window (shortcut, menu, or drag).
  case pagePoppedOut
  /// Entered Site Search via Tab in Lazy Search.
  case siteSearchUsed
  /// Opened a Hindsight passage hit from Lazy Search.
  case hindsightUsed
  /// Opened the Ctrl-Tab Recent Pages switcher.
  case recentPagesOpened
  /// Opened the bottom-right "+" Create menu in the sidebar.
  case sidebarCreateOpened
  /// Interacted with the sidebar Now Playing mini media player card.
  case mediaPlayerUsed
  /// The sidebar Now Playing card appeared for a background media page.
  case mediaCardShown
  /// Archived a workspace.
  case workspaceArchived
  /// Used Hold-Command Link Previews.
  case magicPreviewUsed
  /// Opened the Agents hub workspace.
  case agentsHubOpened
  /// Started a chat from New chat in the Agents hub.
  case agentsChatStarted
  /// Used Send to Agent element picker.
  case agentPickedElement
  /// An agent thread opened a page inside its folder in the Agents hub.
  case agentThreadOpenedPage
  /// Opened an agent thread's page beside its chat in the Agents hub.
  case agentThreadSideOpened
  /// An agent asked for input while the person was in another workspace.
  case agentWaiting
  /// Replied to a waiting agent through Lazy Search.
  case agentRepliedFromSearch
  /// A link from another app, or a page Dew opened for the account, landed in Junk drawer.
  case linkArrivedInJunkDrawer
  /// Dew Help was opened.
  case helpOpened
  /// Two pages were paired together into one split row (attached side page).
  case pagesPaired
}

/// Inline text, highlighted keyword, keycap, or control-icon segment shared by hint cards, tour cards, and compact tip toasts.
public enum HintTextPart: Equatable, Sendable {
  case text(String)
  /// Highlighted keyword or action (parsed from `**…**` in catalog copy), rendered semibold in accent ink.
  case emphasis(String)
  case keys([String])
  /// A control's own icon in the words (`{more}`: the ⋯ button's; `{done}`: a row's ✓).
  case icon(String)
}

/// Why a hint must wait: the moments Dew stays quiet. Any one of them is enough.
public struct HintBusy: OptionSet, Codable, Sendable, Hashable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }

  /// A key or an input method in the last few seconds, or a field has the keyboard.
  public static let typing = HintBusy(rawValue: 1 << 0)
  /// The pointer is down, dragging or scrolling.
  public static let pointer = HintBusy(rawValue: 1 << 1)
  /// A modal, Lazy Search, a menu or a popup is open.
  public static let modal = HintBusy(rawValue: 1 << 2)
  public static let focusMode = HintBusy(rawValue: 1 << 3)
  /// The window with the keyboard is a mini-window.
  public static let miniWindow = HintBusy(rawValue: 1 << 4)
  /// A private workspace or page is in front.
  public static let privatePage = HintBusy(rawValue: 1 << 5)
  /// A page in sight plays video, is full screen, or uses the camera, the microphone or the screen.
  public static let media = HintBusy(rawValue: 1 << 6)
  /// Dew isn't the app in front, or its main window isn't the one with the keyboard.
  public static let inactive = HintBusy(rawValue: 1 << 7)
  /// An agent is driving a page.
  public static let agent = HintBusy(rawValue: 1 << 8)
  /// Signed out, setup, a permission guide, a page's error or comeback card: something more important is up.
  public static let attention = HintBusy(rawValue: 1 << 9)
  /// The window is being resized or is in full screen's transition.
  public static let resizing = HintBusy(rawValue: 1 << 10)
}

/// A number about the app right now that a hint's rule reads.
public enum HintStat: String, Codable, Sendable {
  /// Pages of the workspace in front.
  case pagesInWorkspace
  /// Pages in front that Clear would actually close (`PinnedSection.isClearTarget`).
  case clearablePagesInWorkspace
  /// Workspaces the person can go to (not the private or special ones).
  case workspaces
  /// The main window's width in points.
  case windowWidth
  /// 1 when the page list of the workspace in front is longer than the sidebar shows (it scrolls): too many pages
  /// for this window, whatever their number.
  case pageListOverflows
  /// The most pages of one site among the workspace's loose pages (not pinned, not in a folder).
  case pagesOfOneSite
  // The engine's own (from the ledger):
  case sessions, activeDays, distinctKeyCommands
}

/// A yes/no about the app right now.
public enum HintFlag: String, Codable, Sendable {
  /// Tidy may ask Dew about the workspace in front (signed in, Tidy on, not incognito or one of Dew's own,
  /// and `canTidy` holds without Tidy already running).
  case dewAgentOn
  /// Ask Dew is on (Settings › AI): the chat can be opened.
  case askDewOn
  /// The current workspace is a regular user workspace (not Junk drawer, Private, Agent hub, or Playground).
  case regularWorkspace
  /// Global Lazy Search from anywhere is enabled and has a bound shortcut.
  case globalSearchReady
  /// The sidebar is currently hidden and Focus mode is off.
  case sidebarHiddenNow
  /// Split screen is not currently open in this window.
  case splitClosed
  /// The current workspace is the Agents hub.
  case inAgentsHub
  /// The user has connected at least one external agent or already has agent threads.
  case hasConnectedAgent
  /// The sidebar Now Playing card is currently shown in this window.
  case mediaCardVisible
  /// The key main window's sidebar footer is open and free of higher-priority cards (update / crash note).
  case sidebarFooterFree
  /// Link Previews (hold Command over a link) is enabled in Settings › AI.
  case previewsOn
  /// At least one agent question is currently waiting for a reply in Lazy Search.
  case agentQuestionWaiting
  /// The active Main page row in front is a clearable target (`PinnedSection.isClearTarget`).
  case activePageClearable
  /// Attached side pages (drag a page onto another row to pair them) are active in this build.
  case attachedPagesEnabled
}

/// A control a hint points at. The app reports which are on screen (`HintContext.visibleAnchors`): a hint never
/// brings its control into view, it waits for it.
public enum HintAnchorID: String, Codable, Sendable, CaseIterable {
  case workspaceRow, tidyBroom, activePageRow, playgroundPageRow, dewAgentButton
  /// The New Page row in the sidebar's page list (not the Side section's): a click opens a New Page with Lazy Search
  /// over it. The tour's Lazy Search step and the Lazy Search tips point at it (decided 2026-12-05: the Lazy Search
  /// button went, almost nobody clicked it).
  case newPageButton
  /// A loose page belonging to the site with ≥3 pages (`folder` tip).
  case folderTarget
  /// "Clear", beside the broom.
  case clearButton
  /// The All workspaces button (the sheet "See every workspace" is about).
  case allWorkspacesButton
  /// The Quick workspace tile (bottom bar or workspace rail).
  case quickButton
  /// The Focus mode button in the top bar.
  case focusModeButton
  /// The bottom-right "+" Create menu button in the sidebar.
  case sidebarCreateButton
  /// The Now Playing mini media player card in the sidebar.
  case nowPlayingCard
  /// The Agents hub workspace tile (bottom bar or workspace rail).
  case agentsHubButton
  /// The "+ New chat" row inside the Agents hub sidebar.
  case agentsNewChatButton
  /// The bottom bar's first workspace button, back to the workspace this window showed before
  /// (`SidebarRecentWorkspaceButton`): the tour's Workspaces step points at it for the way back.
  case recentWorkspaceButton
  /// The sidebar's parts, top to bottom (favorites, the workspace's name, the page list): the tour's sidebar step rings
  /// them all.
  case sidebarParts
  /// Each part of the sidebar on its own, for the sidebar step that circles the sections one at a time as the person
  /// clicks through: "Drop here to lock", the page list's drop area and the Side one. (Not the favorites: setup's "Pick
  /// your apps" teaches them.)
  case sidebarPinned = "sidebarLocked"  // its saved name
  case sidebarPages, sidebarSide
  /// The exact control a tour step asks for, circled: the ✓ on the practice page's row, and the tile of the workspace
  /// the person goes back to.
  case practiceDoneButton, homeWorkspaceTile
  /// Dew Agent's Set Up with Dew bubble: the tour's Set Up with Dew step points at it.
  case dewAgentSetupPrompt
  /// The + (New chat) in the header of Dew Agent's panel on a chat: Set Up with Dew's card rings it while that chat has
  /// something in it, so its prompts (Set Up's among them) come back in a new one.
  case dewAgentNewChat
  /// The setup's plan in its Dew Agent chat, by its Open and Apply: the tour's Sort with Dew step rings
  /// them once onboarding's setup has its plan.
  case dewAgentSetupPlan
  /// The top bar's sidebar button: a tour step in the sidebar rings it while the sidebar is closed, to ask for it back.
  case sidebarToggle
}

/// What the app is like at the moment an event arrives.
public struct HintContext: Sendable, Equatable {
  /// Settings › Tips.
  public var tipsOn: Bool
  /// Settings › Reduce informational hints.
  public var reduceHints: Bool
  public var busy: HintBusy
  public var stats: [HintStat: Int]
  public var flags: Set<HintFlag>
  public var visibleAnchors: Set<HintAnchorID>

  public init(tipsOn: Bool = true, reduceHints: Bool = false, busy: HintBusy = [], stats: [HintStat: Int] = [:],
              flags: Set<HintFlag> = [], visibleAnchors: Set<HintAnchorID> = []) {
    self.tipsOn = tipsOn; self.reduceHints = reduceHints; self.busy = busy; self.stats = stats; self.flags = flags
    self.visibleAnchors = visibleAnchors
  }
}

/// How a card left the screen.
public enum HintEnding: String, Codable, Sendable {
  /// "Got it!"
  case gotIt
  /// "Later"
  case later
  /// Hidden because its moment passed (a quiet moment began, its control or window went away): nobody's choice. Hints
  /// never time out.
  case withdrawn
}

/// Who the tour is for.
public enum TourCohort: String, Codable, Sendable {
  /// Started with an empty sidebar.
  case fresh
  /// Brought pages and workspaces over from another browser.
  case imported
}

public enum HintEvent: Sendable, Equatable {
  /// Dew opened: a new session. `ordinary`: the person opened it (not the updater restarting it, or a launch after a
  /// crash): only those count against a tour that isn't moving on.
  case launched(ordinary: Bool)
  /// The person did something in Dew that nothing here counts (went to an address, scrolled the sidebar): they're here.
  case activity
  /// The person did something countable.
  case signal(HintSignal)
  /// Another page came to the front. `page` is an opaque number for it, never stored.
  case pageSwitched(page: Int, via: HintVia)
  /// The person ran a command (not a script, an agent or a test). What the command did is said by its own signal, where
  /// it succeeded (`HintSignal.cheatSheetOpened`, `.tidyUsed`): running one isn't doing it.
  case command(CommandID, via: HintVia)
  /// A panel was opened with the pointer and its command has a key ("Next time, use the shortcut!"), or a classic
  /// shortcut was used where Dew has its own ("Next time, try the Dew way!"): `classic`.
  case shortcutChance(CommandID, classic: Bool)
  /// Something about the context changed (a modal closed, the app came to the front): look again.
  case contextChanged
  /// The time the engine asked for (`HintEffect.wake`) has come.
  case wake
  // The card on screen:
  case presented(token: Int)
  /// The app couldn't show it (its control went away): no harm done.
  case notPresented(token: Int)
  case ended(token: Int, HintEnding, visibleFor: TimeInterval)
  // The tour:
  /// Setup finished (`OnboardingSystem.finish`). `tour`: start it (not for a returning account).
  case setupFinished(cohort: TourCohort, tour: Bool)
  /// Help › Restart walkthrough.
  case tourRestart(cohort: TourCohort)
  /// A step finished (`performed`: true only when the person did the skill themselves; false for Show me, already-open
  /// panels, or left-out/configuration bypasses).
  case tourStepDone(TourStep, performed: Bool)
  /// "Skip tour", the `endWalkthrough` command.
  case tourSkip
  /// "Skip tour" with Set Up with Dew's tick kept: the tour goes straight to that step's card, a later one
  /// (it was asked for on the welcome card; skipping the tour isn't saying no to it).
  case tourSkipTo(TourStep)
  /// The finale's "Start browsing".
  case tourFinish
  /// Settings › Reset tips.
  case reset
  /// Another teaching surface of Dew's showed (Hindsight's one-time offer, which asked first:
  /// `HintSystem.mayShowOtherTeaching`): it counts against the day, the week and the gap between hints.
  case outsideTeaching
}

/// What the app should do now.
public enum HintEffect: Sendable, Equatable {
  /// Show this hint. Answer with `.presented` or `.notPresented`.
  case present(HintPresentation)
  /// Take the card down. `mastered`: the person just did what it teaches (the card may celebrate on its way out).
  case withdraw(token: Int, mastered: Bool)
  case tour(TourEffect)
  /// Send `.wake` after this long (replaces an earlier one).
  case wake(after: TimeInterval)
  /// The ledger changed in a way worth writing down.
  case save
}

public struct HintPresentation: Sendable, Equatable {
  public var token: Int
  public var hint: HintID
  /// The command a per-command hint is about (`HintID.shortcut`'s).
  public var command: CommandID?
  public init(token: Int, hint: HintID, command: CommandID? = nil) {
    self.token = token; self.hint = hint; self.command = command
  }
}

public enum TourEffect: Sendable, Equatable {
  /// Show this step's card (and make the Playground if it isn't there).
  case show(TourStep, cohort: TourCohort, resumed: Bool)
  /// The tour is over: take its card down and put the Playground away.
  case end(completed: Bool)
}
