import AppKit
import Darwin
import DewCore
import Observation

/// Dev servers Dew runs for local pages' projects: Start, Restart and Stop from the project's card and the refused
/// page, the output in the page's log drawer. One per project folder and port. They
/// stop when Dew quits unless Settings keeps them; one kept (or left by a crash) is Dew's again at the next launch.
/// Servers Dew didn't start are never stopped and their output is never read. Nothing here leaves the Mac.
@MainActor
@Observable
final class DevServers {
  enum Phase: Equatable {
    case running
    case stopping
    /// Ended by itself: its exit code when Dew started it in this launch (nil for one adopted at launch).
    case exited(Int32?)
  }

  struct Run: Identifiable {
    let id = UUID()
    var folder: URL
    var root: URL?
    var name: String
    var command: String
    var port: Int?
    var pid: pid_t
    var started: Date
    var phase: Phase = .running
    /// Its output: observed on its own, by the drawer only, so new output doesn't redraw the button, the card or the
    /// page.
    let output: DevServerOutput
  }

  /// By project folder.
  private(set) var runs: [String: Run] = [:]
  /// Pages whose log drawer is open.
  var drawers: Set<UUID> = []

  @ObservationIgnored let memory: DevServerMemory
  @ObservationIgnored private let preferences: Preferences
  @ObservationIgnored private var watchers: [String: DevServerWatcher] = [:]
  @ObservationIgnored private var environment: (values: [String: String]?, at: Date)?
  /// The login shell's variables are read again after this.
  static let environmentFor: TimeInterval = 600
  /// Where the servers' output goes while they run: Dew's own temporary folder, only its user can read it.
  nonisolated static var logFolder: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("dew-dev-servers", isDirectory: true)
  }
  /// Tests: the environment instead of the login shell's.
  @ObservationIgnored var environmentOverride: [String: String]?

  init(defaults: UserDefaults, preferences: Preferences) {
    memory = DevServerMemory(defaults: defaults)
    self.preferences = preferences
  }

  /// For tests (`UIDevServerTests`): the watcher reading `folder`'s log, as it is now.
  func logReadState(_ folder: URL) -> String {
    let key = folder.standardizedFileURL.path
    guard let watcher = watchers[key] ?? watchers[folder.path] else { return "no watcher" }
    let state = watcher.readState()
    return "handle \(state.opened ? "open" : "nil"), offset \(state.offset), \(state.ended ? "ended" : "reading")"
  }

  func run(for folder: URL?) -> Run? {
    guard let folder else { return nil }
    return runs[folder.standardizedFileURL.path]
  }

  /// The run serving this page's project, by what Dew knows of it (found or remembered).
  func run(for state: LocalProjectState?) -> Run? {
    switch state {
    case .found(let found)?: return run(for: found.project.folder)
    case .notRunning(let remembered)?: return run(for: remembered.folderURL)
    default: return nil
    }
  }

  var keepsOnQuit: Bool { preferences.localProjectsKeepServers }

  // MARK: Start, Stop, Restart

  /// Starts the plan's script. Why not, when it can't (a server of this project or another on its port, a spawn that
  /// failed). The person agreed to the command first (`DevServerMemory.hasAgreed`; the views ask).
  @discardableResult
  func start(_ plan: DevServerPlan) async -> String? {
    let key = plan.folder.standardizedFileURL.path
    if let existing = runs[key], existing.isRunning { return "\(plan.name) is already running." }
    if let port = plan.port {
      if runs.values.contains(where: { $0.port == port && $0.isRunning }) {
        return "Dew already runs a server on port \(port)."
      }
      let taken = await Task.detached(priority: .userInitiated) { PortProbe.isListening(port: port) }.value
      if taken { return "Something is already listening on port \(port)." }
    }
    let env = LoginEnvironment.forServer(login: await loginEnvironment(), port: plan.port)
    let folder = Self.logFolder
    let log = folder.appendingPathComponent("\(UUID().uuidString).log")
    let command = plan.command
    let spawned: Result<(pid_t, UInt64), DevServerProcess.SpawnFailure> = await Task.detached(priority: .userInitiated) {
      try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      switch DevServerProcess.spawn(command, in: plan.folder, environment: env, log: log) {
      case .failure(let failure): return .failure(failure)
      case .success(let pid):
        // Its start time, read at once (a script that fails at once may be gone: then no time, and it's reaped below).
        return .success((pid, DevServerProcess.startTime(pid) ?? 0))
      }
    }.value
    switch spawned {
    case .failure(let failure):
      try? FileManager.default.removeItem(at: log)
      return failure.message
    case .success(let (pid, processStart)):
      // A run started again replaces the ended one (and its log).
      watchers.removeValue(forKey: key)?.discard()
      var run = Run(folder: plan.folder.standardizedFileURL, root: plan.root, name: plan.name, command: plan.command,
                    port: plan.port, pid: pid, started: Date(), output: DevServerOutput())
      run.output.append("\u{1B}[2m$ \(plan.command)\u{1B}[0m\n")
      runs[key] = run
      memory.started(DevServerRecord(folder: key, name: plan.name, command: plan.command, port: plan.port, pid: pid,
                                     processStart: processStart, log: log.path, started: run.started))
      watch(key, pid: pid, processStart: processStart, log: log, child: true, from: 0)
      return nil
    }
  }

  /// Stops the project's server and everything it started (SIGINT, then SIGTERM, then SIGKILL), and forgets its log.
  func stop(_ folder: URL) async {
    let key = folder.standardizedFileURL.path
    guard var run = runs[key] else { return }
    guard run.phase == .running, let watcher = watchers[key] else {
      // Already ended: Stop dismisses it.
      runs[key] = nil
      watchers.removeValue(forKey: key)?.discard()
      return
    }
    run.phase = .stopping
    runs[key] = run
    await watcher.stop(grace: 3)
    watchers[key] = nil
    runs[key] = nil
    memory.ended(folder: key)
  }

  /// Stops it, then starts `plan` (its script read again, `LocalProjects.restart`).
  @discardableResult
  func restart(_ folder: URL, as plan: DevServerPlan) async -> String? {
    await stop(folder)
    return await start(plan)
  }

  /// Every server Dew runs stops (Settings' switch went off: their button, card and drawer go with it, so none is
  /// left running out of reach). Returns how many were running.
  @discardableResult
  func stopAll() async -> Int {
    let running = runs.values.filter(\.isRunning).map(\.folder)
    drawers = []
    // At once: each can take its 6 s of signals, and each waits on its own queue.
    await withTaskGroup(of: Void.self) { group in
      for folder in runs.values.map(\.folder) { group.addTask { await self.stop(folder) } }
    }
    return running.count
  }

  // MARK: Quit and launch

  /// Dew is quitting: the servers stop (a second at most for each to end by itself, then they're killed), unless
  /// Settings keeps them, in which case they're left running and Dew stops reading them.
  func quit() {
    let keep = keepsOnQuit
    let all = Array(watchers.values)
    watchers = [:]
    if keep {
      all.forEach { $0.detach() }
      return
    }
    DispatchQueue.concurrentPerform(iterations: all.count) { all[$0].stopNow(grace: 0.6) }
    for key in runs.keys { memory.ended(folder: key) }
    runs = [:]
  }

  /// At launch: servers kept running (or left by a crash) whose process still runs are Dew's again, with their log;
  /// the logs of those that ended go, as do any logs nothing claims.
  func adoptKept() {
    let (live, gone) = memory.sortAtLaunch { pid, started in DevServerProcess.isAlive(pid, started: started) }
    for record in gone { try? FileManager.default.removeItem(atPath: record.log) }
    // By name: the folder's listing may spell the temporary folder another way (/private/var/… for /var/…).
    let claimed = Set(live.map { URL(fileURLWithPath: $0.log).lastPathComponent })
    if let stray = try? FileManager.default.contentsOfDirectory(at: Self.logFolder, includingPropertiesForKeys: nil) {
      for file in stray where !claimed.contains(file.lastPathComponent) { try? FileManager.default.removeItem(at: file) }
    }
    for record in live where runs[record.folder] == nil {
      let folder = URL(fileURLWithPath: record.folder, isDirectory: true)
      runs[record.folder] = Run(folder: folder, root: nil, name: record.name, command: record.command, port: record.port,
                                pid: record.pid, started: record.started, output: DevServerOutput())
      let log = URL(fileURLWithPath: record.log)
      // The output since it started, its last part (the drawer keeps 5,000 lines anyway).
      let size = (try? FileManager.default.attributesOfItem(atPath: record.log)[.size] as? NSNumber)?.uint64Value ?? 0
      watch(record.folder, pid: record.pid, processStart: record.processStart, log: log, child: false,
            from: size > DevServerWatcher.adoptTail ? size - DevServerWatcher.adoptTail : 0)
    }
  }

  // MARK: Pieces

  private func watch(_ key: String, pid: pid_t, processStart: UInt64, log: URL, child: Bool, from offset: UInt64) {
    let watcher = DevServerWatcher(pid: pid, processStart: processStart, log: log, child: child, offset: offset)
    watchers[key] = watcher
    watcher.start(output: { [weak self] data in
      self?.runs[key]?.output.append(data)
    }, exited: { [weak self] code in
      guard let self, self.watchers[key] === watcher else { return }
      self.watchers[key] = nil
      self.memory.ended(folder: key)
      guard var run = self.runs[key], run.phase == .running else { return }
      run.phase = .exited(code)
      run.output.append("\u{1B}[2m" + (code.map { "Exited with code \($0)" } ?? "Ended") + "\u{1B}[0m\n")
      self.runs[key] = run
    })
  }

  private func loginEnvironment() async -> [String: String]? {
    if let environmentOverride { return environmentOverride }
    if let environment, Date().timeIntervalSince(environment.at) < Self.environmentFor, environment.values != nil {
      return environment.values
    }
    let values = await Task.detached(priority: .userInitiated) { LoginEnvironment.read() }.value
    environment = (values, Date())
    return values
  }
}

