import Foundation

/// Stable, persisted command identifier. Values are kept as is (typos included) because remaps
/// (`CommandSettings.remappedCommands`) and synced sessions are keyed by them.
public struct CommandID: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
  public let rawValue: String
  public init(rawValue: String) {
    self.rawValue = Self.aliases[rawValue] ?? EarlierNames.now(rawValue, in: EarlierNames.commandIDsByDigest) ?? rawValue
  }
  public init(_ rawValue: String) { self.init(rawValue: rawValue) }
  public init(stringLiteral value: String) { self.init(rawValue: value) }
  public var description: String { rawValue }

  /// Ids a command had before, read as its id now wherever one comes in (a saved or synced remap, a Mac on an earlier
  /// build, `dew shortcuts`, a script): Q made a quick workspace of its own each time, and goes to the one Quick now;
  /// and the older ids (`EarlierNames.commandIDs`, and by digest `EarlierNames.commandIDsByDigest`).
  static let aliases: [String: String] = ["createEphemeralWorkspace": "goToQuick"].merging(EarlierNames.commandIDs) { current, _ in current }
}

public extension CommandID {
  // MARK: Workspaces
  static let createWorkspace: CommandID = "createWorkspace"
  /// Q: Quick, the one inbox, with a New Page and the command bar.
  static let goToQuick: CommandID = "goToQuick"
  static let editWorkspaceTitle: CommandID = "editWorkspaceTitle"
  static let editWorkspaceIcon: CommandID = "editWorkspaceIcon"
  static let editWorkspaceSettings: CommandID = "editWorkspaceSettings"
  /// The theme picker for the current workspace's own colors (`Workspace.theme`).
  static let editWorkspaceTheme: CommandID = "editWorkspaceTheme"
  static let archiveWorkspace: CommandID = "archiveWorkspace"
  static let deleteWorkspace: CommandID = "deleteWorkspace"
  static let deleteAllEmptyWorkspaces: CommandID = "deleteAllEmptyWorkspaces"
  static let viewArchivedWorkspacesToggle: CommandID = "viewArchivedWorkspacesToggle"
  static let showAllWorkspaces: CommandID = "showAllWorkspaces"
  static let createPrivateWorkspace: CommandID = "createPrivateWorkspace"
  /// Typo preserved (`clearWorkspace` command).
  static let clearWorkspace: CommandID = "clearWorkpace"
  static let tidyWorkspace: CommandID = "tidyWorkspace"
  static let previousWorkspace: CommandID = "previousWorkspace"
  static let nextWorkspace: CommandID = "nextWorkspace"
  static let moveWorkspaceUp: CommandID = "moveWorkspaceUp"
  static let moveWorkspaceDown: CommandID = "moveWorkspaceDown"
  static func goToWorkspace(_ index: Int) -> CommandID { CommandID("goToWorkspace\(index)") }

  // MARK: Page
  static let doneActivePage: CommandID = "doneActivePage"
  static let doneMainPage: CommandID = "doneMainPage"
  static let doneSidePage: CommandID = "doneSidePage"
  /// `doneMainSubPages` persisted as `doneSubPages`.
  static let doneMainSubPages: CommandID = "doneSubPages"
  static let doneSideSubPages: CommandID = "doneSideSubPages"
  static let toggleAssistant: CommandID = "toggleAssistant"
  static let toggleRecordingForAssistant: CommandID = "toggleRecordingForAssistant"
  static let translatePage: CommandID = "translatePage"
  static let rewordContent: CommandID = "rewordContent"
  static let summarizeMainPage: CommandID = "summarizeMainPage"
  static let summarizeSidePage: CommandID = "summarizeSidePage"
  static let copyLinkMainPage: CommandID = "copyLinkMainPage"
  /// Opens the address on the clipboard as a new page (⌘⌥V).
  static let pasteLinkAsNewPage: CommandID = "pasteLinkAsNewPage"
  static let copyLinkSidePage: CommandID = "copyLinkSidePage"
  static let moveMainPage: CommandID = "moveMainPage"
  static let moveSidePage: CommandID = "moveSidePage"
  /// Settings › Advanced › Experimental "Per-page profiles": the profiles the page can be put on.
  static let changePageProfile: CommandID = "changePageProfile"
  static let togglePipInMainPage: CommandID = "togglePipInMainPage"
  static let togglePipInSidePage: CommandID = "togglePipInSidePage"

