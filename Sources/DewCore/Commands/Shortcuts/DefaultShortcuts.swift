import Foundation

/// An ordered command → shortcuts mapping. Order = dispatch priority (first match wins).
public struct ShortcutMapping: Equatable, Sendable {
  public struct Entry: Equatable, Sendable {
    public var id: CommandID
    public var shortcuts: [Shortcut]
    public init(id: CommandID, shortcuts: [Shortcut]) {
      self.id = id; self.shortcuts = shortcuts
    }
  }

  public private(set) var entries: [Entry] = []
  private var index: [CommandID: Int] = [:]

  public init() {}
  public init(_ pairs: [(CommandID, Shortcut)]) {
    for (id, shortcut) in pairs { append(shortcut, for: id) }
  }

  public subscript(id: CommandID) -> [Shortcut]? { index[id].map { entries[$0].shortcuts } }
  public var count: Int { entries.count }
  public var ids: [CommandID] { entries.map(\.id) }

  /// Appends to an existing entry, or adds a new entry at the end (OrderedDictionary `default: []` semantics).
  public mutating func append(_ shortcut: Shortcut, for id: CommandID) {
    if let i = index[id] { entries[i].shortcuts.append(shortcut) } else { add(Entry(id: id, shortcuts: [shortcut])) }
  }

  /// Replaces an entry in place (keeps its position), or appends it.
  public mutating func set(_ shortcuts: [Shortcut], for id: CommandID) {
    if let i = index[id] { entries[i].shortcuts = shortcuts } else { add(Entry(id: id, shortcuts: shortcuts)) }
  }

  public mutating func add(_ entry: Entry) {
    if let i = index[entry.id] { entries[i] = entry; return }
    index[entry.id] = entries.count
    entries.append(entry)
  }

  public mutating func remove(_ id: CommandID) {
    guard let i = index[id] else { return }
    entries.remove(at: i)
    rebuildIndex()
  }

  public func filter(_ isIncluded: (Entry) -> Bool) -> ShortcutMapping {
    var mapping = ShortcutMapping()
    for entry in entries where isIncluded(entry) { mapping.add(entry) }
    return mapping
  }

  public func mapShortcuts(_ transform: (Shortcut) -> Shortcut) -> ShortcutMapping {
    var mapping = self
    for i in mapping.entries.indices { mapping.entries[i].shortcuts = mapping.entries[i].shortcuts.map(transform) }
    return mapping
  }

  /// Flattened `(command, shortcut)` pairs in priority order.
  public var pairs: [(id: CommandID, shortcut: Shortcut, entry: Entry)] {
    entries.flatMap { entry in entry.shortcuts.map { (entry.id, $0, entry) } }
  }

  private mutating func rebuildIndex() {
    index = [:]
    for (i, entry) in entries.enumerated() { index[entry.id] = i }
  }

  public static func == (lhs: Self, rhs: Self) -> Bool { lhs.entries == rhs.entries }
}

/// A browser-classic shortcut: the key and the Dew command that does its job.
public struct ClassicShortcut: Equatable, Sendable {
  public let shortcut: Shortcut
  public let command: CommandID
}

/// How Chrome orders one of its shortcuts against the page (`BrowserCommandController::IsReservedCommandOrKey`,
/// `ChromeCommandDispatcherDelegate` pre / post `performKeyEquivalent:`). Classic mode follows it.
public enum ChromeKeyPriority: Sendable {
  /// Chrome's reserved commands (`kReservedCommandIds`): the browser runs them before the page, which never gets the
  /// key, also while one of its fields is being typed in.
  case reserved
  /// The page has the key first; the browser runs the command only if the page didn't handle it.
  case pageFirst
}

/// One of Chrome's shortcuts, on the Dew command that does the same job.
public struct ChromeShortcut: Sendable {
  public let shortcut: Shortcut
  public let command: CommandID
  public let priority: ChromeKeyPriority
}

public enum DefaultShortcuts {
  /// The browsers' keys Dew has in both styles, on the commands that do the same jobs: Classic's are its own keys (with
  /// Chrome's order against the page, `chrome`); Modern has them too, after the page but for `modernReserved`.
  public static let classic: [ClassicShortcut] = [
    // ⇧⌘N: a new incognito workspace in both mappings.
    .init(shortcut: Shortcut("n", [.command, .shift]), command: .createPrivateWorkspace),
    .init(shortcut: Shortcut("t", .command), command: .newPage),
    .init(shortcut: Shortcut("w", .command), command: .doneActivePage),
    // ⇧⌘T reopens the page closed last, not Undo (which takes back whatever was done last). The quick search's ⌘ key is ⌘J
    // (`quickSearchKey`).
    .init(shortcut: Shortcut("t", [.command, .shift]), command: .reopenClosedPage),
    .init(shortcut: Shortcut("l", .command), command: .editActivePageLink),
    .init(shortcut: Shortcut(.tab, .control), command: .recentPageNext),
    // Chrome's next and previous tab, in the active pane's sidebar order.
    .init(shortcut: Shortcut("]", [.command, .shift]), command: .nextPageInActive),
    .init(shortcut: Shortcut(.tab, [.control, .shift]), command: .recentPagePrevious),
    .init(shortcut: Shortcut("[", [.command, .shift]), command: .previousPageInActive),
    .init(shortcut: Shortcut("]", .command), command: .goForwardInActive),
    .init(shortcut: Shortcut("[", .command), command: .goBackInActive),
    .init(shortcut: Shortcut("z", .command), command: .undoLastAction),
    .init(shortcut: Shortcut(">", .shift), command: .makeSubpage),
    .init(shortcut: Shortcut("<", .shift), command: .removeSubpage),
  ]

