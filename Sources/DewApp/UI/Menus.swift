import AppKit
import DewCore

/// Menus in AppKit from `DewMenuItem`s: a button with its symbol, a tick, grayed out when not enabled; a submenu; a
/// divider; a section's title then its items.
@MainActor
enum Menus {
  static func menu(_ items: [DewMenuItem]) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    add(items, to: menu, ticks: hasTicks(items))
    return menu
  }

  /// Whether the menu shows a tick anywhere (its sections' items included): AppKit then gives every row a tick's
  /// column before its words, and a row of swatches moves over with them.
  private static func hasTicks(_ items: [DewMenuItem]) -> Bool {
    items.contains { item in
      if case .section(let inner) = item.kind, !item.isSwatchRow { return hasTicks(inner) }
      if case .action = item.kind { return item.checked }
      return false
    }
  }

  private static func add(_ items: [DewMenuItem], to menu: NSMenu, ticks: Bool) {
    for item in items {
      switch item.kind {
      case .divider:
        menu.addItem(.separator())
      case .section(let inner) where item.isSwatchRow:
        let entry = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
        entry.view = SwatchRow(title: item.title, items: inner, besideTicks: ticks)
        menu.addItem(entry)
      case .section(let inner):
        if !item.title.isEmpty { menu.addItem(NSMenuItem.sectionHeader(title: item.title)) }
        add(inner, to: menu, ticks: ticks)
      case .submenu(let inner):
        let entry = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
        entry.image = image(item)
        entry.isEnabled = item.enabled
        entry.submenu = Self.menu(inner)
        menu.addItem(entry)
      case .action(let perform):
        let target = Target(perform)
        let entry = NSMenuItem(title: item.title, action: #selector(Target.run), keyEquivalent: "")
        entry.target = target
        entry.representedObject = target
        entry.image = image(item)
        entry.state = item.checked ? .on : .off
        entry.isEnabled = item.enabled
        if item.role == .destructive {
          // Dew's danger color (raspberry), as on the workspace menu's Delete.
          entry.attributedTitle = NSAttributedString(string: item.title, attributes: [.foregroundColor: BrandColor.raspberry.nsColor])
        }
        menu.addItem(entry)
      }
    }
  }

  private static func image(_ item: DewMenuItem) -> NSImage? {
    if let image = item.image { return image }
    // Keep loaded's mug, centered by its handle (`KeepMarkGlyph.menuImage`).
    if item.systemImage == DewSymbol.keepLoaded.rawValue { return KeepMarkGlyph.menuImage }
    return item.systemImage.flatMap { NSImage.symbol(named: $0) }
  }

  /// A menu item's icon for `command`: the person's override from `layout` when set (SF Symbol by name, or emoji /
  /// drawn symbol rendered at the menu's font size), else `defaultSymbol` (2026-12-07).
  static func commandIcon(for command: CommandID, defaultSymbol: String, in layout: ButtonLayout) -> (systemImage: String?, image: NSImage?) {
    guard let chosen = CommandIcons.icon(for: command, in: layout) else { return (defaultSymbol, nil) }
    if case .symbol(let name) = chosen, CommandIcons.symbolExists(name) { return (name, nil) }
    // text-size: an NSMenu's item, at the menu's own size (macOS draws native menus; they never scale).
    let pointSize = NSFont.menuFont(ofSize: 0).pointSize
    let style = IconGlyph.Style(color: .labelColor, fontSize: pointSize, weight: .regular, size: 16, height: 16)
    guard let drawn = IconGlyph.draw(chosen, style, cache: nil, offline: true, appearance: NSApp.effectiveAppearance, scale: 2) else {
      return (defaultSymbol, nil)
    }
    let size = drawn.frame.size
    let image = NSImage(size: size, flipped: false) { rect in
      let appearance = NSAppearance.currentDrawing()
      guard let rendered = IconGlyph.draw(chosen, style, cache: nil, offline: true, appearance: appearance, scale: 2),
            let context = NSGraphicsContext.current?.cgContext else { return false }
      context.draw(rendered.image, in: rect)
      return true
    }
    if case .drawn = chosen { image.isTemplate = true }
    return (nil, image)
  }

  @MainActor
  private final class Target: NSObject {
    let perform: @MainActor () -> Void
    init(_ perform: @escaping @MainActor () -> Void) { self.perform = perform }
    @objc func run() { perform() }
  }
}

