import Foundation

extension Commands {
  static var customization: [CommandDefinition] {
    [
      CommandDefinition(.pinMainPage, row: { env in
        let tab = env.context.primaryTab
        // Nothing is pinned in Quick; a page that can't be pinned (a New Page, `PinnedSection.canPin`) grays it out.
        let inQuick = env.context.currentWorkspace?.isQuick == true
        return CommandRow(title: "Pin page", subtitle: inQuick ? quickRefusal : tab?.commandSubtitle, icon: .symbol("dew.pin.fill"),
                          disabled: tab == nil || tab?.isPinned == true || tab?.canPin == false || inQuick,
                          category: .customization, keywords: "pin pinned unpin tab lock unlock locked", priority: .medium)
      }) { inv in
        inv.withSelectionTarget(.primaryTab) { target in
          switch target {
          case .selection(let ids): inv.context.setTabPinned(ids, pinned: true)
          case .tab(let id): if inv.context.tab(id)?.isPinned == false { inv.context.setTabPinned([id], pinned: true) }
          }
        }
      },

      CommandDefinition(.unpinMainPage, row: { env in
        let tab = env.context.primaryTab
        return CommandRow(title: "Unpin page", subtitle: tab?.commandSubtitle, icon: .symbol("dew.pin.slash.fill"), disabled: tab == nil || tab?.isPinned == false,
                          category: .customization, keywords: "pin pinned unpin tab lock unlock locked", priority: .medium)
      }) { inv in
        inv.withSelectionTarget(.primaryTab) { target in
          switch target {
          case .selection(let ids): inv.context.setTabPinned(ids, pinned: false)
          case .tab(let id): if inv.context.tab(id)?.isPinned == true { inv.context.setTabPinned([id], pinned: false) }
          }
        }
      },

      // The page in focus (a Side Page, a mini-window's), never a selection: each page kept loaded is its own choice,
      // after its own warning.
      CommandDefinition(.toggleKeepPageLoaded, row: { env in
        let tab = env.context.activeTabID.flatMap { env.context.tab($0) }
        let kept = tab?.keepLoaded == true
        return CommandRow(title: kept ? "Allow page to unload" : "Keep page loaded", subtitle: tab?.commandSubtitle,
                          icon: kept ? .symbol("moon.zzz") : .custom(BrowserActions.KeepLoadedCopy.icon), disabled: tab == nil || !(kept || tab?.canKeepLoaded == true),
                          category: .customization, keywords: "keep loaded unload suspend sleep free memory awake", priority: .low)
      }) { inv in
        guard let id = inv.tabID(.activeTab), let tab = inv.context.tab(id) else { return }
        inv.context.setKeepLoaded(id, !tab.keepLoaded)
      },

      CommandDefinition(.renameMainPage, row: { env in
        CommandRow(title: "Rename page", icon: .symbol("highlighter"), disabled: env.context.primaryTabID == nil, category: .customization,
                   keywords: "edit modify tab", priority: .high)
      }) { inv in
        guard let tabID = inv.tabID(.primaryTab) else { return }
        inv.modals.present(.renameTab(tabID: tabID), keyboardShortcut: inv.keyboardShortcut)
      },

      // "Your buttons": the top bar's, the title bar's and the sidebar row's buttons, edited in place.
      CommandDefinition(.editButtons, persistedID: false, row: { _ in
        CommandRow(title: "Customize Buttons", subtitle: "add, remove or move the buttons in the top bar, the title bar and the sidebar",
                   icon: .symbol("slider.horizontal.below.rectangle"), category: .customization,
                   keywords: "edit customize toolbar top bar title bar sidebar button add remove reorder")
      }) { inv in
        inv.context.customizeButtons()
      },

      CommandDefinition(.newFolder, row: { env in
        CommandRow(title: env.context.isSelectMode ? "New folder with selected pages" : "New folder",
                   subtitle: "group pages in the sidebar", icon: .symbol("folder.badge.plus"),
                   disabled: !env.context.canMakeNewFolder, category: .customization,
                   keywords: "folder group organize divider section", priority: .medium)
      }) { inv in
        inv.context.newFolder()
      },

      CommandDefinition(.duplicateMainPage, row: { env in
        CommandRow(title: "Duplicate page", icon: .symbol("doc.on.doc"), disabled: env.context.primaryTabID == nil, category: .customization,
                   keywords: "copy tab", priority: .high)
      }) { inv in
        guard let tabID = inv.tabID(.primaryTab) else { return }
        // Run on a named page (a Side row's button, the Side Page's pill): the copy goes below it in its own section.
        let inSide = inv.target != nil && inv.context.tab(tabID)?.isInSideView == true
        inv.context.duplicateTab(tabID, inSide: inSide, switchToTab: false)
      },

      CommandDefinition(.makeSubpage, row: { env in
        let ctx = env.context
        // Old (always-false) disabled condition kept: `!selectMode && primary == nil && primary?.parent != nil`.
        return CommandRow(title: "Make main subpage", subtitle: pageSubtitle(env, secondary: false), icon: .symbol("chevron.right"),
                          disabled: !ctx.isSelectMode && ctx.primaryTab == nil && ctx.primaryTab?.parentID != nil,
                          category: .customization, keywords: "indent tab page subtab", priority: .low)
      }) { inv in
        inv.withSelectionTarget(.primaryTab) { target in target.tabIDs.forEach(inv.context.makeSubtab) }
      },

      CommandDefinition(.removeSubpage, row: { env in
        let ctx = env.context
        return CommandRow(title: "Remove main subpage", subtitle: pageSubtitle(env, secondary: false), icon: .symbol("chevron.left"),
                          disabled: !ctx.isSelectMode && ctx.primaryTab == nil && ctx.primaryTab?.parentID == nil,
                          category: .customization, keywords: "indent tab page subtab", priority: .low)
      }) { inv in
        inv.withSelectionTarget(.primaryTab) { target in target.tabIDs.forEach(inv.context.removeSubtab) }
      },

      CommandDefinition(.pinSidePage, row: { env in
        let tab = env.context.secondaryTab
        let inQuick = env.context.currentWorkspace?.isQuick == true
        // Side pages can't be pinned (`PinnedSection.canPin`): a pair is pinned through its main page.
        let inSide = tab?.canPin == false
        return CommandRow(title: "Pin side page", subtitle: inQuick ? quickRefusal : inSide ? sideRefusal : tab?.commandSubtitle,
                          icon: .symbol("dew.pin.fill"), disabled: tab == nil || tab?.isPinned == true || inQuick || inSide,
                          shiftOption: true, category: .customization, keywords: "pin pinned unpin tab lock unlock locked", priority: .medium)
      }) { inv in
        inv.withSelectionTarget(.secondaryTab) { target in
          switch target {
          case .selection(let ids): inv.context.setTabPinned(ids, pinned: true)
          case .tab(let id):
            if inv.context.tab(id)?.isPinned == true {
              inv.context.showToast(ToastRequest(title: "Did you mean unpin?", importance: .critical, sentiment: .negative, primary: false))
            } else {
              inv.context.setTabPinned([id], pinned: true)
            }
          }
        }
      },

      CommandDefinition(.unpinSidePage, row: { env in
        let tab = env.context.secondaryTab
        // As Unlock main page: unavailable with no side page, or one that isn't pinned.
        return CommandRow(title: "Unpin side page", subtitle: tab?.commandSubtitle, icon: .symbol("dew.pin.slash.fill"), disabled: tab == nil || tab?.isPinned == false,
                          shiftOption: true, category: .customization, keywords: "pin pinned unpin tab lock unlock locked", priority: .medium)
      }) { inv in
        inv.withSelectionTarget(.secondaryTab) { target in
          switch target {
          case .selection(let ids): inv.context.setTabPinned(ids, pinned: false)
          case .tab(let id):
            if inv.context.tab(id)?.isPinned == true {
              inv.context.setTabPinned([id], pinned: false)
            } else {
              inv.context.showToast(ToastRequest(title: "Did you mean pin?", importance: .critical, sentiment: .negative, primary: false))
            }
          }
        }
      },

      CommandDefinition(.renameSidePage, row: { env in
        CommandRow(title: "Rename side page", icon: .symbol("highlighter"), disabled: env.context.secondaryTabID == nil, category: .customization,
                   keywords: "edit modify tab", priority: .medium)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.modals.present(.renameTab(tabID: tabID), keyboardShortcut: inv.keyboardShortcut)
      },

      CommandDefinition(.duplicateSidePage, row: { env in
        CommandRow(title: "Duplicate side page", icon: .symbol("doc.on.doc"), disabled: env.context.secondaryTabID == nil, shiftOption: true,
                   category: .customization, keywords: "copy tab", priority: .medium)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.context.duplicateTab(tabID, inSide: true, switchToTab: false)
      },

      CommandDefinition(.makeSideSubpage, row: { env in
        let ctx = env.context
        return CommandRow(title: "Make side subpage", subtitle: pageSubtitle(env, secondary: true), icon: .symbol("chevron.right"),
                          disabled: !ctx.isSelectMode && ctx.secondaryTab == nil && ctx.secondaryTab?.parentID != nil,
                          category: .customization, keywords: "indent tab page subtab", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.context.makeSubtab(tabID)
      },

      CommandDefinition(.removeSideSubpage, row: { env in
        let ctx = env.context
        return CommandRow(title: "Remove side subpage", subtitle: pageSubtitle(env, secondary: true), icon: .symbol("chevron.left"),
                          disabled: !ctx.isSelectMode && ctx.secondaryTab == nil && ctx.secondaryTab?.parentID == nil,
                          category: .customization, keywords: "indent tab page subtab", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.context.removeSubtab(tabID)
      },
    ]
  }

  static var webNavigation: [CommandDefinition] {
    [
      CommandDefinition(.findText, layerBehind: true, row: { env in
        CommandRow(title: "Find in page", icon: .symbol("text.viewfinder"), disabled: env.context.primaryTabID == nil, category: .webNavigation,
                   keywords: "search lookup tab", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.activeTab) else { return }
        inv.context.startFind(tabID)
      },

      CommandDefinition(.reloadPage, layerBehind: true, row: { env in
        CommandRow(title: "Reload page", icon: .symbol("arrow.clockwise"), disabled: env.context.primaryTabID == nil, category: .webNavigation,
                   keywords: "refresh tab", priority: .high)
      }) { inv in
        guard let tabID = inv.tabID(.activeTab) else { return }
        inv.context.reload(tabID, ignoringCache: false)
      },

      CommandDefinition(.goBack, fixedRow: {
        CommandRow(title: "Go back in page history", icon: .symbol("arrow.left.to.line.alt"), category: .webNavigation, keywords: "tab", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.miniWindowAndPrimaryTab) else { return }
        inv.context.goBack(tabID)
      },

      CommandDefinition(.goForward, fixedRow: {
        CommandRow(title: "Go forward in page history", icon: .symbol("arrow.right.to.line.alt"), category: .webNavigation, keywords: "tab", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.miniWindowAndPrimaryTab) else { return }
        inv.context.goForward(tabID)
      },

      CommandDefinition(.previousLastAccessedPage, fixedRow: {
        CommandRow(title: "Go to last accessed page", icon: .symbol("arrow.left.to.line.alt"), category: .webNavigation,
                   keywords: "tab last previous visited", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.activeTab) else { return }
        inv.context.goToPreviousLastAccessedTab(from: tabID)
      },

      CommandDefinition(.nextLastAccessedPage, fixedRow: {
        CommandRow(title: "Go to next accessed page", icon: .symbol("arrow.right.to.line.alt"), category: .webNavigation,
                   keywords: "tab next visited", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.activeTab) else { return }
        inv.context.goToNextLastAccessedTab(from: tabID)
      },

      documentationRow(.openLinkAsSubpage, "Open link as subpage", icon: "chevron.right", fixed: Shortcut(fake: "click", .command)),
      documentationRow(.openLinkInSplitScreen, "Open link as side page", icon: "rectangle.split.2x1", shift: true,
                       fixed: Shortcut(fake: "click", .shift)),
      documentationRow(.openLinkInSeparatePage, "Open link in separate page", icon: "doc.on.doc", shift: true,
                       fixed: Shortcut(fake: "click", [.command, .option])),
      // Labels are swapped vs behavior (⌃J scrolls down); kept as is.
      documentationRow(.smoothScrollUp, "Smooth scroll up", icon: "arrow.up.square", keywords: "vertical", fixed: Shortcut("j", .control)),
      documentationRow(.smoothScrollDown, "Smooth scroll down", icon: "arrow.down.square", keywords: "vertical", fixed: Shortcut("k", .control)),
      documentationRow(.smoothScrollLeft, "Smooth scroll left", icon: "arrow.left.square", keywords: "horizontal", fixed: Shortcut("h", .control)),
      documentationRow(.smoothScrollRight, "Smooth scroll right", icon: "arrow.right.square", keywords: "horizontal", fixed: Shortcut("l", .control)),

      CommandDefinition(.printPage, layerBehind: true, row: { env in
        CommandRow(title: "Print page", icon: .symbol("printer.fill"), disabled: env.context.activeTabID == nil, category: .webNavigation,
                   keywords: "tab", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.activeTab) else { return }
        inv.context.printPage(tabID)
      },

      // Rows for the View menu's Zoom In / Zoom Out / Actual Size (with ⌘ + a number-row key always the digit, French
      // PC laptops have no zoom out by key otherwise). Same commands as ⌘= / ⌘- / ⌘0; zoom of the active page.
      // Off while a popup or Peek is open: its mapping has no zoom, and the active page is the one under it.
      CommandDefinition(.zoomIn, row: { env in
        CommandRow(title: "Zoom in", icon: .symbol("plus.magnifyingglass"), disabled: Commands.noPageToZoom(env), category: .webNavigation,
                   keywords: "bigger larger magnify page text small tiny", priority: .low)
      }) { inv in if let id = inv.tabID(.activeTab) { inv.context.zoom(id, .zoomIn) } },

      CommandDefinition(.zoomOut, row: { env in
        CommandRow(title: "Zoom out", icon: .symbol("minus.magnifyingglass"), disabled: Commands.noPageToZoom(env), category: .webNavigation,
                   keywords: "smaller page", priority: .low)
      }) { inv in if let id = inv.tabID(.activeTab) { inv.context.zoom(id, .zoomOut) } },

      CommandDefinition(.zoomReset, row: { env in
        CommandRow(title: "Actual size", icon: .symbol("1.magnifyingglass"), disabled: Commands.pageInFront(env.context) == nil, category: .webNavigation,
                   keywords: "zoom reset 100% default page", priority: .low)
      }) { inv in if let id = Commands.pageInFront(inv) { inv.context.zoom(id, .reset) } },

      CommandDefinition(.fitPageWidth, row: { env in
        let canFit = Commands.pageInFront(env.context).map { env.context.canFitPageWidth($0) } ?? false
        return CommandRow(title: "Fit page width", icon: .symbol("arrow.left.and.right"), disabled: !canFit,
                          category: .webNavigation, keywords: "zoom sideways overflow", priority: .low)
      }) { inv in if let id = Commands.pageInFront(inv) { inv.context.fitPageWidth(id) } },

      CommandDefinition(.goBackInSideView, fixedRow: {
        CommandRow(title: "Go back in side page history", icon: .symbol("arrow.left.to.line.alt"), shiftOption: true, category: .webNavigation,
                   keywords: "tab", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.context.goBack(tabID)
      },

      CommandDefinition(.goForwardInSideView, fixedRow: {
        CommandRow(title: "Go forward in side page history", icon: .symbol("arrow.right.to.line.alt"), shiftOption: true, category: .webNavigation,
                   keywords: "tab", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.context.goForward(tabID)
      },

      documentationRow(.smoothScrollUpInSide, "Smooth scroll up side page", icon: "arrow.up.square", shift: true, keywords: "vertical",
                       fixed: Shortcut("j", [.shift, .control])),
      documentationRow(.smoothScrollDownInSide, "Smooth scroll down side page", icon: "arrow.down.square", shift: true, keywords: "vertical",
                       fixed: Shortcut("k", [.shift, .control])),
      documentationRow(.smoothScrollLeftInSide, "Smooth scroll left side page", icon: "arrow.left.square", shift: true, keywords: "horizontal",
                       fixed: Shortcut("h", [.shift, .control])),
      documentationRow(.smoothScrollRightInSide, "Smooth scroll right side page", icon: "arrow.right.square", shift: true, keywords: "horizontal",
                       fixed: Shortcut("l", [.shift, .control])),
    ]
  }

  /// Disabled "documentation" rows (commands without id).
  static func documentationRow(_ id: CommandID, _ title: String, icon: String, shift: Bool = false, keywords: String? = nil,
                               fixed: Shortcut) -> CommandDefinition {
    CommandDefinition(id, persistedID: false, fixedRow: {
      CommandRow(title: title, icon: .symbol(icon), disabled: true, shiftOption: shift, category: .webNavigation, keywords: keywords,
                 priority: .low, fixedShortcut: fixed)
    }) { _ in }
  }

  static var lazySearch: [CommandDefinition] {
    [
      CommandDefinition(.newPage, fixedRow: {
        CommandRow(title: "New page", subtitle: "open a new page and mentally reset", icon: .symbol("magnifyingglass"), category: .lazySearch,
                   keywords: "new tab go to page", priority: .critical)
      }) { inv in
        inv.env.newPageCommand(inSide: false)
      },

      CommandDefinition(.lazySearch, fixedRow: {
        CommandRow(title: "Lazy Search", subtitle: "search your pages or jump to an existing one", icon: .symbol("magnifyingglass"),
                   category: .lazySearch, keywords: "go to page", priority: .medium)
      }) { inv in
        // Over its own plain bar it closes it; over any other Lazy Search (history, commands, the Side Page's, a page's
        // address) it opens the plain one instead, as its ⌘ key does from the field (`toggleQuickSearch`).
        inv.env.toggleQuickSearch(keyboardShortcut: inv.keyboardShortcut)
      },

      CommandDefinition(.editMainPageLink, row: { env in
        CommandRow(title: "Search in current page", icon: .symbol("magnifyingglass"),
                   disabled: env.context.currentWorkspaceID.map { env.context.tabFlags(inWorkspace: $0).isEmpty } ?? false,
                   category: .lazySearch, keywords: "edit tab change url link", priority: .medium)
      }) { inv in
        // In a mini-window, its own page (the bar shows there).
        guard let tabID = inv.tabID(.miniWindowAndPrimaryTab) else { return }
        inv.env.editTabURL(tabID, keyboardShortcut: inv.keyboardShortcut)
      },

      CommandDefinition(.lazySearchHistory, fixedRow: {
        CommandRow(title: "Search history", icon: .symbol("clock"), category: .lazySearch, priority: .high)
      }) { inv in
        // Over a New Page under Modern: its own search's history mode (`toggleNewPagesOwnSearch`), as for ⌘K, ★ and ⇧Space.
        if inv.env.toggleNewPagesOwnSearch(.mode(.history), keyboardShortcut: inv.keyboardShortcut) { return }
        if inv.env.floatingLazySearchShown {
          inv.modals.dismissCancelled()
        } else {
          inv.modals.present(.lazySearch(LazySearchRequest(filter: .history)), keyboardShortcut: inv.keyboardShortcut)
        }
      },

      CommandDefinition(.lazySearchInSide, fixedRow: {
        CommandRow(title: "Search in a new side page", subtitle: "to multi-task", icon: .symbol("magnifyingglass"), shiftOption: true,
                   category: .lazySearch, keywords: "go to page split screen", priority: .low)
      }) { inv in
        if inv.env.toggleNewPagesOwnSearch(.side, keyboardShortcut: inv.keyboardShortcut) { return }
        if inv.modals.modal == .lazySearch(LazySearchRequest(modifiers: .side)) {
          inv.modals.dismissCancelled()
        } else {
          inv.env.presentLazySearch(inSide: true, keyboardShortcut: inv.keyboardShortcut)
        }
      },

      CommandDefinition(.editSidePageLink, fixedRow: {
        CommandRow(title: "Search in current side page", icon: .symbol("magnifyingglass"), shiftOption: true, category: .lazySearch,
                   keywords: "edit tab change url link", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.env.editTabURL(tabID, keyboardShortcut: inv.keyboardShortcut)
      },

      CommandDefinition(.lazySearchCommands, fixedRow: {
        CommandRow(title: "Command line", subtitle: "search all Dew commands", icon: .symbol("magnifyingglass"), category: .lazySearch,
                   keywords: "palette functions help tools", priority: .critical)
      }) { inv in
        if inv.env.toggleNewPagesOwnSearch(.mode(.command), keyboardShortcut: inv.keyboardShortcut) { return }
        if case .lazySearch(let request) = inv.modals.modal, request.filter == .command {
          inv.modals.dismissCancelled()
        } else {
          inv.modals.present(.lazySearch(LazySearchRequest(filter: .command)), keyboardShortcut: inv.keyboardShortcut)
        }
      },
    ]
  }

  static var navigation: [CommandDefinition] {
    [
      CommandDefinition(.recentPageNext, fixedRow: {
        CommandRow(title: "Next recent page", icon: .symbol("clock"), category: .navigation, priority: .medium)
      }) { inv in inv.env.cycleRecentPages(backwards: false, keyboardShortcut: inv.keyboardShortcut) },
      CommandDefinition(.recentPagePrevious, fixedRow: {
        CommandRow(title: "Previous recent page", icon: .symbol("clock"), category: .navigation, priority: .medium)
      }) { inv in inv.env.cycleRecentPages(backwards: true, keyboardShortcut: inv.keyboardShortcut) },
      CommandDefinition(.previousPage, fixedRow: {
        CommandRow(title: "Go up a page", icon: .symbol("arrow.up.to.line.alt"), category: .navigation, keywords: "navigate tab", priority: .low)
      }) { inv in inv.context.goToPreviousTab(primary: true) },

      CommandDefinition(.nextPage, fixedRow: {
        CommandRow(title: "Go down a page", icon: .symbol("arrow.down.to.line.alt"), category: .navigation, keywords: "navigate tab", priority: .low)
      }) { inv in inv.context.goToNextTab(primary: true) },

      CommandDefinition(.previousWorkspace, fixedRow: {
        CommandRow(title: "Go up a workspace", icon: .symbol("arrow.up.to.line.alt"), category: .navigation, keywords: "change navigate", priority: .high)
      }) { inv in inv.context.goToPreviousWorkspace(opensNewPage: !inv.isAutomated) },

      CommandDefinition(.nextWorkspace, fixedRow: {
        CommandRow(title: "Go down a workspace", icon: .symbol("arrow.down.to.line.alt"), category: .navigation, keywords: "change navigate", priority: .high)
      }) { inv in inv.context.goToNextWorkspace(opensNewPage: !inv.isAutomated) },

      // More windows on one session: another monitor, or side by side.
      CommandDefinition(.newWindow, global: true, fixedRow: {
        CommandRow(title: "New window", subtitle: "your workspaces in another window, side by side or on another screen",
                   icon: .symbol("macwindow.badge.plus"), category: .navigation, keywords: "open second monitor screen display", priority: .medium)
      }) { inv in inv.context.openNewWindow() },

      CommandDefinition(.newPrivateWindow, global: true, fixedRow: {
        CommandRow(title: "New private window", subtitle: "a new window on a private workspace",
                   icon: .symbol("macwindow.badge.plus"), category: .navigation, keywords: "incognito private window", priority: .medium)
      }) { inv in inv.context.openNewPrivateWindow() },

      CommandDefinition(.closeWindow, global: true, fixedRow: {
        CommandRow(title: "Close window", subtitle: "its workspace keeps everything", icon: .symbol("macwindow"),
                   category: .navigation, keywords: "close window", priority: .low)
      }) { inv in inv.context.closeWindow() },

      CommandDefinition(.moveMainPageUp, fixedRow: {
        CommandRow(title: "Move page up", icon: .symbol("arrow.up.to.line.alt"), category: .navigation, keywords: "reorder tab", priority: .low)
      }) { inv in
        inv.withSelectionTarget(.primaryTab) { target in inv.env.moveTabs(target, up: true) }
      },

      CommandDefinition(.moveMainPageDown, fixedRow: {
        CommandRow(title: "Move page down", icon: .symbol("arrow.down.to.line.alt"), category: .navigation, keywords: "reorder tab", priority: .low)
      }) { inv in
        inv.withSelectionTarget(.primaryTab) { target in inv.env.moveTabs(target, up: false) }
      },

      CommandDefinition(.undoLastAction, fixedRow: {
        CommandRow(title: "Undo last action", icon: .symbol("arrow.uturn.backward"), category: .navigation, priority: .high)
      }) { inv in inv.context.undo() },

      // Reopens the page closed last, deliberately not Undo: after a page was marked as done and another moved, Undo
      // takes the move back and the page stays closed. Undo (⌘Z / z) takes back the last action of any kind. ⇧⌘T in
      // both styles, before the page, as in Chrome (`DefaultShortcuts`).
      CommandDefinition(.reopenClosedPage, row: { _ in
        CommandRow(title: "Reopen closed page", icon: .symbol("arrow.uturn.backward.square"), category: .navigation,
                   keywords: "reopen last closed tab restore", priority: .medium)
      }) { inv in inv.context.reopenClosedPage() },

      CommandDefinition(.selectMainPage, row: { env in
        CommandRow(title: "Multi-select pages", icon: .symbol("checklist"), disabled: env.context.primaryTabID == nil, category: .navigation,
                   keywords: "select tabs batch", priority: .medium)
      }) { inv in
        guard let tabID = inv.context.hoveredTabID ?? inv.context.primaryTabID else { return }
        inv.env.toggleSelection(tabID)
      },

      CommandDefinition(.focusMode, row: { env in
        CommandRow(title: "Turn \(env.context.chrome.focusMode ? "off" : "on") Focus Mode", subtitle: "hides all distractions, including the top-bar",
                   icon: .symbol("✨"), newFeature: true, category: .navigation, keywords: "focus fullscreen", priority: .medium)
      }) { inv in inv.env.toggleFocusMode() },

      CommandDefinition(.selectAllPages, fixedRow: {
        CommandRow(title: "Select all in multi-select mode", icon: .symbol("checklist"), category: .navigation, priority: .low,
                   fixedShortcut: Shortcut("a", .command))
      }) { inv in inv.env.selectAllPages() },

      CommandDefinition(.previousPageInSideView, row: { env in
        CommandRow(title: "Go up a side page", icon: .symbol("arrow.up.to.line.alt"), disabled: env.context.secondaryTabID == nil, shiftOption: true,
                   category: .navigation, keywords: "navigate tab", priority: .high)
      }) { inv in inv.context.goToPreviousTab(primary: false) },

      CommandDefinition(.nextPageInSideView, row: { env in
        CommandRow(title: "Go down a side page", icon: .symbol("arrow.down.to.line.alt"), disabled: env.context.secondaryTabID == nil, shiftOption: true,
                   category: .navigation, keywords: "navigate tab", priority: .high)
      }) { inv in inv.context.goToNextTab(primary: false) },

      CommandDefinition(.moveSidePageUp, row: { env in
        CommandRow(title: "Move side page up", icon: .symbol("arrow.up.to.line.alt"), disabled: env.context.secondaryTabID == nil, shiftOption: true,
                   category: .navigation, keywords: "reorder tab", priority: .high)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.context.movePages([tabID], up: true)
      },

      CommandDefinition(.moveSidePageDown, row: { env in
        CommandRow(title: "Move side page down", icon: .symbol("arrow.down.to.line.alt"), disabled: env.context.secondaryTabID == nil, shiftOption: true,
                   category: .navigation, keywords: "reorder tab", priority: .high)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.context.movePages([tabID], up: false)
      },

      CommandDefinition(.selectSidePage, row: { env in
        CommandRow(title: "Multi-select side pages", icon: .symbol("checklist"), disabled: env.context.secondaryTabID == nil, shiftOption: true,
                   category: .navigation, priority: .low)
      }) { inv in
        guard let tabID = inv.context.hoveredTabID ?? inv.context.secondaryTabID else { return }
        inv.env.toggleSelection(tabID)
      },
    ]
  }

  static var splitScreen: [CommandDefinition] {
    [
      CommandDefinition(.toggleRightPanel, global: true, row: { env in
        let showing = env.context.chrome.rightPanelShowing
        // Old quirk kept: the row is disabled while the split screen shows.
        return CommandRow(title: "\(showing ? "Close" : "Open") side page", icon: .symbol("rectangle.split.2x1"), disabled: showing, shiftOption: true,
                          category: .splitScreen, keywords: "hide right panel split screen", priority: .critical)
      }) { inv in inv.context.toggleSplitScreen() },

      CommandDefinition(.toggleLeftPanel, global: true, row: { env in
        // "left panel" where it's on the left, as it always said; "sidebar" elsewhere.
        let onLeft = env.context.sidebarPlacement == .left
        return CommandRow(title: "\(env.context.chrome.leftPanelShowing ? "Close" : "Open") \(onLeft ? "left panel" : "sidebar")",
                          icon: .symbol(env.context.sidebarPlacement.toggleSymbol), shiftOption: true,
                          category: .splitScreen, keywords: "hide left panel sidebar", priority: .critical)
      }) { inv in
        let chrome = inv.context.chrome
        guard chrome.walkthroughComplete else { return }
        if inv.context.toggleSidebarFocusIfNeeded() { return }
        if chrome.isSmallWindow {
          let nextShowing = !chrome.leftPanelShowing
          inv.context.setLeftPanel(showing: nextShowing, floating: chrome.leftPanelFloating)
          if !nextShowing && !chrome.focusMode { inv.env.hints.signal(.sidebarHidden) }
        } else if chrome.leftPanelFloating && !chrome.focusMode {
          inv.context.setLeftPanel(showing: true, floating: false)
        } else {
          let nextShowing = !chrome.leftPanelShowing
          inv.context.setLeftPanel(showing: nextShowing, floating: chrome.leftPanelFloating)
          if !nextShowing && !chrome.focusMode { inv.env.hints.signal(.sidebarHidden) }
        }
      },

      // Settings › General "Sidebar position" from the command bar (every window's).
      CommandDefinition(.sidebarToLeft, persistedID: false, row: { env in
        guard env.context.sidebarPlacement != .left else { return nil }
        return CommandRow(title: "Move sidebar to the left", icon: .symbol("sidebar.left"), category: .splitScreen,
                          keywords: "sidebar position side left panel layout")
      }) { inv in inv.context.sidebarPlacement = .left },

      CommandDefinition(.sidebarToRight, persistedID: false, row: { env in
        guard env.context.sidebarPlacement != .right else { return nil }
        return CommandRow(title: "Move sidebar to the right", icon: .symbol("sidebar.right"), category: .splitScreen,
                          keywords: "sidebar position side right panel layout")
      }) { inv in inv.context.sidebarPlacement = .right },

      CommandDefinition(.sidebarToTop, persistedID: false, row: { env in
        guard env.context.sidebarPlacement != .top else { return nil }
        return CommandRow(title: "Move sidebar to the top", icon: .symbol("rectangle.topthird.inset.filled"), category: .splitScreen,
                          keywords: "sidebar position top tab strip tabs horizontal layout")
      }) { inv in inv.context.sidebarPlacement = .top },

      CommandDefinition(.sidebarToBottom, persistedID: false, row: { env in
        guard env.context.sidebarPlacement != .bottom else { return nil }
        return CommandRow(title: "Move sidebar to the bottom", icon: .symbol("rectangle.bottomthird.inset.filled"), category: .splitScreen,
                          keywords: "sidebar position bottom tab strip tabs horizontal layout")
      }) { inv in inv.context.sidebarPlacement = .bottom },

      CommandDefinition(.sendToSideView, row: { env in
        CommandRow(title: "Send page to side", icon: .symbol("rectangle.split.2x1"), disabled: env.context.primaryTabID == nil,
                   shiftOption: true, category: .splitScreen, keywords: "move tab", priority: .high)
      }) { inv in
        inv.withSelectionTarget(.primaryTab) { target in
          switch target {
          case .selection(let ids):
            // One Undo for the pages sent.
            inv.context.sendPagesAcross(ids, toSide: true)
            inv.context.selectedTabIDs = []
          case .tab(let id):
            inv.context.sendPagesAcross([id], toSide: true)
          }
        }
      },

      CommandDefinition(.sendToMainView, row: { env in
        CommandRow(title: "Send side page to main", icon: .symbol("rectangle.lefthalf.inset.fill.arrow.left"), disabled: env.context.secondaryTabID == nil,
                   shiftOption: true, category: .splitScreen, keywords: "move tab", priority: .high)
      }) { inv in
        let panelShowing = inv.context.chrome.rightPanelShowing
        inv.withSelectionTarget(.secondaryTab) { target in
          switch target {
          case .selection(let ids):
            inv.context.sendPagesAcross(ids, toSide: false)
            inv.context.selectedTabIDs = []
          case .tab(let id):
            guard panelShowing else { return }
            inv.context.sendPagesAcross([id], toSide: false)
          }
        }
      },
    ]
  }

  static var miniWindow: [CommandDefinition] {
    [
      CommandDefinition(.searchFromAnyApp, fixedRow: {
        CommandRow(title: "Search from anywhere", subtitle: "Lazy Search over any app; what you pick opens in a mini-window",
                   icon: .symbol("magnifyingglass"), category: .miniWindow,
                   keywords: "little arc quick search any app anywhere global hotkey mini window", priority: .low)
      }) { inv in
        // Its keys in a browser window: that window's Lazy Search, as Space opens it, and again closes it
        // Over a mini-window, and from its command-bar row, the bar it shows over other apps.
        guard inv.keyboardShortcut, inv.env.poppedOutActiveTab == nil else { return inv.context.showQuickSearch() }
        if inv.env.floatingLazySearchShown {
          inv.modals.dismissCancelled()
        } else if !inv.env.toggleNewPagesOwnSearch(keyboardShortcut: true) {
          inv.env.presentLazySearch(keyboardShortcut: true)
        }
      },

      CommandDefinition(.toggleMainPagePopOut, row: { env in
        // An agent thread's chat stays in the hub (`DewPage.canPopOut`): the row is off, the key does nothing.
        let target = env.context.miniWindowOrPrimaryTabID.flatMap(env.context.tab)
        return CommandRow(title: "Toggle main page in mini-window", icon: .symbol("pip"), disabled: target?.canToggleMiniWindow != true,
                          category: .miniWindow, keywords: "open close mini window mini-window", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.miniWindowAndPrimaryTab), let tab = inv.context.tab(tabID), tab.canToggleMiniWindow else { return }
        inv.context.setPoppedOut(tabID, !tab.isPoppedOut)
      },

      CommandDefinition(.toggleSidePagePopOut, row: { env in
        let target = (env.context.miniWindowTabID ?? env.context.secondaryTabID).flatMap(env.context.tab)
        return CommandRow(title: "Toggle side page in mini-window", icon: .symbol("pip"), disabled: target?.canToggleMiniWindow != true,
                          shiftOption: true, category: .miniWindow, keywords: "open close mini window mini-window", priority: .low)
      }) { inv in
        // In a mini-window, its page goes back (as ⌥O): the same keys twice put a side page back where it was. An agent
        // thread's chat beside the page stays there.
        guard let tabID = inv.tabID(.miniWindowAndSecondaryTab), let tab = inv.context.tab(tabID), tab.canToggleMiniWindow else { return }
        inv.context.setPoppedOut(tabID, !tab.isPoppedOut)
      },

      CommandDefinition(.markMiniWindowAsDone, persistedID: false, row: { env in
        CommandRow(title: "Mark mini-window as done", icon: .symbol("pip"), disabled: env.poppedOutActiveTab == nil, category: .miniWindow,
                   keywords: "mini window mini-window close", priority: .low, fixedShortcut: env.shortcuts.hintShortcut(for: .doneMainPage))
      }) { inv in
        guard let tabID = inv.env.poppedOutActiveTab else { return }
        // As D there, and with the person's own source (as "Mark page as done"): the window closes where its close light
        // sends it, a favorite, a pinned page or a page already open kept where it is.
        inv.env.markDone(.tab(tabID), source: inv.source)
      },

      CommandDefinition(.reloadMiniWindow, persistedID: false, row: { env in
        CommandRow(title: "Reload mini-window", icon: .symbol("pip"), disabled: env.poppedOutActiveTab == nil, category: .miniWindow,
                   keywords: "mini window refresh", priority: .low, fixedShortcut: env.shortcuts.hintShortcut(for: .reloadPage))
      }) { inv in
        guard let tabID = inv.env.poppedOutActiveTab else { return }
        inv.context.reload(tabID, ignoringCache: false)
      },

      CommandDefinition(.copyMiniWindowLink, persistedID: false, row: { env in
        CommandRow(title: "Copy mini-window link", icon: .symbol("pip"), disabled: env.poppedOutActiveTab == nil, category: .miniWindow,
                   keywords: "mini window", priority: .low, fixedShortcut: env.shortcuts.hintShortcut(for: .copyLinkMainPage))
      }) { inv in
        guard let tabID = inv.env.poppedOutActiveTab else { return }
        inv.env.copyLink(tabID)
      },

      CommandDefinition(.findInMiniWindow, persistedID: false, row: { env in
        CommandRow(title: "Find in mini-window", icon: .symbol("pip"), disabled: env.poppedOutActiveTab == nil, category: .miniWindow,
                   keywords: "mini window search lookup", priority: .low, fixedShortcut: env.shortcuts.hintShortcut(for: .findText))
      }) { inv in
        guard let tabID = inv.env.poppedOutActiveTab else { return }
        inv.context.startFind(tabID)
      },
    ]
  }
}

public extension CommandEnvironment {
  /// The active tab when it is shown in a mini-window.
  var poppedOutActiveTab: UUID? {
    guard let id = context.activeTabID, context.tab(id)?.isPoppedOut == true else { return nil }
    return id
  }

  /// ⌘T / "New page": reuse the workspace's fresh new page or create one, then open Lazy Search with `createLastTab`.
  /// ⌘T never takes a New Page away: on a New Page already (its own search up, or a New Page's floating bar) it stays
  /// there, the caret back in its field; Esc is what gives it up. Over any other Lazy Search the bar closes, except from
  /// ⌥⌘N's bar or a mini-window's address bar, which leave the main window alone, as their Esc does.
  func newPageCommand(inSide: Bool) {
    // Still the presentation that opened by itself, a moment ago (not another bar opened since).
    let rightAfterNaming = openedAfterNaming.map {
      $0.modalID == modals.modalID && ProcessInfo.processInfo.systemUptime - $0.at < timing.newPageAfterNamingKeepsOpen
    } ?? false
    openedAfterNaming = nil
    if !inSide, isEmbeddedNewPageSearch(modals.modal) {
      // ⌘T on the New Page's own search, main's or the Side Page's: the page stays, whatever is in the field (it never
      // toggles back to the page before, nor empties an incognito workspace, which would leave it), and the caret goes
      // back to the field with its text selected, as the search presses down and springs back: "you're already here".
      // Not right after a workspace was named.
      if rightAfterNaming { return }
      currentLazySearchModel()?.showAlreadyHere()
      return
    }
    if !inSide, case .lazySearch(let request)? = modals.modal {
      // Opened by itself as the new workspace was named: the ⌘T pressed out of habit right behind it doesn't close it.
      if rightAfterNaming { return }
      // A New Page's floating bar (its own search can't show there): the page stays, as above.
      if request.createLastTab, !request.opensInMiniWindow, !modals.showingInMiniWindow,
         context.primaryTabID.flatMap({ context.tab($0) })?.isFreshNewPage == true {
        currentLazySearchModel()?.requestFieldFocus()
        return
      }
      if !request.opensInMiniWindow, !modals.showingInMiniWindow { modalCenterLazySearchClickOut(keyboardShortcut: true) }
      modals.dismiss()
      return
    }
    context.newPage(inSide: inSide)
    presentLazySearch(inSide: inSide, createLastTab: true)
  }

  /// A new workspace was just named (Return in its settings): Lazy Search opens there by itself, as ⌘T opens it
  /// so the new workspace starts with a page. A ⌘T pressed right behind it out of habit keeps it open
  /// (`Timing.newPageAfterNamingKeepsOpen`).
  func newPageAfterNamingWorkspace() {
    // A ⌘T pressed before this ran already opened it: left open (toggling would close it). Anything else opened meanwhile
    // (the click that kept the name, on Add favorites): left in front.
    guard modals.modal == nil else { return }
    newPageCommand(inSide: false)
    if case .lazySearch? = modals.modal { openedAfterNaming = (ProcessInfo.processInfo.systemUptime, modals.modalID) }
  }

  /// Toggles a tab (and its children) in the multi-select selection.
  func toggleSelection(_ tabID: UUID) {
    guard let tab = context.tab(tabID) else { return }
    var selection = context.selectedTabIDs
    if selection.contains(tabID) {
      if tab.parentID == nil || !selection.contains(tab.parentID!) {
        selection.removeAll { $0 == tabID || tab.childIDs.contains($0) }
      }
    } else {
      selection.append(tabID)
      selection.append(contentsOf: tab.childIDs)
    }
    context.selectedTabIDs = selection
  }

  /// ⌘A in multi-select mode.
  func selectAllPages() {
    guard context.isSelectMode, let workspaceID = context.currentWorkspaceID else { return }
    var selection = context.selectedTabIDs
    for tab in context.tabs(inWorkspace: workspaceID) where tab.parentID == nil && !selection.contains(tab.id) {
      selection.append(tab.id)
      selection.append(contentsOf: tab.childIDs)
    }
    context.selectedTabIDs = selection
  }

  /// Move tabs up/down, one undo step per press (a run of presses on the same pages, one); multi-select moves are ordered
  /// so the list doesn't reshuffle (ascending for up, descending for down).
  func moveTabs(_ target: ModalTarget, up: Bool) {
    switch target {
    case .tab(let id):
      context.movePages([id], up: up)
    case .selection(let ids):
      guard let workspaceID = context.currentWorkspaceID else { return }
      let order = context.tabs(inWorkspace: workspaceID).map(\.id)
      let sorted = ids.compactMap { id in order.firstIndex(of: id).map { (id, $0) } }.sorted { up ? $0.1 < $1.1 : $0.1 > $1.1 }
      context.movePages(sorted.map(\.0), up: up)
    }
  }
}
