import Foundation
import Observation

/// Approving another device for the account's key, on
/// live sync's records (`keyjoin`, `SyncJoin`): this Mac asking for the key when it has none, and answering, showing and
/// sealing to another device's request when it has the key. `LiveSyncService` hands it the `keyjoin` rows that come
/// down, sends what it queues (`outbox`), and tells it what the server refused.
///
/// The one-off keys live in memory only: after a relaunch an open request can't go on (Ask again makes another).
///
/// **Every exchange needs a person.** A server in the middle could otherwise collect fresh
/// one-off keys and work through the six digits offline until they match. So this Mac answers another device's request
/// only when the person asks to see the numbers (`showNumbers`), at most 5 times an hour; and it asks for the key by
/// itself at most once an hour, and 5 times an hour with Ask again. Both are counted here, kept across launches
/// (`defaults`): the server's own limits don't count against a server that cheats.
///
/// The iOS app compiles it by path too: it only asks (it never has the key to answer with).
@MainActor
@Observable
public final class LiveKeyRequests {
  /// This Mac asking for the account's key.
  public enum Ask: Equatable, Sendable {
    /// Not asking (it has the key, or the account isn't sealed).
    case none
    /// Asked: the digits once a Mac has answered (nil until then).
    case waiting(digits: String?)
    /// Not asked: it asked by itself within the hour, so the person asks (Ask).
    case notAsked
    /// The other Mac pressed Don't allow.
    case refused
    /// 15 minutes went by with no Allow.
    case unanswered
    /// Too many requests this hour (5).
    case limited
    /// The answer didn't hold (a key that changed, or a seal that doesn't open): ask again.
    case failed
  }

  /// Another device's request this Mac shows (its Needs you card).
  public struct Approval: Identifiable, Equatable, Sendable {
    /// Where the card is.
    public enum Stage: Equatable, Sendable {
      /// Not answered: Show numbers (the person's), or Don't allow.
      case asking
      /// Answered here; the asking device's key is on its way.
      case checking
      /// The six digits: Allow or Don't allow.
      case digits(String)
      /// Another Mac answered first: answer there (its model).
      case elsewhere(String)
      /// This Mac answered 5 requests this hour: no more numbers until it's past.
      case tooMany
    }

    /// The asking device's id (its request's).
    public let id: String
    /// The request's commitment: a request a device makes again (a relaunch) is another request, with another card.
    public let commit: String
    /// Its model ("MacBook Air").
    public let name: String
    public let stage: Stage

    /// The six digits, once its key is revealed and matches its commitment.
    public var digits: String? { if case .digits(let digits) = stage { digits } else { nil } }
    /// Another Mac answered first (its model).
    public var answeredOn: String? { if case .elsewhere(let name) = stage { name } else { nil } }

    public init(id: String, commit: String, name: String, stage: Stage) {
      self.id = id
      self.commit = commit
      self.name = name
      self.stage = stage
    }
  }

  /// The request a Mac shows (its Needs you card): never one the person closed (a request, not a device: one
  /// made again by the same device shows), and one that still needs answering before an "… is showing the numbers", so
  /// neither hides another device's request.
  public nonisolated static func shown(_ approvals: [Approval], closed: (Approval) -> Bool) -> Approval? {
    let open = approvals.filter { !closed($0) }
    return open.first { $0.answeredOn == nil } ?? open.first
  }

  /// Whether another device's request bounces Dew's Dock icon (once, `.informationalRequest`: it stops when Dew comes
  /// forward): Dew is in the background, the request still waits for an answer, no notification can show it (macOS's
  /// permission is off, or was never given), and it hasn't drawn attention yet. In front, its card shows; with
  /// notifications on, the notification does.
  public nonisolated static func bouncesDock(inFront: Bool, notifies: Bool, stillOpen: Bool, alreadyBounced: Bool) -> Bool {
    !inFront && !notifies && stillOpen && !alreadyBounced
  }

