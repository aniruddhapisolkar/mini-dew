import Foundation

/// A hint's name, as the ledger keeps it. Never rename one that shipped: the ledger would forget who learned it.
public struct HintID: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
  public let rawValue: String
  public init(rawValue: String) { self.rawValue = rawValue }
  public init(stringLiteral value: String) { self.rawValue = value }
  public var description: String { rawValue }

  // Set off by what the person just did:
  /// Site Search beside the matching row in Lazy Search (e.g. typing "youtube").
  public static let siteSearch: HintID = "site-search"
  /// Lazy Search from anywhere (Footer Strip when returning to Dew, or inside a 2nd+ Mini Window).
  public static let lazyAnywhere: HintID = "lazy-anywhere"
  /// The Workspaces sheet, for someone with three or more workspaces.
  public static let overview: HintID = "overview"
  /// Quick workspace, for someone doing repeated one-off lookups in a regular workspace.
  public static let quick: HintID = "quick"
  /// Bottom-right "+" Create menu in the sidebar.
  public static let sidebarCreate: HintID = "sidebar-create"
  /// Sidebar Now Playing mini media player card.
  public static let mediaPlayer: HintID = "media-player"
  /// Ctrl-Tab Recent Pages switcher, for someone flipping between pages.
  public static let recentPages: HintID = "recent-pages"
  /// Ask Hindsight beside the "From pages you read" passage rows in Lazy Search.
  public static let hindsight: HintID = "hindsight"
  /// Archiving finished workspaces, for someone with four or more workspaces.
  public static let archiveWorkspace: HintID = "archive-workspace"
  /// Hold-Command Link Previews when Dew Agent is on.
  public static let magicPreviews: HintID = "magic-previews"
  /// Open the Agents hub workspace from the bottom bar.
  public static let agentsHub: HintID = "agents-hub"
  /// Inside Agents hub: start any agent from + New chat.
  public static let agentsNewChat: HintID = "agents-new-chat"
  /// Inside Agents hub: point at any page element with Send to Agent.
  public static let agentsSendToAgent: HintID = "agents-send-to-agent"
  /// Inside Agents hub: inspect a thread's pages side by side.
  public static let agentsSideBySide: HintID = "agents-side-by-side"
  /// Reply to a waiting agent from Lazy Search without switching workspaces.
  public static let agentsReplyAnywhere: HintID = "agents-reply-anywhere"
  /// ⌥⌘-click, for someone who opens link after link as pages.
  public static let peek: HintID = "peek"
  /// A page out in its own small window, for someone whose video just began.
  public static let popOut: HintID = "pop-out"
  /// A folder, for a page list that no longer fits and has a site's pages in a row.
  public static let folder: HintID = "folder"
  public static let tidy: HintID = "tidy"
  /// Clear, for a page list that no longer fits.
  public static let clear: HintID = "clear"
  /// Shelves, for someone who just saved a page for later.
  public static let shelves: HintID = "shelves"
  /// Waypoints, for someone who moves links from other apps between workspaces by hand.
  public static let sendHome: HintID = "send-home"
  /// Focus mode, for someone who repeatedly hides the sidebar.
  public static let focus: HintID = "focus"
  public static let cheatSheet: HintID = "cheat-sheet"
  // Progressive / tour-backup hints (skip/rush-safe):
  public static let doneKey: HintID = "done-key"
  public static let findPage: HintID = "find-page"
  public static let markDone: HintID = "mark-done"
  public static let workspace: HintID = "workspace"
  /// Links from other apps land in Junk drawer. Deliberately an id of its own, apart from the External links card's,
  /// so someone who saw that card learns where they go now.
  public static let linksInJunkDrawer: HintID = "links-in-junk-drawer"
  public static let split: HintID = "split"
  /// Attached side pages: pair two pages into one shared sidebar row that always opens side by side.
  public static let pairPages: HintID = "pair-pages"
  public static let askDew: HintID = "ask-dew"
  public static let tourSkipped: HintID = "tour-skipped"
  /// "Faster with a shortcut": one hint for every command, remembered per command (`HintLedger.shortcuts`).
  public static let shortcut: HintID = "shortcut"
  /// "Try Dew’s single-key way": a classic shortcut used where Dew has its own.
  public static let dewWay: HintID = "dew-way"
}

/// Whether Ask Dew can answer right now in the active window (evaluates build support, AI setting, page/workspace
/// privacy, and whether the Dew Agent panel is already open so copy never tells someone to press a toggle key that closes it).
public enum AskDewAvailability: Sendable, Equatable {
  case ready(panelOpen: Bool)
  case aiOff
  case unavailable
}

/// How far back a count looks.
public enum HintWindow: Sendable, Equatable {
  /// Since Dew opened (or since half an hour away from it).
  case session
  case seconds(TimeInterval)
  case ever
}

/// A hint's rule, as data: it can be printed, compared and tested, and the catalog stays `Sendable`.
public indirect enum HintCondition: Sendable, Equatable {
  case count(HintSignal, atLeast: Int, within: HintWindow)
  case stat(HintStat, atLeast: Int)
  case statAtMost(HintStat, Int)
  case flag(HintFlag)
  case all([HintCondition])
}

public enum HintStyle: String, Sendable {
  /// The nudge card, beside the control it's about.
  case card
  /// One line and its keys, where toasts show.
  case compact
}

public struct HintCopy: Sendable, Equatable {
  /// SF Symbol.
  public var icon: String
  public var title: String
  /// One or two short sentences explaining what the feature does, why it matters, and how to use it.
  /// `{keys}` stands for the hint's command's keycaps (or `staticKeys`), `{command}` for a per-command hint's title.
  public var body: String
  /// What it says when the command has no key (single-key shortcuts off, or none by default): it points at the control.
  /// Nil: the hint has nothing to say without a key, and doesn't show.
  public var bodyWithoutKey: String?
  /// Fixed modifier/key caps for gestures not bound to a command (e.g. Peek's `["option", "command"]`).
  public var staticKeys: [String]
  public init(icon: String, title: String, body: String, bodyWithoutKey: String? = nil, staticKeys: [String] = []) {
    self.icon = icon; self.title = title; self.body = body; self.bodyWithoutKey = bodyWithoutKey; self.staticKeys = staticKeys
  }

  /// The body for a command that has a key or not; nil when the hint can't be shown without one.
  public func text(hasKey: Bool) -> String? {
    if hasKey || !staticKeys.isEmpty || !body.contains("{keys}") { return body }
    return bodyWithoutKey
  }
}

