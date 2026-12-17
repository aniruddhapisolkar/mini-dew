import Foundation

/// Agents' threads in the library (`AgentThread`, the Agents workspace). Every change goes
/// through these, so each is logged (`ModelChangeLog.touchAgentThread`) and written with the next flush, in the same
/// batch as its tab. Synced by `BrowserLibrary+AgentThreadSync.swift`: the threads and their events, never the
/// Agents workspace, its pages or folders.
extension BrowserLibrary {
  public func agentThread(_ id: UUID) -> AgentThread? { indexedAgentThread(id, \.byID) { $0.id == id } }

  /// The thread whose tab (its chat in the hub) is `tabID`.
  public func agentThread(tab tabID: UUID) -> AgentThread? { indexedAgentThread(tabID, \.byTab) { $0.tabID == tabID } }

  /// The thread whose folder in the hub is `folderID`.
  public func agentThread(folder folderID: UUID) -> AgentThread? { indexedAgentThread(folderID, \.byFolder) { $0.folderID == folderID } }

  /// The first thread `matches` takes, found through the index rather than by reading every thread: these run for every
  /// page of the hub on each agent command and each icon a command view loads, and archived threads stay in the list.
  /// Reads `agentThreads` as the scan did, so what observes a lookup still follows every change.
  private func indexedAgentThread(_ key: UUID, _ table: KeyPath<AgentThreadKeys, [UUID: Int]>,
                                  matches: (AgentThread) -> Bool) -> AgentThread? {
    indexedAgentThreadPosition(key, table, matches: matches).map { agentThreads[$0] }
  }

  private func indexedAgentThreadPosition(_ key: UUID, _ table: KeyPath<AgentThreadKeys, [UUID: Int]>,
                                          matches: (AgentThread) -> Bool) -> Int? {
    let threads = agentThreads
    let keys = agentThreadKeys ?? AgentThreadKeys(threads)
    agentThreadKeys = keys
    guard let i = keys[keyPath: table][key] else { return nil }
    // Every change to the list drops the index (its didSet) or, in `addAgentThread` and `updateAgentThread`, keeps one
    // that still holds, so a hit always matches; checked anyway, as it's cheap.
    guard threads.indices.contains(i), matches(threads[i]) else {
      assertionFailure("agent thread index out of date")
      agentThreadKeys = AgentThreadKeys(threads)
      return threads.firstIndex(where: matches)
    }
    return i
  }

  /// The thread `page` belongs to in the hub: its chat's tab, or a page of its folder (a subpage by its page; one shown
  /// beside the chat as the side page keeps its folder, `BrowserTab.folderID`). Nil for any page outside the hub, and for
  /// a hub page in no thread's folder.
  public func agentThread(owning page: BrowserTab) -> AgentThread? {
    guard page.workspace?.isAgents == true else { return nil }
    let root = page.parent ?? page
    if let thread = agentThread(tab: root.id) { return thread }
    guard let folderID = root.folderID, page.workspace?.folder(withID: folderID) != nil else { return nil }
    return agentThread(folder: folderID)
  }

  /// The Chromium profile a page of a thread's folder in the hub uses: the profile of the workspace the thread was
  /// started from, Personal's included, whatever the hub's own is. Private handling wins: a source workspace that's
  /// incognito now gives each page an off-the-record
  /// context of its own, as its own pages get. A source profile that's gone (deleted since) gives one too, so no other
  /// account's sign-ins are used for it (`agentThreadProfileIsMissing`: Dew Agent says so and opens nothing there). Nil for
  /// a page in no thread's folder: the hub's own.
  public func agentThreadProfile(forPage tabID: UUID) -> ProfileKind? {
    guard let page = tab(withID: tabID), let thread = agentThread(owning: page) else { return nil }
    if let source = thread.sourceWorkspaceID.flatMap(workspace(withID:)), source.isPrivate {
      return .incognito(id: tabID.uuidString, parent: source.privateParentID)
    }
    if agentThreadProfileIsMissing(thread) { return .incognito(id: tabID.uuidString, parent: nil) }
    return BrowserProfile.engineProfile(for: thread.sourceProfileID)
  }

  /// A page of a thread in the hub whose source workspace is incognito now: it browses off the record
  /// (`agentThreadProfile`), so it counts as private where pages cross between workspaces (`BrowserActions.canMove`).
  public func agentThreadSourceIsPrivate(_ page: BrowserTab) -> Bool {
    guard let thread = agentThread(owning: page), page.dewPage != .agentThread else { return false }
    return thread.sourceWorkspaceID.flatMap(workspace(withID:))?.isPrivate == true
  }

