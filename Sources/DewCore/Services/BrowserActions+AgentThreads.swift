import Foundation

/// Agents' threads in the Agents workspace.
extension BrowserActions {
  /// Keeps a new thread and gives it its tab in the hub (`dew://agent-thread/<id>`), first under the hairline. Its
  /// row's place in the hub's sidebar is its thread's (`SidebarRowsBuilder.hubRows`: Chats, Working, Archived, newest
  /// first), not its tab's. Both are written in the same batch. A thread kept already keeps its tab; nil when it has
  /// none.
  @discardableResult
  public func openAgentThread(_ thread: AgentThread) -> BrowserTab? {
    if let kept = library.agentThread(thread.id) { return kept.tabID.flatMap(library.tab(withID:)) }
    let hub = ensureAgents()
    var thread = thread
    let tab = createTab(in: hub, url: thread.url, placement: .sectionTop, title: thread.displayTitle)
    thread.tabID = tab?.id
    library.addAgentThread(thread)
    return tab
  }

  // MARK: Folders

  /// The thread becomes a folder in the hub, its chat's tab first in it: once it takes an
  /// action (at its card or its dispatch; opening a page counts) or before a second page is attached to it. Named as the
  /// thread ("Dew Agent · Fix login bug"), and its name follows the thread's (`setAgentThreadTitle`). Done once: a thread with
  /// its folder gets that folder back. One the person removed (Remove Folder, Keep Pages) is made again for its next page,
  /// so its pages never lose their sign-ins. Nil for a thread that isn't kept, is archived, or has no chat in the hub.
  @discardableResult
  public func promoteAgentThread(_ id: UUID) -> PageFolder? {
    guard let thread = library.agentThread(id), thread.archivedAt == nil,
          let chat = thread.tabID.flatMap(library.tab(withID:)), let hub = chat.workspace, hub.isAgents else { return nil }
    if let folder = thread.folderID.flatMap(hub.folder(withID:)) { return folder }
    let folder = PageFolder(name: thread.displayTitle)
    hub.insertFolder(folder)
    // The folder shows where its first page is: the chat's place (`FolderLayout.normalize`).
    if chat.displayInSideView { toggleTabInSideView(chat, userInitiated: false) }
    chat.setMembership(FolderMembership(folderID: folder.id))
    FolderLayout.normalize(hub)
    library.updateAgentThread(id) { $0.folderID = folder.id }
    return folder
  }

  /// A page the thread opened in the hub (`dew open` as its Dew Agent, an answer's link, a page its pages opened): into its
  /// folder, at the end, made first when it has none. Before the page's browser is made, so it starts in the thread's
  /// sign-ins (`Workspace.profileKind(forPage:)`). Pages elsewhere stay where they are.
  public func placeInAgentThread(_ page: BrowserTab, thread id: UUID) {
    guard let folder = promoteAgentThread(id), let hub = folder.workspace, page.workspace === hub else { return }
    move([page], into: folder)
    hints.agentSignal(.agentThreadOpenedPage)
  }

  /// A page the thread opens (an answer's link): in its folder in the hub, in the background. Nil when the thread isn't
  /// kept, or the sign-ins it browses with are gone (`BrowserLibrary.agentThreadProfileIsMissing`: nothing opens there
  /// until they're replaced).
  @discardableResult
  public func openInAgentThread(_ url: URL, thread id: UUID) -> BrowserTab? {
    guard let thread = library.agentThread(id), !library.agentThreadProfileIsMissing(thread), promoteAgentThread(id) != nil,
          let tab = createTab(in: ensureAgents(), url: url, switchToTab: false, placement: .sectionTop) else { return nil }
    placeInAgentThread(tab, thread: id)
    return tab
  }

