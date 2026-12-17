import CryptoKit
import Foundation

/// What became of a reply or answer another Mac sent to one of this Mac's threads: its delivery, and what
/// to say under it there.
public struct AgentDeliveryResult: Sendable, Equatable {
  public var delivery: AgentThreadEvent.Delivery
  public var note: String?

  public init(_ delivery: AgentThreadEvent.Delivery, note: String? = nil) {
    self.delivery = delivery
    self.note = note
  }
}

/// Agents' threads on every Mac of the account: which threads may go up, the threads taken back for good
/// (`retiredAgentThreads`), Dew Agent's turns as
/// events another Mac can draw, and another Mac's replies this Mac delivers. The Agents workspace, its pages and folders
/// stay on each Mac: only the threads and their events sync.
extension BrowserLibrary {
  // MARK: Which threads sync

  /// The thread may be on the account's records: another Mac's thread shown here, or one of this
  /// Mac's checked not private (`sourceIsPrivate == false`) whose source is eligible now (`agentSourceIsEligible`). A
  /// source that's missing or not checked (a thread kept before this was) keeps it here. Never one taken back
  /// (`retiredAgentThreads`), nor one whose source is private now.
  public func agentThreadSyncs(_ thread: AgentThread) -> Bool {
    guard retiredAgentThreads[thread.id] == nil else { return false }
    if thread.isRemote { return true }
    return thread.sourceIsPrivate == false && agentSourceIsEligible(thread)
  }

  /// The thread's source as it is now: none by design (a hub or outside agent's thread), or a
  /// workspace that's here and syncs (`LiveSyncRecords.isSynced`: not incognito, not kept off the account). A panel
  /// thread always had a source, so one without is unverified; a source that's gone is too.
  func agentSourceIsEligible(_ thread: AgentThread) -> Bool {
    guard let source = thread.sourceWorkspaceID else { return thread.surface != .panel }
    guard let ws = workspace(withID: source) else { return false }
    return LiveSyncRecords.isSynced(ws, in: self)
  }

  /// The source is private for this thread's sake: incognito here, or turned incognito on another Mac (it's kept off the
  /// account here since: `liveSyncDetachedWorkspaces`).
  func agentSourceIsPrivate(_ thread: AgentThread) -> Bool {
    guard let source = thread.sourceWorkspaceID, let ws = workspace(withID: source) else { return false }
    return ws.isPrivate || liveSyncDetachedWorkspaces().contains(source.uuidString)
  }

  /// A workspace turned incognito (`Workspace.isPrivate`), sync on or not: this Mac's threads
  /// started from it stay here for good, and one that was eligible (it may have gone up) is taken back everywhere.
  /// Another Mac's thread from it is taken back too, as turned private: kept in
  /// `retiredAgentThreads`, so the Mac that runs it hears it even if the workspace is public again before it syncs, and
  /// keeps it, private. Its copy here goes at the next sync (`LiveSyncService`).
  func agentSourceTurnedPrivate(_ workspaceID: UUID) {
    for thread in agentThreads where thread.sourceWorkspaceID == workspaceID {
      if thread.isRemote { retireAgentThread(thread.id, sourcePrivate: true) } else { markAgentThreadPrivate(thread) }
    }
  }

  private func markAgentThreadPrivate(_ thread: AgentThread, now: Date = Date()) {
    guard !thread.isRemote, thread.sourceIsPrivate != true else { return }
    let mayHaveGoneUp = thread.sourceIsPrivate == false
    updateAgentThread(thread.id) { $0.sourceIsPrivate = true }
    if mayHaveGoneUp { retireAgentThread(thread.id, now: now, sourcePrivate: true) }
  }