public struct HintDefinition: Sendable, Equatable {
  public var id: HintID
  /// Higher shows first when two are due.
  public var priority: Int
  public var style: HintStyle
  /// The control it points at: it waits until that's on screen. Nil: no control (a compact hint).
  public var anchor: HintAnchorID?
  /// What the person does that sets it off: any of these signals (an empty set: none, it's offered some other way)…
  public var on: Set<HintSignal>
  /// …or running any of these commands, by key, click or Lazy Search.
  public var onCommands: Set<CommandID>
  /// What must hold at that moment.
  public var trigger: HintCondition
  /// Doing any of these, `masteryCount` times in all, retires it for good: shown or not.
  public var mastery: Set<HintSignal>
  public var masteryCommands: Set<CommandID>
  public var masteryCount: Int
  /// Its `{keys}`.
  public var command: CommandID?
  /// Shown under "Reduce informational hints" too.
  public var showsWhenReduced: Bool
  /// A crucial hint: after this much use since the tour it shows without its moment, once, when `netNeeds` holds.
  public var byUse: TimeInterval?
  public var netNeeds: HintCondition
  /// Busy moments that don't hold it back, because it's about them.
  public var ignores: HintBusy
  /// Tour step this hint backs up: eligible whenever the person has not performed that step themselves (skipped, left
  /// out, or watched via Show me). Nil: eligible regardless of tour steps performed.
  public var repeatsStep: TourStep?
  public var copy: HintCopy

  public init(id: HintID, priority: Int, style: HintStyle, anchor: HintAnchorID? = nil, on: Set<HintSignal> = [],
              onCommands: Set<CommandID> = [], trigger: HintCondition = .all([]), mastery: Set<HintSignal> = [],
              masteryCommands: Set<CommandID> = [], masteryCount: Int = 1, command: CommandID? = nil,
              showsWhenReduced: Bool = true, byUse: TimeInterval? = nil, netNeeds: HintCondition = .all([]),
              ignores: HintBusy = [], repeatsStep: TourStep? = nil, copy: HintCopy) {
    self.id = id; self.priority = priority; self.style = style; self.anchor = anchor; self.on = on
    self.onCommands = onCommands; self.trigger = trigger; self.mastery = mastery; self.masteryCommands = masteryCommands
    self.masteryCount = masteryCount; self.command = command; self.showsWhenReduced = showsWhenReduced
    self.byUse = byUse; self.netNeeds = netNeeds; self.ignores = ignores; self.repeatsStep = repeatsStep; self.copy = copy
  }
}

/// The hints Dew knows. Each is set off by something the person just did and shows right then, beside what it's
/// about; none repeats the tour for
/// someone who took it. Copy leads with the user takeaway (what the feature does and why it matters) followed by
/// the action, in two short sentences at most. Short enough to stay a tip: a title is one line of `titleLimit`
/// characters at most, a body `bodyLimit`.
public enum HintCatalog {
  public static let titleLimit = 26
  public static let bodyLimit = 110
  /// Strips inline `**…**` emphasis markers so copy-length checks and plain-text surfaces measure visible characters.
  public static func plainText(_ text: String) -> String { text.replacingOccurrences(of: "**", with: "") }
  /// Banned sparkle/star/wand SF Symbols that must never appear on tips or AI surfaces.
  public static let bannedAIIcons: Set<String> = ["sparkles", "sparkle", "wand.and.stars", "wand.and.rays", "star", "star.fill"]