  /// How many answers this Mac gives in an hour, across every request; how often it asks for the key.
  public nonisolated static let answersAnHour = 5
  public nonisolated static let asksAnHour = 5
  /// Asking by itself (without Ask): once an hour.
  public nonisolated static let ownAsksAnHour = 1
  /// Forgets this device's counts of answers and requests (tests only: each E2E starts from none).
  public nonisolated static func forgetCounts(in defaults: UserDefaults) {
    for key in [answersKey, asksKey, ownAsksKey, answeredRequestsKey] { defaults.removeObject(forKey: key) }
  }
  nonisolated static let answersKey = "sync.keyRequests.answered"
  /// The requests this Mac answered (Show numbers) and when, by asking device: kept across launches, so a request this
  /// Mac can't finish after a relaunch goes (`dropAnswersFromBefore`).
  nonisolated static let answeredRequestsKey = "sync.keyRequests.answeredRequests"
  nonisolated static let asksKey = "sync.keyRequests.asked"
  nonisolated static let ownAsksKey = "sync.keyRequests.askedByItself"

  public private(set) var ask: Ask = .none
  public private(set) var approvals: [Approval] = []

  /// This device's id (its own request is `keyjoin/<it>`) and model name.
  let device: String
  let name: String
  @ObservationIgnored public var now: () -> Date = Date.init
  /// Where the hour's answers and requests are counted, kept across launches (nil: this launch only, in tests).
  @ObservationIgnored public var defaults: UserDefaults?
  @ObservationIgnored private var counted: [String: [Double]] = [:]

  /// The request this Mac made, and the answer it took (the first it saw: one that changes after is refused).
  @ObservationIgnored private var asker: SyncJoin.Asker?
  @ObservationIgnored private var takenAnswer: String?
  @ObservationIgnored private var revealed = false
  /// The answers this Mac gave, by the asking device: for which request (its commitment), with which one-off key.
  @ObservationIgnored private var answers: [String: (commit: String, answerer: SyncJoin.Answerer)] = [:]
  /// Requests this Mac allowed or refused (by commitment): their cards are done here.
  @ObservationIgnored private var settled = Set<String>()
  /// Requests whose numbers the person asked to see (by commitment): only these are answered.
  @ObservationIgnored private var wanted = Set<String>()
  /// The account and key the last rows were taken with (Show numbers answers with them).
  @ObservationIgnored private var lastAccount: String?
  @ObservationIgnored private var lastKey: SyncKey?
  /// The newest row of each request.
  @ObservationIgnored private var rows: [String: LiveRow] = [:]
  /// Changes waiting to go up with the next push.
  @ObservationIgnored public private(set) var outbox: [LiveChange] = []

  public init(device: String, name: String = SyncJoin.modelName, defaults: UserDefaults? = nil) {
    self.device = device
    self.name = name
    self.defaults = defaults
  }

  private var nowMS: Double { (now().timeIntervalSince1970 * 1000).rounded() }

  // MARK: This device's own counts

  /// The times (ms) noted under `key` in the last hour.
  private func recent(_ key: String) -> [Double] {
    let all = defaults.map { $0.array(forKey: key) as? [Double] ?? [] } ?? counted[key] ?? []
    let since = nowMS - 3_600_000
    // A time ahead of the clock (the clock set back) counts as now.
    return all.filter { $0 > since }.map { min($0, nowMS) }
  }

  private func note(_ key: String) {
    let times = recent(key) + [nowMS]
    if let defaults { defaults.set(times, forKey: key) } else { counted[key] = times }
  }

  /// Takes the newest time noted under `key` back (a request that was taken back before anyone answered it).
  private func unnote(_ key: String) {
    let times = Array(recent(key).dropLast())
    if let defaults { defaults.set(times, forKey: key) } else { counted[key] = times }
  }

  // MARK: Asking

  /// Makes a request for the account's key (replacing this Mac's last one): every Mac with it is asked. `byItself`: not
  /// the person's Ask; once an hour, else it waits for Ask (`notAsked`). False when it didn't ask.
  @discardableResult
  public func startAsking(byItself: Bool = false) -> Bool {
    if byItself, recent(Self.ownAsksKey).count >= Self.ownAsksAnHour {
      if asker == nil {
        ask = .notAsked
        dropUnfinishable()
      }
      return false
    }
    guard recent(Self.asksKey).count < Self.asksAnHour else {
      asker = nil
      ask = .limited
      dropUnfinishable()
      return false
    }
    note(Self.asksKey)
    if byItself { note(Self.ownAsksKey) }
    let asker = SyncJoin.Asker()
    self.asker = asker
    takenAnswer = nil
    revealed = false
    ask = .waiting(digits: nil)
    let at = nowMS
    outbox.removeAll { $0.id == device }
    outbox.append(LiveChange(collection: SyncJoin.collection, id: device,
                             set: ["name": [.string(name), .number(at)], "commit": [.string(asker.commit), .number(at)], "made": [.number(at), .number(at)]],
                             create: true))
    return true
  }