/// A run's output as the drawer shows it, and each line's file references (found once per line, not per drawing).
@MainActor
@Observable
final class DevServerOutput {
  private(set) var log = DevServerLog()
  @ObservationIgnored private var links: [Int: (text: String, links: [DevServerFileLink])] = [:]

  func append(_ data: Data) { log.append(data); trim() }
  func append(_ text: String) { log.append(text); trim() }

  /// Line `number`'s links into the project (`plain` is its text without colors), kept while the line is.
  func links(_ number: Int, plain: String, folder: URL, root: URL?) -> [DevServerFileLink] {
    if let hit = links[number], hit.text == plain { return hit.links }
    let found = DevServerFileLinks.links(in: plain, folder: folder, root: root) { FileManager.default.fileExists(atPath: $0.path) }
    links[number] = (plain, found)
    return found
  }

  private func trim() {
    let first = log.dropped
    if links.count > DevServerLog.limit + 200 { links = links.filter { $0.key >= first } }
  }
}

extension DevServers.Run {
  var isRunning: Bool { phase == .running || phase == .stopping }
}

/// One server's process and log, watched on a queue of its own: new output read as it's written, four times a second at
/// most (`readGap`); its end noticed as it comes; the processes it starts looked at every 5 s. Past `cutAt` read bytes,
/// the disk under them is freed (the drawer keeps what it read), and the file is removed when the server ends.
final class DevServerWatcher: @unchecked Sendable {
  static let cutAt: UInt64 = 8 * 1024 * 1024
  static let adoptTail: UInt64 = 512 * 1024