  /// A page `source` opened (a popup kept as a page, ⇧-click's page in the other pane) in the hub: in `source`'s thread's
  /// folder, with its sign-ins: a popup inherits its opener's. A subpage is in its page's folder already.
  public func inheritAgentThread(_ page: BrowserTab, from source: BrowserTab?) {
    guard let source, page.parent == nil, page.workspace?.isAgents == true, source.workspace === page.workspace,
          let thread = library.agentThread(owning: source) else { return }
    // An archived thread's folder is kept as it is (it isn't unarchived): the page goes in with its sign-ins.
    if thread.archivedAt != nil {
      guard let hub = page.workspace, let folder = thread.folderID.flatMap(hub.folder(withID:)) else { return }
      if page.displayInSideView { page.setMembership(FolderMembership(folderID: folder.id)) } else { move([page], into: folder) }
      return
    }
    if page.displayInSideView {
      // The other pane's page keeps its folder there (as a page shown beside the chat does).
      if let folder = promoteAgentThread(thread.id) { page.setMembership(FolderMembership(folderID: folder.id)) }
    } else {
      placeInAgentThread(page, thread: thread.id)
    }
  }

  // MARK: Opening

  /// A hub row's click, and its keys' (the keys follow the same rule as a click: the thread's chat in front, its page
  /// beside it): a thread's chat opens in the main pane, a page of its folder beside its chat; any other page shows as
  /// it does anywhere. False outside the hub. `click`: the person clicked the row, so an archived thread's chat comes
  /// back to Chats (as its row menu's Unarchive does); ↑ / ↓ only look at it, and one of its pages clicked is only shown
  /// beside it.
  @discardableResult
  public func openInHub(_ tab: BrowserTab, click: Bool = false) -> Bool {
    guard tab.workspace?.isAgents == true else { return false }
    if let thread = library.agentThread(tab: tab.id) {
      if click, thread.archivedAt != nil { unarchiveAgentThreads([thread.id]) }
      return openAgentThreadChat(thread.id)
    }
    if showBesideThread(tab) { return true }
    goToTab(tab)
    return true
  }

  /// A hub chat row's caret: its pages fold or unfold, the folder's fold when
  /// the thread has one, else the chat's sub-pages'. Folding, a sub-page of the chat shown in the main pane gives way to
  /// the chat (as a page's caret does); a page beside it stays, peeking out.
  public func toggleHubChatPages(_ thread: AgentThread) {
    guard let chat = thread.tabID.flatMap(library.tab(withID:)), let hub = chat.workspace, hub.isAgents else { return }
    if let folder = thread.folderID.flatMap(hub.folder(withID:)) {
      toggleCollapse(folder)
    } else {
      toggleCollapse(chat)
    }
  }

  /// A thread's chat in the hub's main pane, where a page would be. A page of its own beside it
  /// stays; another thread's goes back to its folder (the right side is this thread's pages).
  @discardableResult
  public func openAgentThreadChat(_ id: UUID) -> Bool {
    guard let thread = library.agentThread(id), let chat = thread.tabID.flatMap(library.tab(withID:)),
          let hub = chat.workspace, hub.isAgents else { return false }
    // Read before the page leaves: the window turns an emptied split screen to its home at once. (`rightPanelShown`, which
    // every window's effects answer.)
    let splitOpen = hub.secondaryTab != nil && hub === library.currentWorkspace
      && fx.rightPanelShown.map { $0.showing && $0.view == .sideWebView } == true
    setBesideInHub(chat, false, in: hub)
    if let side = hub.secondaryTab, library.agentThread(owning: side)?.id != id { setBesideInHub(side, false, in: hub) }
    goToTab(chat)
    // Another thread's page went back to its folder: the split screen closes with it rather than showing its home beside
    // the chat (else a new chat would open in the middle with "New Side Page" beside it).
    if splitOpen, hub.secondaryTab == nil { fx.setSplitScreen(open: false) }
    hub.liveState.focusedOn = .primary
    markAgentThreadRead(id)
    noteAgentThreadUse(id)
    return true
  }

