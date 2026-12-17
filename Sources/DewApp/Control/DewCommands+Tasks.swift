import AppKit
import DewCore

/// `dew tasks`: Task Manager's list (`TaskManager`), and its two actions. The list is the window's: each loaded page,
/// each running extension and Dew's own processes, heaviest first, with memory, CPU and Energy Impact (since a second
/// before) and process ids. `unload` frees pages as the window's Unload does (they stay in their list and load again when opened, a hidden
/// one where it was); `end` ends a page's or an extension's process as the window's End process does (its pages load
/// again when shown).
/// A private page is counted, never named, and can't be acted on from outside the app (`refusePrivatePage`); a job's
/// worker names and acts on its own pages only.
extension DewCommands {
  nonisolated static let tasksUsage = "tasks [--all] | unload <page>… | end <process id>…"

  func tasks(_ args: DewArguments) async throws -> Output {
    try requireBrowser()
    let words = args.positionals
    let action = words.first?.lowercased()
    // Dew Agent unloads and ends through its tasks tool, which asks the person on a card first.
    if Self.isDewAgentCall, action == "unload" || action == "end" {
      throw Failure("Dew Agent unloads pages and ends processes with its tasks tool, on a card", code: 3)
    }
    switch action {
    case nil: return try await listTasks(all: args.has("all"))
    case "unload": return try await unloadTasks(Array(words.dropFirst()))
    case "end": return try await endTasks(Array(words.dropFirst()))
    default: throw Failure("usage: dew \(Self.tasksUsage)", code: 2)
    }
  }

  /// The rows shown when the list isn't `--all`.
  static let tasksShown = 20

  private func listTasks(all: Bool) async throws -> Output {
    let app = try app
    let list = await app.services.taskManager.list(cpu: true)
    let own = ownThreadPages().map { Set($0.map(\.id)) }
    let rows = all ? list.rows : Array(list.rows.prefix(Self.tasksShown))
    var table: [[String]] = [["MEMORY", "CPU", "ENERGY", "PROCESS", "KIND", "ID", "TASK"]]
    var data: [[String: Any]] = []
    for row in rows {
      let named = taskName(row, app: app, own: own)
      // The process End process would end first (a page's main renderer), then how many more it has.
      let pid = (row.endablePID ?? row.pids.first).map { row.pids.count > 1 ? "\($0) +\(row.pids.count - 1)" : "\($0)" } ?? ""
      table.append([TaskList.memoryText(row), TaskList.cpuText(row.cpu), TaskList.cpuText(row.energy), pid, row.kind.rawValue,
                    named.id.map(Self.shortID) ?? "", Self.clip(named.title, 60)])
      var entry: [String: Any] = [
        "kind": row.kind.rawValue, "title": named.title, "memory": row.measured ? row.memoryBytes : NSNull(), "cpu": orNull(row.cpu),
        "energyImpact": orNull(row.energy), "processes": row.pids, "endable": row.endTarget != nil && named.mayAct, "endsProcess": orNull(row.endablePID),
      ]
      if let id = named.id { entry["id"] = id.uuidString }
      if let ext = row.extensionID { entry["extension"] = ext }
      if row.kind == .page {
        entry["shown"] = row.isShown
        entry["sharesProcessWith"] = row.sharesProcessWith
      }
      if !named.mayAct, row.kind == .page { entry["private"] = named.isPrivate }
      data.append(entry)
    }
    var text = Self.table(table)
    let pages = list.rows.filter { $0.kind == .page }.count
    let uses = [TaskList.memoryText(list.memoryBytes)] + (list.cpu.map { [String(format: "%.1f%% CPU", $0)] } ?? [])
      + (list.energy.map { [String(format: "Energy Impact %.1f", $0)] } ?? [])
    text += "\n\nDew uses \(uses.joined(separator: ", ")) in all; \(pages) \(pages == 1 ? "page" : "pages") loaded."
    if !all, list.rows.count > rows.count { text += " \(list.rows.count - rows.count) more with --all." }
    text += "\nCPU is percent of one core; ENERGY is Energy Impact, as Activity Monitor gives it. unload <page id> frees pages (they"
      + " load again when opened); end <process> ends a page's or extension's process (its pages load again when shown)."
    return Output(text, data: ["tasks": data, "memory": list.memoryBytes, "cpu": orNull(list.cpu), "energyImpact": orNull(list.energy),
                               "pages": pages])
  }