  /// A request of this Mac's may still be open that it can never finish: one made before a relaunch or a reset, or
  /// before Ask ran into the hour's limit (its one-off keys are in memory only). It goes, so the other Macs' cards go too
  /// rather than wait on it for the rest of its 15 minutes, their Show numbers answering nothing. A delete of a request
  /// that isn't open changes nothing on the server.
  private func dropUnfinishable() {
    guard asker == nil else { return }
    queueDelete(device)
  }

  /// Requests this Mac answered before this launch (or before live sync last started) whose 15 minutes aren't up: its
  /// one-off keys went, so it can't show their digits or Allow. They go, so the asking device says nobody answered and can
  /// ask again, rather than both waiting it out. (A delete of one that's done, or that its device made again, changes
  /// nothing.) Call once the defaults are set.
  public func dropAnswersFromBefore() {
    guard let defaults, let answered = defaults.dictionary(forKey: Self.answeredRequestsKey) as? [String: Double] else { return }
    defaults.removeObject(forKey: Self.answeredRequestsKey)
    let since = nowMS - (SyncJoin.lifetime + 60) * 1000
    for (id, at) in answered where at > since && answers[id] == nil { queueDelete(id) }
  }

  private func noteAnswered(_ id: String) {
    guard let defaults else { return }
    var answered = defaults.dictionary(forKey: Self.answeredRequestsKey) as? [String: Double] ?? [:]
    let since = nowMS - (SyncJoin.lifetime + 60) * 1000
    answered = answered.filter { $0.value > since }
    answered[id] = nowMS
    defaults.set(answered, forKey: Self.answeredRequestsKey)
  }

  /// Live sync is stopping on this Mac (its sync turned off) with a request of its own that may be open on the server:
  /// the request's delete, for the service to send as it stops, so the other Macs' cards and notifications go now rather
  /// than at the end of its 15 minutes. Nil when there's none to take back (never sent, or already gone). A request
  /// taken back doesn't count against the hour's one by itself: turning sync back on asks again.
  public func withdrawal() -> LiveChange? {
    let queued = outbox.contains { $0.id == device && $0.delete != nil }
    let sent = rows[device].map { !$0.deleted } ?? (asker != nil && !outbox.contains { $0.id == device && $0.create == true })
    guard queued || sent else { return nil }
    if asker != nil { unnote(Self.ownAsksKey) }
    return LiveChange(collection: SyncJoin.collection, id: device, delete: nowMS)
  }

  /// Whether this Mac has asked since it found it needs the key (it asks once by itself; then Ask again).
  public var hasAsked: Bool { asker != nil || ask != .none }

  /// The key came another way (the recovery code): the request goes.
  public func stopAsking() {
    // A request not sent yet doesn't go at all (it would ask the other Macs for a key this Mac has).
    outbox.removeAll { $0.id == device && $0.create == true }
    if asker != nil, rows[device]?.deleted == false { queueDelete(device) }
    asker = nil
    ask = .none
  }

  // MARK: Answering

  /// Show numbers, on the card (the person's): this Mac answers the request with a one-off key of its own, so both
  /// devices can work out the digits. At most 5 an hour (`tooMany` after). False when it didn't answer.
  @discardableResult
  public func showNumbers(_ id: String) -> Bool {
    guard let row = rows[id], !row.deleted, let commit = row.fields["commit"]?.string, row.fields["answer"]?.string == nil,
          !settled.contains(commit), lastKey != nil else { return false }
    guard recent(Self.answersKey).count < Self.answersAnHour else {
      showOthers(account: lastAccount ?? "", key: lastKey)
      return false
    }
    note(Self.answersKey)
    noteAnswered(id)
    wanted.insert(commit)
    let answerer = SyncJoin.Answerer()
    answers[id] = (commit, answerer)
    outbox.append(LiveChange(collection: SyncJoin.collection, id: id,
                             set: ["answer": [.string(answerer.answer), .number(nowMS)], "by": [.string(device), .number(nowMS)],
                                   "byName": [.string(name), .number(nowMS)]]))
    showOthers(account: lastAccount ?? "", key: lastKey)
    return true
  }