  /// Ensures dynamic command icons (e.g. shortcut nudges) never display a banned AI sparkle/star/wand glyph.
  public static func sanitizedIcon(_ name: String, fallback: String = "command") -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !bannedAIIcons.contains(trimmed) else { return fallback }
    return trimmed
  }

  public static let all: [HintDefinition] = [
    // MARK: Contextual beside Lazy Search rows (rendered beside Lazy Search when their row appears)
    HintDefinition(
      id: .siteSearch, priority: 5, style: .compact,
      mastery: [.siteSearchUsed],
      copy: HintCopy(icon: "magnifyingglass", title: "Search any site directly",
                     body: "Press {keys} right here in Lazy Search to search inside this site.",
                     staticKeys: ["tab"])),
    HintDefinition(
      id: .hindsight, priority: 4, style: .compact,
      mastery: [.hindsightUsed],
      copy: HintCopy(icon: "text.magnifyingglass", title: "Ask Hindsight",
                     body: "Search any page by what you read inside it, right from Lazy Search.")),

    // MARK: Anchored next to their clickable control (unified compact card with directional beak)
    // Focus mode: actively hid the sidebar twice in one session; anchored under the top-right Focus icon.
    HintDefinition(
      id: .focus, priority: 3, style: .card, anchor: .focusModeButton, on: [.sidebarHidden],
      trigger: .all([.count(.sidebarHidden, atLeast: 2, within: .session), .flag(.sidebarHiddenNow)]),
      mastery: [.focusModeEntered], masteryCommands: [.focusMode], command: .focusMode,
      copy: HintCopy(icon: "circle.circle", title: "Read without distractions",
                     body: "Hide the sidebar and top bar so only the page shows. Press {keys}.",
                     bodyWithoutKey: "Hide the sidebar and top bar so only the page shows. Click Focus above.")),
    // Bottom-right "+" Create menu in the sidebar.
    HintDefinition(
      id: .sidebarCreate, priority: 3, style: .card, anchor: .sidebarCreateButton, on: [.pageOpened],
      trigger: .all([.stat(.pagesInWorkspace, atLeast: 8), .flag(.regularWorkspace)]),
      mastery: [.sidebarCreateOpened], byUse: 45 * 60,
      netNeeds: .flag(.regularWorkspace),
      copy: HintCopy(icon: "plus.square.on.square", title: "Create anything from +",
                     body: "Start a workspace, incognito space, folder, or favorite here, or drop a page onto it.")),
    // Sidebar Now Playing mini media player card.
    HintDefinition(
      id: .mediaPlayer, priority: 4, style: .card, anchor: .nowPlayingCard, on: [.mediaCardShown],
      trigger: .flag(.mediaCardVisible),
      mastery: [.mediaPlayerUsed], ignores: [.media],
      copy: HintCopy(icon: "speaker.wave.2.fill", title: "Background audio",
                     body: "Play, pause, or jump straight back to the page playing audio right here.")),
    // A third regular workspace made or switched to: every workspace and its pages in one sheet.
    HintDefinition(
      id: .overview, priority: 5, style: .card, anchor: .allWorkspacesButton, on: [.workspaceCreated, .workspaceSwitched],
      trigger: .all([.stat(.workspaces, atLeast: 3), .flag(.regularWorkspace)]),
      masteryCommands: [.showAllWorkspaces], command: .showAllWorkspaces, byUse: 3 * 3600,
      netNeeds: .all([.stat(.workspaces, atLeast: 3), .flag(.regularWorkspace)]),
      copy: HintCopy(icon: "dew.clutterBox", title: "See every workspace",
                     body: "Spot any open page across all your workspaces in one view. Press {keys}.",
                     bodyWithoutKey: "Spot any open page across all your workspaces in one view. Click All workspaces.")),
    // Two quick one-off lookups opened and marked Done inside a regular project workspace in one session.
    HintDefinition(
      id: .quick, priority: 4, style: .card, anchor: .quickButton, on: [.quickLookupDone],
      trigger: .all([.count(.quickLookupDone, atLeast: 2, within: .session), .flag(.regularWorkspace)]),
      mastery: [.quickOpened], masteryCommands: [.goToQuick], command: .goToQuick,
      copy: HintCopy(icon: "bolt", title: Workspace.quickTitle,
                     body: "A place for loose pages and links from other apps. Press {keys} for **\(Workspace.quickTitle)**.",
                     bodyWithoutKey: "A place for loose pages and links from other apps. **Click \(Workspace.quickTitle)** below.")),
    // The page list no longer fits the sidebar: a folder when one site has three loose pages or more.
    HintDefinition(
      id: .folder, priority: 4, style: .card, anchor: .folderTarget, on: [.pageOpened],
      trigger: .all([.stat(.pageListOverflows, atLeast: 1), .stat(.pagesOfOneSite, atLeast: 3), .flag(.regularWorkspace)]),
      mastery: [.folderMade],
      copy: HintCopy(icon: "folder", title: "Group a site’s pages",
                     body: "Keep scattered pages from one site together. **Right-click** this page and pick **Turn\u{00A0}into\u{00A0}Folder**.")),
    // Tidy asks Dew (uses Dew's real broom icon, zero sparkles; Undo key follows Modern Z vs Classic ⌘Z).
    HintDefinition(
      id: .tidy, priority: 3, style: .card, anchor: .tidyBroom, on: [.pageOpened],
      trigger: .all([.stat(.pageListOverflows, atLeast: 1), .flag(.dewAgentOn), .flag(.regularWorkspace)]),
      mastery: [.tidyUsed, .workspaceCleared], command: .undoLastAction,
      copy: HintCopy(icon: "dew.tidyBroom", title: "Sort pages with Dew",
                     body: "Let Dew Agent group a messy list by topic. Click the broom, or press {keys} to undo.",
                     bodyWithoutKey: "Let Dew Agent group a messy list by topic. Click the broom to sort your pages.")),
    // Crucial: by two hours of use, in a workspace with enough actual Clear targets.
    HintDefinition(
      id: .clear, priority: 2, style: .card, anchor: .clearButton, on: [.pageOpened],
      trigger: .all([.stat(.pageListOverflows, atLeast: 1), .stat(.clearablePagesInWorkspace, atLeast: 1), .flag(.regularWorkspace)]),
      mastery: [.workspaceCleared], byUse: 2 * 3600,
      netNeeds: .all([.stat(.clearablePagesInWorkspace, atLeast: 6), .flag(.regularWorkspace)]),
      copy: HintCopy(icon: "tornado", title: "Clear the clutter",
                     body: "Sweep away unpinned pages at once. Pinned pages stay safe, and undo brings closed pages back.")),
    // Agents hub discovery tip: anchored right above the Agents hub button in the bottom bar.
    HintDefinition(
      id: .agentsHub, priority: 4, style: .card, anchor: .agentsHubButton, on: [.dewAgentAsked, .pageOpened],
      trigger: .all([.flag(.hasConnectedAgent), .flag(.regularWorkspace)]),
      mastery: [.agentsHubOpened], byUse: 90 * 60,
      netNeeds: .all([.flag(.hasConnectedAgent), .flag(.regularWorkspace)]),
      copy: HintCopy(icon: "terminal", title: "Open \(Workspace.agentsTitle)",
                     body: "Run Claude Code, Codex, and Dew Agent threads with their own pages right here. Click below to open it.")),
    // Inside Agents hub A: anchored beside + New chat.
    HintDefinition(
      id: .agentsNewChat, priority: 5, style: .card, anchor: .agentsNewChatButton, on: [.agentsHubOpened],
      trigger: .flag(.inAgentsHub),
      mastery: [.agentsChatStarted],
      copy: HintCopy(icon: "plus.bubble", title: "Start any agent here",
                     body: "Pick Dew Agent, Claude Code, Codex, or Cursor from the composer. Each thread keeps its own pages.")),

    // MARK: Update-Style Strip in Sidebar Footer (zero floating notification toasts)
    // Flipping back and forth between pages: Ctrl-Tab Recent Pages switcher (tracks user's active shortcut mapping).
    HintDefinition(
      id: .recentPages, priority: 3, style: .compact, on: [.flipBetweenTwoPages],
      trigger: .count(.flipBetweenTwoPages, atLeast: 1, within: .seconds(120)),
      mastery: [.recentPagesOpened], command: .recentPageNext,
      copy: HintCopy(icon: "clock.arrow.2.circlepath", title: "See your recent pages",
                     body: "Hold {keys} to flip through recent pages across workspaces.")),
    // Came back to Dew from another app and opened a New Page (also offered inside a 2nd+ Mini Window).
    HintDefinition(
      id: .lazyAnywhere, priority: 5, style: .compact, on: [.newPageOpened],
      trigger: .all([.count(.cameBackToDew, atLeast: 1, within: .seconds(60)), .flag(.globalSearchReady)]),
      mastery: [.searchedFromAnyApp], command: .searchFromAnyApp, byUse: 30 * 60,
      netNeeds: .flag(.globalSearchReady),
      copy: HintCopy(icon: "magnifyingglass", title: "Search from anywhere",
                     body: "Open pages or search from any app without switching windows. Press {keys}.")),
    // Four or more workspaces: archive finished projects.
    HintDefinition(
      id: .archiveWorkspace, priority: 2, style: .compact, on: [.workspaceCreated, .workspaceSwitched],
      trigger: .all([.stat(.workspaces, atLeast: 4), .flag(.regularWorkspace)]),
      mastery: [.workspaceArchived],
      copy: HintCopy(icon: "archivebox", title: "Archive old workspaces",
                     body: "Tuck finished projects away without losing their pages. **Right-click** a workspace to archive it.")),
    // Hold Command over links for Link Previews when previews are enabled (zero wands/stars).
    HintDefinition(
      id: .magicPreviews, priority: 2, style: .compact, on: [.linkOpenedPage],
      trigger: .all([.count(.linkOpenedPage, atLeast: 5, within: .session), .flag(.previewsOn)]),
      mastery: [.magicPreviewUsed],
      copy: HintCopy(icon: "doc.text.magnifyingglass", title: "Link Previews",
                     body: "Hold {keys} over any link to preview a quick summary before opening it.",
                     staticKeys: ["command"])),
    // First page saved to Shelves.
    HintDefinition(
      id: .shelves, priority: 3, style: .compact, on: [.pageSavedToShelves],
      trigger: .count(.pageSavedToShelves, atLeast: 1, within: .session),
      mastery: [.shelvesOpened], masteryCommands: [.showShelves, .searchShelves], command: .showShelves,
      copy: HintCopy(icon: "books.vertical", title: "Stash pages on Shelves",
                     body: "Save pages for later from a page’s menu. Press {keys} to open Shelves.",
                     bodyWithoutKey: "Save pages for later from a page’s menu. Open Shelves to bring them back.")),
    // The third link opened as a page of its own in one sitting.
    HintDefinition(
      id: .peek, priority: 3, style: .compact, on: [.linkOpenedPage],
      trigger: .count(.linkOpenedPage, atLeast: 3, within: .session),
      mastery: [.peekOpened],
      copy: HintCopy(icon: "eye", title: "Peek without a new page",
                     body: "Preview links in a quick overlay without opening a page. Hold {keys} and **click** a link.",
                     staticKeys: ["option", "command"])),
    // A video with sound just began.
    HintDefinition(
      id: .popOut, priority: 3, style: .compact, on: [.videoStarted],
      trigger: .count(.videoStarted, atLeast: 1, within: .session),
      mastery: [.pagePoppedOut], masteryCommands: [.toggleMainPagePopOut, .toggleSidePagePopOut], command: .toggleMainPagePopOut,
      ignores: [.media],
      copy: HintCopy(icon: "pip", title: "Keep watching anywhere",
                     body: "Float this video in a mini-window over your other apps while you work. Press {keys}.")),
    // Two links from other apps moved between regular workspaces by hand: Waypoints.
    HintDefinition(
      id: .sendHome, priority: 2, style: .compact, on: [.externalPageMovedToWorkspace],
      trigger: .count(.externalPageMovedToWorkspace, atLeast: 2, within: .session),
      mastery: [.linkRuleSaved],
      copy: HintCopy(icon: "arrow.triangle.branch", title: "Route links automatically",
                     body: "Send Mail, Slack, or any links to the right workspace with **Waypoints** in Settings\u{00A0}›\u{00A0}Pages\u{00A0}&\u{00A0}Links.")),
    // Shortcut cheat sheet.
    HintDefinition(
      id: .cheatSheet, priority: 1, style: .compact, on: [.commandByKey],
      trigger: .stat(.distinctKeyCommands, atLeast: 6),
      mastery: [.cheatSheetOpened], command: .toggleCheatSheet,
      copy: HintCopy(icon: "command", title: "Every shortcut at a glance",
                     body: "See every Dew shortcut in one searchable sheet. Press {keys}.")),
    // Inside Agents hub B: Send to Agent element picker.
    HintDefinition(
      id: .agentsSendToAgent, priority: 4, style: .compact, on: [.agentThreadOpenedPage],
      trigger: .all([.count(.agentThreadOpenedPage, atLeast: 1, within: .session), .flag(.inAgentsHub)]),
      mastery: [.agentPickedElement], masteryCommands: [.sendToAgent],
      copy: HintCopy(icon: "scope", title: "Send any part of a page",
                     body: "**Right-click** anything on a page and pick **Send to Agent** to share that spot with your agent.")),
    // Inside Agents hub C: Inspect thread folder pages side by side.
    HintDefinition(
      id: .agentsSideBySide, priority: 3, style: .compact, on: [.agentThreadOpenedPage],
      trigger: .all([.count(.agentThreadOpenedPage, atLeast: 2, within: .session), .flag(.inAgentsHub)]),
      mastery: [.agentThreadSideOpened],
      copy: HintCopy(icon: "rectangle.split.2x1", title: "Inspect pages side by side",
                     body: "Every thread keeps its pages in its folder. Click any page to inspect it beside the chat.")),
    // Inside Agents hub D: Reply to waiting agents from Lazy Search anywhere.
    HintDefinition(
      id: .agentsReplyAnywhere, priority: 4, style: .compact, on: [.agentWaiting],
      trigger: .all([.count(.agentWaiting, atLeast: 1, within: .session), .flag(.regularWorkspace), .flag(.agentQuestionWaiting)]),
      mastery: [.agentRepliedFromSearch],
      copy: HintCopy(icon: "text.bubble", title: "Reply from anywhere",
                     body: "Open Lazy Search, type **agents**, then press {keys} to jump straight to any waiting thread.",
                     staticKeys: ["tab"])),

    // MARK: Skip/rush-safe progressive tips & tour backups
    // Lazy Search backup: switching pages by pointer repeatedly when the user did not perform Lazy Search in the tour.
    HintDefinition(
      id: .findPage, priority: 4, style: .card, anchor: .newPageButton, on: [.switchByPointer],
      trigger: .all([.count(.switchByPointer, atLeast: 5, within: .seconds(180)), .stat(.pagesInWorkspace, atLeast: 6), .flag(.regularWorkspace)]),
      mastery: [.foundPageInLazySearch], command: .lazySearch, byUse: 20 * 60,
      netNeeds: .all([.stat(.pagesInWorkspace, atLeast: 2), .flag(.regularWorkspace)]),
      repeatsStep: .lazySearch,
      copy: HintCopy(icon: "magnifyingglass", title: "Find any open page",
                     body: "Skip scrolling the sidebar. Press {keys} to open Lazy Search, type part of the page’s name, and pick it.",
                     bodyWithoutKey: "Skip scrolling the sidebar. Click New Page to open Lazy Search, type part of the page’s name, and pick it.")),
    // Mark Done basics: pages piling up when the user did not perform Done in the tour (reveals the row's ✓ button).
    HintDefinition(
      id: .markDone, priority: 3, style: .card, anchor: .activePageRow, on: [.pageOpened],
      trigger: .all([.stat(.clearablePagesInWorkspace, atLeast: 5), .flag(.activePageClearable), .flag(.regularWorkspace)]),
      mastery: [.doneByPointer, .doneByKey], command: .doneMainPage, byUse: 30 * 60,
      netNeeds: .all([.stat(.clearablePagesInWorkspace, atLeast: 3), .flag(.activePageClearable), .flag(.regularWorkspace)]),
      repeatsStep: .done,
      copy: HintCopy(icon: "checkmark", title: "Mark pages done",
                     body: "Finished with a page? Mark it done to clear it from your list with {keys} or {done}.",
                     bodyWithoutKey: "Finished with a page? Click its {done} to clear it from your list.")),
    // Mark Done shortcut: teaches the key after 3 pointer Dones even if the tour Done step was clicked by pointer.
    HintDefinition(
      id: .doneKey, priority: 3, style: .compact, on: [.doneByPointer],
      trigger: .count(.doneByPointer, atLeast: 3, within: .session),
      mastery: [.doneByKey], masteryCount: 2, command: .doneMainPage,
      copy: HintCopy(icon: "checkmark", title: "Mark pages done faster",
                     body: "Finished with a page? Press {keys} to mark it done.")),
    // User workspaces vs. Dew's built-in spaces (anchored to Quick below, so copy leads with Dew's bottom spaces).
    HintDefinition(
      id: .workspace, priority: 5, style: .card, anchor: .quickButton, on: [.workspaceSwitched, .workspaceCreated],
      trigger: .flag(.regularWorkspace),
      mastery: [.quickOpened, .agentsHubOpened], byUse: 60 * 60,
      netNeeds: .flag(.regularWorkspace), repeatsStep: .workspaces,
      copy: HintCopy(icon: "rectangle.3.group", title: "Your workspaces vs Dew’s",
                     body: "\(Workspace.quickTitle), \(Workspace.agentsTitle) and your last workspace live below. Click your workspace name up top to see yours.")),
    // The first link from another app (or a page Dew opens for the account) that lands in Junk drawer. Learned once
    // three have landed there, not by a visit to Junk drawer (one before doesn't teach that links land there); else it
    // goes once it's seen or closed.
    HintDefinition(
      id: .linksInJunkDrawer, priority: 4, style: .card, anchor: .quickButton, on: [.linkArrivedInJunkDrawer],
      mastery: [.linkArrivedInJunkDrawer], masteryCount: 3, command: .goToQuick,
      copy: HintCopy(icon: "tray.and.arrow.down", title: Workspace.quickTitle,
                     body: "Links from other apps and loose pages land here. Press {keys} for **\(Workspace.quickTitle)**.",
                     bodyWithoutKey: "Links from other apps and loose pages land here. **Click \(Workspace.quickTitle)** below.")),
    // Split screen: flipping back and forth between two pages (beats Recent Pages at priority 4 > 3).
    HintDefinition(
      id: .split, priority: 4, style: .card, anchor: .activePageRow, on: [.flipBetweenTwoPages],
      trigger: .all([.stat(.windowWidth, atLeast: 1000), .flag(.splitClosed), .flag(.regularWorkspace)]),
      mastery: [.sideOpened], masteryCommands: [.sendToSideView], command: .sendToSideView,
      repeatsStep: .split,
      copy: HintCopy(icon: "rectangle.split.2x1", title: "Two pages side by side",
                     body: "Compare two pages at once without flipping back and forth. Press {keys} or drag a page right.",
                     bodyWithoutKey: "Compare two pages at once without flipping back and forth. Drag a page to the right side.")),
    // Attached / paired pages: gated by `.attachedPagesEnabled` so it only fires once pairing is active.
    HintDefinition(
      id: .pairPages, priority: 4, style: .card, anchor: .activePageRow, on: [.sideOpened],
      trigger: .all([.count(.sideOpened, atLeast: 2, within: .session), .flag(.regularWorkspace), .flag(.attachedPagesEnabled)]),
      mastery: [.pagesPaired],
      copy: HintCopy(icon: "rectangle.split.2x1", title: "Pair two pages together",
                     body: "**Drop** any page onto another row to pair them. They share one row and always open side by side.")),
    // Confused? Ask Dew (triggered on `.lookedLost` and 15-minute net; title/body/keys chosen by AskDewAvailability).
    HintDefinition(
      id: .askDew, priority: 7, style: .compact, on: [.lookedLost],
      trigger: .count(.lookedLost, atLeast: 1, within: .session),
      mastery: [.dewAgentAsked, .helpOpened], command: .toggleAssistant, byUse: 15 * 60,
      copy: HintCopy(icon: "ellipsis.bubble.fill", title: "Confused? Ask Dew",
                     body: "Ask how to do anything in Dew, or let Dew Agent change settings for you. Press {keys}.",
                     bodyWithoutKey: "Ask how to do anything in Dew, or let Dew Agent change settings. Type **“Ask Dew”** in Lazy Search.")),
    // Non-blocking parting strip queued once on Skip tour.
    HintDefinition(
      id: .tourSkipped, priority: 8, style: .compact, command: .toggleAssistant,
      copy: HintCopy(icon: "ellipsis.bubble.fill", title: "Tips as you browse",
                     body: "Tips show up as you browse. If anything is confusing, ask Dew with {keys}.",
                     bodyWithoutKey: "Tips show up as you browse. If anything is confusing, type **“Ask Dew”** in Lazy Search.")),

    // MARK: Per command (offered by `HintEvent.shortcutChance`, never by a signal)
    HintDefinition(
      id: .shortcut, priority: 1, style: .compact, showsWhenReduced: false,
      copy: HintCopy(icon: "keyboard", title: "{command}",
                     body: "Run {commandLower} right from your keyboard instead of the menu. Press {keys}.")),
    HintDefinition(
      id: .dewWay, priority: 1, style: .compact, showsWhenReduced: false,
      copy: HintCopy(icon: "command", title: "{command} in one key",
                     body: "Trigger {commandLower} with a single key in Dew mode. Press {keys}.")),
  ]

  public static func definition(_ id: HintID, in catalog: [HintDefinition] = all) -> HintDefinition? {
    catalog.first { $0.id == id }
  }

  /// Unified title, body, and key-usage selection for Dew Agent-backed compact tips (`.askDew`, `.tourSkipped`) across
  /// every availability state, keeping title, body, and key cue in lockstep.
  public static func dewAgentTipCopy(for id: HintID, availability: AskDewAvailability, hasKey: Bool) -> (title: String, body: String, usesKey: Bool)? {
    switch id {
    case .tourSkipped:
      let title = "Tips as you browse"
      switch availability {
      case .ready(let panelOpen):
        if panelOpen {
          return (title, "Tips show up as you browse. If anything is confusing, ask in the open Dew Agent panel.", false)
        }
        return hasKey
          ? (title, "Tips show up as you browse. If anything is confusing, ask Dew with {keys}.", true)
          : (title, "Tips show up as you browse. If anything is confusing, type **“Ask Dew”** in Lazy Search.", false)
      case .aiOff:
        return (title, "Tips show up as you browse. If anything is confusing, turn on AI in Settings or open Dew Help.", false)
      case .unavailable:
        return (title, "Tips show up as you browse. If anything is confusing, open Dew Help from the Help menu.", false)
      }
    case .askDew:
      switch availability {
      case .ready(let panelOpen):
        let title = "Confused? Ask Dew"
        if panelOpen {
          return (title, "Ask how to do anything in Dew, or let Dew Agent change settings. Ask in the open Dew Agent panel.", false)
        }
        return hasKey
          ? (title, "Ask how to do anything in Dew, or let Dew Agent change settings for you. Press {keys}.", true)
          : (title, "Ask how to do anything in Dew, or let Dew Agent change settings. Type **“Ask Dew”** in Lazy Search.", false)
      case .aiOff:
        return ("Need a hand in Dew?", "Turn on Ask Dew in Settings › AI for help, or open Dew Help from the Help menu.", false)
      case .unavailable:
        return ("Need a hand in Dew?", "Open Dew Help from the Help menu to search guides and shortcuts.", false)
      }
    default:
      return nil
    }
  }

  /// `.markDone`'s words with ✓ hidden from page rows (`ButtonLayout.BuiltIn.pageDone`): the row's menu and the key, no
  /// ✓, as the tour's Done step says then (`TourScript.copy(_:doneButton:)`).
  public static let markDoneWithoutButton = HintCopy(
    icon: "checkmark", title: "Mark pages done",
    body: "Finished with a page? Mark it done with {keys}, or right-click it and choose Mark as done.",
    bodyWithoutKey: "Finished with a page? Right-click it and choose Mark as done to clear it from your list.")

  /// Column-mode adaptation for `.workspace` tip copy (leads with Junk drawer and Agent hub since the card points below;
  /// with the row on, the bottom bar's first button goes back to the last workspace too).
  public static func workspaceTipBody(row: Bool, recent: Bool = true) -> String {
    if row && !recent {
      // (No workspace left in this window yet: no button back to one.)
      return "\(Workspace.quickTitle) and \(Workspace.agentsTitle) live below. Click your workspace name up top to see yours."
    }
    return row
      ? "\(Workspace.quickTitle), \(Workspace.agentsTitle) and your last workspace live below. Click your workspace name up top to see yours."
      : "\(Workspace.quickTitle) and \(Workspace.agentsTitle) here come with Dew. Your own workspaces live in the sidebar."
  }
}