  // MARK: Customization
  static let pinMainPage: CommandID = "pinMainPage"
  static let unpinMainPage: CommandID = "unpinMainPage"
  static let togglePinPage: CommandID = "togglePinPage"
  /// "Keep page loaded" / "Allow page to unload" (`BrowserTab.keepLoaded`): on after its warning, off at once.
  static let toggleKeepPageLoaded: CommandID = "toggleKeepPageLoaded"
  static let pinSidePage: CommandID = "pinSidePage"
  static let unpinSidePage: CommandID = "unpinSidePage"
  static let editButtons: CommandID = "editButtons"
  static let renameMainPage: CommandID = "renameMainPage"
  static let renameSidePage: CommandID = "renameSidePage"
  static let duplicateMainPage: CommandID = "duplicateMainPage"
  static let duplicateSidePage: CommandID = "duplicateSidePage"
  static let makeSubpage: CommandID = "makeSubpage"
  static let removeSubpage: CommandID = "removeSubpage"
  static let makeSideSubpage: CommandID = "makeSideSubpage"
  static let removeSideSubpage: CommandID = "removeSideSubpage"
  static let editPinnedUrl: CommandID = "editPinnedUrl"
  static let editSidePinnedUrl: CommandID = "editSidePinnedUrl"

  // MARK: Web navigation
  static let findText: CommandID = "findText"
  /// `reloadPage` persisted as `reloadMainPage`.
  static let reloadPage: CommandID = "reloadMainPage"
  static let forceReloadPage: CommandID = "forceReloadPage"
  static let goBack: CommandID = "goBack"
  static let goForward: CommandID = "goForward"
  static let goBackInSideView: CommandID = "goBackInSideView"
  static let goForwardInSideView: CommandID = "goForwardInSideView"
  static let goBackInActive: CommandID = "goBackInActive"
  static let goForwardInActive: CommandID = "goForwardInActive"
  static let previousLastAccessedPage: CommandID = "previousLastAccessedPage"
  static let nextLastAccessedPage: CommandID = "nextLastAccessedPage"
  static let printPage: CommandID = "printPage"
  static let goBackToMainPinnedUrl: CommandID = "goBackToMainPinnedUrl"
  static let goBackToSidePinnedUrl: CommandID = "goBackToSidePinnedUrl"
  static let zoomIn: CommandID = "zoomIn"
  static let zoomOut: CommandID = "zoomOut"
  static let zoomTextIn: CommandID = "zoomTextIn"
  static let zoomTextOut: CommandID = "zoomTextOut"
  static let zoomReset: CommandID = "zoomReset"
  static let fitPageWidth: CommandID = "fitPageWidth"
  static let newFolder: CommandID = "newFolder"
  // Documentation-only rows.
  static let openLinkAsSubpage: CommandID = "doc.openLinkAsSubpage"
  static let openLinkInSplitScreen: CommandID = "doc.openLinkInSplitScreen"
  static let openLinkInSeparatePage: CommandID = "doc.openLinkInSeparatePage"
  static let smoothScrollUp: CommandID = "doc.smoothScrollUp"
  static let smoothScrollDown: CommandID = "doc.smoothScrollDown"
  static let smoothScrollLeft: CommandID = "doc.smoothScrollLeft"
  static let smoothScrollRight: CommandID = "doc.smoothScrollRight"
  static let smoothScrollUpInSide: CommandID = "doc.smoothScrollUpInSide"
  static let smoothScrollDownInSide: CommandID = "doc.smoothScrollDownInSide"
  static let smoothScrollLeftInSide: CommandID = "doc.smoothScrollLeftInSide"
  static let smoothScrollRightInSide: CommandID = "doc.smoothScrollRightInSide"