  /// A thread's chat put in the hub's middle without going there (the hub opening on New chat: the switch that follows
  /// shows it, `goToWorkspace`); as `openAgentThreadChat` places it, another thread's page beside it going back to its
  /// folder (a window showing the hub closes the split screen it emptied; a switch into it does, `goToWorkspace`). Its use
  /// is now: a New chat used again isn't due for the 7-day sweep while it's shown.
  public func placeAgentThreadChat(_ id: UUID) {
    guard let thread = library.agentThread(id), let chat = thread.tabID.flatMap(library.tab(withID:)),
          let hub = chat.workspace, hub.isAgents else { return }
    let splitOpen = hub.secondaryTab != nil && hub === library.currentWorkspace
      && fx.rightPanelShown.map { $0.showing && $0.view == .sideWebView } == true
    setBesideInHub(chat, false, in: hub)
    if let side = hub.secondaryTab, library.agentThread(owning: side)?.id != id { setBesideInHub(side, false, in: hub) }
    if splitOpen, hub.secondaryTab == nil { fx.setSplitScreen(open: false) }
    hub.liveState.focusedOn = .primary
    setPrimary(chat, in: hub)
    noteAgentThreadUse(id)
  }

  /// The Agents hub's one live wall page (`dew://agents/live`, "Agents at work") in its
  /// middle, the hub in front: its sidebar row's click, and where the address goes when it's typed or opened anywhere.
  /// `stray`, a page with that address that isn't the hub's wall (typed in another workspace, or a second one in the hub),
  /// closes, with no Undo. A page shown beside goes back to its folder, as for a chat. Its page never syncs: the hub
  /// doesn't (`LiveSyncRecords.isSynced`).
  @discardableResult
  public func openLiveWall(replacing stray: BrowserTab? = nil) -> BrowserTab? {
    let hub = ensureAgents()
    let wall: BrowserTab
    if let kept = AgentHub.liveWall(in: hub, except: stray) {
      wall = kept
    } else if let stray, stray.workspace === hub, !stray.displayInSideView {
      wall = stray
    } else {
      guard let made = createTab(in: hub, url: NativePages.liveURL) else { return nil }
      wall = made
    }
    if let stray, stray !== wall { removeTab(stray, userInitiated: false, canUndo: false, showPinWarning: false) }
    let splitOpen = hub.secondaryTab != nil && hub === library.currentWorkspace
      && fx.rightPanelShown.map { $0.showing && $0.view == .sideWebView } == true
    if let side = hub.secondaryTab { setBesideInHub(side, false, in: hub) }
    if library.currentWorkspace !== hub || library.isShownInOtherWindow(hub) { goToWorkspace(hub, userInitiated: false) }
    goToTab(wall)
    if splitOpen, hub.secondaryTab == nil { fx.setSplitScreen(open: false) }
    hub.liveState.focusedOn = .primary
    return wall
  }

  /// The person used thread `id` (its chat opened in the hub, or used in a panel: opened, focused, typed in, sent from,
  /// scrolled, a card answered): its 7-day time starts over, on the archive's
  /// clock, which counts from the person's last use. Callers check it's the person's act.
  public func noteAgentThreadUse(_ id: UUID) {
    let now = agentClock()
    library.updateAgentThread(id) { $0.usedAt = now }
  }

  /// A page of a thread's folder in the hub as the side page beside its thread's chat (the chat stays in front, the
  /// right side shows the pages the agent is looking at): the chat in the main pane,
  /// the page in the split screen, still in its folder and its place there (`setBesideInHub`). The page shown beside
  /// before goes back to its folder. False for a page that's no thread's, or the chat itself.
  @discardableResult
  public func showBesideThread(_ page: BrowserTab) -> Bool {
    guard let hub = page.workspace, hub.isAgents, let thread = library.agentThread(owning: page),
          let chat = thread.tabID.flatMap(library.tab(withID:)), chat.workspace === hub, page !== chat else { return false }
    // The hub first (in the window showing it, if another does): the panes are set as it shows them.
    if library.currentWorkspace !== hub || library.isShownInOtherWindow(hub) { goToWorkspace(hub, userInitiated: false) }
    for other in hub.secondaryTabs where other !== page { setBesideInHub(other, false, in: hub) }
    setBesideInHub(chat, false, in: hub)
    setBesideInHub(page, true, in: hub)
    setSecondary(page, in: hub)
    fx.setSplitScreen(open: true)
    setPrimary(chat, in: hub)
    hub.liveState.focusedOn = .secondary
    if hub === library.currentWorkspace { fx.didActivate(page) }
    hints.signal(.agentThreadSideOpened)
    return true
  }