/// A page row's context menu (Sidebar/Rows/TabRowMenuContent.swift's `TabRowMenuContent`, as `DewMenuItem`s): the same
/// items, order, titles, symbols, enabled states and actions.
@MainActor
enum TabRowMenu {
  /// `AttachSideMenuItems`: Split with and Separate for pages paired with main pages (`BrowserActions.attach`): a page
  /// joins the main page shown (from either section), the main page shown takes the side page shown; a pair's row
  /// separates them. Not in Agents.
  static func attachSideItems(for tab: BrowserTab, app: AppState) -> [DewMenuItem] {
    guard let workspace = tab.workspace, !workspace.isAgents else { return [] }
    let split = "rectangle.split.2x1"
    if tab.displayInSideView {
      if let main = workspace.attachedMain(of: tab) {
        return [.button("Separate from \(short(main.titleForTabRow))", systemImage: "xmark.rectangle") { app.actions.detach(tab) }]
      } else if let main = workspace.primaryTab, app.actions.canAttach(tab, to: main) {
        return [.button("Split with \(short(main.titleForTabRow))", systemImage: split) { app.actions.attach(tab, to: main) }]
      }
    } else if let side = workspace.attachedSide(of: tab) {
      return [.button("Separate \(short(side.titleForTabRow))", systemImage: "xmark.rectangle") { app.actions.detach(side) }]
    } else if let main = workspace.primaryTab, main !== tab, app.actions.canAttach(tab, to: main) {
      // A main page not shown joins the one shown, as its side page.
      return [.button("Split with \(short(main.titleForTabRow))", systemImage: split) { app.actions.attach(tab, to: main) }]
    } else if workspace.primaryTab === tab, let side = workspace.secondaryTab, app.actions.canAttach(side, to: tab) {
      return [.button("Split with \(short(side.titleForTabRow))", systemImage: split) { app.actions.attach(side, to: tab) }]
    }
    return []
  }

  /// `AttachSideMenuItems.short`: a page's name short enough for a menu item.
  static func short(_ title: String) -> String {
    title.count > 28 ? String(title.prefix(27)) + "…" : title
  }

  /// `FolderPageMenuItems`: turn the page (or the selection) into a folder, or a divider when they're all in one folder;
  /// move them to another folder (in this workspace or another one it can move to), as pages or as a new divider; take
  /// them out of their folder.
  static func folderItems(for tab: BrowserTab, pages: [BrowserTab], app: AppState) -> [DewMenuItem] {
    // Folders in Junk drawer too (Organize makes them there).
    guard let workspace = tab.workspace, FolderLayout.isMain(tab) else { return [] }
    let roots = pages.filter { $0.parent.map { !pages.contains($0) } ?? true }.filter(FolderLayout.isMain)
    let shared = app.actions.sharedFolder(of: roots)
    var items: [DewMenuItem] = [.divider]
    items.append(.button(shared != nil ? "Turn into Divider" : "Turn into Folder", systemImage: shared != nil ? "minus" : "folder.badge.plus") {
      switch app.actions.group(roots) {
      case .folder(let folder)?:
        app.sidebar.renamingFolderItemID = folder.id
        app.actions.hints.signal(.folderMade)
      case .divider(let divider)?: app.sidebar.renamingFolderItemID = divider.id
      case nil: break
      }
    })
    // Not the tour's Playground, nor Agents (`Workspace.isMoveTarget`).
    let elsewhere = app.library.visibleWorkspaces.filter {
      $0 !== workspace && !$0.isPlayground && $0.isMoveTarget && app.actions.canMove(tab, to: $0) && !FolderLayout.shownFolders(of: $0).isEmpty
    }
    let here = FolderLayout.shownFolders(of: workspace).filter { $0 !== shared }
    let entries = { (folders: [PageFolder]) -> [DewMenuItem] in
      folders.map { folder in
        .menu(folder.displayName, [
          .button("As Pages") { app.actions.move(roots, into: folder) },
          .button("As a New Divider") {
            if let divider = app.actions.moveAsDivider(roots, into: folder) { app.sidebar.renamingFolderItemID = divider.id }
          },
        ])
      }
    }
    if !here.isEmpty || !elsewhere.isEmpty {
      var move: [DewMenuItem] = []
      if elsewhere.isEmpty {
        move = entries(here)
      } else {
        if !here.isEmpty { move.append(.section(workspace.titleWithIcon(), entries(here))) }
        for other in elsewhere { move.append(.section(other.titleWithIcon(), entries(FolderLayout.shownFolders(of: other)))) }
      }
      items.append(.menu("Move to Folder", systemImage: "folder", move))
    }
    if roots.contains(where: { FolderLayout.folder(of: $0) != nil }) {
      items.append(.button("Take Out of Folder", systemImage: "folder.badge.minus") { app.actions.takeOutOfFolder(roots) })
    }
    return items
  }