// MARK: - The tour

/// The tour's steps, in order: where things live, find, finish, workspaces, moving between them, two at once, ask.
/// Each is done by doing it, in the Playground. Two at once is split screen.
public enum TourStep: String, Codable, Sendable, CaseIterable {
  /// The sidebar's parts, shown empty in the Playground, each as its dashed drop area with a short line saying what it
  /// is for. Read, then "Next". Only with the Pinned section (Classic sidebar off).
  case sidebar
  /// Open Lazy Search and pick the practice page.
  case lazySearch
  /// Mark a practice page done.
  case done
  /// Open the workspace row from the workspace's name: it shows that hovering or clicking the name opens the row, shows
  /// the row open, then says how to move between workspaces. Only with the workspace row (Classic sidebar off).
  case workspaceRow
  /// Go to another workspace and come back: the steps after it are in the Playground too. With the workspace row its
  /// card comes with the row open.
  case workspaces
  /// Send a practice page to the side: two pages at once. Left out in a window too narrow for two.
  case split
  /// Open Dew Agent: nothing in Dew has to be memorized, it can be asked. Left out where Ask Dew is off. Last.
  case askDew
  /// Set Up with Dew, when the person kept its tick on the welcome card after an import: the walkthrough's last step
  /// before it says they're all set up. The setup ran meanwhile, out of sight, so its result is ready: the card shows
  /// its plan (`TourSetupCard`). After a quit, which loses that run, it asks for one again:
  /// the person picks the prompt, or Not now; with AI off the card asks for it to be turned on first. Left out without
  /// the tick.
  case dewAgentSetup
  /// "You're all set!"
  case finale