  /// What a row may be called to this caller: a private page and, for a job's worker or a hub session, another thread's
  /// page, without its title or id.
  private func taskName(_ row: TaskList.Row, app: AppState, own: Set<UUID>?) -> (title: String, id: UUID?, mayAct: Bool, isPrivate: Bool) {
    // An extension's process is the person's: a caller kept to its own pages (a job's worker, a hub session) doesn't end it.
    guard row.kind == .page, let id = row.pageID else {
      return (row.label, nil, row.endTarget != nil && own == nil && sessionThreadPages() == nil, false)
    }
    let isPrivate = Self.holdsPrivatePages
      && (row.isPrivate || app.findTab(id).map { app.services.taskManager.isOffLimits($0) } ?? false)
    if isPrivate { return (Self.privatePageName, nil, false, true) }
    if let own, !own.contains(id) { return ("another page", nil, false, false) }
    if (try? refuseOtherThreadsPage(id)) == nil { return ("another page", nil, false, false) }
    // Dew Agent (which `refuseOtherThreadsPage` leaves to its own checks): another thread's page in Agents isn't its to
    // name, only its chat's thread's.
    if Self.isDewAgentCall, let tab = app.findTab(id), tab.workspace?.isAgents == true,
       Self.threadPages?.chatThread.map({ app.library.agentThread(owning: tab)?.id == $0 }) != true {
      return ("another page", nil, false, false)
    }
    return (row.label, id, true, false)
  }

  private func unloadTasks(_ refs: [String]) async throws -> Output {
    guard !refs.isEmpty else { throw Failure("usage: dew tasks unload <page>… (ids from dew tasks or dew tabs)", code: 2) }
    let app = try app
    let manager = app.services.taskManager
    // Resolved before any unloads: a page of the sidebar (`tab`: a private page and another thread's refused, a worker's
    // own pages only), else a favorite of the list by its id, held to the same rules. A page `tab` refused stays refused.
    var listed: TaskList?
    var tabs: [BrowserTab] = []
    for ref in refs {
      let tab: BrowserTab
      do {
        let summary = try self.tab(ref)
        guard let found = app.library.tab(withID: summary.id) else { throw Failure("no page \"\(ref)\" (dew tasks and dew tabs list them)") }
        tab = found
      } catch {
        if listed == nil { listed = await manager.list() }
        let favorites = Set((listed?.rows ?? []).compactMap(\.pageID).filter { app.library.tab(withID: $0)?.isFavorite == true })
        // Among the sidebar's pages too, so a short id two of them share is refused as one, never taken as the favorite's.
        let among = favorites.union(app.tabs.map(\.id))
        guard case .found(let id) = DewReference.find(ref, numbered: [], among: among.map { .init(id: $0) }), favorites.contains(id),
              let found = app.library.tab(withID: id) else { throw error }
        if let own = ownThreadPages(), !own.contains(where: { $0 === found }) { throw Failure("page \"\(ref)\" isn't yours", code: 3) }
        tab = found
      }
      if Self.holdsPrivatePages, manager.isOffLimits(tab) { throw Failure(Self.privatePageRefusal, code: 3) }
      if !tabs.contains(where: { $0 === tab }) { tabs.append(tab) }
    }
    let plan = manager.unloadPlan(tabs)
    let asleep = tabs.filter { t in !plan.contains { $0 === t } }.count
    let sides = plan.filter { p in !tabs.contains { $0 === p } }
    // A side page goes with its main page only as the person's own Free would take it: one this caller can't act on stops it.
    for side in sides {
      if Self.holdsPrivatePages, manager.isOffLimits(side) { throw Failure(Self.privatePageRefusal, code: 3) }
      if (try? refuseOtherThreadsPage(side.id)) == nil { throw Failure("its side page isn't yours", code: 3) }
    }
    let unloaded = manager.unload(tabs, actions: app.actions)
    let text = "unloaded \(unloaded.count) \(unloaded.count == 1 ? "page" : "pages")"
      + (sides.isEmpty ? "" : " (with \(sides.count == 1 ? "its side page" : "\(sides.count) side pages"))")
      + (asleep > 0 ? "; \(asleep) wasn't loaded" : "")
      + (unloaded.isEmpty ? "" : ": \(unloaded.count == 1 ? "it loads" : "they load") again when opened")
    return Output(text, data: ["unloaded": unloaded.map(\.id.uuidString), "sidePages": sides.map(\.id.uuidString), "notLoaded": asleep])
  }