  /// Settings › Advanced › Experimental "Per-page profiles": Profile, the profiles as the workspace's Profile picker lists
  /// them, the workspace's own marked "(default)" (picking it, the pages follow their workspace again), a tick on the
  /// one the page loads in (in select mode, on the one every selected page loads in), then New Profile and Manage
  /// Profiles. Not where a page can't have one (`BrowserLibrary.takesPageProfiles`), nor on the tour's practice pages.
  static func profileItems(for tab: BrowserTab, pages: [BrowserTab], app: AppState) -> [DewMenuItem] {
    let library = app.library
    guard library.perPageProfiles, let workspace = tab.workspace, BrowserLibrary.takesPageProfiles(workspace),
          !pages.contains(where: \.isPlaygroundPractice) else { return [] }
    let workspaceProfile = workspace.profileID ?? BrowserProfile.personalID
    let inUse = Set(pages.map { library.profileID(of: $0) })
    var items: [DewMenuItem] = library.profiles.map { profile in
      let name = profile.id == workspaceProfile ? "\(profile.name) (default)" : profile.name
      return .button(name, checked: inUse == [profile.id]) { app.actions.setPageProfile(profile.id, for: pages) }
    }
    items += [.divider, .button("New Profile") { app.actions.createProfile(forPages: pages) },
              .button("Manage Profiles") { app.commandSystem?.env.modals.present(.accountPreferences(.profiles)) }]
    return [.menu("Profile", systemImage: "person.crop.circle", items)]
  }

  /// The Profile submenu's choices for a page alone (`profileItems`), as the top bar's `PageProfileTag` lists them.
  static func profileChoices(for tab: BrowserTab, app: AppState) -> [DewMenuItem] {
    guard let profile = profileItems(for: tab, pages: [tab], app: app).first, case .submenu(let inner) = profile.kind else { return [] }
    return inner
  }

