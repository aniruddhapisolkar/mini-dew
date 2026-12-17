import Foundation

/// Agents' threads as live sync's records: `agentthread` (the thread, never its tab, folder, session or conversation),
/// `agentevent` (what happened in
/// it, one each; not in `structure`, so a join or a trim never takes one for deleted) and `agentretired` (a thread taken
/// back for good; never deleted, not in `structure`). Each record stays within the server's 16 KiB (no server change).
extension LiveSyncRecords {
  public nonisolated static let agentThread = "agentthread"
  public nonisolated static let agentEvent = "agentevent"
  /// A thread deleted, or whose source turned private (`BrowserLibrary.retiredAgentThreads`): its field `at` (seconds),
  /// and `private` (true) when its source turned private (`BrowserLibrary.privatelyRetiredAgentThreads`).
  public nonisolated static let agentRetired = "agentretired"

  /// The server's limit for a record (`live.ts` `MAX_RECORD_BYTES`), less room for what a push adds around the fields.
  public nonisolated static let maxRecordBytes = 16 * 1024 - 512
  /// A waiting request's words on a thread's record: the card says the rest.
  nonisolated static let maxPendingTitleBytes = 1024
  /// A thread's words and its agent's and Mac's names on its record (the person may name a chat, and their Mac, at any
  /// length). Each is cut to its share as the record is written (`clipped`, escapes counted), so with the rest (ids,
  /// times, kinds) a thread's record is never near `maxRecordBytes`.
  nonisolated static let maxTitleBytes = 1024
  nonisolated static let maxNameBytes = 256

  // MARK: Threads

  /// A thread as its record, or nil when it doesn't sync (`BrowserLibrary.agentThreadSyncs`). This Mac's own thread names
  /// this Mac when it has no Mac yet (stamped on its first upload, `settleAgentThreadSync`). Which Mac runs it and what
  /// its run is doing (`execution`, `executionMac`, `executionMacName`) are only ever in the record of the Mac that runs
  /// it: another Mac's thread's record leaves them out, and only ever changes the row that Mac made (`LiveSyncService`
  /// never makes it from here). Its words and names are cut to their shares (`maxTitleBytes`,
  /// `maxNameBytes`, `maxPendingTitleBytes`, escapes counted), so a thread's record always fits.
  static func agentThreadRecord(_ thread: AgentThread, in sources: LiveSyncSources) -> LiveFields? {
    guard sources.library.agentThreadSyncs(thread) else { return nil }
    // This Mac's New chat goes up at its first question: before, it's nothing another Mac could show.
    // Nothing is written meanwhile (as for a thread not syncing now, `agentRecords`), so one an older build sent up stays
    // until it's deleted here (`BrowserActions.removeEmptyHubChats`).
    if !thread.isRemote, thread.isUnstartedHubChat { return nil }
    var fields: LiveFields = [
      "kind": .string(thread.kind.rawValue),
      "agentName": .string(clipped(thread.agentName, to: maxNameBytes)),
      "title": LiveValue(thread.title.map { clipped($0, to: maxTitleBytes) }),
      "titleSource": LiveValue(thread.titleSource?.rawValue),
      "sourceWorkspace": LiveValue(thread.sourceWorkspaceID),
      "sourceProfile": LiveValue(thread.sourceProfileID),
      "surface": .string(thread.surface.rawValue),
      "archived": LiveValue(seconds(thread.archivedAt)),
      "readAt": LiveValue(seconds(thread.readAt)),
      "usedAt": LiveValue(seconds(thread.usedAt)),
      "created": .number(thread.createdAt.timeIntervalSince1970),
      "lastMessage": LiveValue(seconds(thread.lastMessageAt)),
      "lastActivity": LiveValue(seconds(thread.lastActivityAt)),
    ]
    guard !thread.isRemote else { return fields }
    let mac = thread.executionMacID ?? sources.deviceID
    fields["executionMac"] = LiveValue(mac)
    let macName = thread.executionMacName ?? (mac != nil && mac == sources.deviceID ? sources.deviceName : nil)
    fields["executionMacName"] = LiveValue(macName.map { clipped($0, to: maxNameBytes) })
    fields["execution"] = executionValue(thread)
    return fields
  }

  /// What its run is doing: its state, run, and the request it waits on (its words cut to `maxPendingTitleBytes`).
  static func executionValue(_ thread: AgentThread) -> LiveValue {
    .object([
      "state": .string(thread.state.rawValue),
      "runId": LiveValue(thread.runID),
      "pendingId": LiveValue(thread.pendingRequest?.id),
      "pendingTitle": LiveValue(thread.pendingRequest.map { clipped($0.title, to: maxPendingTitleBytes) }),
    ])
  }

  // MARK: Events

