import Foundation

/// Which of Dew's commands Dew Agent runs for the person, and how it asks. `DewAgentPolicy` stays the one gate: this list
/// only narrows it, and a test holds it to that. Every registered command is either in a tier here, and then not the
/// person's by the policy, or out of the tiers with a reason (kept with Dew Agent's own code, or the policy), so a command
/// added later fails the test until someone sorts it.
public enum DewAgentAppTier: String, Sendable, Equatable {
  /// Reversible in one step; removes, hides or moves none of the person's pages or workspaces; sends nothing out of Dew;
  /// changes no setting. Just runs, with Undo in the chat.
  case one
  /// Opens a view for the person and changes nothing. Just runs; it covers the chat or the window, so the answer ends.
  case show
  /// Closes, hides, moves or archives the person's pages or workspaces. A card first (auto mode may answer it when the
  /// chat has it on), then Undo.
  case two
}

/// What a command acts on.
public enum DewAgentAppScope: Sendable, Equatable {
  /// A page of the chat's workspace (the one asked from, unless Dew Agent names one).
  case page
  /// A workspace (the chat's, unless Dew Agent names one).
  case workspace
  /// The chat's window.
  case window
}

/// One command Dew Agent runs.
public struct DewAgentAppCommand: Sendable, Equatable {
  public var id: CommandID
  public var tier: DewAgentAppTier
  public var scope: DewAgentAppScope
  /// The step row once it's done ("Pinned", "Opened beside"), before the page's or workspace's name.
  public var done: String
  /// The command that puts it back on the same target, when one does.
  public var inverse: CommandID?
  /// The right panel shows something else now (a side page or view): the chat is behind it.
  public var coversChat: Bool
  /// The button on a `.two` command's confirmation, and auto mode's step kind.
  public var verb: String?
  public var kind: String?

  init(_ id: CommandID, _ tier: DewAgentAppTier, _ scope: DewAgentAppScope, done: String, inverse: CommandID? = nil,
       coversChat: Bool = false, verb: String? = nil, kind: String? = nil) {
    self.id = id; self.tier = tier; self.scope = scope; self.done = done; self.inverse = inverse
    self.coversChat = coversChat; self.verb = verb; self.kind = kind
  }
}

public enum DewAgentAppTiers {
  /// v1. The main-page command with a named page covers its side-page twin.
  public static let commands: [DewAgentAppCommand] = [
    // Tier 1: just runs, with Undo.
    .init(.pinMainPage, .one, .page, done: "Pinned", inverse: .unpinMainPage),
    .init(.unpinMainPage, .one, .page, done: "Unpinned", inverse: .pinMainPage),
    .init(.duplicateMainPage, .one, .page, done: "Copied"),
    .init(.makeSubpage, .one, .page, done: "Made a subpage:", inverse: .removeSubpage),
    .init(.removeSubpage, .one, .page, done: "No longer a subpage:", inverse: .makeSubpage),
    .init(.moveMainPageUp, .one, .page, done: "Moved up", inverse: .moveMainPageDown),
    .init(.moveMainPageDown, .one, .page, done: "Moved down", inverse: .moveMainPageUp),
    .init(.sendToSideView, .one, .page, done: "Opened beside", inverse: .sendToMainView, coversChat: true),
    .init(.sendToMainView, .one, .page, done: "Back in the main list:", inverse: .sendToSideView),
    .init(.zoomIn, .one, .page, done: "Zoomed in", inverse: .zoomOut),
    .init(.zoomOut, .one, .page, done: "Zoomed out", inverse: .zoomIn),
    .init(.zoomReset, .one, .page, done: "Actual size:"),
    // No Undo: whether Picture in Picture is on isn't something Dew can read back, so a second toggle could turn it on.
    .init(.togglePipInMainPage, .one, .page, done: "Picture in Picture:"),
    .init(.addPageToFavorites, .one, .page, done: "Added to Favorites:"),
    .init(.savePage, .one, .page, done: "Saved to Unsorted:"),
    .init(.goBackToMainPinnedUrl, .one, .page, done: "Back to its pinned address:"),
    .init(.toggleRightPanel, .one, .window, done: "Side page", inverse: .toggleRightPanel, coversChat: true),
    .init(.toggleLeftPanel, .one, .window, done: "Sidebar", inverse: .toggleLeftPanel),
    .init(.focusMode, .one, .window, done: "Focus mode", inverse: .focusMode),
    .init(.mutePages, .one, .window, done: "Muted"),
    // Show: opens a view; the answer ends.
    .init(.accountPreferences, .show, .window, done: "Showed Settings"),
    .init(.showShortcutsSettings, .show, .window, done: "Showed Settings › Shortcuts"),
    .init(.showWebsiteSettings, .show, .window, done: "Showed Settings › Websites"),
    .init(.showSiteSearchSettings, .show, .window, done: "Showed Settings › Site Search"),
    .init(.showTweaks, .show, .window, done: "Showed Settings › Tweaks"),
    .init(.showAccountInformation, .show, .window, done: "Showed your account"),
    .init(.showAllWorkspaces, .show, .window, done: "Showed all workspaces"),
    .init(.viewArchivedWorkspacesToggle, .show, .window, done: "Showed archived workspaces"),
    .init(.toggleCheatSheet, .show, .window, done: "Showed the cheat sheet", coversChat: true),
    .init(.showWhatsNew, .show, .window, done: "Showed What's New"),
    .init(.showHelp, .show, .window, done: "Showed Help"),
    .init(.showReports, .show, .window, done: "Showed your reports"),
    .init(.showShelves, .show, .window, done: "Showed Shelves", coversChat: true),
    .init(.toggleDownloadsManager, .show, .window, done: "Showed downloads", coversChat: true),
    .init(.toggleExtensionsManager, .show, .window, done: "Showed extensions", coversChat: true),
    .init(.showTaskManager, .show, .window, done: "Showed Task Manager"),
    // Tier 2: a card first.
    .init(.doneMainPage, .two, .page, done: "Marked as done:", verb: "Mark as done", kind: "close"),
    .init(.doneMainSubPages, .two, .page, done: "Closed the subpages of", verb: "Close them", kind: "close"),
    .init(.tidyWorkspace, .two, .workspace, done: "Tidied", verb: "Tidy", kind: "move"),
  ]

