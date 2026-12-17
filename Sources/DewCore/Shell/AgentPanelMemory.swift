import Foundation

/// What a window's quick-access panel (Ask Dew in the right panel of every workspace but the hub) shows now: its list,
/// or one thread's chat. Each window's own, never saved (`RightPanelState.agentPanel`):
/// two windows on one workspace keep their own view.
public enum AgentPanelView: Equatable, Sendable {
  case list
  case thread(UUID)
}

/// A window's quick-access view and what it was decided for: the workspace the window showed, and the panel's entry
/// (`RightPanelState.assistantEntry`) it belongs to. `entry` nil: chosen while the panel was closed (New chat, a card's
/// fallback, a notification's click), what its next entry opens on.
public struct AgentPanelShown: Equatable, Sendable {
  public var workspaceID: UUID?
  public var view: AgentPanelView
  public var entry: Int?

  public init(workspaceID: UUID?, view: AgentPanelView, entry: Int?) {
    self.workspaceID = workspaceID
    self.view = view
    self.entry = entry
  }
}

/// The last chat the person used in any panel and when: what a panel resumes.
public struct AgentPanelPointer: Equatable, Sendable {
  public var threadID: UUID
  public var lastHumanUseAt: Date

  public init(threadID: UUID, lastHumanUseAt: Date) {
    self.threadID = threadID
    self.lastHumanUseAt = lastHumanUseAt
  }
}

/// The quick-access panel's memory and its rule (the right panel in every workspace but the Agents hub).
///
/// Chats aren't tied to a workspace: a new chat lists the person's chats that moved in the last 8 hours, from any
/// workspace (`recent`), and the panel resumes the last chat they used in any panel, in whatever workspace they open it.
///
/// Memory: one pointer, the last chat used and the time, in the open account's defaults under a key of the account's
/// own (never synced), so every window of this Mac shares it. Only the person's acts write it (`noteUse`): never a run
/// finishing, another agent's input, a chat merely shown, or the list opened.
///
/// Rule (`decide`): pure, the clock given, so a test can stand eight hours later. Checked on entry only: opening the
/// panel, or switching workspace with it open.
@MainActor
public final class AgentPanelMemory {
  /// What a panel opens on: a thread's chat, the list, or nothing (the hub has no quick-access panel: its right side is
  /// the side page).
  public enum Decision: Equatable, Sendable {
    case thread(UUID)
    case list
    case off
  }

  /// A thread used less than this long ago is resumed; at 8:00:00 it isn't.
  public nonisolated static let resumeWindow: TimeInterval = 8 * 60 * 60

  nonisolated static let defaultsKey = "agentPanelMemory"

  private let defaults: UserDefaults
  private let accountID: @MainActor () -> String?

  /// - Parameters:
  ///   - defaults: the open account's defaults (`AppState.defaults`).
  ///   - accountID: the signed-in account (nil: signed out): each account's memory is its own even where its defaults are
  ///     shared (launches whose data isn't divided by account), as `ReportsStore` keys its own.
  public init(defaults: UserDefaults, accountID: @escaping @MainActor () -> String? = { nil }) {
    self.defaults = defaults
    self.accountID = accountID
  }

  // MARK: The rule

  /// What `workspace`'s panel opens on, at `now`, given the pointer and every thread:
  ///
  /// - The hub: nothing (`.off`). No workspace: the list.
  /// - `explicit`, a click on a thread, its flag, a page's notice or a notification: that thread whatever its age, while
  ///   it's here and not archived; else the list.
  /// - Exactly one listed thread (`isListed`), from any workspace or the hub, needs the person: its card, whatever the
  ///   pointer says; two or more: the list, where they come first.
  /// - The pointer's thread, when the person used it less than 8 hours ago and it's still listed: it. Absent, invalid
  ///   or future times, and a thread that's gone or archived: the list.
  public static func decide(workspace: Workspace?, pointer: AgentPanelPointer?, threads: [AgentThread], now: Date,
                            explicit: UUID? = nil) -> Decision {
    guard let workspace else { return .list }
    if workspace.isAgents { return .off }
    func live(_ id: UUID) -> AgentThread? { threads.first { $0.id == id && $0.archivedAt == nil } }
    if let explicit { return live(explicit).map { .thread($0.id) } ?? .list }
    let waiting = threads.filter { isListed($0) && $0.needsYou }
    if waiting.count == 1 { return .thread(waiting[0].id) }
    if waiting.count > 1 { return .list }
    guard let pointer, let thread = live(pointer.threadID), isListed(thread),
          isRecent(pointer.lastHumanUseAt, now: now) else { return .list }
    return .thread(thread.id)
  }

  /// A chat the panel lists and may open by itself: Dew Agent's, on this Mac, not archived, not a job's worker (its
  /// lead's row stands for it, as in the hub), and not one with nothing in it. Chats aren't tied to a workspace: where it
  /// started, the hub or a workspace private now, doesn't matter.
  public nonisolated static func isListed(_ thread: AgentThread) -> Bool {
    thread.archivedAt == nil && !thread.isRemote && thread.kind == .dewAgent && thread.leadID == nil && !thread.isEmpty
  }