  /// Underlying default mapping in dispatch-priority order.
  public static let underlyingPairs: [(CommandID, Shortcut)] = {
    var pairs: [(CommandID, Shortcut)] = [
      (.showInspectorMain, Shortcut("i", [.command, .option])),
      (.showConsoleMain, Shortcut("j", [.command, .option])),

      (.lazySearch, Shortcut(.space)),
      (.lazySearchInSide, Shortcut(.space, .shift)),
      (.lazySearch, Shortcut("/")),
      (.lazySearchInSide, Shortcut("/", .shift)),
      (.editMainPageLink, Shortcut(.space, .option)),
      (.editSidePageLink, Shortcut(.space, [.option, .shift])),

      (.lazySearchCommands, commandLineKey),
      // The quick search over the page you're on (`quickSearchKey`): no order of its own, so "When shortcuts clash"
      // decides who gets it, as for Dew's other keys.
      (.lazySearch, Shortcut("j", .command)),
      (.pasteLinkAsNewPage, Shortcut("v", [.command, .option])),
      (.lazySearchHistory, Shortcut("y", .command)),
      (.toggleLeftPanel, Shortcut(.leftArrow, .command)),
      (.toggleRightPanel, Shortcut(.rightArrow, .command)),
      (.toggleFocus, Shortcut(";", .command)),
      (.toggleCheatSheet, Shortcut("c")),
      (.toggleExtensionsManager, Shortcut("e", .option)),
      (.favoriteExtensionsLauncher, Shortcut("e")),
      (.focusMode, Shortcut("f")),
      (.undoLastAction, Shortcut("z")),
      (.openPasswordManager, Shortcut("p")),
      (.changePasswordManager, Shortcut("p", .option)),
      // Shelves: ⌘D stays Done; ⌘S goes to the page first (a site that saves on ⌘S keeps it).
      (.savePage, Shortcut("b")),
      (.saveSidePage, Shortcut("b", .shift)),
      // Beside them, as ⌥E shows its panel.
      (.showShelves, Shortcut("b", .option)),
      (.savePage, Shortcut("s", .command, layerBehind: true)),
      (.saveSidePage, Shortcut("s", [.command, .shift], layerBehind: true)),
      (.toggleAssistant, Shortcut("a")),
      (.toggleRecordingForAssistant, Shortcut("a", .option)),
      (.printPage, Shortcut("p", .command)),

      (.goForward, Shortcut("]")),
      (.goBack, Shortcut("[")),
      (.goForwardInSideView, Shortcut("]", .shift)),
      (.goBackInSideView, Shortcut("[", .shift)),
      (.nextLastAccessedPage, Shortcut("]", .option)),
      (.previousLastAccessedPage, Shortcut("[", .option)),
      (.findText, Shortcut("f", .command)),
      (.reloadPage, Shortcut("r", .command)),
      (.forceReloadPage, Shortcut("r", [.command, .option])),
      (.zoomIn, Shortcut("=", .command)),
      (.zoomOut, Shortcut("-", .command)),
      (.zoomTextIn, Shortcut("=", [.command, .option])),
      (.zoomTextOut, Shortcut("-", [.command, .option])),
      (.zoomReset, Shortcut("0", .command)),
    ]
    for index in 0..<9 {
      pairs.append((.goToWorkspace(index), Shortcut(Character("\(index + 1)"), .command)))
    }
    pairs += [
      (.doneMainPage, Shortcut("d")),
      (.doneSidePage, Shortcut("d", .shift)),
      (.doneMainSubPages, Shortcut("d", .option)),
      (.doneSideSubPages, Shortcut("d", [.option, .shift])),
      (.moveMainPage, Shortcut("m")),
      (.moveSidePage, Shortcut("m", .shift)),
      (.sendToSideView, Shortcut(.rightArrow, .shift)),
      (.sendToMainView, Shortcut(.leftArrow, .shift)),
      (.summarizeMainPage, Shortcut("s")),
      (.summarizeSidePage, Shortcut("s", .shift)),
      (.copyLinkMainPage, Shortcut("l")),
      (.copyLinkSidePage, Shortcut("l", .shift)),
      (.editMainPageLink, Shortcut("l", .option)),
      (.editSidePageLink, Shortcut("l", [.option, .shift])),
      (.nextPage, Shortcut(.downArrow)),
      (.nextPage, Shortcut("j")),
      (.previousPage, Shortcut(.upArrow)),
      (.previousPage, Shortcut("k")),
      (.nextPageInSideView, Shortcut(.downArrow, .shift)),
      (.nextPageInSideView, Shortcut("j", .shift)),
      (.previousPageInSideView, Shortcut(.upArrow, .shift)),
      (.previousPageInSideView, Shortcut("k", .shift)),
      (.moveMainPageDown, Shortcut("j", .option)),
      (.moveMainPageUp, Shortcut("k", .option)),
      (.moveSidePageDown, Shortcut("j", [.shift, .option])),
      (.moveSidePageUp, Shortcut("k", [.shift, .option])),
      (.selectMainPage, Shortcut("x")),
      (.selectSidePage, Shortcut("x", .shift)),
      (.removeSubpage, Shortcut(.leftArrow, .option)),
      (.makeSubpage, Shortcut(.rightArrow, .option)),
      (.removeSideSubpage, Shortcut(.leftArrow, [.shift, .option])),
      (.makeSideSubpage, Shortcut(.rightArrow, [.shift, .option])),
      (.goBackToMainPinnedUrl, Shortcut("r", .control)),
      (.goBackToSidePinnedUrl, Shortcut("r", [.shift, .control])),
      (.mutePages, Shortcut("m", .control)),

      (.togglePipInMainPage, Shortcut("o")),
      (.togglePipInSidePage, Shortcut("o", .shift)),

      (.createWorkspace, Shortcut("w")),
      (.goToQuick, Shortcut("q")),
      (.editWorkspaceTitle, Shortcut("w", .option)),
      // ⇧W makes an incognito workspace: it is the shortcut shown. ⌃W still works.
      (.createPrivateWorkspace, Shortcut("w", .shift)),
      (.createPrivateWorkspace, Shortcut("w", .control)),
      (.previousWorkspace, Shortcut(.upArrow, .command)),
      (.nextWorkspace, Shortcut(.downArrow, .command)),
      (.moveWorkspaceUp, Shortcut(.upArrow, [.command, .option])),
      (.moveWorkspaceDown, Shortcut(.downArrow, [.command, .option])),
      // The Workspaces sheet, on Chrome's "Search tabs" keys (every open page, with a search).
      (.showAllWorkspaces, Shortcut("a", [.command, .shift])),
      (.accountPreferences, Shortcut(",", .command)),
      (.toggleMainPagePopOut, Shortcut("o", .option)),
      (.toggleSidePagePopOut, Shortcut("o", [.option, .shift])),

      (.windowFullscreen, Shortcut("f", [.command, .control])),
      // ⌘N is New Window, as in Classic. ⇧⌘N stays an incognito workspace.
      (.newWindow, Shortcut("n", .command)),
      // Lazy Search inside Dew, and the same keys from any other app: `QuickSearchHotKey`.
      (.searchFromAnyApp, Shortcut("n", [.command, .option])),
      (.closeWindow, Shortcut("w", [.command, .shift])),

      (.doneMainPage, Shortcut("d", .command)),
      (.doneSidePage, Shortcut("d", [.command, .shift])),
      (.closePeek, Shortcut("w", .command)),
      (.keepPopupAsPage, Shortcut(.rightArrow, .option)),
      (.keepPopupAsPage, Shortcut(">", .shift, layerBehind: true)),
    ]
    // ⌥1–⌥9: the current workspace's favorites, in tile order (`favoriteDigitKeys`). Last, so they give way to any other
    // command on those keys (⌥[ / ⌥], which the German and Nordic layout tables turn into ⌥5 / ⌥6; `yielding`).
    for index in 0..<favoriteDigitKeys {
      pairs.append((.goToFavorite(index), Shortcut(Character("\(index + 1)"), .option)))
    }
    return pairs
  }()