  /// The step a tour starts at: the sidebar sections in the person's own workspace, then playable shortcuts.
  public static let first = TourStep.sidebar

  /// How many cards the sidebar step has when it shows its parts one at a time (`TourScript.sidebarPart`). `pinned`: the
  /// sidebar has its Pinned section (Classic sidebar off); without it (a new account's sidebar) Pages and Side.
  public static func sidebarParts(pinned: Bool) -> Int { TourScript.sidebarPartList(pinned: pinned).count }

  /// A step a ledger kept that this build doesn't have (a tour caught mid-way by an update that changed the steps)
  /// reads as the last card: never a failed read of everything that was learned.
  public init(from decoder: Decoder) throws {
    self = TourStep(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .finale
  }

  public var next: TourStep? {
    let all = Self.allCases
    guard let index = all.firstIndex(of: self), index + 1 < all.count else { return nil }
    return all[index + 1]
  }
}

/// Onboarding's setup as the tour's Sort with Dew card shows it (`SetupInBackground`). Nil there: none ran this launch
/// (a quit lost it), and the card asks for one.
public enum TourSetupCard: Equatable, Sendable {
  /// Still placing pages, or redoing the plan: Show it later.
  case working
  /// The plan waits in Dew Agent's chat, which the card rings: Open, Apply, or the card's Not now.
  case ready
  /// The plan is ready, and Dew Agent's panel shows another chat or is closed: the card's Show plan brings it back.
  case readyElsewhere
  /// Edit in chat answered the plan, and Dew Agent's panel left that chat before the person said what to change: the card's
  /// Show chat brings it back, where they say it.
  case editingElsewhere
  /// It didn't get to a plan, and why: Next.
  case couldNot(String)
}

public struct TourCopy: Sendable, Equatable {
  /// The small line under the title, in the step's color. Empty: none.
  public var subtitle: String
  public var title: String
  /// `{keys}`: the step's command's keycaps. `{more}`: the ⋯ button's icon, drawn as it is, not three periods;
  /// `{done}`: a row's ✓.
  public var body: String
  /// The body when the command has no key.
  public var bodyWithoutKey: String
  /// The body when the command has no key and the control isn't on screen either (the card points at nothing).
  public var bodyWithoutControl: String?
  /// What Lazy Search's own hint line says while the step has it open (the card steps aside for it), over the bar.
  public var inLazySearch: String?
  /// The step's second half, where it has one ("Hop between them": gone to another workspace, now come back).
  /// `{keys2}`: `command2`'s keycaps.
  public var bodyAway: String?
  public var bodyAwayWithoutKey: String?
  /// The second half while Show me does it (it went there itself, and comes back by itself): no ask, no keys.
  public var bodyDemo: String?
  public var command: CommandID?
  /// `{keys2}`: a second command's keycaps (the next workspace beside the previous one).
  public var command2: CommandID?
  public var anchor: HintAnchorID?
  /// The body when the command has a key and `command2` has none of its own (Lazy Search's: its key over a page).
  /// Nil: `body` needs both keys.
  public var bodyWithoutKey2: String?