  /// `own`: the person's page-row buttons that don't show on the row (a narrow row's, a pair's), at the top
  /// (`PageRowButtons.menuItems`); not in select mode, where the menu acts on the selection.
  static func items(for tab: BrowserTab, app: AppState, own: [CommandID] = []) -> [DewMenuItem] {
    let workspace = tab.workspace
    let isSelectMode = workspace?.isSelectMode ?? false
    let selectionOrTab: [BrowserTab] = isSelectMode ? (workspace?.liveState.selection ?? [tab]) : [tab]
    let roots = selectionOrTab.selectionRoots
    // A hub chat's row is its thread: the thread's menu, not a page's.
    if !isSelectMode, let thread = AgentHubChatMenu.items(for: tab, app: app) { return thread }
    var items: [DewMenuItem] = isSelectMode ? [] : PageRowButtons.menuItems(own, page: tab, app: app)
    // A thread's chat in Agents: Archive or Unarchive, and Delete Chat….
    if !isSelectMode, tab.dewPage == .agentThread, let thread = app.library.agentThread(tab: tab.id) {
      let threadItems = AppExtras.appChat?.threadMenuItems(threadID: thread.id, app: app) ?? []
      if !threadItems.isEmpty { items += threadItems + [.divider] }
    }
    // One Undo for the pages it closes, started by the first that closes. Unlike the keyboard's Mark as done, pinned
    // pages go too, without "It's pinned" (`markDoneByPointer`), so does a selected pinned subpage of a selected page
    // (its page lets it go rather than closing it). (TabRowMenuContent.markDone.)
    items.append(.button("Mark as done", systemImage: "checkmark") {
      // (Tips hear a page marked done by the pointer: `markDoneByPointer`.)
      app.markDoneByPointer(roots + selectionOrTab.filter { t in t.pinned && !roots.contains { $0 === t } })
      if isSelectMode, let ws = workspace { app.actions.clearSelection(in: ws) }
    })
    items.append(.button("Free (unload)", systemImage: "bolt.fill", enabled: isSelectMode || tab.liveState.hasBrowser) {
      app.actions.unloadByHand(selectionOrTab)
    })
    // One page at a time, after its warning (`BrowserActions.setKeepLoaded`); off at once.
    if !isSelectMode, tab.keepLoaded || BrowserActions.canKeepLoaded(tab) {
      items.append(.button(tab.keepLoaded ? "Allow unloading" : "Keep loaded", systemImage: tab.keepLoaded ? "moon.zzz" : BrowserActions.KeepLoadedCopy.icon) {
        app.actions.setKeepLoaded(!tab.keepLoaded, for: tab)
      })
    }
    items.append(.divider)
    // Nothing is pinned in Quick, nor in the Side section (`PinnedSection.canPin`): no Pin there.
    if workspace?.isQuick != true {
      if isSelectMode {
        if selectionOrTab.contains(where: PinnedSection.canPin) {
          items.append(.button("Pin all", systemImage: "dew.pin") { app.actions.pinTabs(selectionOrTab, pinned: true) })
        }
        items.append(.button("Unpin all", systemImage: "dew.pin.slash") { app.actions.pinTabs(selectionOrTab, pinned: false) })
      } else if tab.pinned || PinnedSection.canPin(tab) {
        items.append(.button(tab.pinned ? "Unpin" : "Pin", systemImage: tab.pinned ? "dew.pin.slash" : "dew.pin") { app.actions.togglePin(tab) })
      }
    }
    items.append(.menu("Pinned URL", systemImage: "dew.pin", enabled: !isSelectMode && tab.pinned, [
      .button("Reset to Pinned URL", systemImage: "arrow.left", enabled: tab.canGoBackToPinnedURL) {
        if let url = app.actions.resetToPinnedURL(tab) { app.runtime.navigate(tab, to: url) }
      },
      .button("Edit Pinned URL", systemImage: "pencil") { app.openCommandBar?(CommandBarRequest(mode: .editURL(tabID: tab.id))) },
      .button("Replace Pinned URL with Current", systemImage: "arrow.triangle.2.circlepath", enabled: tab.canGoBackToPinnedURL) {
        app.actions.replacePinnedURLWithCurrent(tab)
      },
    ]))
    items.append(.divider)
    items.append(.button("Rename", systemImage: "character.cursor.ibeam") { app.sidebar.renamingTabID = tab.id })
    if isSelectMode {
      items.append(.button("Indent", systemImage: "chevron.right") { app.actions.indentPages(selectionOrTab, indent: true) })
      items.append(.button("Remove indents", systemImage: "chevron.left") { app.actions.indentPages(selectionOrTab, indent: false) })
    } else if tab.isSubTab {
      items.append(.button("Remove indent", systemImage: "chevron.left") { app.actions.removeSubtab(tab) })
    } else {
      // Indent's "not across the hairline" (`SubtabUseCase.attachmentParent`) reads `PinnedSection.isEnabled`. Classic
      // sidebar's flip keeps the row (`RowUpdate.keep`), and the menu is made as it opens, so a kept row's Indent is
      // read afresh.
      items.append(.button("Indent", systemImage: "chevron.right",
                           enabled: !(workspace?.primaryTabs.first === tab || SubtabUseCase.attachmentParent(for: tab) == nil)) {
        app.actions.makeSubtab(tab)
      })
    }
    if !isSelectMode {
      items.append(.button("Duplicate", systemImage: "doc.on.doc") { app.actions.duplicateTab(tab, belowTab: tab) })
    }
    items += folderItems(for: tab, pages: selectionOrTab, app: app)
    if tab.liveState.isMuted {
      items.append(.button("Unmute page", systemImage: "speaker.wave.2.fill") { app.runtime.browser(for: tab)?.setAudioMuted(false) })
    } else {
      items.append(.button("Mute page", systemImage: "speaker.slash.fill", enabled: tab.liveState.hasBrowser) {
        app.runtime.browser(for: tab)?.setAudioMuted(true)
      })
    }
    items.append(.divider)
    let shiftIcon: (systemImage: String?, image: NSImage?) = tab.displayInSideView
      ? ("rectangle.lefthalf.inset.fill", nil)
      : Menus.commandIcon(for: .sendToSideView, defaultSymbol: BarButtons.sidePageSymbol, in: app.preferences.buttonLayout)
    items.append(.button(tab.displayInSideView ? "Shift to Main area" : "Shift to Side page",
                         systemImage: shiftIcon.systemImage, image: shiftIcon.image) {
      // One Undo for them all.
      app.actions.sendPagesAcross(roots, toSide: !tab.displayInSideView)
    })
    if !isSelectMode { items += attachSideItems(for: tab, app: app) }
    if tab.liveState.miniWindowID != nil {
      items.append(.button("Return to main window", systemImage: "pip.exit") { app.effects.returnFromMiniWindow(tab) })
    } else {
      // Not an agent thread's chat: it stays in the hub (`DewPage.canPopOut`).
      items.append(.button("Open in mini-window", systemImage: "pip", enabled: DewPage.canPopOut(tab.url)) { app.effects.openMiniWindows(for: [tab]) })
    }
    if !isSelectMode, app.actions.editsFavorites(in: workspace) {
      items.append(.button("Add to Favorites", systemImage: "star", enabled: app.actions.canMakeFavorite(tab)) { app.actions.makeFavorite(tab) })
    }
    // Not across the private browsing boundary (`BrowserActions.canMove`). Junk drawer takes pages too (pages without a
    // home yet), not the tour's Playground nor Agents (`Workspace.isMoveTarget`); the tour's practice pages stay in the
    // Playground.
    let targets = app.library.visibleWorkspaces.filter {
      $0 !== workspace && !$0.isPlayground && $0.isMoveTarget && app.actions.canMove(tab, to: $0)
    }
    items.append(.menu("Move to", systemImage: "arrow.left.arrow.right", enabled: !roots.contains(where: \.isPlaygroundPractice), targets.map { target in
      .button(target.titleWithIcon()) {
        // The pages that open again there (other cookies) with unsaved changes ask first.
        app.actions.askBeforeMoving(roots, to: target) { for (i, t) in roots.enumerated() { app.actions.moveTab(t, to: target, stackUndo: i != 0) } }
      }
    } + [.divider, .button("Create new workspace") {
      // Private pages go to a new private workspace; the others to one named for its pages, then by Dew Agent (never a
      // throwaway quick workspace).
      if tab.isPrivatePage || app.library.agentThreadSourceIsPrivate(tab) {
        let ws = app.actions.createPrivateWorkspace(goTo: false)
        for (i, t) in roots.enumerated() { app.actions.moveTab(t, to: ws, stackUndo: i != 0) }
        app.actions.goToWorkspace(ws, opensNewPage: false)
      } else {
        app.actions.createWorkspace(movingIn: roots)
      }
    }]))
    items += profileItems(for: tab, pages: selectionOrTab, app: app)
    items.append(.divider)
    var select: [DewMenuItem] = [isSelectMode
      ? .button("Quit multiselect") { if let ws = workspace { app.actions.clearSelection(in: ws) } }
      : .button("Select") { app.actions.toggleSelection(tab) }]
    if let ws = workspace, ws.liveState.selection.count == ws.tabs.count, isSelectMode {
      select.append(.button("Deselect all") { app.actions.clearSelection(in: ws) })
    } else if let ws = workspace {
      select.append(.button("Select all") { app.actions.selectAll(in: ws) })
    }
    items.append(.menu("Multi-select", systemImage: "checklist", select))
    items.append(.divider)
    items.append(.menu("Share", systemImage: "paperplane.fill", [
      .button("Send outside Dew", systemImage: "square.and.arrow.up") {
        if let url = tab.url { NSSharingServicePicker(items: [url]).show(relativeTo: .zero, of: NSApp.keyWindow?.contentView ?? NSView(), preferredEdge: .minY) }
      },
      .button("Copy link", systemImage: "link") {
        guard let url = tab.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        app.toasts.post(Toast(title: "Copied link", text: url.host() ?? "", icon: "link", iconColorRole: .accent))
      },
    ]))
    // Website settings with the page's site chosen. Not for a private page: its site's settings live in its own session
    // (the title pill's site menu edits them there), and the list would keep the site.
    if let host = tab.url?.host(), app.privateProfile(of: tab) == nil, app.commandSystem?.sitePreferences != nil {
      // An extension's own page: the extension's settings, by its name, not a site's for its id.
      let extensionSettings = WebsitePreferences.extensionSettings(for: tab.url, app: app)
      items.append(.divider)
      items.append(.button(extensionSettings?.title ?? "Settings for \(host)", systemImage: "doc.badge.gearshape") {
        app.commandSystem?.env.modals.present(.preferencesList(host: extensionSettings?.key ?? host))
      })
    }
    return items
  }
}