  /// The Classic style's default mapping in dispatch-priority order: Chrome's baseline + Dew's own features,
  /// zero clashes, no Reminders shortcuts. Chrome's shortcuts get Chrome's order against the page (`chromeOrdered`).
  public static let classicStylePairs: [(CommandID, Shortcut)] = {
    var pairs: [(CommandID, Shortcut)] = [
      (.showInspectorMain, Shortcut("i", [.command, .option])),
      (.showConsoleMain, Shortcut("j", [.command, .option])),

      (.lazySearch, Shortcut(.space)),
      (.lazySearchInSide, Shortcut(.space, .shift)),
      (.lazySearch, Shortcut("/")),
      (.lazySearchInSide, Shortcut("/", .shift)),
      (.editMainPageLink, Shortcut(.space, .option)),
      (.editSidePageLink, Shortcut(.space, [.option, .shift])),

      (.lazySearchCommands, commandLineKey),
      // The quick search over the page you're on (`quickSearchKey`): no order of its own, so "When shortcuts clash"
      // decides who gets it, as for Dew's other keys. Chrome's ⇧⌘T reopens a closed page here.
      (.lazySearch, Shortcut("j", .command)),
      (.pasteLinkAsNewPage, Shortcut("v", [.command, .option])),
      (.lazySearchHistory, Shortcut("y", .command)),
      // Sidebar & universal split-view toggle (frees ⌘← / ⌘→ for Chrome Back / Forward).
      (.toggleLeftPanel, Shortcut("s", .command)),
      (.toggleRightPanel, Shortcut("\\", .command)),
      (.toggleFocus, Shortcut(";", .command)),
      (.toggleCheatSheet, Shortcut("/", .command)),
      (.toggleCheatSheet, Shortcut("c")),
      (.favoriteExtensionsLauncher, Shortcut("e", [.command, .option])),
      (.favoriteExtensionsLauncher, Shortcut("e")),
      (.toggleExtensionsManager, Shortcut("e", .option)),
      (.focusMode, Shortcut("f", [.command, .shift])),
      (.focusMode, Shortcut("f")),
      (.undoLastAction, Shortcut("z")),
      (.undoLastAction, Shortcut("z", .command, layerBehind: true)),
      (.openPasswordManager, Shortcut("p", [.command, .option])),
      (.openPasswordManager, Shortcut("p")),
      (.changePasswordManager, Shortcut("p", .option)),
      // Shelves: ⌘D replaces the old Done-closes-page trap (Chrome Bookmark); ⇧⌘B / ⌥B show Shelves.
      (.savePage, Shortcut("d", .command, layerBehind: true)),
      (.savePage, Shortcut("b")),
      (.saveSidePage, Shortcut("b", .shift)),
      (.showShelves, Shortcut("b", [.command, .shift])),
      (.showShelves, Shortcut("b", .option)),
      (.toggleAssistant, Shortcut("a", [.command, .option])),
      (.toggleAssistant, Shortcut("a")),
      (.toggleRecordingForAssistant, Shortcut("a", .option)),
      (.summarizeMainPage, Shortcut("s", [.command, .option])),
      (.summarizeMainPage, Shortcut("s")),
      (.summarizeSidePage, Shortcut("s", .shift)),
      (.toggleDownloadsManager, Shortcut("j", [.command, .shift])),
      (.printPage, Shortcut("p", .command)),

      (.goForward, Shortcut("]")),
      (.goBack, Shortcut("[")),
      (.goForwardInSideView, Shortcut("]", .shift)),
      (.goBackInSideView, Shortcut("[", .shift)),
      (.nextLastAccessedPage, Shortcut("]", .option)),
      (.previousLastAccessedPage, Shortcut("[", .option)),
      (.findText, Shortcut("f", .command)),
      (.reloadPage, Shortcut("r", .command)),
      (.forceReloadPage, Shortcut("r", [.command, .shift])),
      (.zoomIn, Shortcut("=", .command)),
      (.zoomOut, Shortcut("-", .command)),
      (.zoomTextIn, Shortcut("=", [.command, .option])),
      (.zoomTextOut, Shortcut("-", [.command, .option])),
      (.zoomReset, Shortcut("0", .command)),
    ]
    // ⌘1–⌘9 jump to pages 1–8 and the last page (as in Chrome); ⌃1–⌃9 jump to Workspaces 1–9.
    for index in 0..<9 {
      pairs.append((.goToPage(index), Shortcut(Character("\(index + 1)"), .command)))
    }
    for index in 0..<9 {
      pairs.append((.goToWorkspace(index), Shortcut(Character("\(index + 1)"), .control)))
    }
    pairs += [
      (.doneMainPage, Shortcut("d")),
      (.doneSidePage, Shortcut("d", .shift)),
      (.doneMainSubPages, Shortcut("d", .option)),
      (.doneSideSubPages, Shortcut("d", [.option, .shift])),
      (.moveMainPage, Shortcut("m", [.command, .shift])),
      (.moveMainPage, Shortcut("m")),
      (.moveSidePage, Shortcut("m", .shift)),
      (.duplicateMainPage, Shortcut("d", [.command, .shift])),
      (.togglePinPage, Shortcut("l", [.command, .option])),
      (.newFolder, Shortcut("g", [.command, .option])),
      (.sendToSideView, Shortcut(.rightArrow, [.control, .shift])),
      (.sendToSideView, Shortcut(.rightArrow, .shift)),
      (.sendToMainView, Shortcut(.leftArrow, [.control, .shift])),
      (.sendToMainView, Shortcut(.leftArrow, .shift)),
      (.copyLinkMainPage, Shortcut("c", [.command, .shift])),
      (.copyLinkMainPage, Shortcut("l")),
      (.copyLinkSidePage, Shortcut("l", .shift)),
      (.editMainPageLink, Shortcut("l", .option)),
      (.editSidePageLink, Shortcut("l", [.option, .shift])),
      (.nextPage, Shortcut(.downArrow)),
      (.nextPage, Shortcut("j")),
      (.previousPage, Shortcut(.upArrow)),
      (.previousPage, Shortcut("k")),
      (.nextPageInSideView, Shortcut(.downArrow, .shift)),
      (.nextPageInSideView, Shortcut("j", .shift)),
      (.previousPageInSideView, Shortcut(.upArrow, .shift)),
      (.previousPageInSideView, Shortcut("k", .shift)),
      (.moveMainPageDown, Shortcut("j", .option)),
      (.moveMainPageUp, Shortcut("k", .option)),
      (.moveSidePageDown, Shortcut("j", [.shift, .option])),
      (.moveSidePageUp, Shortcut("k", [.shift, .option])),
      (.selectMainPage, Shortcut("x")),
      (.selectSidePage, Shortcut("x", .shift)),
      (.removeSubpage, Shortcut(.leftArrow, .option)),
      (.removeSubpage, Shortcut("<", .shift, layerBehind: true)),
      (.makeSubpage, Shortcut(.rightArrow, .option)),
      (.makeSubpage, Shortcut(">", .shift, layerBehind: true)),
      (.removeSideSubpage, Shortcut(.leftArrow, [.shift, .option])),
      (.makeSideSubpage, Shortcut(.rightArrow, [.shift, .option])),
      (.goBackToMainPinnedUrl, Shortcut("r", .control)),
      (.goBackToSidePinnedUrl, Shortcut("r", [.shift, .control])),
      (.mutePages, Shortcut("m", .control)),

      (.togglePipInMainPage, Shortcut("o", [.command, .option])),
      (.togglePipInMainPage, Shortcut("o")),
      (.togglePipInSidePage, Shortcut("o", .shift)),

      // Side page paired directly with ⌘T New page.
      (.newPageInSide, Shortcut("t", [.command, .option])),

      // Windows (as in Chrome), Search from anywhere (⌥⌘N), Workspaces (⌃ family).
      (.newWindow, Shortcut("n", .command)),
      (.newPrivateWindow, Shortcut("n", [.command, .shift])),
      (.searchFromAnyApp, Shortcut("n", [.command, .option])),
      (.closeWindow, Shortcut("w", [.command, .shift])),
      (.createWorkspace, Shortcut("n", [.command, .control])),
      (.createWorkspace, Shortcut("w")),
      (.createPrivateWorkspace, Shortcut("n", [.command, .control, .shift])),
      (.createPrivateWorkspace, Shortcut("w", .shift)),
      (.createPrivateWorkspace, Shortcut("w", .control)),
      (.goToQuick, Shortcut("q", .control)),
      (.goToQuick, Shortcut("q")),
      (.editWorkspaceTitle, Shortcut("w", .option)),
      (.previousWorkspace, Shortcut(.upArrow, [.command, .control])),
      (.nextWorkspace, Shortcut(.downArrow, [.command, .control])),
      (.moveWorkspaceUp, Shortcut(.upArrow, [.command, .control, .option])),
      (.moveWorkspaceDown, Shortcut(.downArrow, [.command, .control, .option])),
      (.showAllWorkspaces, Shortcut("a", [.command, .shift])),
      (.accountPreferences, Shortcut(",", .command)),
      (.toggleMainPagePopOut, Shortcut("o", .option)),
      (.toggleSidePagePopOut, Shortcut("o", [.option, .shift])),
      (.windowFullscreen, Shortcut("f", [.command, .control])),

      // Peek-only shortcuts (`popupOnly`, editable in Settings › Shortcuts).
      (.closePeek, Shortcut("w", .command)),
      (.keepPopupAsPage, Shortcut(.rightArrow, .option)),
      (.keepPopupAsPage, Shortcut(">", .shift, layerBehind: true)),
      (.keepPopupAsPage, Shortcut("o", .command)),
    ]
    for index in 0..<favoriteDigitKeys {
      pairs.append((.goToFavorite(index), Shortcut(Character("\(index + 1)"), .option)))
    }
    return pairs
  }()