  public static func command(_ id: CommandID) -> DewAgentAppCommand? { commands.first { $0.id == id } }
}

/// How a step Dew Agent took in Dew is put back (its Undo in the chat), aimed at the same page or workspace. Never Dew's ⌘Z,
/// which could undo something the person did since.
public enum DewAgentAppUndo: Codable, Equatable, Sendable {
  /// The inverse command on the same page (lock ↔ unlock…), or on the window when `page` is nil, only while `expect` still
  /// holds (what the step left): a page unpinned since, or focus mode turned off, is left as it is.
  case run(CommandID, page: UUID?, expect: DewAgentAppState?)
  /// Close the pages the step made (a copy).
  case close([UUID])
  /// Bring back the pages the step closed.
  case reopen([UUID])
  /// Unmute the pages the step muted.
  case unmute([UUID])
  /// Take the shelf item the step made off Shelves, while it's still in Unsorted, where Dew Agent put it.
  case unshelve(item: String)
  /// Unpin the favorite the step pinned.
  case unfavorite(UUID)
  /// Pin the favorite back.
  case refavorite(UUID)
  /// The page goes back a step in its history (a pinned page reset to its address).
  case back(UUID)
  /// Back to the page that was in front (`back`), while the one Dew Agent went to (`from`) still is.
  case go(back: UUID, from: UUID)
  /// The page's own name back (nil: none, its site's title), while it's still the one Dew Agent gave it.
  case renamePage(UUID, from: String?, to: String?)
  /// Back to its workspace, while it's still in the one Dew Agent moved it to.
  case movePage(UUID, from: UUID, to: UUID)
  case renameWorkspace(UUID, from: String, to: String)
  case unarchive(UUID)
  case archive(UUID)
  /// A workspace the step made, removed while it's still empty.
  case removeWorkspace(UUID)
  /// The buttons as they were (`ButtonLayout.storage`), while they're still as the step left them.
  case buttons(from: [String: [String]], to: [String: [String]])
}

/// What a step left, checked before its Undo runs.
public enum DewAgentAppState: Codable, Equatable, Sendable {
  case pinned(Bool)
  case sidePage(Bool)
  case subpage(Bool)
  /// The page's place among its workspace's pages.
  case position(Int)
  case focusMode(Bool)
  case sidebar(Bool)
  /// The right panel as the step left it: whether it shows, and what (the side page, the chat, another side view by its
  /// `SideViewType` raw value).
  case sidePanel(showing: Bool, view: String)
  /// The page's zoom (`TabLiveState.zoomLevel`, set by the engine a moment after) isn't back at what it was before.
  case zoomedFrom(Double)
}

/// A step Dew Agent took in Dew, as the chat lists it with its Undo (`HelpChange.What.dew`).
public struct DewAgentAppStep: Codable, Equatable, Sendable {
  /// "Pinned “Plan”", "Created Thesis".
  public var line: String
  public var undo: DewAgentAppUndo?
  /// A workspace the step made or put something in: the row's Go to it switches there (the person's click).
  public var goTo: UUID?

  public init(line: String, undo: DewAgentAppUndo?, goTo: UUID? = nil) { self.line = line; self.undo = undo; self.goTo = goTo }
}