  /// A hub page to the split screen (beside its thread's chat) or back, where it is: its place in `Workspace.tabs`, its
  /// folder and its page all kept. Intentionally not the ordinary move (`toggleTabInSideView`): it puts a page back at
  /// its folder's end, so looking at a thread's pages would reorder them and ↓ would go round two of them for good.
  func setBesideInHub(_ page: BrowserTab, _ beside: Bool, in hub: Workspace) {
    guard hub.isAgents, page.workspace === hub, page.displayInSideView != beside else { return }
    if beside, hub.primaryTab === page { hub.primaryTab = nil }
    page.displayInSideView = beside
    if !beside, hub.secondaryTab === page { setSecondary(hub.secondaryTabs.first, in: hub) }
  }

  /// ↑ / ↓ in the hub: the next or previous of its rows' chats and pages as they show (closed
  /// folders' pages and a folded Archived left out, `AgentHub.navigationItems`), opened as a click opens it. Wraps.
  func stepThroughHub(_ hub: Workspace, forward: Bool) {
    let items = AgentHub.navigationItems(in: hub)
    guard !items.isEmpty else { return }
    let at = AgentHub.current(in: hub).flatMap { current in items.firstIndex { $0 === current } }
    let next = at.map { (forward ? $0 + 1 : $0 - 1 + items.count) % items.count } ?? (forward ? 0 : items.count - 1)
    openInHub(items[next])
  }

  /// The hub's Archived section's label: opens or folds it.
  public func toggleArchivedThreads(in hub: Workspace) {
    guard hub.isAgents else { return }
    hub.liveState.archivedThreadsOpen.toggle()
  }

  // MARK: Archive and delete

  /// Archives threads: by hand (a row's menu in the hub or the panel's list) or by the 7-day
  /// sweep (`sweepAgentThreads`). Their pending work stops or is refused first (`onAgentThreadsStopping`: a run stopped, a
  /// card answered as refused), so an archived thread is never working or waiting. Then each goes to Archived with its
  /// folder: its transcript and pages are kept, its pages unloaded, not closed; the hub's panes move off it
  /// (`stepHubOff`); every panel showing it goes to its list and no workspace resumes it
  /// (`BrowserLibrary.onAgentThreadsLeft`). `announce`: a toast with Undo, which brings them back to Chats. An empty thread
  /// (`AgentThread.isEmpty`: nothing ever happened in it) is deleted instead, with nothing to undo: Archived is only for
  /// chats with something in them.
  public func archiveAgentThreads(_ ids: [UUID], automatically: Bool = false, announce: Bool = true) {
    let leaving = ids.compactMap { library.agentThread($0) }.filter { $0.archivedAt == nil }
    let hub = library.workspaces.first(where: \.isAgents)
    let empty = leaving.filter(agentThreadIsDiscardable)
    // The hub moves off the whole batch at once, so deleting the empty ones never shows one about to be archived.
    if let hub, !empty.isEmpty { stepHubOff(Set(leaving.map(\.id)), in: hub) }
    for thread in empty { deleteAgentThread(thread.id) }
    let threads = leaving.filter { thread in !empty.contains { $0.id == thread.id } }
    guard !threads.isEmpty else {
      if announce, !automatically, !empty.isEmpty {
        fx.present(toast: .init(title: empty.count == 1 ? "Empty chat removed" : "\(empty.count) empty chats removed", icon: "trash"))
      }
      return
    }
    let archiving = threads.map(\.id)
    onAgentThreadsStopping?(archiving)
    let now = agentClock()
    if let hub { stepHubOff(Set(archiving), in: hub) }
    for id in archiving {
      library.updateAgentThread(id) {
        $0.archivedAt = now
        $0.state = .idle
        $0.runID = nil
        $0.pendingRequest = nil
      }
      if let hub { for page in agentThreadPages(id, in: hub) { fx.unload(page) } }
    }
    guard announce else { return }
    let title = threads.count == 1 ? "Chat archived" : "\(threads.count) chats archived"
    let subtitle: String? = automatically ? "Untouched for 7 days" : threads.count == 1 ? threads[0].displayTitle : nil
    // Unknown: unarchiving threads reaches their pages and folders in Agents.
    fx.registerUndo(title: title, menuName: threads.count == 1 ? "Archive Chat" : "Archive Chats", stack: false, scope: .unknown, undo: { [weak self] in self?.unarchiveAgentThreads(archiving) }, cleanup: nil)
    fx.present(toast: .init(title: title, subtitle: subtitle, icon: "archivebox.fill", showsUndo: true))
  }

