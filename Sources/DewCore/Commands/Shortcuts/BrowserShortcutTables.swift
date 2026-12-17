import Foundation

/// Other browsers' macOS shortcuts, each on the Dew command that does the same job: what "set up my shortcuts like
/// Arc" applies (`ShortcutPreset`). Data only, each table from that browser's own published list or its own menus,
/// never from memory. A row the source doesn't give is left out.
///
/// Left out of every table: mouse and trackpad actions, keys inside a field or a list (typing in the address bar, Tab
/// between links, a PDF's or a video's keys), text editing (⌘C, ⌘Z), and bare function keys (F5, F12): Dew never gives a
/// command one (`HelpShortcutRules`).
public struct BrowserShortcutTable: Sendable {
  /// Where a row comes from: the browser's own list, its own menus, or a dated release note (which a later release may
  /// have changed).
  public struct Source: Sendable, Equatable {
    public enum Kind: String, Sendable { case list, menus, releaseNotes }
    public let kind: Kind
    public let title: String
    public let url: String
    /// When it was read.
    public let checked: String
  }

  public enum Match: Sendable, Equatable {
    /// A Dew command does the same job.
    case command(CommandID)
    /// Dew has nothing that does it.
    case none
    /// macOS's or every Mac app's (⌘Q, ⌘M, ⌘`): already the same in Dew.
    case builtIn
  }

  public struct Row: Sendable {
    /// The browser's own words for it.
    public let action: String
    /// As `DewKeys` reads them, US layout ("cmd+shift+t", "opt+cmd+up").
    public let keys: [String]
    public let match: Match
    /// Index into the table's `sources`.
    public let source: Int
  }

  /// "arc": what the tool and `dew shortcuts like` take, with `aliases`.
  public let id: String
  public let name: String
  public let aliases: [String]
  /// The shortcut style it starts from.
  public let style: ShortcutMappingMode
  public let sources: [Source]
  public let rows: [Row]

  /// The browser `name` names (its id, name or an alias, any case, "Google Chrome" too), or nil.
  public static func named(_ name: String) -> BrowserShortcutTable? {
    let wanted = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: " browser", with: "").replacingOccurrences(of: "the ", with: "")
    return all.first { table in
      ([table.id, table.name.lowercased()] + table.aliases).contains(wanted)
    }
  }

  /// Every browser Dew knows, as the person reads them ("Arc, Aside, Brave, Chrome…"): aliases that are their own
  /// browsers count.
  public static var knownNames: [String] {
    (all.map(\.name) + ["Brave", "Edge", "Helium"]).sorted()
  }

  public static let all: [BrowserShortcutTable] = [arc, ardia, aside, chrome, dia, firefox, safari]
}

private func row(_ action: String, _ keys: [String], _ match: BrowserShortcutTable.Match, source: Int = 0) -> BrowserShortcutTable.Row {
  .init(action: action, keys: keys, match: match, source: source)
}

private func row(_ action: String, _ keys: String, _ match: BrowserShortcutTable.Match, source: Int = 0) -> BrowserShortcutTable.Row {
  .init(action: action, keys: [keys], match: match, source: source)
}

private func command(_ id: CommandID) -> BrowserShortcutTable.Match { .command(id) }

/// ⌘1–⌘8 to pages 1–8 and ⌘9 to the last: Chrome's, Safari's and Firefox's.
private func numberedPages(_ action: String, last: String, source: Int = 0) -> [BrowserShortcutTable.Row] {
  (0..<8).map { row("\(action) \($0 + 1)", "cmd+\($0 + 1)", command(.goToPage($0)), source: source) }
    + [row(last, "cmd+9", command(.goToPage(8)), source: source)]
}