  private let queue = DispatchQueue(label: "dew.devServer", qos: .utility)
  private let pid: pid_t
  private let processStart: UInt64
  private let log: URL
  /// Dew's own child (started in this launch): reaped with `waitpid`, its exit code known.
  private let child: Bool
  private var offset: UInt64
  /// The start of the file freed so far (`punch`).
  private var punched: UInt64 = 0
  private var handle: FileHandle?
  private var timer: DispatchSourceTimer?
  /// The file grew (any process's write): read at once, or once `readGap` after the last read (`outputCame`).
  private var written: DispatchSourceFileSystemObject?
  /// When the last read was (`DispatchTime` nanoseconds), and the one read waiting for `readGap` to pass, if any.
  private var lastRead: UInt64?
  private var pendingRead: DispatchWorkItem?
  /// The process ended: its end handled at once.
  private var exit: DispatchSourceProcess?
  private var tracked: [pid_t: UInt64] = [:]
  private var ended = false
  private var output: (@MainActor @Sendable (Data) -> Void)?
  private var exited: (@MainActor @Sendable (Int32?) -> Void)?

  init(pid: pid_t, processStart: UInt64, log: URL, child: Bool, offset: UInt64) {
    self.pid = pid; self.processStart = processStart; self.log = log; self.child = child; self.offset = offset
  }