  /// An event as its record, or nil when its thread doesn't sync (or isn't here). The person's words go as they are:
  /// one too long for a record never got in (`agentReplyTooLong`); an agent's were cut when they were kept.
  static func agentEventRecord(_ event: AgentThreadEvent, in library: BrowserLibrary) -> LiveFields? {
    guard let thread = library.agentThread(event.threadID), library.agentThreadSyncs(thread) else { return nil }
    var fields = agentEventFields(event)
    // A delivery's long note (another app's words) is cut to the room the reply leaves, never the reply.
    if !fits(fields), let note = event.deliveryNote {
      fields["deliveryNote"] = .string("")
      fields["deliveryNote"] = .string(clipped(note, to: maxRecordBytes - recordBytes(fields)))
    }
    return fits(fields) ? fields : nil
  }

  static func agentEventFields(_ event: AgentThreadEvent) -> LiveFields {
    [
      "thread": .string(event.threadID.uuidString),
      "kind": .string(event.kind.rawValue),
      "author": .string(event.author.rawValue),
      "text": .string(event.text),
      "requestId": LiveValue(event.requestID),
      "created": .number(event.createdAt.timeIntervalSince1970),
      "claimed": LiveValue(seconds(event.claimedAt)),
      "delivery": LiveValue(event.delivery?.rawValue),
      "deliveryNote": LiveValue(event.deliveryNote),
      "fromMac": LiveValue(event.fromMac),
    ]
  }

  /// Why the person's words can't go to an agent on another Mac, or nil when they fit a record (checked
  /// before they're taken, with what to do about it). `answer`: their answer to a question an agent asks
  /// (`dew ask-human`), kept in a synced thread.
  public static func agentReplyTooLong(_ text: String, thread: UUID, answer: Bool = false) -> String? {
    let event = AgentThreadEvent(threadID: thread, kind: answer ? .answer : .reply, author: .person, text: text, requestID: UUID(),
                                 delivery: .sending, deliveryNote: String(repeating: "x", count: 120), fromMac: String(repeating: "x", count: 64))
    let size = recordBytes(agentEventFields(event))
    guard size > maxRecordBytes else { return nil }
    let room = maxRecordBytes - (size - text.utf8.count)
    let sizes = "(\(kilobytes(text.utf8.count)) KB; up to \(kilobytes(room)) KB)"
    return answer ? "This answer is too long to keep in this chat on your other Macs \(sizes). Shorten it."
      : "This reply is too long to send to another Mac \(sizes). Shorten it, or send it in parts."
  }

  private static func kilobytes(_ bytes: Int) -> Int { max(1, Int((Double(bytes) / 1024).rounded())) }

  // MARK: Retired

  static func agentRetiredRecord(_ at: Date, sourcePrivate: Bool) -> LiveFields {
    sourcePrivate ? ["at": .number(at.timeIntervalSince1970), "private": .bool(true)] : ["at": .number(at.timeIntervalSince1970)]
  }

  static func agentRetiredRecord(_ id: UUID, in library: BrowserLibrary) -> LiveFields? {
    library.retiredAgentThreads[id].map { agentRetiredRecord($0, sourcePrivate: library.privatelyRetiredAgentThreads.contains(id)) }
  }

  // MARK: Sizes

  /// A record's size as a push sends it (`{field: [value, time]}`, as JSON, UTF-8: never less than the server counts).
  nonisolated static func recordBytes(_ fields: LiveFields) -> Int {
    let set = fields.mapValues { LiveValue.array([$0, .number(1_800_000_000_000)]) }
    return (try? JSONEncoder().encode(set).count) ?? .max
  }

  nonisolated static func fits(_ fields: LiveFields) -> Bool { recordBytes(fields) <= maxRecordBytes }

  /// `text` cut to `bytes` as a push writes it (JSON: an escaped character counts as its escape), with "…" when cut.
  nonisolated static func clipped(_ text: String, to bytes: Int) -> String {
    var used = 0
    var end = text.startIndex
    var cut: String.Index?
    for i in text.indices {
      let n = text[i].unicodeScalars.reduce(0) { $0 + escapedBytes($1) }
      if cut == nil, used + n > bytes - 3 { cut = end }
      used += n
      if used > bytes { return String(text[..<(cut ?? end)]) + "…" }
      end = text.index(after: i)
    }
    return text
  }

  /// A character's bytes in JSON as `JSONEncoder` writes it, or more: `"`, `\`, `/`, tab and newlines escaped in two,
  /// any other control character counted as `\uXXXX`.
  private nonisolated static func escapedBytes(_ scalar: Unicode.Scalar) -> Int {
    switch scalar.value {
    case 0x22, 0x5C, 0x2F, 0x09, 0x0A, 0x0D: return 2
    case 0..<0x20: return 6
    default: return String(scalar).utf8.count
    }
  }

  // MARK: Records by item