  private func endTasks(_ refs: [String]) async throws -> Output {
    guard !refs.isEmpty else { throw Failure("usage: dew tasks end <process id>… (from dew tasks)", code: 2) }
    var pids: [Int32] = []
    for ref in refs {
      guard let pid = Int32(ref.trimmingCharacters(in: .whitespaces)), pid > 1 else { throw Failure("\(ref) isn't a process id (dew tasks lists them)", code: 2) }
      if !pids.contains(pid) { pids.append(pid) }
    }
    let app = try app
    let manager = app.services.taskManager
    let list = await manager.list()
    let own = ownThreadPages().map { Set($0.map(\.id)) }
    var targets: [TaskList.EndTarget] = []
    // The pages seen in each: one that joined since (maybe one this caller can't act on) leaves it alone.
    var seen: [Int32: Set<UUID>] = [:]
    for pid in pids {
      guard let target = list.rows.lazy.compactMap(\.endTarget).first(where: { $0.pid == pid }) else {
        throw Failure("process \(pid) isn't a page's or an extension's process of Dew's now: dew tasks lists the ones that end")
      }
      // An extension's process is the person's: not a job's worker's or a session's to end.
      if list.rows.contains(where: { $0.kind == .extensionProcess && $0.endablePID == pid && !taskName($0, app: app, own: own).mayAct }) {
        throw Failure("process \(pid) is an extension's: only your own pages' processes are yours to end", code: 3)
      }
      // A process holding a page this caller can't act on (a private one, another worker's), its main frame or one of
      // its frames, isn't this caller's to end.
      let held = list.rows.filter { $0.kind == .page && $0.pids.contains(pid) }
      if held.contains(where: { !taskName($0, app: app, own: own).mayAct }) {
        throw Failure(Self.holdsPrivatePages && held.contains(where: { taskName($0, app: app, own: own).isPrivate })
                      ? Self.privatePageRefusal : "process \(pid) holds a page that isn't yours", code: 3)
      }
      targets.append(target)
      seen[pid] = Set(held.compactMap(\.pageID))
    }
    // Asked again just before each ends: a page made private or moved to another thread meanwhile keeps it.
    let ended = await manager.end(targets, onlyHolding: seen) { [self] page in
      (Self.holdsPrivatePages && manager.isOffLimits(page)) || (try? refuseOtherThreadsPage(page.id)) == nil
    }.map(\.pid)
    let missed = pids.filter { !ended.contains($0) }
    let text = "ended \(ended.count) \(ended.count == 1 ? "process" : "processes")"
      + (missed.isEmpty ? "" : " (\(missed.map(String.init).joined(separator: ", ")) had ended or changed since the list)")
      + (ended.isEmpty ? "" : ": the pages in \(ended.count == 1 ? "it" : "them") load again when shown")
    return Output(text, data: ["ended": ended, "missed": missed])
  }
}