  // MARK: Lazy Search
  /// No persisted id (not remappable).
  static let newPage: CommandID = "newPage"
  /// No persisted id (not remappable).
  static let newPageInSide: CommandID = "newPageInSide"
  static let lazySearch: CommandID = "lazySearch"
  static let lazySearchInSide: CommandID = "lazySearchInSide"
  static let editMainPageLink: CommandID = "editMainPageLink"
  static let editSidePageLink: CommandID = "editSidePageLink"
  static let editActivePageLink: CommandID = "editActivePageLink"
  static let lazySearchHistory: CommandID = "lazySearchHistory"
  static let lazySearchCommands: CommandID = "lazySearchCommands"
  static let lazySearchNewDocs: CommandID = "lazySearchNewDocs"

  // MARK: Navigation
  static let recentPageNext: CommandID = "recentPageNext"
  static let recentPagePrevious: CommandID = "recentPagePrevious"
  static let previousPage: CommandID = "previousPage"
  static let nextPage: CommandID = "nextPage"
  static let previousPageInSideView: CommandID = "previousPageInSideView"
  static let nextPageInSideView: CommandID = "nextPageInSideView"
  static let previousPageInActive: CommandID = "previousPageInActive"
  static let nextPageInActive: CommandID = "nextPageInActive"
  static let moveMainPageUp: CommandID = "moveMainPageUp"
  static let moveMainPageDown: CommandID = "moveMainPageDown"
  static let moveSidePageUp: CommandID = "moveSidePageUp"
  static let moveSidePageDown: CommandID = "moveSidePageDown"
  static let undoLastAction: CommandID = "undoLastAction"
  /// ⇧⌘T as the browsers have it, in both styles: the page marked as done last comes back,
  /// whatever was done since.
  static let reopenClosedPage: CommandID = "reopenClosedPage"
  static let selectMainPage: CommandID = "selectMainPage"
  static let selectSidePage: CommandID = "selectSidePage"
  static let selectAllPages: CommandID = "selectAllPages"
  static let focusMode: CommandID = "focusMode"
  static let goToFirstPage: CommandID = "goToFirstPage"
  /// Typo preserved (`goToLastPage` command).
  static let goToLastPage: CommandID = "goToLasttPage"
  /// Classic ⌘1–⌘9: page 1–8 and the last page (index 8) in the active pane.
  static func goToPage(_ index: Int) -> CommandID { CommandID("goToPage\(index)") }

  // MARK: Split screen / mini-window
  static let toggleLeftPanel: CommandID = "toggleLeftPanel"
  static let toggleRightPanel: CommandID = "toggleRightPanel"
  /// "Move sidebar to the left / right / top / bottom" (`SidebarPlacement`): each listed only while the sidebar is elsewhere.
  static let sidebarToLeft: CommandID = "sidebarToLeft"
  static let sidebarToRight: CommandID = "sidebarToRight"
  static let sidebarToTop: CommandID = "sidebarToTop"
  static let sidebarToBottom: CommandID = "sidebarToBottom"
  static let sendToSideView: CommandID = "sendToSideView"
  static let sendToMainView: CommandID = "sendToMainView"
  static let toggleMainPagePopOut: CommandID = "toggleMainPagePopOut"
  static let toggleSidePagePopOut: CommandID = "toggleSidePagePopOut"
  static let markMiniWindowAsDone: CommandID = "miniWindow.markAsDone"
  static let addPageToFavorites: CommandID = "addPageToFavorites"
  static let unfavorite: CommandID = "unfavorite"
  static let addFavorite: CommandID = "addFavorite"
  static func goToFavorite(_ index: Int) -> CommandID { CommandID("goToFavorite\(index)") }
  static let reloadMiniWindow: CommandID = "miniWindow.reload"
  static let copyMiniWindowLink: CommandID = "miniWindow.copyLink"
  static let findInMiniWindow: CommandID = "miniWindow.find"

  // MARK: Extensions
  static let favoriteExtensionsLauncher: CommandID = "favoriteExtensionsLauncher"
  static let toggleExtensionsManager: CommandID = "toggleExtensionsManager"
  static let importUnpackedExtension: CommandID = "importUnpackedExtension"
  static let openUnpackedExtensions: CommandID = "openUnpackedExtensions"

  // MARK: Shelves
  static let savePage: CommandID = "savePage"
  static let saveSidePage: CommandID = "saveSidePage"
  static let showShelves: CommandID = "showShelves"
  static let searchShelves: CommandID = "searchShelves"
  static let exportShelves: CommandID = "exportShelves"

