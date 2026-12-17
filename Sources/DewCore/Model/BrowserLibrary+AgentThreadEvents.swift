import Foundation

/// What happens in outside agents' threads (`AgentThreadEvent`). Every change goes
/// through these, so each is logged (`ModelChangeLog.touchAgentThreadEvent`) and written with the next flush.
extension BrowserLibrary {
  /// A thread's events, oldest first (`AgentThreadEvent.inOrder`).
  public func agentThreadEvents(_ threadID: UUID) -> [AgentThreadEvent] { agentThreadEvents[threadID] ?? [] }

  public func agentThreadEvent(_ id: UUID) -> AgentThreadEvent? {
    for events in agentThreadEvents.values { if let event = events.first(where: { $0.id == id }) { return event } }
    return nil
  }

  /// Another Mac's agent asks the person (`dew ask-human`) in `thread` and still waits (the thread's synced request is
  /// this one), with no answer sent from here yet: the ask's row (its card in the thread, and a needs-you card while
  /// its chat isn't on screen). Answered here, it goes to that Mac, where the first answer wins.
  public func remoteOpenAsk(_ thread: AgentThread) -> AgentThreadEvent? {
    guard thread.isRemote, thread.archivedAt == nil, let pending = thread.pendingRequest?.id else { return nil }
    let events = agentThreadEvents(thread.id)
    guard let ask = events.last(where: { $0.kind == .ask && $0.requestID == pending }),
          !events.contains(where: { $0.kind == .answer && $0.requestID == pending && $0.author == .person }) else { return nil }
    return ask
  }

  /// Adds an event at the end of a kept thread, and moves the thread's times: a message (the agent's or the person's)
  /// moves `lastMessageAt`, anything moves `lastActivityAt`. Nil for a thread that isn't kept.
  @discardableResult
  public func addAgentThreadEvent(_ threadID: UUID, kind: AgentThreadEvent.Kind, author: AgentThreadEvent.Author, text: String,
                                  requestID: UUID? = nil, delivery: AgentThreadEvent.Delivery? = nil, id: UUID = UUID(),
                                  now: Date = Date(), fromMac: String? = nil, attachments: [AgentAttachment] = []) -> AgentThreadEvent? {
    guard agentThread(threadID) != nil else { return nil }
    let event = AgentThreadEvent(id: id, threadID: threadID, kind: kind, author: author,
                                 text: author == .agent ? AgentThreadEvent.clipped(text) : text, requestID: requestID,
                                 createdAt: now, delivery: delivery, fromMac: fromMac, attachments: attachments)
    agentThreadEvents[threadID, default: []].append(event)
    agentThreadEvents[threadID]?.sort(by: AgentThreadEvent.inOrder)
    changeLog.touchAgentThreadEvent(event.id)
    updateAgentThread(threadID) { thread in
      if kind != .step { thread.lastMessageAt = now }
      thread.lastActivityAt = now
    }
    return event
  }

  /// Keeps an event as it is (another Mac's, a mirrored Dew Agent turn), in order, without moving its thread's times. Nil
  /// for a thread that isn't kept, or an id kept already.
  @discardableResult
  public func insertAgentThreadEvent(_ event: AgentThreadEvent) -> AgentThreadEvent? {
    guard agentThread(event.threadID) != nil, agentThreadEvent(event.id) == nil else { return nil }
    agentThreadEvents[event.threadID, default: []].append(event)
    agentThreadEvents[event.threadID]?.sort(by: AgentThreadEvent.inOrder)
    changeLog.touchAgentThreadEvent(event.id)
    return event
  }

  /// An event kept already, as given (its thread and id the same); recorded only when something changed.
  func replaceAgentThreadEvent(_ event: AgentThreadEvent) {
    updateAgentThreadEvent(event.id) { kept in
      guard kept.threadID == event.threadID else { return }
      kept = event
    }
    agentThreadEvents[event.threadID]?.sort(by: AgentThreadEvent.inOrder)
  }

  /// An event that went (another Mac took it back): recorded.
  func removeAgentThreadEvent(_ id: UUID) {
    for (threadID, events) in agentThreadEvents {
      guard let i = events.firstIndex(where: { $0.id == id }) else { continue }
      agentThreadEvents[threadID]?.remove(at: i)
      changeLog.touchAgentThreadEvent(id)
      return
    }
  }

  /// Changes an event; recorded only when something changed.
  public func updateAgentThreadEvent(_ id: UUID, _ change: (inout AgentThreadEvent) -> Void) {
    for (threadID, events) in agentThreadEvents {
      guard let i = events.firstIndex(where: { $0.id == id }) else { continue }
      var event = events[i]
      change(&event)
      guard event != events[i] else { return }
      agentThreadEvents[threadID]?[i] = event
      changeLog.touchAgentThreadEvent(id)
      return
    }
  }

  /// The person's replies `dew replies` hasn't handed the agent yet, oldest first; with `claim`, handed over now (each
  /// once), written before they're returned.
  public func unclaimedAgentReplies(_ threadID: UUID, claim: Bool, now: Date = Date()) -> [AgentThreadEvent] {
    let waiting = agentThreadEvents(threadID).filter(\.isPullable)
    guard claim else { return waiting }
    for reply in waiting {
      updateAgentThreadEvent(reply.id) {
        $0.claimedAt = now
      }
    }
    return waiting.map { reply in agentThreadEvent(reply.id) ?? reply }
  }

  /// "Continue in Dew" takes this reply only while it's still the agent's to pull (the person's,
  /// waiting, unclaimed), and in the same step, so a `dew replies` poll and a Continue never both get it. Reserved, it's
  /// `sending` and claimed: no poll hands it over. Nil when it isn't pullable any more (a poll claimed it first).
  public func reserveAgentReply(_ id: UUID, note: String, now: Date = Date()) -> AgentThreadEvent? {
    guard let event = agentThreadEvent(id), event.isPullable else { return nil }
    updateAgentThreadEvent(id) {
      $0.claimedAt = now
      $0.delivery = .sending
      $0.deliveryNote = note
    }
    return agentThreadEvent(id)
  }

  /// A reserved reply given back after a definite failure before anything reached the agent: pull again, unclaimed, so
  /// the next `dew replies` takes it. Only one still reserved (`sending` or `queued`, claimed): one the agent may have
  /// had stays as it is.
  public func releaseAgentReply(_ id: UUID, note: String) {
    guard let event = agentThreadEvent(id), event.kind == .reply, event.author == .person, event.claimedAt != nil,
          event.delivery == .sending || event.delivery == .queued else { return }
    updateAgentThreadEvent(id) {
      $0.delivery = .pull
      $0.claimedAt = nil
      $0.deliveryNote = note
    }
  }

  /// The events as saved, without recording changes (session restore). Repeated ids keep the first; events of threads
  /// that aren't kept are left out.
  public func restoreAgentThreadEvents(_ restored: [AgentThreadEvent]) {
    var seen = Set<UUID>()
    let kept = Set(agentThreads.map(\.id))
    var byThread: [UUID: [AgentThreadEvent]] = [:]
    for event in restored where kept.contains(event.threadID) && seen.insert(event.id).inserted {
      byThread[event.threadID, default: []].append(event)
    }
    agentThreadEvents = byThread.mapValues { $0.sorted(by: AgentThreadEvent.inOrder) }
  }

  /// A thread removed: its events go with it (its rows go with the thread's, `ON DELETE CASCADE`).
  func dropAgentThreadEvents(_ threadID: UUID) {
    agentThreadEvents[threadID] = nil
  }
}