  /// Mark as done on a thread's chat in the hub (its row's ✓, its menu's item, the keys) or on its folder (✓, Mark Folder
  /// as Done…): the thread is archived (its run stopped, its pages unloaded, a toast with Undo),
  /// never its chat's tab closed. Already archived: nothing more to do. False for a tab or folder that's no thread's
  /// chat or folder in the hub, which is marked as done as any page or folder is.
  @discardableResult
  public func markAgentThreadDone(chat tab: BrowserTab? = nil, folder: PageFolder? = nil) -> Bool {
    let thread: AgentThread?
    if let tab {
      guard tab.workspace?.isAgents == true, tab.dewPage == .agentThread else { return false }
      thread = library.agentThread(tab: tab.id)
    } else if let folder {
      guard folder.workspace?.isAgents == true else { return false }
      thread = library.agentThread(folder: folder.id)
    } else {
      thread = nil
    }
    guard let thread else { return false }
    archiveAgentThreads([thread.id])
    return true
  }

  /// Back from Archived to Chats (its row's menu or click, an Undo, a question asked in it). Its time starts over
  /// (`AgentThread.usedAt`), so the next sweep doesn't archive it again at once.
  public func unarchiveAgentThreads(_ ids: [UUID]) {
    let now = agentClock()
    for id in ids where library.agentThread(id)?.archivedAt != nil {
      library.updateAgentThread(id) {
        $0.archivedAt = nil
        $0.usedAt = now
      }
    }
  }

  /// The 7-day sweep, on `agentClock`: at launch, when Dew comes to the front, and at the next
  /// deadline (`nextAgentSweep`). Threads whose last use or transcript activity is over 7 days old archive; working and
  /// needs-you ones never (`AgentThread.isDueForArchive`). `announce` (Dew in front): its toast with Undo. The ids archived.
  @discardableResult
  public func sweepAgentThreads(announce: Bool) -> [UUID] {
    let now = agentClock()
    let due = library.agentThreads.filter { $0.isDueForArchive(now: now) }.map(\.id)
    archiveAgentThreads(due, automatically: true, announce: announce)
    return due
  }

  /// When the next sweep is due after `now`: the earliest deadline of a thread in Chats (a second past it: "over 7
  /// days"), and at the latest 7 days on. A thread working or waiting now has no deadline yet; it's touched when it stops,
  /// so its deadline is more than 7 days away, and the sweep at `now + 7 days` looks again.
  public func nextAgentSweep(after now: Date) -> Date {
    let latest = now.addingTimeInterval(AgentThread.autoArchiveAge)
    let soonest = library.agentThreads.compactMap(\.archiveDeadline).map { $0.addingTimeInterval(1) }.filter { $0 > now }.min()
    return soonest.map { min($0, latest) } ?? latest
  }