/// A workspace's tile and title menu (Sidebar/SidebarView.swift's `WorkspaceContextMenuContent`): Settings for it (its
/// settings), Rename, Change Icon, then Clean up, then Archive and Delete (Delete alone for an incognito workspace that
/// closes once empty), then Show All Workspaces (the Workspaces sheet). Quick's: its name, Organize…, Clear, Show All
/// Workspaces.
@MainActor
enum WorkspaceMenu {
  static func items(for workspace: Workspace, app: AppState) -> [DewMenuItem] {
    if workspace.isQuick {
      // Quick's name, icon and settings are Dew's, and it's never archived or deleted.
      return [
        .button(workspace.titleWithIcon(), enabled: false) {},
        .divider,
        .button("Organize", enabled: AppExtras.appChat?.canOrganize(workspace, in: app) == true) {
          AppExtras.appChat?.organize(workspace, in: app)
        },
        .button("Clear", enabled: workspace.tabs.contains(where: PinnedSection.closedByClear)) { app.actions.confirmClearWorkspace(workspace) },
        .divider,
        .button("Show All Workspaces") { app.commandSystem?.env.run(.showAllWorkspaces) },
      ]
    }
    if workspace.isAgents {
      // Agents' name, icon and settings are Dew's too, and it's never archived or deleted. Its pages
      // are threads' chats: no Clear.
      return [
        .button(workspace.titleWithIcon(), enabled: false) {},
        .divider,
        .button("Show All Workspaces") { app.commandSystem?.env.run(.showAllWorkspaces) },
      ]
    }
    var items: [DewMenuItem] = [
      .button("Settings for \(workspace.titleWithIcon())") { app.actions.goToWorkspace(workspace, opensNewPage: false); workspace.liveState.editingAttribute = .settings },
      .divider,
      .button("Rename") { app.actions.goToWorkspace(workspace, opensNewPage: false); workspace.liveState.editingAttribute = .title },
      .button("Change Icon") { app.actions.goToWorkspace(workspace, opensNewPage: false); workspace.liveState.editingAttribute = .icon },
      .divider,
      // Something Clean up would close: not a pinned or Pinned-section page, nor an open one (`PinnedSection.closedByClear`).
      .button("Clean up", enabled: workspace.tabs.contains(where: PinnedSection.closedByClear)) { app.actions.confirmClearWorkspace(workspace) },
    ]
    if workspace.closesWhenEmpty {
      items.append(.button("Delete", enabled: !workspace.isBuiltIn) {
        app.actions.askBeforeLeaving(workspace.tabs, .close) { app.actions.deleteWorkspace(workspace) }
      })
    } else {
      items.append(.button("Archive", enabled: !workspace.isBuiltIn) {
        app.actions.askBeforeLeaving(workspace.tabs, .close) { app.actions.archiveWorkspace(workspace) }
      })
      // Under Archive: deleting outright, with Undo in its toast, in the danger color (a destructive item). Not for a
      // built-in one (the tour's Playground): a colored item doesn't dim when disabled.
      if !workspace.isBuiltIn {
        items.append(.button("Delete", role: .destructive) {
          app.actions.askBeforeLeaving(workspace.tabs, .close) { app.actions.deleteWorkspace(workspace) }
        })
      }
    }
    items += [
      .divider,
      // The Workspaces sheet: every workspace with its pages (`WorkspaceOverviewModalView`).
      .button("Show All Workspaces") { app.commandSystem?.env.run(.showAllWorkspaces) },
    ]
    return items
  }
}