  func start(output: @escaping @MainActor @Sendable (Data) -> Void, exited: @escaping @MainActor @Sendable (Int32?) -> Void) {
    queue.async { [self] in
      self.output = output
      self.exited = exited
      handle = try? FileHandle(forUpdating: log)
      // Taken back at launch: what came before the part shown (written while Dew was closed) is freed.
      if offset > 0 { punch(upTo: offset) }
      // What's there now, at once: a server taken back may write nothing more, and Dew behind other apps (App Nap) can
      // have its timers' first ticks put off.
      read()
      // Output is read as it's written, and the end noticed as it comes, with no clock: the file's own events, which
      // come for every append, the server's too, and the process's exit (at once for one already gone). A server writing
      // a stream of small appends is read four times a second at most, as the drawer was fed before (`outputCame`).
      // Its own descriptor, for events only, closed once the source is done with it.
      let fd = open(log.path, O_EVTONLY)
      if fd >= 0 {
        let written = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend], queue: queue)
        written.setEventHandler { [weak self] in
          guard let self, !self.ended else { return }
          self.outputCame()
        }
        written.setCancelHandler { Darwin.close(fd) }
        self.written = written
        written.resume()
      }
      let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
      exit.setEventHandler { [weak self] in self?.checkEnd() }
      self.exit = exit
      exit.resume()
      // What has no event: the processes it starts, kept for Stop (a tool that leaves its watcher behind). Each look
      // also reads and checks the end, in case an event was missed.
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now() + Self.lookEvery, repeating: Self.lookEvery, leeway: .seconds(1))
      timer.setEventHandler { [weak self] in self?.tick() }
      self.timer = timer
      timer.resume()
      DevServerProcess.track(pid, into: &tracked)
    }
  }

  /// How often the processes it started are looked at again, with no event for them.
  static let lookEvery: DispatchTimeInterval = .seconds(5)
  /// The least time between two reads of new output: each read hands the drawer what came, on the main thread.
  static let readGap: UInt64 = 250_000_000

  /// The file grew: read now if the last read was `readGap` ago or more; otherwise once, when it will be (one waiting
  /// at most: what comes meanwhile is read with it). Nothing waits while no output comes.
  private func outputCame() {
    guard pendingRead == nil else { return }
    let now = DispatchTime.now().uptimeNanoseconds
    guard let last = lastRead, now < last + Self.readGap else { return read() }
    let pending = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.pendingRead = nil
      guard !self.ended else { return }
      self.read()
    }
    pendingRead = pending
    queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: last + Self.readGap), execute: pending)
  }

  /// For tests (`UIDevServerTests`): whether its file opened, how far it has read, and whether it stopped reading.
  func readState() -> (opened: Bool, offset: UInt64, ended: Bool) {
    queue.sync { (handle != nil, offset, ended) }
  }

  private func tick() {
    guard !ended else { return }
    read()
    if checkEnd() { return }
    DevServerProcess.track(pid, into: &tracked)
  }

  /// Finishes when the process has ended; true then.
  @discardableResult
  private func checkEnd() -> Bool {
    guard !ended else { return true }
    guard let code = endedCode() else { return false }
    finish(code)
    return true
  }

  /// The process's end: its code for Dew's child (reaped), nil code for one adopted. Nil while it runs.
  private func endedCode() -> Int32?? {
    if child {
      var status: Int32 = 0
      let done = waitpid(pid, &status, WNOHANG)
      guard done == pid || (done == -1 && errno == ECHILD) else { return nil }
      if done == -1 { return .some(nil) }
      let code = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
      return .some(code)
    }
    return DevServerProcess.isAlive(pid, started: processStart) ? nil : .some(nil)
  }

  /// The server ended by itself: what it started is ended too (a tool that leaves its watcher behind still holds the
  /// port), the last output is read and the file goes.
  private func finish(_ code: Int32?) {
    ended = true
    DevServerProcess.stop(group: pid, started: processStart, tracked: tracked, grace: 1)
    read()
    close()
    let exited = exited
    DispatchQueue.main.async { MainActor.assumeIsolated { exited?(code) } }
  }

  private func read() {
    guard let handle else { return }
    lastRead = DispatchTime.now().uptimeNanoseconds
    do {
      try handle.seek(toOffset: offset)
      guard let data = try handle.readToEnd(), !data.isEmpty else { return }
      offset += UInt64(data.count)
      let output = output
      DispatchQueue.main.async { MainActor.assumeIsolated { output?(data) } }
      if offset - punched > Self.cutAt { punch(upTo: offset) }
    } catch {}
  }

  /// Frees the disk under what's been read (`F_PUNCHHOLE`): the file keeps its length and the server keeps appending,
  /// so nothing it writes meanwhile is lost (cutting the file back would lose what came between the read and the cut).
  private func punch(upTo end: UInt64) {
    guard let fd = handle?.fileDescriptor else { return }
    let block: UInt64 = 64 * 1024
    let upTo = end / block * block
    guard upTo > punched else { return }
    var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(punched), fp_length: off_t(upTo - punched))
    if fcntl(fd, F_PUNCHHOLE, &hole) == 0 { punched = upTo }
  }

  private func close() {
    stopWatching()
    try? handle?.close()
    handle = nil
    try? FileManager.default.removeItem(at: log)
  }

  private func stopWatching() {
    pendingRead?.cancel()
    pendingRead = nil
    timer?.cancel()
    timer = nil
    written?.cancel()
    written = nil
    exit?.cancel()
    exit = nil
  }

  private func reap() {
    guard child else { return }
    var status: Int32 = 0
    _ = waitpid(pid, &status, WNOHANG)
  }

  /// Stop pressed: the whole tree ends, then the file goes. Returns when it has.
  func stop(grace: TimeInterval) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      queue.async { [self] in
        stopNowOnQueue(grace: grace)
        continuation.resume()
      }
    }
  }

  /// Quitting: the same, waiting here.
  func stopNow(grace: TimeInterval) {
    queue.sync { stopNowOnQueue(grace: grace) }
  }

  private func stopNowOnQueue(grace: TimeInterval) {
    guard !ended else { return }
    ended = true
    // Dew's own child collected before the watcher goes (`close` ends the timer that reaps it).
    DevServerProcess.stop(group: pid, started: processStart, tracked: tracked, grace: grace, reap: { [self] in reap() },
                          collect: child ? pid : nil)
    close()
  }

  /// Quitting with servers kept: they run on, writing to their file; Dew stops reading it.
  func detach() {
    queue.sync {
      ended = true
      stopWatching()
      try? handle?.close()
      handle = nil
    }
  }

  /// The run was replaced or dismissed after it ended (never while it runs: that's `stop`).
  func discard() {
    queue.async { [self] in
      guard !ended else { return }
      ended = true
      close()
    }
  }
}