  /// The favorites ⌥ and a digit opens by default (⌥1–⌥9): one digit a place, so places past the ninth (with more
  /// "Favorite rows") have Go to favorite but no default key.
  public static let favoriteDigitKeys = 9

  /// Commands whose default shortcuts give way to every other command's (dispatch is first match): kept at the end of a
  /// mapping unless remapped (`ShortcutStore.rebuild`).
  /// The favorites' ⌥ + digit keys (`favoriteDigitKeys`): Go to favorite past the ninth has no default key to give way.
  public static let yielding: [CommandID] = (0..<favoriteDigitKeys).map(CommandID.goToFavorite)

  /// `mapping` with the `yielding` commands (not in `except`) moved to its end, in their order.
  static func yieldingLast(_ mapping: ShortcutMapping, except: Set<CommandID> = []) -> ShortcutMapping {
    var mapping = mapping
    for id in yielding where !except.contains(id) {
      guard let shortcuts = mapping[id] else { continue }
      mapping.remove(id)
      mapping.set(shortcuts, for: id)
    }
    return mapping
  }

  public static let underlying = ShortcutMapping(underlyingPairs)

  /// Chrome's shortcuts (macOS) on the Dew commands that do the same job, with the order Chrome gives each against
  /// the page. Classic mode (Modern keeps its own order, but `modernReserved`). ⌘Q, also reserved, is the pipeline's
  /// own step.
  public static let chrome: [ChromeShortcut] = [
    .init(shortcut: Shortcut("t", .command), command: .newPage, priority: .reserved),
    .init(shortcut: Shortcut("n", .command), command: .newWindow, priority: .reserved),
    .init(shortcut: Shortcut("n", [.command, .shift]), command: .newPrivateWindow, priority: .reserved),
    .init(shortcut: Shortcut("w", .command), command: .doneActivePage, priority: .reserved),
    .init(shortcut: Shortcut("w", [.command, .shift]), command: .closeWindow, priority: .reserved),
    .init(shortcut: Shortcut("t", [.command, .shift]), command: .reopenClosedPage, priority: .reserved),
    .init(shortcut: Shortcut(.tab, .control), command: .recentPageNext, priority: .reserved),
    .init(shortcut: Shortcut("]", [.command, .shift]), command: .nextPageInActive, priority: .reserved),
    .init(shortcut: Shortcut(.rightArrow, [.command, .option]), command: .nextPageInActive, priority: .reserved),
    .init(shortcut: Shortcut(.pageDown, .control), command: .nextPageInActive, priority: .reserved),
    .init(shortcut: Shortcut(.tab, [.control, .shift]), command: .recentPagePrevious, priority: .reserved),
    .init(shortcut: Shortcut("[", [.command, .shift]), command: .previousPageInActive, priority: .reserved),
    .init(shortcut: Shortcut(.leftArrow, [.command, .option]), command: .previousPageInActive, priority: .reserved),
    .init(shortcut: Shortcut(.pageUp, .control), command: .previousPageInActive, priority: .reserved),

    .init(shortcut: Shortcut("l", .command), command: .editActivePageLink, priority: .pageFirst),
    .init(shortcut: Shortcut("[", .command), command: .goBackInActive, priority: .pageFirst),
    .init(shortcut: Shortcut("]", .command), command: .goForwardInActive, priority: .pageFirst),
    .init(shortcut: Shortcut(.leftArrow, .command), command: .goBackInActive, priority: .pageFirst),
    .init(shortcut: Shortcut(.rightArrow, .command), command: .goForwardInActive, priority: .pageFirst),
    .init(shortcut: Shortcut("r", .command), command: .reloadPage, priority: .pageFirst),
    .init(shortcut: Shortcut("r", [.command, .shift]), command: .forceReloadPage, priority: .pageFirst),
    .init(shortcut: Shortcut("f", .command), command: .findText, priority: .pageFirst),
    .init(shortcut: Shortcut("p", .command), command: .printPage, priority: .pageFirst),
    .init(shortcut: Shortcut("=", .command), command: .zoomIn, priority: .pageFirst),
    .init(shortcut: Shortcut("-", .command), command: .zoomOut, priority: .pageFirst),
    .init(shortcut: Shortcut("0", .command), command: .zoomReset, priority: .pageFirst),
    .init(shortcut: Shortcut("y", .command), command: .lazySearchHistory, priority: .pageFirst),
    .init(shortcut: Shortcut("j", [.command, .shift]), command: .toggleDownloadsManager, priority: .pageFirst),
    .init(shortcut: Shortcut("d", .command), command: .savePage, priority: .pageFirst),
    .init(shortcut: Shortcut(",", .command), command: .accountPreferences, priority: .pageFirst),
    .init(shortcut: Shortcut("1", .command), command: .goToPage(0), priority: .pageFirst),
    .init(shortcut: Shortcut("2", .command), command: .goToPage(1), priority: .pageFirst),
    .init(shortcut: Shortcut("3", .command), command: .goToPage(2), priority: .pageFirst),
    .init(shortcut: Shortcut("4", .command), command: .goToPage(3), priority: .pageFirst),
    .init(shortcut: Shortcut("5", .command), command: .goToPage(4), priority: .pageFirst),
    .init(shortcut: Shortcut("6", .command), command: .goToPage(5), priority: .pageFirst),
    .init(shortcut: Shortcut("7", .command), command: .goToPage(6), priority: .pageFirst),
    .init(shortcut: Shortcut("8", .command), command: .goToPage(7), priority: .pageFirst),
    .init(shortcut: Shortcut("9", .command), command: .goToPage(8), priority: .pageFirst),
  ]