/// A folder row's menu (Rows/FolderRowViews.swift's `FolderMenuContent` and `MoveToFolderMenu`).
@MainActor
enum FolderMenu {
  static func items(for folder: PageFolder, app: AppState) -> [DewMenuItem] {
    var items: [DewMenuItem] = [
      .button("New Page in Folder", systemImage: "plus") { app.actions.newPage(in: folder) },
      .button("Paste Link into Folder", systemImage: "doc.on.clipboard") { FolderLinkActions.paste(into: folder, app: app) },
      .button("New Divider", systemImage: "minus") {
        let divider = app.actions.createDivider(in: folder)
        app.sidebar.renamingFolderItemID = divider.id
      },
    ]
    if let workspace = folder.workspace {
      let others = FolderLayout.shownFolders(of: workspace).filter { $0 !== folder }
      if !others.isEmpty {
        items.append(.menu("Move to Folder", systemImage: "folder", others.map { target in
          .menu(target.displayName, [
            .button("As Pages") { app.actions.mergeFolder(folder, into: target, asDivider: false) },
            .button("As a Divider") { app.actions.mergeFolder(folder, into: target) },
          ])
        }))
      }
      // The whole folder to another workspace: the workspaces its pages could go to (the page menu's "Move to"), never
      // Agents or the tour's Playground; off for a thread's folder or one holding the tour's practice pages.
      if !workspace.isAgents {
        let targets = app.actions.folderMoveTargets(folder)
        items.append(.menu("Move to", systemImage: "arrow.left.arrow.right", enabled: app.actions.canMoveFolderOut(folder), targets.map { target in
          .button(target.titleWithIcon()) {
            app.actions.askBeforeMoving(FolderLayout.rootPages(in: folder), to: target) { app.actions.moveFolder(folder, to: target) }
          }
        } + [.divider, .button("Create new workspace") { app.actions.moveFolderToNewWorkspace(folder) }]))
      }
    }
    items += [
      .divider,
      .button("Rename", systemImage: "character.cursor.ibeam") { app.sidebar.renamingFolderItemID = folder.id },
      .button("Change Icon", systemImage: "face.smiling") { app.sidebar.iconPickerItemID = folder.id },
      .button(folder.isCollapsed ? "Open Folder" : "Close Folder", systemImage: folder.isCollapsed ? "chevron.down" : "chevron.right") {
        app.actions.toggleCollapse(folder)
      },
    ]
    // Up into the Pinned section with its pages pinned, or back down under the hairline with them unpinned
    // (`PinnedSection`). Not with Classic sidebar on: no Pinned section. Read from the preferences as the menu opens,
    // so a row a flip keeps (`RowUpdate.keep`) has its menu read afresh.
    // (Nor in Quick: nothing is pinned there.)
    if app.preferences.pinnedSectionEnabled, folder.workspace?.isQuick != true {
      items.append(.button(folder.isPinned ? "Unpin Folder" : "Pin Folder", systemImage: folder.isPinned ? "dew.pin.slash" : "dew.pin") {
        app.actions.setPinned(!folder.isPinned, for: folder)
      })
    }
    items += [
      .button("Copy All Links", systemImage: "link") { FolderLinkActions.copy(app.actions.links(in: folder), from: folder.displayName, app: app) },
      .divider,
      .button("Remove Folder, Keep Pages", systemImage: "folder.badge.minus") { app.actions.removeFolder(folder) },
      .button("Mark Folder as Done", systemImage: "checkmark") { app.actions.requestMarkFolderAsDone(folder) },
    ]
    return items
  }
}