public extension BrowserShortcutTable {
  /// Arc's help page, taken down before Arc's announced sunset (2026-12-22): read from the Internet Archive's capture of
  /// 2026-07-25. Its "common shortcuts", the list Arc published.
  static let arc = BrowserShortcutTable(
    id: "arc", name: "Arc", aliases: ["arc browser"], style: .classic,
    sources: [.init(kind: .list, title: "Keyboard Shortcuts, Arc Help Center",
                    url: "https://web.archive.org/web/20260725225600/https://resources.arc.net/hc/en-us/articles/20595231349911-Keyboard-Shortcuts",
                    checked: "2026-12-01")],
    rows: [
      row("New tab", "cmd+t", command(.newPage)),
      row("New window", "cmd+n", command(.newWindow)),
      row("New incognito window", "cmd+shift+n", command(.newPrivateWindow)),
      row("Close current tab or window", "cmd+w", command(.doneActivePage)),
      row("Open Little Arc", "opt+cmd+n", command(.searchFromAnyApp)),
      row("Re-open last closed tab", "cmd+shift+t", command(.reopenClosedPage)),
      row("Pin/Unpin current tab", "cmd+d", command(.togglePinPage)),
      row("Copy current tab URL", "cmd+shift+c", command(.copyLinkMainPage)),
      row("Copy current tab URL as Markdown", "opt+shift+cmd+c", .none),
      row("Change current tab URL", "cmd+l", command(.editActivePageLink)),
      row("Show/Hide the Sidebar", "cmd+s", command(.toggleLeftPanel)),
      row("Clear unpinned tabs", "cmd+shift+k", command(.clearWorkspace)),
    ] + (0..<9).map { row("Go directly to tab \($0 + 1)", "cmd+\($0 + 1)", command(.goToPage($0))) }
      + (0..<9).map { row("Focus on Space \($0 + 1)", "ctrl+\($0 + 1)", command(.goToWorkspace($0))) } + [
      row("Toggle between recent tabs", "ctrl+tab", command(.recentPageNext)),
      row("Switch between tabs (up)", "opt+cmd+up", command(.previousPageInActive)),
      row("Switch between tabs (down)", "opt+cmd+down", command(.nextPageInActive)),
      row("Switch between Spaces (left)", "opt+cmd+left", command(.previousWorkspace)),
      row("Switch between Spaces (right)", "opt+cmd+right", command(.nextWorkspace)),
      row("Go forward on tab history", ["cmd+right", "cmd+]"], command(.goForwardInActive)),
      row("Go back on tab history", ["cmd+left", "cmd+["], command(.goBackInActive)),
      row("Add Split View", "ctrl+shift+=", command(.newPageInSide)),
      // Dew's side page has a key that shows or hides it, not one that only closes it.
      row("Close Split View", "ctrl+shift+-", .none),
      row("Switch Split View focus", ["ctrl+shift+1", "ctrl+shift+2"], .none),
      row("View History", "cmd+y", command(.lazySearchHistory)),
      row("Zoom in webpage", "cmd+=", command(.zoomIn)),
      row("Zoom out webpage", "cmd+-", command(.zoomOut)),
      row("Reset webpage zoom", "cmd+0", command(.zoomReset)),
      row("Reload webpage", "cmd+r", command(.reloadPage)),
      row("Find in webpage", "cmd+f", command(.findText)),
    ])

  /// Aside's help page lists its own; its release notes add the rest. Aside is a Chromium browser: Chrome's keys it
  /// doesn't list come with Classic.
  static let aside = BrowserShortcutTable(
    id: "aside", name: "Aside", aliases: ["aside browser"], style: .classic,
    sources: [
      .init(kind: .list, title: "Browser basics, Aside docs", url: "https://docs.aside.com/help/browser-basics", checked: "2026-12-01"),
      .init(kind: .releaseNotes, title: "Aside Browser changelog", url: "https://docs.aside.com/changelog/native", checked: "2026-12-01"),
    ],
    rows: [
      row("Toggle Sidebar", "cmd+s", command(.toggleLeftPanel)),
      row("Ask Aside", "cmd+e", command(.toggleAssistant)),
      row("New Task", "cmd+shift+e", .none),
      row("Copy URL", "cmd+shift+c", command(.copyLinkMainPage)),
      row("Split tab", "cmd+shift+\\", command(.newPageInSide)),
      row("Split tab alternate", "cmd+shift+-", .none),
      row("Reopen closed tab", "cmd+shift+t", command(.reopenClosedPage)),
      row("Tab Switcher", "ctrl+tab", command(.recentPageNext), source: 1),
      row("Switch profiles by profile order", (1...9).map { "ctrl+\($0)" }, .none, source: 1),
    ] + (0..<9).map { row("Numbered tab \($0 + 1)", "cmd+\($0 + 1)", command(.goToPage($0)), source: 1) })