  /// `away`: the step's second half (`bodyAway`); `demo`: Show me is doing it (`bodyDemo`). `hasKey2`: `command2` has
  /// a key of its own to name (`bodyWithoutKey2`).
  public func text(hasKey: Bool, hasControl: Bool = true, away: Bool = false, demo: Bool = false, hasKey2: Bool = true) -> String {
    if away, demo, let bodyDemo { return bodyDemo }
    if away, let bodyAway { return hasKey ? bodyAway : bodyAwayWithoutKey ?? bodyAway }
    // (Lazy Search's step names New Page's row beside its key: with the row hidden, the words that name no control.)
    if !hasControl, bodyWithoutKey2 != nil, let bodyWithoutControl { return bodyWithoutControl }
    if hasKey, !hasKey2, let bodyWithoutKey2 { return bodyWithoutKey2 }
    if hasKey || !body.contains("{keys}") { return body }
    return hasControl ? bodyWithoutKey : bodyWithoutControl ?? bodyWithoutKey
  }
}

/// The tour's words: a subtitle in the step's color, a big title, a line or two.
public enum TourScript {
  /// What the practice page the first step asks for is called (its title, and what the card says to type).
  public static let practicePage = "Page two"
  /// Pill shown over Lazy Search while `.workspaces` hops into an empty Junk drawer that will return on Esc.
  public static let quickEmptyPill = "This is \(Workspace.quickTitle), for loose pages and links. Esc takes you back."
  /// Pill shown over Lazy Search while `.workspaces` hops into Junk drawer when Esc will stay there (pages already there).
  public static let quickOccupiedPill = "This is \(Workspace.quickTitle), for loose pages and links. Esc closes search."
  /// A step's words at their longest: more than a hint's (`HintCatalog.bodyLimit`), since a step says what the thing
  /// is for before what to do.
  public static let bodyLimit = 150

  /// The steps whose controls are in the sidebar: the sidebar's parts, Done, Workspaces (both halves: Quick below and
  /// the way back), the workspace row and Two things at once, and Lazy Search (its New Page button). Dew Agent's steps
  /// and the last card point at nothing in it.
  public static func needsSidebar(_ step: TourStep) -> Bool {
    switch step {
    case .sidebar, .lazySearch, .done, .workspaceRow, .workspaces, .split: true
    case .askDew, .dewAgentSetup, .finale: false
    }
  }