/// A divider row's menu (Rows/FolderRowViews.swift's `DividerMenuContent`).
@MainActor
enum DividerMenu {
  static func items(for divider: PageDivider, folder: PageFolder, app: AppState) -> [DewMenuItem] {
    // Its folder now: a row kept after the divider was dragged into another folder may still name the one it left.
    let own = divider.folder ?? folder
    var items: [DewMenuItem] = [
      .button("New Page Under Divider", systemImage: "plus") { app.actions.newPage(in: own, divider: divider) },
      .button("Paste Link Under Divider", systemImage: "doc.on.clipboard") { FolderLinkActions.paste(into: own, divider: divider, app: app) },
    ]
    if let workspace = folder.workspace {
      let others = FolderLayout.shownFolders(of: workspace).filter { $0 !== own }
      if !others.isEmpty {
        items.append(.menu("Move to Folder", systemImage: "folder", others.map { target in
          .menu(target.displayName, [
            .button("As Pages") { app.actions.moveDivider(divider, into: target, asDivider: false) },
            .button("As a Divider") { app.actions.moveDivider(divider, into: target) },
          ])
        }))
      }
      items.append(.button("Turn into Folder", systemImage: "folder.badge.plus") { app.actions.makeFolder(of: divider) })
    }
    items += [
      .divider,
      .button("Rename", systemImage: "character.cursor.ibeam") { app.sidebar.renamingFolderItemID = divider.id },
      .button("Change Icon", systemImage: "face.smiling") { app.sidebar.iconPickerItemID = divider.id },
      .button(divider.isCollapsed ? "Open Divider" : "Close Divider", systemImage: divider.isCollapsed ? "chevron.down" : "chevron.right") {
        app.actions.toggleCollapse(divider)
      },
      .button("Copy All Links", systemImage: "link") {
        FolderLinkActions.copy(app.actions.links(in: own, divider: divider), from: divider.name.isEmpty ? "this divider" : divider.name, app: app)
      },
      .divider,
      .button("Remove Divider", systemImage: "minus.circle") { app.actions.removeDivider(divider) },
    ]
    return items
  }
}

/// A menu's row of color dots (`DewMenuItem.swatches`), as Finder's tags row: 16 pt dots 6 pt apart, the first dot's
/// edge on the menu's words (17 pt in; 31 pt when the menu has a tick's column, measured on Dew's own menus), so the
/// row lines up with the rows under it either way; the one now ticked (a white ✓ in it, readable on its color); a
/// hovered dot ringed in the primary at 35 %.
/// A click picks it and closes the menu. Each dot is a button to VoiceOver, named by its item's title.
@MainActor
final class SwatchRow: NSView {
  private let items: [DewMenuItem]
  private var dots: [CALayer] = []
  private var rings: [CAShapeLayer] = []
  private var ticks: [CALayer] = []
  private var hovered: Int?
  private var tracking: NSTrackingArea?
  private static let dot: CGFloat = 16
  private static let gap: CGFloat = 6
  /// Where a menu's words start: without a tick's column, and with one.
  private static let wordsInset: CGFloat = 17
  private static let wordsInsetBesideTicks: CGFloat = 31
  private let inset: CGFloat

