import Foundation

/// Where the app's code reports what happened: `Analytics.capture(.pageClosed)`. Nothing is sent unless the app
/// installed a client (`client`), which only someone's own published Dew does (docs/analytics.md, "Who sends").
@MainActor
public enum Analytics {
  public static var client: AnalyticsClient?

  /// The event isn't even built when nothing would send it.
  public static func capture(_ event: @autoclosure () -> AnalyticsEvent) {
    guard let client else { return }
    client.capture(event())
  }

  /// An event of an account that isn't the open one yet (a sign-in whose data opens next): sent as that account's,
  /// once its data is open (`AnalyticsClient.dataOpened`).
  public static func capture(_ event: @autoclosure () -> AnalyticsEvent, asAccount id: String) {
    guard let client else { return }
    client.capture(event(), asAccount: id)
  }
}

/// Sends `AnalyticsEvent`s to PostHog (docs/analytics.md): by the Dew account when signed in, else by a random id made
/// on this Mac that joins the account at sign-in. Events wait in a small queue and go once an hour, in batches; what
/// waits is kept on disk, so a quit or a crash keeps it for the next launch. Off (Settings › General › "Share usage
/// stats"), nothing is queued: what already waited goes if the person turned it off here, else it's dropped. Every event
/// says who did it (`by`: the person, an agent through the `dew` tool, or Dew Agent).
@MainActor
public final class AnalyticsClient {
  public struct Config: Sendable, Equatable {
    /// The PostHog project's key ("phc_…": write-only, public by design, as on any website that uses PostHog).
    public var projectKey: String
    /// PostHog's US cloud, where the company's other projects live.
    public var host: URL
    public var appVersion: String
    public var appBuild: String
    public var osVersion: String
    /// "Mac16,1".
    public var macModel: String
    /// Events sent at once, at most.
    public var batchSize = 50
    /// Events that go as soon as there are this many, without waiting for `flushInterval`: only a very busy hour, so
    /// nothing is dropped for the cap.
    public var flushAt = 500
    /// How long events wait, from the oldest one waiting: they go in a batch once an hour.
    public var flushInterval: Duration = .seconds(3600)
    /// After a try that didn't reach PostHog (offline), the next one: not at every new event.
    public var retryInterval: Duration = .seconds(300)
    /// How soon what waits is written to disk after it changes: a crash or a force quit loses at most this much.
    /// Zero writes at once.
    public var saveDelay: Duration = .seconds(10)
    /// The most events kept while PostHog can't be reached; the oldest go first.
    public var queueLimit = 2000

    public init(projectKey: String, host: URL = Config.usHost, appVersion: String, appBuild: String, osVersion: String, macModel: String) {
      self.projectKey = projectKey; self.host = host; self.appVersion = appVersion; self.appBuild = appBuild
      self.osVersion = osVersion; self.macModel = macModel
    }

    /// This build on this Mac.
    public static func current(projectKey: String, info: [String: Any]? = Bundle.main.infoDictionary) -> Config {
      let v = ProcessInfo.processInfo.operatingSystemVersion
      return Config(projectKey: projectKey, appVersion: AppVersion.value("CFBundleShortVersionString", in: info) ?? "unknown",
                    appBuild: AppVersion.value("CFBundleVersion", in: info) ?? "unknown",
                    osVersion: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
                    macModel: ReportDetails.sysctlString("hw.model") ?? "unknown")
    }

    public static let usHost = URL(string: "https://us.i.posthog.com")!