  /// Ardia's own list: the keys where it isn't Chrome (the rest are Chrome's, which come with Classic).
  static let ardia = BrowserShortcutTable(
    id: "ardia", name: "Ardia", aliases: ["ardia browser"], style: .classic,
    sources: [.init(kind: .list, title: "Keyboard shortcuts, Ardia docs", url: "https://docs.ardia.dev/shortcuts", checked: "2026-12-01")],
    rows: [
      row("New Little Ardia window", "opt+cmd+n", command(.searchFromAnyApp)),
      row("Tab switcher", "ctrl+tab", command(.recentPageNext)),
      row("Tab switcher, back", "ctrl+shift+tab", command(.recentPagePrevious)),
      row("Pin or unpin tab", "opt+shift+cmd+d", command(.togglePinPage)),
      row("Back to pinned URL", "cmd+return", command(.goBackToMainPinnedUrl)),
      row("New tab in group", "opt+cmd+t", .none),
      row("New group with tab", "ctrl+cmd+n", command(.newFolder)),
      row("Close all unpinned tabs", "cmd+shift+k", command(.clearWorkspace)),
      row("Clean up tabs", "opt+cmd+k", command(.tidyWorkspace)),
      row("Open the command bar", "cmd+l", command(.editActivePageLink)),
      row("Find and replace", "opt+cmd+f", .none),
      row("Copy the page's address", "cmd+shift+c", command(.copyLinkMainPage)),
      row("Copy the address as Markdown", "opt+shift+cmd+c", .none),
      row("Share", "opt+cmd+s", .none),
      row("Tabs in the sidebar or across the top", "cmd+shift+s", .none),
      row("Hide or show the sidebar", "cmd+s", command(.toggleLeftPanel)),
      row("Minimalism mode", "ctrl+cmd+m", command(.focusMode)),
      row("Add a pane to the right", "ctrl+shift+=", command(.newPageInSide)),
      row("Add a pane below", "ctrl+shift+-", .none),
      row("Focus the next or previous pane", ["ctrl+shift+]", "ctrl+shift+["], command(.toggleFocus)),
      row("Move the focused pane", ["ctrl+opt+left", "ctrl+opt+right", "ctrl+opt+up", "ctrl+opt+down"], .none),
      row("Go to profile 1 to 9", (1...9).map { "ctrl+\($0)" }, .none),
      row("Next profile", "opt+cmd+right", .none),
      row("Previous profile", "opt+cmd+left", .none),
    ])