  /// Whether `shortcut` is one of the browser's own on `command` (`classic` or `chrome`): what Classic's hints
  /// prefer (`ShortcutStore.displayShortcut`).
  public static func isBrowserShortcut(_ shortcut: Shortcut, for command: CommandID) -> Bool {
    chrome.contains { $0.command == command && $0.shortcut == shortcut }
      || classic.contains { $0.command == command && $0.shortcut == shortcut }
  }

  /// Main-page commands and the active-page commands that hold the browser's shortcut for the same job (the main page
  /// is the active one unless the side is): Classic's hints for Go back show ⌘[, Done ⌘W, Edit link ⌘L.
  public static let activePageTwins: [CommandID: CommandID] = [
    .goBack: .goBackInActive, .goForward: .goForwardInActive, .doneMainPage: .doneActivePage,
    .editMainPageLink: .editActivePageLink, .nextPage: .nextPageInActive, .previousPage: .previousPageInActive,
  ]

  /// Chrome drops the key repeats of a held new tab / window / incognito window shortcut.
  public static let chromeUnrepeated: Set<CommandID> = [.newPage, .newWindow, .newPrivateWindow, .createWorkspace, .createPrivateWorkspace]

  /// `mapping` with Chrome's order on its shortcuts (`chrome`): reserved ones run before the page, the others after it
  /// (layer-behind). A remap keeps it on the default shortcuts it keeps (`ShortcutStore.rebuild`).
  static func chromeOrdered(_ mapping: ShortcutMapping) -> ShortcutMapping {
    var ordered = mapping
    for entry in mapping.entries {
      let shortcuts = entry.shortcuts.map { shortcut -> Shortcut in
        guard let match = Self.chrome.first(where: { $0.command == entry.id && $0.shortcut == shortcut }) else { return shortcut }
        var flagged = shortcut
        flagged.reserved = match.priority == .reserved
        flagged.layerBehind = match.priority == .pageFirst
        return flagged
      }
      ordered.set(shortcuts, for: entry.id)
    }
    return ordered
  }