    /// `DO_NOT_TRACK` set in Dew's environment (the console convention, consoledonottrack.com): no
    /// analytics for the whole life of that launch, whatever the switch says. Any value but empty, "0" or "false".
    public static func doNotTrack(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
      guard let value = environment["DO_NOT_TRACK"]?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
      return !["", "0", "false"].contains(value)
    }
    /// The PostHog project this build sends to: `DEW_POSTHOG_KEY` when it was built (Config/Backend.xcconfig, carried in
    /// the Info.plist's `DewPostHogKey`). Empty, as in a build made without one or with the setting left unexpanded
    /// (`$(…)`): no analytics client.
    public static func bundledProjectKey(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
      let key = (info?["DewPostHogKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return key.hasPrefix("$(") ? "" : key
    }
  }

  /// What waits, kept in the data root (the Mac's, so the account data's sweep leaves it: `AccountDataFolders.machineItems`).
  nonisolated public static let queueFileName = "analytics-queue.json"

  /// This Mac's settings (`MachineSettings`: every key starts with "analytics.").
  public enum Keys {
    public static let anonymousID = "analytics.anonymousID"
    /// This Mac's own random id, on every event as `$device_id`: kept across sign-ins and sign-outs, so one person's
    /// Macs can be told apart. Never made from the hardware.
    public static let deviceID = "analytics.deviceID"
    /// The account this Mac's anonymous id was joined to (`$identify` sent).
    public static let identifiedAs = "analytics.identifiedAs"
    public static let launched = "analytics.launched"
    public static let lastBuild = "analytics.lastBuild"
    public static let lastActiveDay = "analytics.lastActiveDay"
    /// The day and the once-a-day events already sent on it (`AnalyticsEvent.oncePerDay`).
    public static let onceDay = "analytics.onceDay"
    public static let onceSent = "analytics.onceSent"
    /// What waits was kept by a turn-off on this Mac (`followSwitch(setHere:)`): it still goes, at the next launch too,
    /// though the switch is off. Gone once it's sent or the switch is on.
    public static let sendingAfterOff = "analytics.sendingAfterOff"
  }

  public let config: Config
  private let transport: any DewHTTPTransport
  private let defaults: UserDefaults
  private let queueFile: URL?

  /// Settings › General › "Share usage stats" (the open account's).
  public var isOn: @MainActor () -> Bool = { true }
  /// The signed-in account's id (the server's user id); nil signed out.
  public var accountID: @MainActor () -> String? = { nil }
  /// A private workspace is in front: only the app's own life is sent (`AnalyticsEvent.sentInPrivate`).
  public var isPrivate: @MainActor () -> Bool = { false }
  /// The day's "who" snapshot, read when `active_day` is sent.
  public var who: @MainActor () -> AnalyticsWho = { AnalyticsWho() }
  /// Who is doing what's reported right now (every event's `by`): the person unless a `dew` command is running.
  public var actor: @MainActor () -> AnalyticsActor = { .person }
  public var now: @MainActor () -> Date = { Date() }
  public var calendar = Calendar.current

  /// What waits to be sent, as PostHog takes it (JSON objects).
  private(set) var queue: [[String: Any]] = []
  private var timer: Task<Void, Never>?
  private var saveTimer: Task<Void, Never>?
  private var sending = false
  /// When the last try failed to reach PostHog (offline, a 5xx, a 429); nil once one gets through.
  private var lastFailure: Date?
  /// Whether "Share usage stats" was on when last looked at (`followSwitch`); nil before the first look, and before the
  /// first in another account's data (`dataOpened`).
  private var wasOn: Bool?
  /// An event of an account whose data opens next (`capture(_:asAccount:)`), kept until it's open.
  private var waiting: (event: AnalyticsEvent, account: String)?

  public init(config: Config, transport: any DewHTTPTransport = URLSessionDewTransport(), defaults: UserDefaults, queueFile: URL? = nil) {
    self.config = config
    self.transport = transport
    self.defaults = defaults
    self.queueFile = queueFile
    if let queueFile, let data = try? Data(contentsOf: queueFile),
       let saved = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
      // The file stays until the queue's next save: a crash before then keeps it.
      queue = Array(saved.suffix(config.queueLimit))
    }
  }

  // MARK: What the app tells it

  /// A launch: `app_launched`, `app_updated` on another build, and the day's `active_day`.
  public func launched() {
    let first = !defaults.bool(forKey: Keys.launched)
    let lastBuild = defaults.string(forKey: Keys.lastBuild)
    guard followSwitch() else { return }
    defaults.set(true, forKey: Keys.launched)
    defaults.set(config.appBuild, forKey: Keys.lastBuild)
    capture(.appLaunched(first: first))
    if let lastBuild, lastBuild != config.appBuild { capture(.appUpdated(fromBuild: lastBuild, toBuild: config.appBuild)) }
    becameActive()
  }

  /// Dew came to the front: the day's first time sends `active_day`.
  public func becameActive() {
    guard followSwitch() else { return }
    let day = Self.dayString(now(), calendar: calendar)
    guard defaults.string(forKey: Keys.lastActiveDay) != day else { return }
    defaults.set(day, forKey: Keys.lastActiveDay)
    capture(.activeDay(who: who()))
  }

  /// "Share usage stats" was set on this Mac (the switch, `dew settings`): turned off, what waited goes now with one last
  /// event that says so, once.
  public func switchChanged() {
    followSwitch(setHere: true)
  }

  /// Another account's data is open now (a sign-in or sign-out that hands off): the switch is that data's own, so what
  /// it was before says nothing of a change, and a sign-in that waited for it is told if it's on.
  public func dataOpened() {
    wasOn = nil
    guard let waiting else { return }
    self.waiting = nil
    guard followSwitch(), waiting.event.sentInPrivate || !isPrivate() else { return }
    append(waiting.event, distinctID: waiting.account)
    schedule()
  }

  /// Looks at the switch, and answers whether it's on. Off since the last look, nothing more is queued, and:
  /// - `setHere` (the person turned it off on this Mac, in the same data): what waited goes now, the sign-in's join and
  ///   setup's events with it, followed by one last `analytics_turned_off` as the account's or this Mac's id, so the
  ///   turn-off is linked to the person's earlier events. A quit before it lands keeps it for the next launch
  ///   (`Keys.sendingAfterOff`).
  /// - Otherwise (an off that came by sync, with other data, or while Dew was closed, `DO_NOT_TRACK`'s launches
  ///   included): everything that waited is dropped, and nothing is said: the Mac it was turned off on did.
  @discardableResult
  private func followSwitch(setHere: Bool = false) -> Bool {
    let on = isOn()
    defer { wasOn = on }
    if on, defaults.object(forKey: Keys.sendingAfterOff) != nil { defaults.removeObject(forKey: Keys.sendingAfterOff) }
    guard !on, wasOn != false else { return on }
    if setHere, wasOn == true {
      append(.analyticsTurnedOff, distinctID: distinctID)
      defaults.set(true, forKey: Keys.sendingAfterOff)
      // Now, and again after the retry's wait if that didn't land.
      schedule()
      Task { await flush() }
      return on
    }
    // The first look of a launch (or of other data) after a turn-off here that hadn't gone yet: it still goes.
    if wasOn == nil, defaults.bool(forKey: Keys.sendingAfterOff), !queue.isEmpty {
      schedule()
      return on
    }
    queue.removeAll()
    // The dropped queue's hour goes with it: what's captured once it's back on waits its own.
    timer?.cancel()
    timer = nil
    // Off the disk at once: a crash after it's back on never sends what was dropped.
    saveTimer?.cancel()
    saveTimer = nil
    saveQueue()
    return on
  }

  public func capture(_ event: AnalyticsEvent) {
    guard followSwitch(), event.sentInPrivate || !isPrivate(), firstToday(event) else { return }
    enqueue(event)
  }

  /// An event of account `id`, which isn't the open one yet (`Analytics.capture(_:asAccount:)`): it waits for that
  /// account's data (`dataOpened`), whose switch says whether it goes. The switch open now is another account's: a last
  /// look at it, so an off that came by sync drops what that account left waiting. (Data that opens with the switch off
  /// drops what waited too, the last account's last half minute with it: fewer events, never more.)
  public func capture(_ event: AnalyticsEvent, asAccount id: String) {
    followSwitch()
    waiting = (event, id)
  }

  /// False for a once-a-day event already sent today (`AnalyticsEvent.oncePerDay`).
  private func firstToday(_ event: AnalyticsEvent) -> Bool {
    guard let key = event.oncePerDay else { return true }
    let day = Self.dayString(now(), calendar: calendar)
    var sent = defaults.string(forKey: Keys.onceDay) == day ? defaults.stringArray(forKey: Keys.onceSent) ?? [] : []
    guard !sent.contains(key) else { return false }
    sent.append(key)
    defaults.set(day, forKey: Keys.onceDay)
    defaults.set(sent, forKey: Keys.onceSent)
    return true
  }

  /// Quitting: what waits is kept on disk for the next launch (a send that's on its way may not land).
  public func suspend() {
    timer?.cancel()
    timer = nil
    saveTimer?.cancel()
    saveTimer = nil
    saveQueue()
  }

  // MARK: Identity

  /// The id events carry now: the account's, else this Mac's random one.
  var distinctID: String { accountID() ?? anonymousID }

  private var anonymousID: String {
    if let id = defaults.string(forKey: Keys.anonymousID), !id.isEmpty { return id }
    let id = UUID().uuidString
    defaults.set(id, forKey: Keys.anonymousID)
    return id
  }

  /// This Mac's random id (`Keys.deviceID`), made once and never reset.
  var deviceID: String {
    if let id = defaults.string(forKey: Keys.deviceID), !id.isEmpty { return id }
    let id = UUID().uuidString
    defaults.set(id, forKey: Keys.deviceID)
    return id
  }

  /// Signed in since the last event: this Mac's anonymous events join the account (PostHog's `$identify`), once. Signed
  /// out since: a new anonymous id, so the next person on this Mac isn't taken for the last account.
  private func followAccount() {
    let account = accountID()
    let identified = defaults.string(forKey: Keys.identifiedAs)
    if let account, account != identified {
      // Another account right after one (no sign-out seen between): its own anonymous id, never the last account's.
      if identified != nil { defaults.removeObject(forKey: Keys.anonymousID) }
      defaults.set(account, forKey: Keys.identifiedAs)
      append(name: "$identify", distinctID: account, properties: ["$anon_distinct_id": anonymousID], person: [:])
    } else if account == nil, identified != nil {
      defaults.removeObject(forKey: Keys.identifiedAs)
      defaults.removeObject(forKey: Keys.anonymousID)
    }
  }

  // MARK: The queue

  private func enqueue(_ event: AnalyticsEvent) {
    followAccount()
    append(event, distinctID: distinctID)
    schedule()
  }

  /// Sends at `sendDue`: an hour after the oldest event waiting, or at once with `flushAt` waiting.
  private func schedule() {
    guard let due = sendDue else { return }
    if queue.count >= config.flushAt, lastFailure.map({ now() >= $0 + Self.seconds(config.retryInterval) }) ?? true {
      Task { await flush() }
    } else if timer == nil {
      let wait = max(0, due.timeIntervalSince(now()))
      timer = Task { [weak self] in
        try? await Task.sleep(for: .seconds(wait))
        guard !Task.isCancelled else { return }
        self?.timer = nil
        await self?.flush()
      }
    }
  }

  /// When what waits should go: an hour after the oldest event waiting was made, by the clock rather than this launch's
  /// time, so a short session's events don't start their hour again at every launch (what an earlier launch left an
  /// hour ago goes now). At once with `flushAt` waiting. Never before the retry after a failed try, and never more than
  /// an hour off (a clock moved back). Nil with nothing waiting.
  var sendDue: Date? {
    guard let oldest = queue.first else { return nil }
    let interval = Self.seconds(config.flushInterval)
    let made = (oldest["timestamp"] as? String).flatMap { try? Self.timestampStyle.parse($0) } ?? now()
    var due = queue.count >= config.flushAt ? now() : min(made + interval, now() + interval)
    if let lastFailure { due = max(due, min(lastFailure, now()) + Self.seconds(config.retryInterval)) }
    return due
  }

  private static func seconds(_ duration: Duration) -> TimeInterval {
    TimeInterval(duration.components.seconds) + TimeInterval(duration.components.attoseconds) / 1e18
  }

  private func append(_ event: AnalyticsEvent, distinctID: String) {
    append(name: event.name, distinctID: distinctID, properties: event.properties.mapValues(\.json), person: event.person.mapValues(\.json),
           by: event.by)
  }

  private func append(name: String, distinctID: String, properties: [String: Any], person: [String: Any], by: AnalyticsActor? = nil) {
    var properties = properties
    properties["$lib"] = "dew-mac"
    properties["$app_version"] = config.appVersion
    properties["$app_build"] = config.appBuild
    properties["$os"] = "Mac OS X"
    properties["$os_version"] = config.osVersion
    properties["$device_id"] = deviceID
    properties["signed_in"] = accountID() != nil
    properties["by"] = (by ?? actor()).rawValue
    var person = person
    // The account's id is all that links its events to it: no email or name. What the account's person in PostHog
    // still holds from builds that sent them is cleared whenever this Mac speaks for that person (its join and each
    // day's snapshot), since PostHog copies a person's properties onto every event it stores after.
    if name == "$identify" || !person.isEmpty, distinctID == accountID() {
      properties["$unset"] = Self.clearedFromAccountPerson
    }
    if !person.isEmpty {
      person["app_version"] = config.appVersion
      person["app_build"] = config.appBuild
      person["os_version"] = config.osVersion
      person["mac_model"] = config.macModel
      properties["$set"] = person
    }
    queue.append(["uuid": UUID().uuidString, "event": name, "distinct_id": distinctID,
                  "timestamp": Self.timestamp(now()), "properties": properties])
    if queue.count > config.queueLimit { queue.removeFirst(queue.count - config.queueLimit) }
    saveSoon()
  }

  /// Sends what waits, a batch at a time. A batch PostHog refuses (4xx) is dropped; one that couldn't be sent stays for
  /// the next try.
  public func flush() async {
    guard !sending else { return }
    sending = true
    defer {
      sending = false
      // What went is off the disk at once, so a crash now doesn't send it again at the next launch.
      saveTimer?.cancel()
      saveTimer = nil
      saveQueue()
      // What's left (a failed try, or events made meanwhile) waits for its own time, from its own oldest event.
      timer?.cancel()
      timer = nil
      schedule()
    }
    while true {
      // Turned off since (another Mac's choice arriving by sync, before this batch or the next): what waits isn't sent,
      // unless the off was the person's here.
      followSwitch()
      guard !queue.isEmpty else { return }
      let batch = Array(queue.prefix(config.batchSize))
      let ids = Set(batch.compactMap { $0["uuid"] as? String })
      guard let request = Self.request(batch, config: config) else { queue.removeFirst(batch.count); continue }
      let status = (try? await transport.send(request))?.1.statusCode
      guard let status, status < 500, status != 429 else {
        lastFailure = now()
        return
      }
      lastFailure = nil
      // Sent, or refused for good: either way these don't go again. By id: the queue may have lost them meanwhile (its
      // cap, or the switch turned off), and what took their place wasn't sent.
      queue.removeAll { ($0["uuid"] as? String).map(ids.contains) ?? false }
      // Off the disk now, so a crash during the next batch doesn't send this one again.
      saveQueue()
    }
  }

  /// The person properties an account's PostHog person no longer keeps (`$unset`).
  static let clearedFromAccountPerson = ["email", "name"]

  static func request(_ batch: [[String: Any]], config: Config) -> URLRequest? {
    let body: [String: Any] = ["api_key": config.projectKey, "batch": batch]
    guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
    var request = URLRequest(url: config.host.appendingPathComponent("batch/"))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = data
    request.timeoutInterval = 20
    return request
  }

  /// What waits, on disk shortly (`saveDelay`), so a crash keeps it: written once per change burst, not per event.
  private func saveSoon() {
    guard queueFile != nil else { return }
    guard config.saveDelay > .zero else { return saveQueue() }
    guard saveTimer == nil else { return }
    saveTimer = Task { [weak self, delay = config.saveDelay] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      self?.saveTimer = nil
      self?.saveQueue()
    }
  }

  private func saveQueue() {
    if queue.isEmpty, defaults.object(forKey: Keys.sendingAfterOff) != nil { defaults.removeObject(forKey: Keys.sendingAfterOff) }
    guard let queueFile else { return }
    guard !queue.isEmpty, let data = try? JSONSerialization.data(withJSONObject: queue) else {
      try? FileManager.default.removeItem(at: queueFile)
      return
    }
    try? data.write(to: queueFile, options: .atomic)
  }

  // MARK: Dates

  private static let timestampStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
  static func timestamp(_ date: Date) -> String { date.formatted(timestampStyle) }

  /// The person's calendar day ("2026-11-18"): a day of use is theirs, not UTC's.
  static func dayString(_ date: Date, calendar: Calendar) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }
}