  /// Google's own list, Mac keys. Brave's and Edge's Mac lists are Chrome's for these keys, and Helium's everyday keys
  /// are too (its own are a few developer and layout keys, on settings).
  static let chrome = BrowserShortcutTable(
    id: "chrome", name: "Chrome", aliases: ["google chrome", "chromium", "brave", "edge", "microsoft edge", "helium"], style: .classic,
    sources: [.init(kind: .list, title: "Chrome keyboard shortcuts, Google Chrome Help",
                    url: "https://support.google.com/chrome/answer/157179", checked: "2026-12-01")],
    rows: [
      row("Open a new window", "cmd+n", command(.newWindow)),
      row("Open a new window in Incognito mode", "cmd+shift+n", command(.newPrivateWindow)),
      row("Open a new tab, and jump to it", "cmd+t", command(.newPage)),
      row("Reopen previously closed tabs", "cmd+shift+t", command(.reopenClosedPage)),
      row("Jump to the next open tab", "opt+cmd+right", command(.nextPageInActive)),
      row("Jump to the previous open tab", "opt+cmd+left", command(.previousPageInActive)),
    ] + numberedPages("Jump to tab", last: "Jump to the last tab") + [
      row("Open the previous page in your browsing history", ["cmd+[", "cmd+left"], command(.goBackInActive)),
      row("Open the next page in your browsing history", ["cmd+]", "cmd+right"], command(.goForwardInActive)),
      row("Close the current tab or pop-up", "cmd+w", command(.doneActivePage)),
      row("Close the current window", "cmd+shift+w", command(.closeWindow)),
      row("Minimize the window", "cmd+m", .builtIn),
      row("Hide Google Chrome", "cmd+h", .builtIn),
      row("Quit Google Chrome", "cmd+q", .builtIn),
      row("Move tabs left", "ctrl+shift+pageup", command(.moveMainPageUp)),
      row("Move tabs right", "ctrl+shift+pagedown", command(.moveMainPageDown)),
      row("Turn on full-screen mode", "fn+f", .builtIn),
      row("Show or hide the Bookmarks Bar", "cmd+shift+b", command(.showShelves)),
      row("Open the Bookmark Manager", "opt+cmd+b", command(.showShelves)),
      row("Open the Settings page", "cmd+,", command(.accountPreferences)),
      row("Open the History page", "cmd+y", command(.lazySearchHistory)),
      row("Open the Downloads page", "cmd+shift+j", command(.toggleDownloadsManager)),
      row("Open the Find Bar", "cmd+f", command(.findText)),
      row("Open Developer Tools", "opt+cmd+i", command(.showInspectorMain)),
      row("Open the Delete Browsing Data options", "cmd+shift+delete", command(.clearHistory)),
      row("Log in as a different user, browse as a Guest, or access payment and password info", "cmd+shift+m", .none),
      row("Open a feedback form", "opt+shift+cmd+i", command(.openFeedbackForm)),
      row("Open split view in the active tab", "opt+cmd+n", command(.newPageInSide)),
      row("Jump to the address bar", "cmd+l", command(.editActivePageLink)),
      row("Compose a new email message with a link to the current page", "cmd+shift+i", .none),
      row("Open options to print the current page", "cmd+p", command(.printPage)),
      row("Open options to save the current page", "cmd+s", .none),
      row("Open the Page Setup dialog", "opt+cmd+p", .none),
      row("Reload your current page, ignoring cached content", "cmd+shift+r", command(.forceReloadPage)),
      row("Reload your current page", "cmd+r", command(.reloadPage)),
      row("Open a file from your computer", "cmd+o", .none),
      row("Display non-editable HTML source code", "opt+cmd+u", .none),
      row("Open the JavaScript Console", "opt+cmd+j", command(.showConsoleMain)),
      row("Save your current webpage as a bookmark", "cmd+d", command(.savePage)),
      row("Save all open tabs as bookmarks in a new folder", "cmd+shift+d", .none),
      row("Make everything on the page bigger", "cmd+=", command(.zoomIn)),
      row("Make everything on the page smaller", "cmd+-", command(.zoomOut)),
      row("Return everything on the page to the default size", "cmd+0", command(.zoomReset)),
      row("Search the web", "opt+cmd+f", .none),
      row("Open your home page in the current tab", "cmd+shift+h", .none),
    ])