  init(title: String, items: [DewMenuItem], besideTicks: Bool = false) {
    self.items = items
    inset = besideTicks ? Self.wordsInsetBesideTicks : Self.wordsInset
    let width = inset + 17 + CGFloat(items.count) * Self.dot + CGFloat(max(0, items.count - 1)) * Self.gap
    super.init(frame: CGRect(x: 0, y: 0, width: width, height: Self.dot + 12))
    wantsLayer = true
    for _ in items {
      let ring = CAShapeLayer()
      ring.fillColor = nil
      ring.lineWidth = 1.5
      layer?.addSublayer(ring)
      rings.append(ring)
      let dot = CALayer()
      dot.cornerRadius = Self.dot / 2
      layer?.addSublayer(dot)
      dots.append(dot)
      let tick = CALayer()
      layer?.addSublayer(tick)
      ticks.append(tick)
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel(title)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func dotRect(_ k: Int) -> CGRect {
    CGRect(x: inset + CGFloat(k) * (Self.dot + Self.gap), y: (bounds.height - Self.dot) / 2, width: Self.dot, height: Self.dot)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (k, item) in items.enumerated() {
      let r = dotRect(k)
      let color = item.swatch ?? .labelColor
      dots[k].frame = r
      dots[k].backgroundColor = color.cgColor(in: appearance)
      dots[k].opacity = item.enabled ? 1 : 0.5
      rings[k].frame = bounds
      rings[k].path = CGPath(ellipseIn: r.insetBy(dx: -3, dy: -3), transform: nil)
      rings[k].strokeColor = NSColor.labelColor.opacity(hovered == k ? 0.35 : 0).cgColor(in: appearance)
      ticks[k].isHidden = !item.checked
      if item.checked, let tick = SymbolImages.image("checkmark", pointSize: 9, weight: .bold, color: NSColor.white.readable(on: color),
                                                     appearance: appearance, scale: scale) {
        tick.apply(to: ticks[k])
        ticks[k].frame = CGRect(x: r.midX - tick.size.width / 2, y: r.midY - tick.size.height / 2, width: tick.size.width, height: tick.size.height)
      }
    }
    CATransaction.commit()
  }

  private func index(at event: NSEvent) -> Int? {
    let p = convert(event.locationInWindow, from: nil)
    return items.indices.first { dotRect($0).insetBy(dx: -3, dy: -3).contains(p) }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover ring
    let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover ring
  override func mouseMoved(with event: NSEvent) { setHovered(index(at: event)) }
  // Pointer action: none — the hover ring
  override func mouseEntered(with event: NSEvent) { setHovered(index(at: event)) }
  // Pointer action: none — the hover ring
  override func mouseExited(with event: NSEvent) { setHovered(nil) }

  private func setHovered(_ k: Int?) {
    guard k != hovered else { return }
    hovered = k
    needsLayout = true
  }

  // Pointer action: none — a menu row (picked on release, as a menu item is)
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a menu row
  override func mouseUp(with event: NSEvent) {
    guard let k = index(at: event), items[k].enabled, case .action(let perform) = items[k].kind else { return }
    enclosingMenuItem?.menu?.cancelTracking()
    perform()
  }

  /// A button per dot, made once: an assistive app reads an element after this hands it over, so one made per request
  /// is gone by then (an assistive app found the dots with no role).
  private lazy var dotElements: [NSAccessibilityElement] = items.map { item in
    let element = NSAccessibilityElement()
    element.setAccessibilityRole(.button)
    element.setAccessibilityLabel(item.title)
    element.setAccessibilityParent(self)
    // An element answers AXEnabled false unless told: VoiceOver would read every dot "dimmed". Dimmed only when it
    // can't be picked, as its dot is drawn.
    element.setAccessibilityEnabled(item.enabled)
    return element
  }

  override func accessibilityChildren() -> [Any]? {
    for (k, element) in dotElements.enumerated() {
      element.setAccessibilityFrame(NSAccessibility.screenRect(fromView: self, rect: dotRect(k)))
    }
    return dotElements
  }
}