  /// Before a sync: every thread of this Mac's whose source is eligible is marked checked and stamped with
  /// this Mac (`executionMacID`, its name), once, and a Dew Agent thread with no events yet has its last turns mirrored
  /// before it first goes up (the backfill). One whose source turned private (here or on
  /// another Mac) is marked so for good and taken back (`retireAgentThread`) if it may have gone up. Recorded, so the
  /// rows say so.
  public func settleAgentThreadSync(device: String, deviceName: String, now: Date = Date()) {
    for thread in agentThreads where !thread.isRemote && retiredAgentThreads[thread.id] == nil {
      if agentSourceIsPrivate(thread) {
        markAgentThreadPrivate(thread, now: now)
        continue
      }
      guard thread.sourceIsPrivate != true, agentSourceIsEligible(thread) else { continue }
      updateAgentThread(thread.id) {
        $0.sourceIsPrivate = false
        if $0.executionMacID == nil { $0.executionMacID = device }
        if $0.executionMacID == device, $0.executionMacName != deviceName { $0.executionMacName = deviceName }
      }
      if thread.kind == .dewAgent, agentThreadEvents(thread.id).isEmpty {
        DewExtras.core?.mirrorDewAgentTurns(self, thread.id, transcript: thread.transcript)
      }
    }
  }

  /// Takes a thread back for good, on every Mac: deleted, or its source turned private. Its id is kept
  /// (`retiredAgentThreads`, synced as `agentretired`), so no Mac's late write shows or delivers it again; live sync takes
  /// what of it went up back (tombstones). The thread itself stays where the caller leaves it (a private one stays here).
  /// `sourcePrivate`: taken back because its source turned private (`privatelyRetiredAgentThreads`).
  public func retireAgentThread(_ id: UUID, now: Date = Date(), sourcePrivate: Bool = false) {
    guard retiredAgentThreads[id] == nil else { return }
    retiredAgentThreads[id] = now
    if sourcePrivate { privatelyRetiredAgentThreads.insert(id) }
    changeLog.touchSetting(SettingKey.retiredAgentThreads)
  }

  /// Another Mac's retirements, as they come (`LiveSyncApplier`, or a push's answer): kept, never sent back as this
  /// Mac's change. One of this Mac's own threads taken back because its source turned private there stays here, private
  /// for good; the applier takes away any other.
  func takeRetiredAgentThreads(_ retired: [UUID: Date], sourcePrivate: Set<UUID> = []) {
    var changed = false
    for (id, at) in retired where retiredAgentThreads[id] == nil {
      retiredAgentThreads[id] = at
      if sourcePrivate.contains(id) { privatelyRetiredAgentThreads.insert(id) }
      changed = true
    }
    for id in sourcePrivate where agentThread(id)?.isRemote == false { updateAgentThread(id) { $0.sourceIsPrivate = true } }
    if changed { changeLog.touchSetting(SettingKey.retiredAgentThreads) }
  }

  // MARK: Another Mac's replies

  /// Replies and answers typed on another Mac for one of this Mac's threads, waiting to be delivered here (`fromMac`
  /// another Mac, `sending`), oldest first. One claimed here (Continue in Dew reserved it, `dew replies` took it) is
  /// theirs to settle.
  public func remoteAgentEventsToDeliver(device: String) -> [AgentThreadEvent] {
    agentThreads.filter { !$0.isRemote }.flatMap { thread in
      agentThreadEvents(thread.id).filter { event in
        event.author == .person && (event.kind == .reply || event.kind == .answer) && event.delivery == .sending
          && event.fromMac != nil && event.fromMac != device && event.claimedAt == nil
      }
    }.sorted(by: AgentThreadEvent.inOrder)
  }

  /// Another Mac's reply to an outside agent's thread with nowhere to push it: `pull`, so `dew replies`
  /// hands it over. A run Dew started or a bound conversation takes it first
  /// (`LiveSyncService.onRemoteOutsideReply`).
  public func deliverRemoteReply(_ event: AgentThreadEvent) {
    updateAgentThreadEvent(event.id) {
      $0.delivery = .pull
      $0.deliveryNote = nil
    }
  }
}