  /// Of the classic aliases Modern has, these run before the page: ⌘T for immediate typing, the recent-page switcher
  /// (the page must not take Tab while Control is held), and ⇧⌘T, ⇧⌘] and ⇧⌘[ as Chrome and Classic reserve them.
  public static let modernReserved: [(shortcut: Shortcut, command: CommandID)] = [(Shortcut("t", .command), .newPage),
    (Shortcut(.tab, .control), .recentPageNext), (Shortcut(.tab, [.control, .shift]), .recentPagePrevious),
    (Shortcut("t", [.command, .shift]), .reopenClosedPage), (Shortcut("]", [.command, .shift]), .nextPageInActive),
    (Shortcut("[", [.command, .shift]), .previousPageInActive)]

  /// Modern: underlying + the classic aliases, as layer-behind shortcuts (but `modernReserved`).
  public static let modern: ShortcutMapping = {
    var mapping = underlying
    for classic in DefaultShortcuts.classic {
      var shortcut = classic.shortcut
      if modernReserved.contains(where: { $0.command == classic.command && $0.shortcut == shortcut }) {
        shortcut.reserved = true
      } else {
        shortcut.layerBehind = true
      }
      mapping.append(shortcut, for: classic.command)
    }
    return mapping
  }()

  /// The quick search's ⌘ key in both styles (Space and / are its others), ordered against the page by "When shortcuts
  /// clash": ⇧⌘T reopens a closed page in Classic, as in Chrome.
  public static let quickSearchKey = Shortcut("j", .command)