  /// Used less than `resumeWindow` before `now`, and not after it (a clock set back, a time from another Mac): an
  /// absent, invalid or future time isn't recent, so the panel shows the list.
  public nonisolated static func isRecent(_ usedAt: Date, now: Date) -> Bool {
    let age = now.timeIntervalSince(usedAt)
    return usedAt.timeIntervalSinceReferenceDate.isFinite && age.isFinite && age >= 0 && age < resumeWindow
  }

  /// How long an idle chat stays among a new chat's earlier chats after it last moved: at 8:00:00 it's gone from there
  /// (still in the hub's Chats until it's archived).
  public nonisolated static let recentWindow: TimeInterval = 8 * 60 * 60

  /// How many earlier chats a new chat shows; the rest are counted in "N more".
  public nonisolated static let recentLimit = 5

  /// A new chat's earlier chats, under what runs now: every listed thread neither working nor needing the person that
  /// moved less than `recentWindow` before `now` (`AgentThread.latestAt`; a time ahead of the clock counts as now), newest
  /// first (the hub's Chats order). All of them: the list shows `recentLimit` and counts the rest.
  public nonisolated static func recent(_ threads: [AgentThread], now: Date) -> [AgentThread] {
    threads.filter { isListed($0) && !$0.needsYou && !$0.isWorking && now.timeIntervalSince($0.latestAt) < recentWindow }.sorted { a, b in
      if a.latestAt != b.latestAt { return a.latestAt > b.latestAt }
      return a.id.uuidString < b.id.uuidString
    }
  }

  /// When an earlier chat last moved, in a few letters for its row: "Now", "12m", "3h" (today, or under 6 hours),
  /// "Yesterday", a weekday within the week ("Tue"), then the date ("Dec 2").
  public nonisolated static func age(_ date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
    let seconds = max(0, now.timeIntervalSince(date))
    if seconds < 60 { return "Now" }
    if seconds < 3600 { return "\(Int(seconds / 60))m" }
    if calendar.isDate(date, inSameDayAs: now) || seconds < 6 * 3600 { return "\(Int(seconds / 3600))h" }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
      return "Yesterday"
    }
    let format = DateFormatter()
    format.calendar = calendar
    format.timeZone = calendar.timeZone
    format.locale = locale
    format.setLocalizedDateFormatFromTemplate(seconds < 6 * 86400 ? "EEE" : "MMMd")
    return format.string(from: date)
  }

  /// `decide` with the pointer as saved.
  public func decide(workspace: Workspace?, threads: [AgentThread], now: Date, explicit: UUID? = nil) -> Decision {
    Self.decide(workspace: workspace, pointer: pointer, threads: threads, now: now, explicit: explicit)
  }

  // MARK: Memory

  /// The pointer as saved; nil when there's none or it can't be read. The newest entry: memory saved before chats
  /// stopped being split by workspace kept one per workspace.
  public var pointer: AgentPanelPointer? {
    entries().max { $0.pointer.lastHumanUseAt < $1.pointer.lastHumanUseAt }?.pointer
  }

  /// The person used `threadID` in `workspaceID`'s panel at `date`: it's the last chat now, whatever panel opens next.
  public func noteUse(of threadID: UUID, in workspaceID: UUID, at date: Date) {
    save([workspaceID.uuidString: ["thread": threadID.uuidString, "at": date.timeIntervalSinceReferenceDate] as [String: Any]])
  }

  /// ← to the list or + : the next entry shows the list.
  public func clear() { save([:]) }

  /// A workspace turned private or went: a pointer last used there is dropped, so nothing resumes from it.
  public func clear(usedIn workspaceID: UUID) {
    drop { $0.workspace == workspaceID.uuidString }
  }

  /// A thread archived or deleted: nothing resumes it.
  public func forget(thread threadID: UUID) {
    drop { $0.pointer.threadID == threadID }
  }

  /// Drops the entries `matching` picks. Dropping the pointer (the newest) drops them all: an older entry kept per
  /// workspace before never becomes the pointer in its place.
  private func drop(_ matching: ((workspace: String, pointer: AgentPanelPointer)) -> Bool) {
    let entries = entries()
    let gone = entries.filter(matching)
    guard !gone.isEmpty else { return }
    let newest = entries.max { $0.pointer.lastHumanUseAt < $1.pointer.lastHumanUseAt }
    if let newest, gone.contains(where: { $0.workspace == newest.workspace }) { return save([:]) }
    let goneKeys = Set(gone.map(\.workspace))
    save(all().filter { !goneKeys.contains($0.key) })
  }

  private var key: String { accountID().map { "\(Self.defaultsKey).\($0)" } ?? Self.defaultsKey }

  private func all() -> [String: Any] { defaults.dictionary(forKey: key) ?? [:] }

  /// Every readable entry, by the workspace it was used in.
  private func entries() -> [(workspace: String, pointer: AgentPanelPointer)] {
    all().compactMap { workspace, value in
      guard let entry = value as? [String: Any], let thread = (entry["thread"] as? String).flatMap(UUID.init(uuidString:)),
            let at = (entry["at"] as? NSNumber)?.doubleValue, at.isFinite else { return nil }
      return (workspace, AgentPanelPointer(threadID: thread, lastHumanUseAt: Date(timeIntervalSinceReferenceDate: at)))
    }
  }

  private func save(_ map: [String: Any]) {
    if map.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(map, forKey: key) }
  }
}