  // MARK: Advanced
  static let showInspectorMain: CommandID = "showInspectorMain"
  static let showConsoleMain: CommandID = "showConsoleMain"
  static let sendToAgent: CommandID = "sendToAgent"
  static let toggleFocus: CommandID = "toggleFocus"
  static let clearTabs: CommandID = "clearTabs"
  static let clearHistory: CommandID = "clearHistory"
  static let hindsightShowKept: CommandID = "hindsightShowKept"
  static let hindsightForgetPage: CommandID = "hindsightForgetPage"
  static let hindsightExcludeSite: CommandID = "hindsightExcludeSite"
  static let hindsightPauseHour: CommandID = "hindsightPauseHour"
  static let hindsightPauseTomorrow: CommandID = "hindsightPauseTomorrow"
  static let hindsightResume: CommandID = "hindsightResume"
  static let hindsightForgetHour: CommandID = "hindsightForgetHour"
  static let hindsightForgetToday: CommandID = "hindsightForgetToday"
  static let hindsightExport: CommandID = "hindsightExport"
  static let toggleDownloadsManager: CommandID = "toggleDownloadsManager"
  static let showTaskManager: CommandID = "showTaskManager"
  static let clearAllCookies: CommandID = "clearAllCookies"
  static let checkForUpdates: CommandID = "checkForUpdates"
  static let mutePages: CommandID = "mutePages"
  static let windowFullscreen: CommandID = "windowFullscreen"
  static let newWindow: CommandID = "newWindow"
  static let newPrivateWindow: CommandID = "newPrivateWindow"
  /// ⌥⌘N while another app is in front: Lazy Search floating over it, what's picked in a mini-window.
  static let searchFromAnyApp: CommandID = "searchFromAnyApp"
  static let closeWindow: CommandID = "closeWindow"
  static let showEmojiPicker: CommandID = "showEmojiPicker"
  static let pasteAndMatchStyle: CommandID = "pasteAndMatchStyle"
  static let toggleQuitProtection: CommandID = "settings.toggleQuitProtection"
  static let toggleShowLinksOnHover: CommandID = "settings.toggleShowLinksOnHover"
  static let toggleAutomaticPageSuspension: CommandID = "settings.toggleAutomaticPageSuspension"

  // MARK: Help
  static let openFeedbackForm: CommandID = "openFeedbackForm"
  static let suggestIdea: CommandID = "suggestIdea"
  static let askHowTo: CommandID = "askHowTo"
  static let setUpWithDew: CommandID = "setUpWithDew"
  static let putBackSetup: CommandID = "putBackSetup"
  static let reportSlow: CommandID = "reportSlow"
  static let showReports: CommandID = "showReports"
  static let toggleCheatSheet: CommandID = "toggleCheatSheet"
  static let restartWalkthrough: CommandID = "restartWalkthrough"
  static let endWalkthrough: CommandID = "endWalkthrough"
  static let hideTip: CommandID = "hideTip"
  static let showHelp: CommandID = "showHelp"
  /// The notes of recent updates, as What's New in the app menu (published builds only).
  static let showWhatsNew: CommandID = "showWhatsNew"

  // MARK: Migration
  static let migrateBrowser: CommandID = "migrateBrowser"
  static let importBookmarks: CommandID = "importBookmarks"
  static let importCookies: CommandID = "importCookies"
  static let importPasswords: CommandID = "importPasswords"
  static let importHistory: CommandID = "importHistory"
  static let importExtensions: CommandID = "importExtensions"
  static let importPages: CommandID = "importPages"
  /// No persisted id.
  static let resetAccount: CommandID = "resetAccount"

  // MARK: Passwords
  static let openPasswordManager: CommandID = "openPasswordManager"
  static let viewDewPasswords: CommandID = "viewDewPasswords"
  static let addNewCreditCard: CommandID = "addNewCreditCard"
  static let viewCardCredentials: CommandID = "viewCardCredentials"
  static let viewSavedAddresses: CommandID = "viewSavedAddresses"
  static let changePasswordManager: CommandID = "changePasswordManager"