  /// Asks before a thread is deleted (the confirmation Mark Folder as Done uses): for good, no Undo.
  public func confirmDeleteAgentThread(_ id: UUID) {
    guard let thread = library.agentThread(id) else { return }
    let pages = library.workspaces.first(where: \.isAgents).map { hub in
      agentThreadPages(id, in: hub).filter { $0.dewPage != .agentThread }.count
    } ?? 0
    var message = "**\(thread.displayTitle)** will be deleted"
    message += pages == 0 ? "." : ", with its \(pages == 1 ? "page" : "\(pages) pages")."
    message += " This can't be undone."
    fx.present(confirmation: .init(
      title: "Delete this chat?", message: message, icon: "trash",
      buttons: [
        .init(title: "Delete", style: .danger) { [weak self] in
          self?.deleteAgentThread(id)
          self?.fx.dismissModal()
        },
        .init(title: "Cancel", style: .cancel) { [weak self] in self?.fx.dismissModal() },
      ]))
  }

  /// Deletes a thread (its row's menu, after `confirmDeleteAgentThread`): its work stops first, then the thread, its chat's
  /// tab, its folder and its pages go, without Undo and without a place in Recent Pages. Every panel showing it goes to
  /// its list (`BrowserLibrary.onAgentThreadsLeft`), and the hub's panes move off it.
  /// `retire`: taken back on every Mac for good (`BrowserLibrary.removeAgentThread`); live sync's removals don't.
  public func deleteAgentThread(_ id: UUID, retire: Bool = true) {
    guard let thread = library.agentThread(id) else { return }
    onAgentThreadsStopping?([id])
    let hub = library.workspaces.first(where: \.isAgents)
    if let hub { stepHubOff([id], in: hub) }
    let pages = hub.map { agentThreadPages(id, in: $0) } ?? []
    library.removeAgentThread(id, retire: retire)
    // The copies of files the person attached in its chat go with it (archived ones stay: they can come back), and so
    // do the copies of what the person sent an outside agent in it.
    DewExtras.core?.removeChatFiles(id)
    keepingRecentlyClosed {
      for page in pages where page.workspace != nil && !page.liveState.pendingDeletion {
        removingTab(page, userInitiated: false, canUndo: false)
      }
    }
    if let hub, let folder = thread.folderID.flatMap(hub.folder(withID:)) { hub.removeFolder(folder) }
  }

  /// Empty as saved (`AgentThread.isEmpty`), with no page under its chat (a PDF opened over it) and nothing live in its
  /// chat: deleted rather than archived, with nothing to undo.
  func agentThreadIsDiscardable(_ thread: AgentThread) -> Bool {
    let hub = library.workspaces.first(where: \.isAgents)
    return thread.isEmpty && agentThreadIsLive?(thread.id) != true
      && !(hub.map { agentThreadPages(thread.id, in: $0).contains { $0.dewPage != .agentThread } } ?? false)
  }

  /// At launch: this Mac's hub chats nobody asked anything in go, quietly and for good (older builds' New chat kept
  /// one at once, and it stayed as an empty row). Only a discardable one that is New chat's kind
  /// (`AgentThread.isUnstartedHubChat`): never a named, worked-in or archived chat, a job's worker, or one with pages. The
  /// one in the middle of a hub a window shows stays: it's New chat's now, used again next time.
  @discardableResult
  public func removeEmptyHubChats() -> [UUID] {
    let hub = library.workspaces.first(where: \.isAgents)
    let onScreen = hub.map { library.currentWorkspace === $0 || library.isShownInOtherWindow($0) } ?? false
    let shown = onScreen ? hub?.primaryTab?.id : nil
    let empty = library.agentThreads
      .filter { $0.isUnstartedHubChat && (shown == nil || $0.tabID != shown) && agentThreadIsDiscardable($0) }.map(\.id)
    guard !empty.isEmpty else { return [] }
    // The hub moves off them all at once, as an archive does (`archiveAgentThreads`).
    if let hub { stepHubOff(Set(empty), in: hub) }
    for id in empty { deleteAgentThread(id) }
    return empty
  }