  /// The records of the threads, events and retirements the change log names, and of the threads whose source
  /// workspace changed (it may have turned private).
  static func agentRecords(for drained: ModelChangeLog.Drained, in sources: LiveSyncSources) -> [LiveRecordKey: LiveFields?] {
    let library = sources.library
    var out: [LiveRecordKey: LiveFields?] = [:]
    var threads = drained.agentThreads
    var events = drained.agentThreadEvents
    if !drained.workspaces.isEmpty {
      let changed = Set(drained.workspaces.map(\.id))
      for thread in library.agentThreads where thread.sourceWorkspaceID.map(changed.contains) == true {
        threads.insert(thread.id)
        // Its source back (an undo): its events as they are now, changes made while it didn't sync included.
        if library.agentThreadSyncs(thread) { events.formUnion(library.agentThreadEvents(thread.id).map(\.id)) }
      }
    }
    for id in threads {
      let key = LiveRecordKey(agentThread, id.uuidString)
      guard let thread = library.agentThread(id) else {
        out[key] = .some(nil)
        continue
      }
      if let fields = agentThreadRecord(thread, in: sources) {
        out[key] = .some(fields)
      } else if library.retiredAgentThreads[id] != nil {
        out[key] = .some(nil)
      }
      // Here but not syncing now (its source workspace removed, which an undo brings back): nothing is written, so the
      // other Macs keep it and its events; taking it off the account is its retirement's.
    }
    for id in events {
      let key = LiveRecordKey(agentEvent, id.uuidString)
      guard let event = library.agentThreadEvent(id) else {
        out[key] = .some(nil)
        continue
      }
      // A thread that doesn't sync now writes nothing of its events: only its retirement takes them off the account
      // (`withAgentChildren`), not a source that's gone for a while.
      guard let thread = library.agentThread(event.threadID), library.agentThreadSyncs(thread) else { continue }
      // One that can't fit even with its note cut isn't written: a tombstone would take it off the other Macs.
      guard let fields = agentEventRecord(event, in: library) else { continue }
      out[key] = .some(fields)
    }
    if drained.settings.contains(SettingKey.retiredAgentThreads) {
      for id in library.retiredAgentThreads.keys { out[LiveRecordKey(agentRetired, id.uuidString)] = .some(agentRetiredRecord(id, in: library)) }
    }
    return out
  }

  /// Threads here, not retired, that don't sync for now (their source workspace removed, which an undo brings back), and
  /// their events: a full comparison (`LiveSyncEngine.diffAll`, at a relaunch or sync turned on again) leaves their rows
  /// alone, as a change does (`agentRecords`), so the other Macs keep them.
  static func heldAgentRecords(_ sources: LiveSyncSources) -> Set<String> {
    let library = sources.library
    var out = Set<String>()
    for thread in library.agentThreads where library.retiredAgentThreads[thread.id] == nil && agentThreadRecord(thread, in: sources) == nil {
      out.insert(LiveRecordKey(agentThread, thread.id.uuidString).string)
      for event in library.agentThreadEvents(thread.id) { out.insert(LiveRecordKey(agentEvent, event.id.uuidString).string) }
    }
    return out
  }

  /// Every thread, event and retirement that syncs.
  static func allAgentRecords(_ sources: LiveSyncSources) -> [LiveRecordKey: LiveFields] {
    let library = sources.library
    var out: [LiveRecordKey: LiveFields] = [:]
    for thread in library.agentThreads {
      guard let fields = agentThreadRecord(thread, in: sources) else { continue }
      out[LiveRecordKey(agentThread, thread.id.uuidString)] = fields
      for event in library.agentThreadEvents(thread.id) {
        if let r = agentEventRecord(event, in: library) { out[LiveRecordKey(agentEvent, event.id.uuidString)] = r }
      }
    }
    for id in library.retiredAgentThreads.keys { out[LiveRecordKey(agentRetired, id.uuidString)] = agentRetiredRecord(id, in: library) }
    return out
  }

  /// One of them by its key, as this Mac has it now.
  static func agentRecord(for key: LiveRecordKey, in sources: LiveSyncSources) -> LiveFields? {
    let library = sources.library
    guard let id = UUID(uuidString: key.id) else { return nil }
    switch key.collection {
    case agentThread: return library.agentThread(id).flatMap { agentThreadRecord($0, in: sources) }
    case agentEvent: return library.agentThreadEvent(id).flatMap { agentEventRecord($0, in: library) }
    case agentRetired: return agentRetiredRecord(id, in: library)
    default: return nil
    }
  }

  /// The thread a record of `agentthread`, `agentevent` or `agentretired` belongs to (an event's from its fields).
  nonisolated static func agentThreadID(of key: LiveRecordKey, fields: LiveFields?) -> UUID? {
    switch key.collection {
    case agentThread, agentRetired: return UUID(uuidString: key.id)
    case agentEvent: return fields?["thread"]?.string.flatMap(UUID.init(uuidString:))
    default: return nil
    }
  }
}