  // MARK: Settings & privacy
  static let accountPreferences: CommandID = "accountPreferences"
  static let setDefaultBrowser: CommandID = "setDefaultBrowser"
  static let showWebsiteSettings: CommandID = "showWebsiteSettings"
  /// Settings › Shortcuts, opened on that tab.
  static let showShortcutsSettings: CommandID = "showShortcutsSettings"
  /// Settings › General › Site Search: Lazy Search's keywords, the built-in ones and the person's own.
  static let showSiteSearchSettings: CommandID = "showSiteSearchSettings"
  /// Settings › Tweaks.
  static let showTweaks: CommandID = "showTweaks"
  /// "Turn off all tweaks", or back on (`BrowserLibrary.tweaksOff`).
  static let turnOffAllTweaks: CommandID = "turnOffAllTweaks"
  /// Hiding mode over the page: what the person points at is hidden on the site (a page tweak).
  static let hideOnPage: CommandID = "hideOnPage"
  static let changeAdBlocker: CommandID = "changeAdBlocker"
  static let autoHideTopbar: CommandID = "autoHideTopbar"
  static let editAutoSyncPreferences: CommandID = "editAutoSyncPreferences"
  /// The recovery code page, once the account's history is sealed.
  static let recoveryCode: CommandID = "recoveryCode"
  static let showAccountInformation: CommandID = "showAccountInformation"
  static let notificationSettings: CommandID = "settings.notificationSettings"
  static let changeColorScheme: CommandID = "settings.changeColorScheme"
  static let editTheme: CommandID = "settings.editTheme"
  static let changeSearchEngine: CommandID = "settings.changeSearchEngine"
  static let manageWebsiteData: CommandID = "settings.manageWebsiteData"
  static let toggleThirdPartyCookies: CommandID = "settings.toggleThirdPartyCookies"
  static let openPrivacyPolicy: CommandID = "openPrivacyPolicy"
  static let openAcknowledgements: CommandID = "openAcknowledgements"
  static let logOut: CommandID = "logOut"
  static let signIn: CommandID = "signIn"
  static let toggleNudges: CommandID = "toggleNudges"
  static let resetNudges: CommandID = "resetNudges"

  // MARK: Quick actions (new docs)
  static let newDocsCreateWorkspace: CommandID = "newDocsCreateWorkspace"
  static let newDocsCreateEmptyPage: CommandID = "newDocsCreateEmptyPage"
  static func quickCreate(_ command: QuickCreateCommand, inSide: Bool) -> CommandID {
    CommandID("quickCreate.\(command.rawValue)\(inSide ? ".side" : "")")
  }

  // MARK: Developer mode (`DeveloperMode`)
  static let developerRunWithoutDew: CommandID = "developer.runWithoutDew"
  static let developerExtensions: CommandID = "developer.extensions"
  static let developerCopyPageReport: CommandID = "developer.copyPageReport"
  static let developerReplayIntro: CommandID = "developer.replayIntro"

  // MARK: Popup modal
  static let closePopup: CommandID = "closePopup"
  static let sendPopupToSideView: CommandID = "sendPopupToSideView"
  /// A Peek kept as a page / closed with ⌘W (popup mapping only).
  static let keepPopupAsPage: CommandID = "keepPopupAsPage"
  static let closePeek: CommandID = "closePeek"
  static let sendPopupToMiniWindow: CommandID = "sendPopupToMiniWindow"
  /// Find in a Peek's page (⌘F, as Find in page; popup mapping only).
  static let findInPeek: CommandID = "findInPeek"
  static let zoomResetInPeek: CommandID = "zoomResetInPeek"
  /// Copy the Peek's page's link (L, as Copy page link; popup mapping only).
  static let copyLinkInPeek: CommandID = "copyLinkInPeek"

  /// Commands that open the command bar: keys typed right after their shortcut are meant for its field.
  static let opensCommandBar: Set<CommandID> = [
    .newPage, .newPageInSide, .lazySearch, .lazySearchInSide, .lazySearchHistory, .lazySearchCommands,
    .editMainPageLink, .editSidePageLink, .editActivePageLink, .goToQuick, .createPrivateWorkspace,
  ]
}