  /// `step`'s card with the sidebar closed, or only peeking out at the window's edge: its title
  /// stays, and it rings the top bar's sidebar button and asks for the sidebar back. Its main button opens it
  /// (`TourCardModel.needsSidebar`). A step done by key meanwhile still counts.
  public static func openSidebar(_ step: TourCopy) -> TourCopy {
    let ask = "Open the sidebar to go on."
    return TourCopy(subtitle: step.subtitle, title: step.title, body: "\(ask) Press {keys}, or click its button.",
                    bodyWithoutKey: "\(ask) Click its button.", bodyWithoutControl: ask,
                    command: .toggleLeftPanel, anchor: .sidebarToggle)
  }

  /// `dewAgent`: Ask Dew is on (Settings › AI); off, the tour has no Dew Agent step and its last card doesn't name it.
  /// `row`: the workspaces are a row that opens from the workspace's name (Classic sidebar off), not a column.
  /// The words say what each thing is for, then what to do.
  /// The sidebar step one part at a time: part `index` of `TourStep.sidebarParts`, top to bottom, each ringing its own
  /// drop area. The areas keep their usual words ("Drop here to pin"); the card says what the part is for. `pinned`:
  /// the sidebar has its Pinned section; without it (Classic sidebar on, as a new account starts) the step is Pages
  /// and Side. Side is always one of them, whether Two things at once ran or not.
  public static func sidebarPart(_ index: Int, pinned: Bool = true) -> TourCopy {
    let parts = sidebarPartList(pinned: pinned)
    let at = min(max(index, 0), parts.count - 1)
    let (title, body, anchor) = parts[at]
    return TourCopy(subtitle: "", title: title, body: body, bodyWithoutKey: body, command: nil, anchor: anchor)
  }

  static func sidebarPartList(pinned: Bool) -> [(String, String, HintAnchorID)] {
    let all: [(String, String, HintAnchorID)] = [
      ("Pinned pages", "Keep pages open above this line. Done and Clear won't close them. Drag a page here to pin it.", .sidebarPinned),
      // (Its ✓ is taught on the practice page's row, in Done: the area this card rings is empty.)
      ("Pages", "Your open pages live here like a to-do list. Each page stays here until you're done with it.", .sidebarPages),
      ("Side", "Open a second page next to the one you're on. Drop any page here.", .sidebarSide),
    ]
    return all.filter { pinned || $0.2 != .sidebarPinned }
  }

  public static func workspaceList(row: Bool) -> TourCopy {
    let body = row ? "Click your workspace name to see this list anytime." : "Pick a workspace here to switch projects."
    return TourCopy(subtitle: "", title: "Workspaces", body: body, bodyWithoutKey: body, command: nil, anchor: .workspaceRow)
  }