  /// Agents holds a page that's off the record now (`agentThreadSourceIsPrivate`): Dew Agent lists none of Agents then.
  public var agentsHoldOffTheRecordPages: Bool {
    workspaces.first(where: \.isAgents)?.tabs.contains(where: agentThreadSourceIsPrivate) == true
  }

  /// A page of a thread whose sign-ins are gone (`agentThreadProfileIsMissing`): it loads nothing, existing or new, until
  /// they're replaced or the person starts a new thread. The one check every browser is made under
  /// (`TabRuntime.ensureBrowser`, Magic Previews).
  public func agentThreadBrowsingBlocked(forPage tabID: UUID) -> Bool {
    guard let page = tab(withID: tabID), let thread = agentThread(owning: page), page.dewPage != .agentThread else { return false }
    return agentThreadProfileIsMissing(thread)
  }

  /// The thread's source profile isn't there any more (deleted): its folder's pages have no sign-ins to use until it's
  /// replaced.
  public func agentThreadProfileIsMissing(_ thread: AgentThread) -> Bool {
    guard let id = thread.sourceProfileID, id != BrowserProfile.personalID else { return false }
    return profile(withID: id) == nil
  }

  /// A page of Agents changed folder (`BrowserTab.folderID`): checked against its new thread's sign-ins once the turn is
  /// over (Move to Folder, a drop, a folder-edge move, an Undo).
  func agentPageRefiled(_ page: BrowserTab) {
    if refiledAgentPages.isEmpty {
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated { self?.settleRefiledAgentPages() }
      }
    }
    if !refiledAgentPages.contains(where: { $0 === page }) { refiledAgentPages.append(page) }
  }

  /// The pages refiled so far, to their sign-ins now (tests call it rather than wait for the turn to end).
  public func settleRefiledAgentPages() {
    let pages = refiledAgentPages.filter { $0.workspace?.isAgents == true }
    refiledAgentPages = []
    guard !pages.isEmpty else { return }
    onAgentPagesRefiled?(pages)
  }

  /// Threads running now, and waiting on the person: the hub's tile is lit while the first is above zero, and shows ✋
  /// while the second is (`Workspace.isGrayedOut`, `agentsNeedYou`).
  public var workingAgentThreadCount: Int { agentThreads.filter(\.isWorking).count }
  /// Dew Agent's threads with a run going (working, or a card waiting on the person): what a quit or Restart now stops.
  public var dewAgentRunningThreadCount: Int { agentThreads.filter { $0.kind == .dewAgent && ($0.isWorking || $0.needsYou) }.count }
  public var needsYouAgentThreadCount: Int { agentThreads.filter(\.needsYou).count }

  /// Keeps a new thread (once: an id already here is left as it is).
  public func addAgentThread(_ thread: AgentThread) {
    guard agentThread(thread.id) == nil else { return }
    // The index gains the new last position rather than being made again (the append drops it). Taken out first, so
    // it's extended in place, not copied.
    var keys = agentThreadKeys
    agentThreadKeys = nil
    keys?.add(thread, at: agentThreads.count)
    agentThreads.append(thread)
    agentThreadKeys = keys
    changeLog.touchAgentThread(thread.id)
  }

  /// Changes a thread; recorded only when something changed.
  public func updateAgentThread(_ id: UUID, _ change: (inout AgentThread) -> Void) {
    guard let i = indexedAgentThreadPosition(id, \.byID, matches: { $0.id == id }) else { return }
    var thread = agentThreads[i]
    change(&thread)
    guard thread != agentThreads[i] else { return }
    let archived = agentThreads[i].archivedAt == nil && thread.archivedAt != nil
    let back = agentThreads[i].archivedAt != nil && thread.archivedAt == nil
    // A replace moves nothing: with the same id, chat tab and folder the index still holds, so it's kept (the write
    // drops it). A run's status, a sync's changed fields and an archive change none of them.
    let sameKeys = thread.id == id && thread.tabID == agentThreads[i].tabID && thread.folderID == agentThreads[i].folderID
    let keys = sameKeys ? agentThreadKeys : nil
    agentThreads[i] = thread
    agentThreadKeys = keys
    changeLog.touchAgentThread(id)
    if archived { agentThreadsLeft([id]) }
    if back { for observe in agentThreadsBackObservers.values { observe([id]) } }
  }

  private func agentThreadsLeft(_ ids: [UUID]) {
    onAgentThreadsLeft?(ids)
    for observe in agentThreadsLeftObservers.values { observe(ids) }
  }

  /// `retire`: one that may have gone up is taken back on every Mac, for good: its id stays retired. Not
  /// for a thread live sync removes (another Mac took it off the account).
  public func removeAgentThread(_ id: UUID, retire: Bool = true) {
    guard let i = agentThreads.firstIndex(where: { $0.id == id }) else { return }
    let thread = agentThreads[i]
    if retire, thread.isRemote || thread.sourceIsPrivate == false || agentThreadSyncs(thread) { retireAgentThread(id) }
    agentThreads.remove(at: i)
    dropAgentThreadEvents(id)
    changeLog.touchAgentThread(id)
    agentThreadsLeft([id])
  }

  /// The threads as saved, without recording changes (session restore), oldest first. Repeated ids keep the first.
  public func restoreAgentThreads(_ restored: [AgentThread]) {
    var seen = Set<UUID>()
    agentThreads = restored.filter { seen.insert($0.id).inserted }.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
  }

  /// After a load: no run outlives the process that ran it (tasks and continuations are never saved, so a relaunch
  /// never resumes an interrupted local Dew Agent run or revives its old Allow buttons). A thread
  /// saved working or waiting on the person is idle now, its run and request gone, so no old reply can answer them.
  /// Recorded, so the rows say so too. The ones saved working or waiting are kept in `interruptedAtLoad` as they were.
  /// Another Mac's threads are left alone: their run is that Mac's. So are Dew Agent's in a build without it
  /// (`DewExtras.core` nil): their cut run stays as saved for Dew's own build's recovery (`libraryRead`).
  public func settleInterruptedAgentThreads(dewAgentRecovers: Bool = DewExtras.hasPrivateFeatures) {
    let settles = { (thread: AgentThread) in !thread.isRemote && (dewAgentRecovers || thread.kind != .dewAgent) }
    interruptedAtLoad += agentThreads.filter { settles($0) && $0.state != .idle }
    for thread in agentThreads where settles(thread) && (thread.state != .idle || thread.runID != nil || thread.pendingRequest != nil) {
      updateAgentThread(thread.id) {
        $0.state = .idle
        $0.runID = nil
        $0.pendingRequest = nil
      }
    }
  }

  /// The launch's recovery couldn't write: the threads it settled get their run, state and
  /// request back as they were saved, so the next launch finds them and their journals again.
  /// Nothing runs them meanwhile.
  public func unsettleInterruptedAgentThreads() {
    for thread in interruptedAtLoad where agentThread(thread.id) != nil {
      // Its run id is the cut run's: a new run here takes a fresh one, never writing over that run's journal.
      unrecoveredAgentThreads.insert(thread.id)
      updateAgentThread(thread.id) {
        $0.state = thread.state
        $0.runID = thread.runID
        $0.pendingRequest = thread.pendingRequest
      }
    }
  }

  /// After a load, once this Mac's id is known (`installBackend`): a reply this Mac was pushing into its agent's own chat
  /// when Dew quit may have arrived: in doubt, never sent again. Only in threads this Mac runs
  /// (`executionMacID`; nil: from before Macs were named): another Mac's thread is that Mac's to settle, its reservation
  /// synced here included. Another Mac's reply (`fromMac`) is that Mac's to deliver,
  /// unless this one reserved it (Continue in Dew claims it here).
  public func settleInterruptedReplies(thisMac: String?) {
    let owned = Set(agentThreads.filter { $0.executionMacID == nil || $0.executionMacID == thisMac }.map(\.id))
    for (threadID, events) in agentThreadEvents where owned.contains(threadID) {
      for event in events where event.kind == .reply && event.delivery == .sending && (event.fromMac == nil || event.claimedAt != nil) {
        updateAgentThreadEvent(event.id) {
          $0.delivery = .inDoubt
          $0.deliveryNote = "Dew closed while sending it, so it may have arrived. Dew won't send it again."
        }
      }
    }
  }
}

/// `BrowserLibrary.agentThreads`' positions by id, chat tab and folder; on a key two threads share, the first one's, as a
/// scan from the start finds.
struct AgentThreadKeys: Equatable {
  private(set) var byID: [UUID: Int] = [:]
  private(set) var byTab: [UUID: Int] = [:]
  private(set) var byFolder: [UUID: Int] = [:]

  init(_ threads: [AgentThread]) {
    byID.reserveCapacity(threads.count)
    byTab.reserveCapacity(threads.count)
    for i in threads.indices { add(threads[i], at: i) }
  }

  /// `thread` at `i`, past every position already here (an append): on a key already here, the earlier one stays.
  mutating func add(_ thread: AgentThread, at i: Int) {
    if byID[thread.id] == nil { byID[thread.id] = i }
    if let tab = thread.tabID, byTab[tab] == nil { byTab[tab] = i }
    if let folder = thread.folderID, byFolder[folder] == nil { byFolder[folder] = i }
  }
}