  /// Dia publishes no list (its Settings › Shortcuts is in the app only). Two official pages say current keys (its
  /// getting-started page, and Arc's sunset FAQ on moving to Dia); the rest are from dated release notes, which a later
  /// release may have changed. Keys only third-party cheat sheets give are left out.
  static let dia = BrowserShortcutTable(
    id: "dia", name: "Dia", aliases: ["dia browser"], style: .classic,
    sources: [
      .init(kind: .list, title: "Getting started, Dia", url: "https://www.diabrowser.com/getting-started", checked: "2026-12-01"),
      .init(kind: .list, title: "Arc sunset FAQ, Arc Help Center", url: "https://resources.arc.net/hc/en-us/articles/44413577819159", checked: "2026-12-01"),
      .init(kind: .releaseNotes, title: "Dia 1.21.0 release notes", url: "https://diabrowser.com/release-notes/1-21-0-before-you-reach-for-it", checked: "2026-12-01"),
      .init(kind: .releaseNotes, title: "Dia 1.36.0 release notes", url: "https://diabrowser.com/release-notes/1-36-0-pip-stash", checked: "2026-12-01"),
      .init(kind: .releaseNotes, title: "Dia 1.33.0 release notes", url: "https://diabrowser.com/release-notes/1-33-0-tab-performance", checked: "2026-12-01"),
      .init(kind: .releaseNotes, title: "Dia product updates (Mac)", url: "https://www.diabrowser.com/changelog/mac", checked: "2026-12-01"),
      .init(kind: .releaseNotes, title: "Dia 1.5.0 release notes", url: "https://diabrowser.com/release-notes/1-5-0-meet-me-in-dia", checked: "2026-12-01"),
    ],
    rows: [
      row("Open Chat", "cmd+e", command(.toggleAssistant)),
      row("Switch between topbar and sidebar", "cmd+shift+s", .none, source: 1),
      row("Tab Switcher", "ctrl+tab", command(.recentPageNext), source: 1),
      row("Cycle through tabs, back", "ctrl+shift+tab", command(.recentPagePrevious), source: 2),
      row("New tab", "cmd+t", command(.newPage), source: 2),
      row("Copy current URL", "cmd+shift+c", command(.copyLinkMainPage), source: 2),
      row("Close all tabs", "cmd+shift+k", command(.clearWorkspace), source: 2),
      row("Hide or show the tab bar", "cmd+s", command(.toggleLeftPanel), source: 3),
      row("New tab inside the group", "opt+cmd+t", .none, source: 3),
      row("Tidy Tabs", "opt+cmd+k", command(.tidyWorkspace), source: 4),
      row("Tab Search", "cmd+shift+a", command(.showAllWorkspaces), source: 4),
      row("Find in Page", "cmd+f", command(.findText), source: 6),
      row("Pin tabs to Favorites", "cmd+shift+d", command(.addPageToFavorites), source: 5),
      row("New group with selected tabs", "ctrl+cmd+n", command(.newFolder), source: 5),
      row("Switch profiles", (1...9).map { "ctrl+\($0)" }, .none, source: 5),
      row("Open the command bar to Chat", "ctrl+cmd+return", .none, source: 5),
      row("Open the command bar to Google Search", "shift+cmd+return", .none, source: 5),
      row("Copy URL as Markdown", "opt+shift+cmd+c", .none, source: 5),
      row("Return a pinned tab to its base URL", "cmd+return", command(.goBackToMainPinnedUrl), source: 5),
    ])