  /// `doneButton`: page rows show their ✓ (the person didn't hide it); without it the Done step asks for the row's menu.
  /// `setup`: what Set Up with Dew would sort, for its card ("your 214 pages and 1,300 bookmarks"). `setupRun`:
  /// onboarding's setup that ran during the tour, as its card shows it. `setupWaits`: the person chose to see that
  /// setup later: the last card says where it is.
  public static func copy(_ step: TourStep, cohort: TourCohort, dewAgent: Bool = true, row: Bool = false,
                          rowOpen: Bool = true, setup: SetupCounts? = nil, dewAgentAvailability: AskDewAvailability? = nil,
                          hasPracticePages: Bool = true, awayInQuick: Bool = false, backButton: Bool = false,
                          quickInOtherWindow: Bool = false, otherLocalWorkspace: Bool = false,
                          newChat: Bool = false, setupRun: TourSetupCard? = nil, setupWaits: Bool = false,
                          list: Bool = false, doneButton: Bool = true) -> TourCopy {
    let availability = dewAgentAvailability ?? (dewAgent ? .ready(panelOpen: false) : .unavailable)
    let dewAgentReady: Bool = { if case .ready = availability { true } else { false } }()
    switch step {
    case .sidebar:
      let body = "Where you drop a page decides how it stays open."
      return TourCopy(subtitle: "", title: "A place for everything", body: body, bodyWithoutKey: body,
                      command: nil, anchor: .sidebarParts)
    case .lazySearch:
      // Taught from the New Page button, the way most people open Lazy Search (decided 2026-12-05: the Lazy Search
      // button went, almost nobody clicked it), then its key over any page (`command2`), where it has one of its own.
      let what = "for Lazy Search, type “page two”, and pick it."
      let helpTail = dewAgentReady ? " Confused? Ask Dew." : " Confused? Open Dew Help."
      return TourCopy(subtitle: "", title: "New Page",
                      body: "Click New Page or press {keys} \(what) {keys2} opens Lazy Search on top of your page.\(helpTail)",
                      bodyWithoutKey: "Click New Page \(what)\(helpTail)",
                      bodyWithoutControl: "Open a New Page \(what)\(helpTail)",
                      inLazySearch: "Type “page two” and pick it", command: .newPage, command2: .lazySearch,
                      anchor: .newPageButton,
                      bodyWithoutKey2: "Click New Page or press {keys} \(what)\(helpTail)")
    case .done:
      let what = "When you finish a page, mark it as done to take it off your list."
      // ✓ hidden from page rows (`ButtonLayout.BuiltIn.pageDone`): the card rings the practice row, whose menu still has
      // Mark as done, as it rings the row of a pinned page that has no ✓.
      guard doneButton else {
        return TourCopy(subtitle: "", title: "Done",
                        body: "\(what) Press {keys}, or right-click it and choose Mark as done.",
                        bodyWithoutKey: "\(what) Right-click it and choose Mark as done.",
                        command: .doneMainPage, anchor: .playgroundPageRow)
      }
      return TourCopy(subtitle: "", title: "Done",
                      body: "\(what) Press {keys}, or click its {done}.", bodyWithoutKey: "\(what) Click its {done}.",
                      bodyWithoutControl: "\(what) Click its {done}.",
                      command: .doneMainPage, anchor: .practiceDoneButton)
    case .workspaceRow:
      let body = cohort == .imported
        ? "Your spaces came over as workspaces, one per project. Click the name to see them all, and click {more} on one to edit it."
        : "Give each project its own workspace. Click the name to see them all, and click {more} on one to edit it."
      return TourCopy(subtitle: "", title: "Workspaces", body: body, bodyWithoutKey: body,
                      command: nil, anchor: .workspaceRow)
    case .workspaces:
      let awayTitle = awayInQuick ? Workspace.quickTitle : "Workspaces"
      let away: String
      let awayWithoutKey: String
      // `backButton`: the bottom bar's first button, left of Junk drawer, goes back to the starting workspace. In Junk
      // drawer the card rings Junk drawer and names the button on its left; in another workspace it rings that button.
      let junk = "This is \(Workspace.quickTitle), for loose pages and links from other apps."
      if awayInQuick && backButton {
        away = "\(junk) The button on its left goes back to your last workspace, or press {keys2}."
        awayWithoutKey = "\(junk) The button on its left goes back to your last workspace."
      } else if awayInQuick {
        away = "\(junk) Click your workspace up top or press {keys2} to go back."
        awayWithoutKey = "\(junk) Click your workspace up top to go back."
      } else if backButton {
        away = "That's another workspace. Your last one waits down here, beside \(Workspace.quickTitle). Click it or press {keys2} to go back."
        awayWithoutKey = "That's another workspace. Your last one waits down here, beside \(Workspace.quickTitle). Click it to go back."
      } else {
        let whereOwn = row ? "up here" : "in the sidebar"
        away = "That's another workspace \(whereOwn), while \(Workspace.quickTitle) and \(Workspace.agentsTitle) live below. Click your starting workspace or press {keys2} to go back."
        awayWithoutKey = "That's another workspace \(whereOwn), while \(Workspace.quickTitle) and \(Workspace.agentsTitle) live below. Click your starting workspace to go back."
      }
      // The card's Next took them there (no Lazy Search): it rings Junk drawer and says what it is.
      let demo = backButton
        ? "\(junk) The button on its left goes back to your last workspace."
        : "\(junk) \(Workspace.agentsTitle) lives down here too."
      if row && !rowOpen {
        let openBody = cohort == .imported
          ? "Your spaces came over as workspaces. Click your workspace name to see them all, or {more} to edit it."
          : "Keep each project in its own workspace. Click your workspace name to see them all, or {more} to edit it."
        return TourCopy(subtitle: "", title: awayTitle, body: openBody, bodyWithoutKey: openBody,
                        bodyAway: away, bodyAwayWithoutKey: awayWithoutKey, bodyDemo: demo,
                        command: nil, command2: .previousWorkspace, anchor: .workspaceRow)
      }
      // `list`: the row shows its workspaces as a list, each by its name (`WorkspaceRowLayout`).
      let own = row
        ? (list ? "Here are your workspaces by name. Click one to switch." : "Switch between your workspaces here.")
        : "Your workspaces live here ({more} edits)."
      if quickInOtherWindow {
        // (The list's words already say to click one to switch.)
        let fallback = otherLocalWorkspace && !list
          ? "\(Workspace.quickTitle) and \(Workspace.agentsTitle) below come with Dew. Switch workspaces or click Next."
          : "\(Workspace.quickTitle) and \(Workspace.agentsTitle) below come with Dew. Click Next."
        let text = "\(own) \(fallback)"
        return TourCopy(subtitle: "", title: awayTitle, body: text, bodyWithoutKey: text,
                        bodyAway: away, bodyAwayWithoutKey: awayWithoutKey, bodyDemo: demo,
                        command: nil, command2: .previousWorkspace, anchor: .workspaceRow)
      }
      // No ask for Junk drawer's key: Q opens Lazy Search over it. The card's Next takes them there instead.
      let next = "\(own) Next shows you \(Workspace.quickTitle) below."
      return TourCopy(subtitle: "", title: awayTitle, body: next, bodyWithoutKey: next,
                      bodyAway: away, bodyAwayWithoutKey: awayWithoutKey, bodyDemo: demo,
                      command: nil, command2: .previousWorkspace, anchor: .workspaceRow)
    case .split:
      return TourCopy(subtitle: "", title: "Two things at once",
                      body: "See two pages side by side. Press {keys}, or drag this page to the right side.",
                      bodyWithoutKey: "See two pages side by side. Drag this page to the right side.",
                      command: .sendToSideView, anchor: .playgroundPageRow)
    case .askDew:
      // What to ask it, then how to open the chat and close it again. Lazy Search finds "Ask Dew Agent" by name.
      let what = "Ask Dew Agent about your tabs."
      // AI off: Dew Agent is still where to ask, once it's on; its button turns AI on.
      guard dewAgent else {
        let off = "\(what) Turn on AI first."
        return TourCopy(subtitle: "", title: "Ask Dew", body: off, bodyWithoutKey: off)
      }
      return TourCopy(subtitle: "", title: "Ask Dew",
                      body: "\(what) Press {keys} or click Ask Dew. Use the same shortcut or click Close Chat to close it.",
                      bodyWithoutKey: "\(what) Click Ask Dew to open chat and Close Chat to close it.",
                      bodyWithoutControl: "\(what) Open Lazy Search and type “Ask Dew”.",
                      command: .toggleAssistant, anchor: .dewAgentButton)
    case .dewAgentSetup:
      // The setup that ran during the tour: its plan, or where it is.
      switch setupRun {
      case .working:
        let body = "Dew Agent is placing your pages. Your plan shows here when it's ready."
        return TourCopy(subtitle: "", title: "Dew Agent is still sorting", body: body, bodyWithoutKey: body)
      case .ready:
        let pages = setup?.text ?? "your pages"
        let body = "Dew Agent has a plan for \(pages). Open it to look it over, then Apply. Nothing moves until you do."
        return TourCopy(subtitle: "", title: "Your setup is ready", body: body, bodyWithoutKey: body, anchor: .dewAgentSetupPlan)
      case .readyElsewhere:
        let pages = setup?.text ?? "your pages"
        let body = "Dew Agent has a plan for \(pages). Show it to look it over, then Apply. Nothing moves until you do."
        return TourCopy(subtitle: "", title: "Your setup is ready", body: body, bodyWithoutKey: body)
      case .editingElsewhere:
        let body = "Tell Dew Agent what to change in your setup. Show the chat to go on."
        return TourCopy(subtitle: "", title: "Dew Agent needs you", body: body, bodyWithoutKey: body)
      case .couldNot(let why):
        let body = "\(why) Find Set Up with Dew in Lazy Search."
        return TourCopy(subtitle: "", title: "Couldn't sort your pages", body: body, bodyWithoutKey: body)
      case nil:
        break
      }
      // Their pages and bookmarks, sorted by Dew Agent, by their live counts; what it reads, said before it starts: it
      // asks a few questions, then shows the plan before anything moves.
      let sorts = "Dew Agent can sort \((setup?.text ?? "your pages and bookmarks")) into workspaces."
      // The card points at the prompt in Dew Agent's list: picking it is the go-ahead.
      // What it reads, said before it starts, in the tour's room.
      // `newChat`: Dew Agent shows a chat with something in it, where the prompts aren't: a new chat brings them back
      // (the card guides the person to make it; Dew never makes it for them).
      let what = "\(sorts) It reads them and your site visits. "
        + (newChat ? "Start a new chat first." : "Pick “Set up my browser”.")
      return dewAgent
        ? TourCopy(subtitle: "", title: "Sort with Dew", body: what, bodyWithoutKey: what,
                   anchor: newChat ? .dewAgentNewChat : .dewAgentSetupPrompt)
        : TourCopy(subtitle: "", title: "Sort with Dew", body: "\(sorts) Turn on AI first.",
                   bodyWithoutKey: "\(sorts) Turn on AI first.")
    case .finale:
      let lead = hasPracticePages ? "The practice pages close now, and Dew shares tips as you browse." : "Dew shares tips as you browse."
      let end: String = switch availability {
      case .ready: " Ask Dew any time."
      case .aiOff: " Turn on AI in Settings, or open Dew Help."
      case .unavailable: " Open Dew Help any time."
      }
      // Onboarding's setup, to see later: where it waits, in place of the usual pointer.
      let body = lead + (setupWaits ? " Your setup waits in Dew Agent." : end)
      return TourCopy(subtitle: "", title: "You're all set!", body: body, bodyWithoutKey: body)
    }
  }
}