  /// Allow: the account's key, sealed to the asking device. False when the card isn't this Mac's to allow (the digits
  /// not shown yet, or another Mac answered).
  @discardableResult
  func allow(_ id: String, key: SyncKey, account: String) -> Bool {
    guard let row = rows[id], !row.deleted, let commit = row.fields["commit"]?.string, let mine = answers[id], mine.commit == commit,
          row.fields["by"]?.string == device, let pub = row.fields["pub"]?.string, let nonce = row.fields["nonce"]?.string,
          let sealed = mine.answerer.seal(key, commit: commit, pub: pub, nonce: nonce, account: account, device: id) else { return false }
    settled.insert(commit)
    outbox.append(LiveChange(collection: SyncJoin.collection, id: id, set: ["sealed": [.string(sealed), .number(nowMS)]]))
    approvals.removeAll { $0.id == id }
    return true
  }

  /// Don't allow. Before this Mac answered, the card just goes here (the request runs out).
  func refuse(_ id: String) {
    guard let row = rows[id], let commit = row.fields["commit"]?.string else {
      approvals.removeAll { $0.id == id }
      return
    }
    settled.insert(commit)
    guard row.fields["by"]?.string == device else {
      approvals.removeAll { $0.id == id }
      return
    }
    outbox.append(LiveChange(collection: SyncJoin.collection, id: id, set: ["refused": [.number(nowMS), .number(nowMS)]]))
    approvals.removeAll { $0.id == id }
  }

  // MARK: What came down, what went up

  /// The `keyjoin` rows of a page. `key`: this Mac's copy of the account's key when the server has confirmed it (it
  /// answers and seals only then). `keyID`: the key the account names. Returns the account's key when a request of this
  /// Mac's was allowed and it opened.
  public func take(_ incoming: [LiveRow], account: String, key: SyncKey?, keyID: String?) -> SyncKey? {
    lastAccount = account
    lastKey = key
    guard !incoming.isEmpty else { return nil }
    for row in incoming where row.collection == SyncJoin.collection { rows[row.id] = row }
    let got = takeOwn(account: account, keyID: keyID)
    showOthers(account: account, key: key)
    return got
  }

  private func takeOwn(account: String, keyID: String?) -> SyncKey? {
    guard let asker, let row = rows[device] else { return nil }
    // A new request still waiting to go up (Ask again) replaces the last one whole: the last one's delete coming down
    // meanwhile isn't this one's end.
    if row.deleted, outbox.contains(where: { $0.id == device && $0.create == true }) { return nil }
    if row.deleted {
      // Gone before it was done: it ran out, or another Mac took it away after Don't allow.
      if case .waiting = ask { ask = .unanswered }
      self.asker = nil
      return nil
    }
    // An older request of this Mac's (before a relaunch, or replaced): not this one.
    guard row.fields["commit"]?.string == asker.commit else { return nil }
    if let refused = row.fields["refused"], refused != .null {
      return finish(.refused)
    }
    guard let answer = row.fields["answer"]?.string else { return nil }
    // The first answer is the one this Mac revealed its key to: another one after is someone in the middle.
    if let taken = takenAnswer, taken != answer { return finish(.failed) }
    guard let digits = asker.digits(answer: answer, account: account) else { return finish(.failed) }
    takenAnswer = answer
    if !revealed {
      revealed = true
      outbox.append(LiveChange(collection: SyncJoin.collection, id: device,
                               set: ["pub": [.string(asker.pub), .number(nowMS)], "nonce": [.string(asker.nonce), .number(nowMS)]]))
    }
    ask = .waiting(digits: digits)
    guard let sealed = row.fields["sealed"]?.string, let keyID else { return nil }
    guard let key = asker.open(sealed, answer: answer, account: account, device: device, keyID: keyID) else { return finish(.failed) }
    _ = finish(.none)
    return key
  }

  /// This Mac's request is over: it goes, and the page says how it ended.
  private func finish(_ end: Ask) -> SyncKey? {
    queueDelete(device)
    asker = nil
    ask = end
    return nil
  }