  /// A thread's pages in the hub: its chat's tab, its folder's pages and their subpages.
  public func agentThreadPages(_ id: UUID, in hub: Workspace) -> [BrowserTab] {
    hub.tabs.filter { library.agentThread(owning: $0)?.id == id }
  }

  /// The hub's panes move off threads leaving Chats (archived, deleted): a page of theirs beside a chat goes back to its
  /// folder, and the main pane shows the next thread's chat in the sidebar's order, or nothing. Not a use of that chat:
  /// nothing is stamped or marked read.
  func stepHubOff(_ ids: Set<UUID>, in hub: Workspace) {
    func leaving(_ tab: BrowserTab?) -> Bool { tab.flatMap { library.agentThread(owning: $0) }.map { ids.contains($0.id) } ?? false }
    for side in hub.secondaryTabs where leaving(side) { setBesideInHub(side, false, in: hub) }
    if hub.secondaryTab == nil { hub.liveState.focusedOn = .primary }
    guard leaving(hub.primaryTab) else { return }
    let next = AgentHub.navigationItems(in: hub).first { $0.dewPage == .agentThread && !leaving($0) }
    setPrimary(next, in: hub)
  }

  // MARK: Names and reads

  /// A thread's words, and whose they are (`AgentThread.titleSource`): its tab's title and its folder's name
  /// ("Dew Agent · <words>") follow, unless the person named the folder themselves (its name isn't the thread's any more).
  /// The question's words, Dew Agent's name (`applyDewAgentThreadName`) and the person's renames all come here.
  public func setAgentThreadTitle(_ id: UUID, _ title: String, source: AgentThread.TitleSource = .person) {
    let words = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !words.isEmpty, let before = library.agentThread(id) else { return }
    let oldName = before.displayTitle
    library.updateAgentThread(id) {
      $0.title = words
      $0.titleSource = source
    }
    guard let thread = library.agentThread(id) else { return }
    if let tab = thread.tabID.flatMap(library.tab(withID:)), tab.title != thread.displayTitle { tab.title = thread.displayTitle }
    if let folder = thread.folderID.flatMap({ library.workspace(withID: Workspace.agentsWorkspaceId)?.folder(withID: $0) }),
       folder.name == oldName {
      folder.name = thread.displayTitle
    }
  }

  /// Dew Agent's name for a thread, asked when its rename revision was `revision`: taken
  /// only while the thread's words are still the question's and the person hasn't renamed it since, whatever it's
  /// called now (renamed away and back counts). Whether it was taken.
  @discardableResult
  public func applyDewAgentThreadName(_ id: UUID, _ words: String, askedAt revision: Int) -> Bool {
    guard let thread = library.agentThread(id), thread.wantsDewAgentName, thread.renameRevision == revision else { return false }
    setAgentThreadTitle(id, words, source: .dewAgent)
    return true
  }

  /// The person renamed a thread's chat or its folder: its words are theirs now and for good (a person's rename wins),
  /// without the agent's name if they kept it; any name Dew Agent was asked for before is dropped.
  func agentThreadRenamedByPerson(_ id: UUID, as name: String) {
    guard let thread = library.agentThread(id) else { return }
    let prefix = "\(thread.agentName) · "
    let words = name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : name
    library.updateAgentThread(id) { $0.renameRevision += 1 }
    setAgentThreadTitle(id, words, source: .person)
  }

  /// The person has seen its latest answer (its chat drawn): its unread dot goes.
  public func markAgentThreadRead(_ id: UUID) {
    guard library.agentThread(id)?.isUnread == true else { return }
    library.updateAgentThread(id) { $0.readAt = Date() }
  }
}