  /// Mozilla's list, Mac keys. Firefox's own Ctrl+Tab order (recent tabs) is a setting, off unless turned on.
  static let firefox = BrowserShortcutTable(
    id: "firefox", name: "Firefox", aliases: ["mozilla firefox"], style: .classic,
    sources: [.init(kind: .list, title: "Keyboard shortcuts, Firefox Help",
                    url: "https://support.mozilla.org/en-US/kb/keyboard-shortcuts-perform-firefox-tasks-quickly", checked: "2026-12-01")],
    rows: [
      row("Back", ["cmd+left", "cmd+["], command(.goBackInActive)),
      row("Forward", ["cmd+right", "cmd+]"], command(.goForwardInActive)),
      row("Home", "opt+home", .none),
      row("Open File", "cmd+o", .none),
      row("Reload", "cmd+r", command(.reloadPage)),
      row("Reload (override cache)", "cmd+shift+r", command(.forceReloadPage)),
      row("Stop", "cmd+.", .none),
      row("Print", "cmd+p", command(.printPage)),
      row("Save Page As", "cmd+s", .none),
      row("Zoom In", "cmd+=", command(.zoomIn)),
      row("Zoom Out", "cmd+-", command(.zoomOut)),
      row("Zoom Reset", "cmd+0", command(.zoomReset)),
      row("Find in This Page", "cmd+f", command(.findText)),
      row("Focus the Search bar", ["cmd+k", "opt+cmd+f"], command(.lazySearch)),
      row("Close Tab", "cmd+w", command(.doneActivePage)),
      row("Close Window", "cmd+shift+w", command(.closeWindow)),
      row("Cycle through Tabs in Recently Used Order", "ctrl+tab", command(.recentPageNext)),
      row("Quit", "cmd+q", .builtIn),
      row("Go one Tab to the Left / Up", ["ctrl+pageup", "opt+cmd+left", "opt+cmd+up"], command(.previousPageInActive)),
      row("Go one Tab to the Right / Down", ["ctrl+pagedown", "opt+cmd+right", "opt+cmd+down"], command(.nextPageInActive)),
    ] + numberedPages("Go to Tab", last: "Go to Last Tab") + [
      row("Move Tab Left", "ctrl+shift+pageup", command(.moveMainPageUp)),
      row("Move Tab Right", "ctrl+shift+pagedown", command(.moveMainPageDown)),
      row("Mute/Unmute Audio", "ctrl+m", command(.mutePages)),
      row("New Tab", "cmd+t", command(.newPage)),
      row("New Window", "cmd+n", command(.newWindow)),
      row("New Private Window", "cmd+shift+p", command(.newPrivateWindow)),
      row("Expand/collapse vertical tabs", "ctrl+z", command(.toggleLeftPanel)),
      row("Reopen last closed tab or window", "cmd+shift+t", command(.reopenClosedPage)),
      row("Reopen last closed window", "cmd+shift+n", .none),
      row("History sidebar", "cmd+shift+h", command(.lazySearchHistory)),
      row("Clear Recent History", "cmd+shift+delete", command(.clearHistory)),
      row("Bookmark All Tabs", "cmd+shift+d", .none),
      row("Bookmark This Page", "cmd+d", command(.savePage)),
      row("Bookmarks sidebar", "cmd+b", command(.showShelves)),
      row("Show/hide the Bookmarks toolbar", "cmd+shift+b", .none),
      row("Show All Bookmarks (Library Window)", "cmd+shift+o", command(.showShelves)),
      row("Downloads", "cmd+j", command(.toggleDownloadsManager)),
      row("Add-ons", "cmd+shift+a", command(.toggleExtensionsManager)),
      row("Toggle Developer Tools", "opt+cmd+i", command(.showInspectorMain)),
      row("Web Console", "opt+cmd+k", command(.showConsoleMain)),
      row("Inspector", "opt+cmd+c", command(.showInspectorMain)),
      row("Take a screenshot", "cmd+shift+s", .none),
      row("Responsive Design View", "opt+cmd+m", .none),
      row("Page Source", "cmd+u", .none),
      row("Browser Console", "cmd+shift+j", .none),
      row("Page Info", "cmd+i", command(.showWebsiteSettings)),
      row("Toggle Full Screen", "cmd+shift+f", command(.windowFullscreen)),
      row("Toggle Reader Mode", "opt+cmd+r", .none),
      row("Focus Address Bar", "cmd+l", command(.editActivePageLink)),
    ])