  private func showOthers(account: String, key: SyncKey?) {
    var shown: [Approval] = []
    for (id, row) in rows where id != device {
      guard !row.deleted, let commit = row.fields["commit"]?.string, let name = row.fields["name"]?.string, !settled.contains(commit),
            row.fields["refused"].map({ $0 == .null }) ?? true, row.fields["sealed"] == nil, !isExpired(row) else {
        answers[id] = nil
        continue
      }
      // Only a Mac that can send the key shows the card, and answers only on Show numbers.
      guard key != nil else { continue }
      guard let answer = row.fields["answer"]?.string else {
        let stage: Approval.Stage = answers[id]?.commit == commit ? .checking
          : recent(Self.answersKey).count >= Self.answersAnHour ? .tooMany : .asking
        shown.append(Approval(id: id, commit: commit, name: name, stage: stage))
        continue
      }
      // Answered by this Mac before a relaunch: its one-off key went with it, so it can't show the digits or Allow. The
      // request goes, so the asking device says nobody answered and can ask again, rather than both waiting it out.
      if row.fields["by"]?.string == device, answers[id]?.commit != commit {
        answers[id] = nil
        settled.insert(commit)
        queueDelete(id)
        continue
      }
      guard row.fields["by"]?.string == device, let mine = answers[id], mine.commit == commit, mine.answerer.answer == answer,
            wanted.contains(commit) else {
        shown.append(Approval(id: id, commit: commit, name: name, stage: .elsewhere(row.fields["byName"]?.string ?? "another Mac")))
        continue
      }
      guard let pub = row.fields["pub"]?.string, let nonce = row.fields["nonce"]?.string else {
        shown.append(Approval(id: id, commit: commit, name: name, stage: .checking))
        continue
      }
      // A key that doesn't match its commitment: not the device that asked. Refused, never shown.
      guard let digits = mine.answerer.digits(commit: commit, pub: pub, nonce: nonce, account: account) else {
        refuse(id)
        continue
      }
      shown.append(Approval(id: id, commit: commit, name: name, stage: .digits(digits)))
    }
    shown.sort { $0.id < $1.id }
    if approvals != shown { approvals = shown }
  }

  /// Past its 15 minutes by this Mac's clock (with a minute's grace for clocks that differ): the server takes it away too.
  private func isExpired(_ row: LiveRow) -> Bool {
    guard let opened = row.fields["opened"]?.number else { return false }
    return nowMS > opened + (SyncJoin.lifetime + 60) * 1000
  }

  /// Expired cards go even without a new row (the clock moved on).
  public func tick(account: String, key: SyncKey?) {
    lastAccount = account
    lastKey = key
    // Past the hour's 5: once the hour has gone by, Ask is offered again.
    if ask == .limited, recent(Self.asksKey).count < Self.asksAnHour { ask = .notAsked }
    showOthers(account: account, key: key)
  }

  private func queueDelete(_ id: String) {
    outbox.removeAll { $0.id == id && $0.delete == nil && $0.create == true }
    outbox.append(LiveChange(collection: SyncJoin.collection, id: id, delete: nowMS))
  }

  /// The changes the last push carried went (each goes once, taken or refused); what the server refused: a request
  /// over the hour's 5 ("limited"), one that ran out or another Mac answered ("stale").
  public func sent(_ changes: [LiveChange], rejected: [DewAPIClient.LivePage.Rejected]) {
    for change in changes { if let i = outbox.firstIndex(of: change) { outbox.remove(at: i) } }
    for r in rejected where r.collection == SyncJoin.collection {
      if r.id == device {
        switch r.reason {
        case "limited": asker = nil; ask = .limited
        case "stale" where asker != nil: asker = nil; ask = .unanswered
        default: break
        }
      } else if r.reason == "stale", let id = r.id {
        // Another Mac answered first, or the request ran out: the card follows the server's row.
        answers[id] = nil
      }
    }
  }

  /// A new epoch, another account, or live sync off: nothing carries over.
  public func reset() {
    asker = nil
    takenAnswer = nil
    revealed = false
    answers = [:]
    settled = []
    wanted = []
    rows = [:]
    outbox = []
    if ask != .none { ask = .none }
    if !approvals.isEmpty { approvals = [] }
  }
}