  /// Classic: `classicStylePairs` + Chrome's shortcuts in Chrome's order (`chromeOrdered`).
  public static let classicStyle: ShortcutMapping = {
    var mapping = ShortcutMapping(classicStylePairs)
    for chrome in DefaultShortcuts.chrome where !(mapping[chrome.command] ?? []).contains(chrome.shortcut) {
      mapping.append(chrome.shortcut, for: chrome.command)
    }
    return chromeOrdered(mapping)
  }()

  /// Command line's key in both styles. Sites use ⌘K for their own command palettes, and many open it without canceling
  /// the key (react-hotkeys-hook's default): Chromium then hands it back as unhandled, and Dew ran Command line over the
  /// site's palette after the page (`KeyEventPipeline.secondPassMatch`), also under "Always the website". Chrome has no
  /// ⌘K on the Mac, so the palette works there. Under "Always the website" Command line is on ⇧⌘K instead
  /// (`commandLineKeyWebsiteFirst`), so ⌘K is the page's alone.
  public static let commandLineKey = Shortcut("k", .command)
  public static let commandLineKeyWebsiteFirst = Shortcut("k", [.command, .shift])

  /// The style's defaults. `websiteFirst` ("When shortcuts clash: Always the website", `CommandSettings.websiteFirst`):
  /// Command line's ⌘K moves to ⇧⌘K.
  public static func defaults(for mode: ShortcutMappingMode, websiteFirst: Bool = false) -> ShortcutMapping {
    var mapping = yieldingLast(mode == .modern ? modern : classicStyle)
    if websiteFirst, let keys = mapping[.lazySearchCommands] {
      mapping.set(keys.map { key in
        guard Shortcut(key.key, key.modifiers) == commandLineKey else { return key }
        var moved = commandLineKeyWebsiteFirst
        moved.reserved = key.reserved
        moved.layerBehind = key.layerBehind
        return moved
      }, for: .lazySearchCommands)
    }
    return mapping
  }

  /// Popup modal: commands borrowing other commands' shortcuts. Peek's own editable keys (`closePeek`,
  /// `keepPopupAsPage`) live directly in `standardMapping` (`popupOnlyOrder`).
  public static let popupBorrowing: [(CommandID, CommandID)] = [
    (.closePopup, .doneMainPage),
    (.sendPopupToSideView, .sendToSideView),
    (.sendPopupToMiniWindow, .toggleMainPagePopOut),
    (.findInPeek, .findText),
    (.zoomResetInPeek, .zoomReset),
    (.copyLinkInPeek, .copyLinkMainPage),
    (.fitPageWidth, .fitPageWidth),
    // DevTools for the Peek's page (⌥⌘I, ⌥⌘J), as Chrome's for the page in front.
    (.showInspectorMain, .showInspectorMain),
    (.showConsoleMain, .showConsoleMain),
  ]