  /// Apple's list, and the keys Safari's own menus carry that the list leaves out (its MainMenu, Safari 27.2).
  static let safari = BrowserShortcutTable(
    id: "safari", name: "Safari", aliases: ["apple safari"], style: .classic,
    sources: [
      .init(kind: .list, title: "Keyboard shortcuts and gestures in Safari on Mac, Safari User Guide",
            url: "https://support.apple.com/guide/safari/keyboard-shortcuts-and-gestures-cpsh003/mac", checked: "2026-12-01"),
      .init(kind: .menus, title: "Safari 27.2's menus (Safari.app, MainMenu)", url: "/Applications/Safari.app", checked: "2026-12-01"),
    ],
    rows: [
      row("Search the current webpage", "cmd+f", command(.findText)),
      row("Select the Smart Search field", "cmd+l", command(.editActivePageLink)),
      row("Print the current webpage", "cmd+p", command(.printPage)),
      row("Show tab overview", "cmd+shift+\\", command(.showAllWorkspaces)),
      row("Go to the next tab", ["ctrl+tab", "cmd+shift+]"], command(.nextPageInActive)),
      row("Go to the previous tab", ["ctrl+shift+tab", "cmd+shift+["], command(.previousPageInActive)),
    ] + (0..<8).map { row("Select tab \($0 + 1)", "cmd+\($0 + 1)", command(.goToPage($0))) } + [
      row("Select your last tab", "cmd+9", command(.goToPage(8))),
      row("Close the active tab", "cmd+w", command(.doneActivePage)),
      row("Reopen the last tab you closed", "cmd+shift+t", command(.reopenClosedPage)),
      row("Go to your homepage", "cmd+shift+h", .none),
      row("Change Safari settings", "cmd+,", command(.accountPreferences)),
      row("Go back to the previous webpage", "cmd+[", command(.goBackInActive)),
      row("Go forward to the next webpage", "cmd+]", command(.goForwardInActive)),
      row("Zoom website content in", "cmd+=", command(.zoomIn)),
      row("Zoom website content out", "cmd+-", command(.zoomOut)),
      row("Switch to another Safari window", "cmd+`", .builtIn),
      row("Show or Hide the Reading List sidebar", "ctrl+cmd+2", command(.showShelves)),
      row("Add the current webpage to Reading List", "cmd+shift+d", command(.savePage)),
      row("Open Reader", "cmd+shift+r", .none),
      row("Show or Hide the Bookmarks sidebar", "ctrl+cmd+1", command(.showShelves)),
      // Safari's menus.
      row("New Window", "cmd+n", command(.newWindow), source: 1),
      row("New Private Window", "cmd+shift+n", command(.newPrivateWindow), source: 1),
      row("New Tab", "cmd+t", command(.newPage), source: 1),
      row("Close Window", "cmd+shift+w", command(.closeWindow), source: 1),
      row("Close Other Tabs", "opt+cmd+w", .none, source: 1),
      row("Open File", "cmd+o", .none, source: 1),
      row("Save As", "cmd+s", .none, source: 1),
      row("Add Bookmark", "cmd+d", command(.savePage), source: 1),
      row("Edit Bookmarks", "opt+cmd+b", command(.showShelves), source: 1),
      row("Show Favorites Bar", "cmd+shift+b", .none, source: 1),
      row("Show Sidebar", "cmd+shift+l", command(.toggleLeftPanel), source: 1),
      row("Show Downloads", "opt+cmd+l", command(.toggleDownloadsManager), source: 1),
      row("Show History", "cmd+y", command(.lazySearchHistory), source: 1),
      row("Reload Page", "cmd+r", command(.reloadPage), source: 1),
      row("Reload Page From Origin", "opt+cmd+r", command(.forceReloadPage), source: 1),
      row("Stop", "cmd+.", .none, source: 1),
      row("Actual Size", "cmd+0", command(.zoomReset), source: 1),
      row("Make Text Bigger", "opt+cmd+=", command(.zoomTextIn), source: 1),
      row("Make Text Smaller", "opt+cmd+-", command(.zoomTextOut), source: 1),
      row("Enter Full Screen", "ctrl+cmd+f", command(.windowFullscreen), source: 1),
      row("Go To Previous Tab Group", ["cmd+shift+up", "ctrl+cmd+[", "opt+cmd+["], command(.previousWorkspace), source: 1),
      row("Go To Next Tab Group", ["cmd+shift+down", "ctrl+cmd+]", "opt+cmd+]"], command(.nextWorkspace), source: 1),
      row("AutoFill Form", "cmd+shift+a", .none, source: 1),
      row("Google Search", "opt+cmd+f", .none, source: 1),
      row("Return to Search Results", "opt+cmd+s", .none, source: 1),
      row("Show Status Bar", "cmd+/", .none, source: 1),
      row("Minimize", "cmd+m", .builtIn, source: 1),
      row("Hide Safari", "cmd+h", .builtIn, source: 1),
      row("Quit Safari", "cmd+q", .builtIn, source: 1),
    ])
}