/// How a server Dew runs reads and looks: its state's words, its dot's color, and the drawer's terminal colors (on
/// its dark background).
@MainActor
enum DevServerLook {
  static func status(_ run: DevServers.Run, starting: Bool = false) -> String {
    switch run.phase {
    case .running: return starting ? "Starting…" : "Running"
    case .stopping: return "Stopping…"
    case .exited(let code?): return code == 0 ? "Ended" : "Exited with code \(code)"
    case .exited(nil): return "Ended"
    }
  }

  static func color(_ phase: DevServers.Phase) -> NSColor {
    switch phase {
    case .running: return .systemGreen
    case .stopping: return .systemOrange
    case .exited(let code): return code == 0 || code == nil ? .systemGray : .systemRed
    }
  }

  /// The drawer's ground and its plain text.
  static let ground = NSColor(white: 0.11, alpha: 1)
  static let text = NSColor(white: 0.86, alpha: 1)
  static let height: CGFloat = 260

  /// The agreement's code (a script, a hook, a run setting) is shown whole: past `codeScrollLines` lines (or as many
  /// characters as fill them) it scrolls in a block `codeScrollHeight` tall, never cut, since it's what the person
  /// agrees to run.
  nonisolated static let codeScrollLines = 8
  static let codeScrollHeight: CGFloat = 130
  nonisolated static func codeScrolls(_ text: String) -> Bool {
    text.split(separator: "\n", omittingEmptySubsequences: false).count > codeScrollLines || text.count > codeScrollLines * 60
  }