  /// Peek-only commands whose shortcuts live in `popupMapping` (editable in Settings › Shortcuts, never matched in the
  /// main window and never conflicting with `appMapping` commands like `doneActivePage`).
  public static let popupOnlyOrder: [CommandID] = [.closePeek, .keepPopupAsPage]
  public static let popupOnly: Set<CommandID> = Set(popupOnlyOrder)

  /// The app's commands whose keys also work over a Peek (`ShortcutStore.peekMapping`): the ones that leave the page or
  /// open something new (a New Page, another page, a workspace, a window), or act on the window or the app. None acts on
  /// "the page": under a Peek that's the page hidden behind it, so their keys stay the Peek's page's, as before. Left
  /// out on purpose: Undo (⌘Z stays the field's), Mute, Focus, a side page (it would open beside the Peek's page), the
  /// extensions' launcher and the password manager (they act on the page under the Peek). Only their keys with a
  /// modifier other than ⇧: single keys keep reaching the Peek's page.
  public static let overPeekCommands: Set<CommandID> = {
    var ids: Set<CommandID> = [
      .newPage, .pasteLinkAsNewPage, .reopenClosedPage,
      .recentPageNext, .recentPagePrevious, .nextPageInActive, .previousPageInActive, .nextPage, .previousPage,
      .nextLastAccessedPage, .previousLastAccessedPage,
      .goToQuick, .previousWorkspace, .nextWorkspace, .createWorkspace, .createPrivateWorkspace, .showAllWorkspaces,
      .newWindow, .newPrivateWindow, .closeWindow, .windowFullscreen,
      .accountPreferences, .toggleLeftPanel, .toggleDownloadsManager, .toggleExtensionsManager, .toggleCheatSheet,
      .lazySearch, .lazySearchCommands, .lazySearchHistory, .searchFromAnyApp, .showShelves,
      // Print prints what's in front: the Peek (`AppState.printTarget`).
      .printPage,
    ]
    ids.formUnion((0..<9).map(CommandID.goToPage))
    ids.formUnion((0..<9).map(CommandID.goToWorkspace))
    ids.formUnion((0..<BrowserLibrary.favoriteCeiling).map(CommandID.goToFavorite))
    return ids
  }()

  /// Commands whose default keys came after people had remapped theirs: a key the person added to
  /// another command takes the place of theirs (`ShortcutStore.rebuild`) instead of a conflict. Modern's New Window
  /// took ⌘N, which only New Workspace's classic alias had held: a key someone put there keeps it.
  public static func givingWayToRemaps(_ mode: ShortcutMappingMode) -> [CommandID] {
    mode == .modern ? [.savePage, .saveSidePage, .showShelves, .newWindow] : [.savePage, .saveSidePage, .showShelves]
  }

  /// Single default keys that came after people had remapped theirs, on commands whose other keys were already there: the
  /// key gives way as `givingWayToRemaps`' do (to the same key the person added to another command), the command's other
  /// keys stay, and keys put on the command itself still take others' places. The quick search's ⌘J in both styles;
  /// Modern's ⇧⌘T, ⇧⌘] and ⇧⌘[, which were its teaching alert's, behind the person's keys.
  public static func keysGivingWayToRemaps(_ mode: ShortcutMappingMode) -> [(command: CommandID, shortcut: Shortcut)] {
    let quickSearch: [(command: CommandID, shortcut: Shortcut)] = [(.lazySearch, quickSearchKey)]
    guard mode == .modern else { return quickSearch }
    return quickSearch + [(.reopenClosedPage, Shortcut("t", [.command, .shift])), (.nextPageInActive, Shortcut("]", [.command, .shift])),
                          (.previousPageInActive, Shortcut("[", [.command, .shift]))]
  }

  /// Mini-window (pop-out) subset of the standard mapping, plus the browser-classic aliases of its page commands
  /// (⌘W done, ⌘[ / ⌘] back / forward act on the active page, the mini-window's).
  public static let miniWindowCommands: Set<CommandID> = [
    .doneMainPage, .toggleMainPagePopOut, .toggleSidePagePopOut, .reloadPage, .findText, .copyLinkMainPage, .favoriteExtensionsLauncher, .openPasswordManager,
    .savePage, .printPage, .goForward, .goBack, .forceReloadPage, .zoomIn, .zoomOut, .zoomTextIn, .zoomTextOut, .zoomReset, .fitPageWidth,
    .goBackToMainPinnedUrl, .mutePages, .accountPreferences,
    .doneActivePage, .goBackInActive, .goForwardInActive,
    // A new browser window (or private window) from a mini-window too, and Search from anywhere's bar over it.
    .newWindow, .newPrivateWindow, .searchFromAnyApp,
    // Its address is edited there (⌥Space, ⌘L) and M opens its workspace list.
    .editMainPageLink, .editActivePageLink, .moveMainPage,
    // Picture in Picture of its page: a favorite popped out plays its video there.
    .togglePipInMainPage,
    // Close Window (⇧⌘W) closes the mini-window, as its close light does (`AppState.closeWindow`): the key did nothing
    // there, and the menu's Close Window closed the browser window behind it.
    .closeWindow,
    // DevTools for its page, docked in the mini-window or a window of its own.
    .showInspectorMain, .showConsoleMain,
  ]
}