  nonisolated static let ansiBase: [(Double, Double, Double)] = [
    (0.2, 0.2, 0.2), (0.94, 0.38, 0.38), (0.45, 0.82, 0.45), (0.92, 0.8, 0.38), (0.45, 0.62, 0.98), (0.8, 0.5, 0.92),
    (0.4, 0.82, 0.88), (0.85, 0.85, 0.85),
    (0.5, 0.5, 0.5), (1, 0.5, 0.5), (0.55, 0.92, 0.55), (1, 0.9, 0.5), (0.6, 0.75, 1), (0.9, 0.62, 1), (0.55, 0.92, 0.96), (1, 1, 1),
  ]

  /// The 16 terminal colors, the 256-color cube and its grays.
  nonisolated static func ansi(_ index: Int) -> NSColor {
    if index < 16 {
      let (r, g, b) = ansiBase[max(0, index)]
      return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }
    if index < 232 {
      let n = index - 16
      let level = { (v: Int) -> Double in v == 0 ? 0 : Double(55 + v * 40) / 255 }
      return NSColor(srgbRed: level(n / 36), green: level((n / 6) % 6), blue: level(n % 6), alpha: 1)
    }
    return NSColor(white: Double(8 + (min(index, 255) - 232) * 10) / 255, alpha: 1)
  }

  /// A log line drawn: its colored runs (`AnsiText`), its file:line references as links into the editor
  /// (`EditorLink.drawerURL`, found once per line by `DevServerOutput.links`).
  static func attributed(_ line: String, number: Int, output: DevServerOutput, folder: URL, root: URL?, font: NSFont) -> NSAttributedString {
    let out = NSMutableAttributedString()
    let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
    for run in AnsiText.runs(line) {
      var color = run.style.color.map(ansi) ?? text
      if run.style.dim { color = color.withAlphaComponent(0.55) }
      var attributes: [NSAttributedString.Key: Any] = [.font: run.style.bold ? bold : font, .foregroundColor: color]
      if run.style.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
      out.append(NSAttributedString(string: run.text, attributes: attributes))
    }
    let plain = out.string
    for link in output.links(number, plain: plain, folder: folder, root: root) {
      guard let url = EditorLink.drawerURL(link) else { continue }
      out.addAttributes([.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue], range: NSRange(link.range, in: plain))
    }
    return out
  }
}
