import Darwin
import Foundation

// Dev servers Dew starts: the project's own script, run in its folder with the
// person's login-shell environment, in a session of its own, its output to a file only Dew's user can read. Stopping
// ends its whole process tree, including what left its group.

/// Starting and stopping one dev server's processes. Blocking: call off the main thread.
public enum DevServerProcess {
  /// Starts `command` (a project's script, `bun run dev`: never the remembered display command) in `folder` through
  /// `/bin/sh -c` (which runs a lone command in its own place), in a session and process group of its own, stdin from /dev/null, stdout and stderr appended to `log`.
  /// Nothing of Dew's stays open in it. The pid, or why it couldn't start.
  public static func spawn(_ command: String, in folder: URL, environment: [String: String], log: URL) -> Result<pid_t, SpawnFailure> {
    let fd = open(log.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return .failure(SpawnFailure(message: "Dew couldn't make its log file.")) }
    defer { close(fd) }
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, fd, 1)
    posix_spawn_file_actions_adddup2(&actions, fd, 2)
    if #available(macOS 26, *) { posix_spawn_file_actions_addchdir(&actions, folder.path) } else { posix_spawn_file_actions_addchdir_np(&actions, folder.path) }
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    // A session of its own (so its group is its pid and a terminal hang-up of Dew's never reaches it), default signal
    // handling, nothing blocked, and only stdin, stdout and stderr open.
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
    var noSignals = sigset_t()
    sigemptyset(&noSignals)
    posix_spawnattr_setsigmask(&attributes, &noSignals)
    var allSignals = sigset_t()
    sigfillset(&allSignals)
    posix_spawnattr_setsigdefault(&attributes, &allSignals)

    let argv = ["/bin/sh", "-c", command]
    let cArgs = argv.map { strdup($0) } + [nil]
    let cEnv = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
      cArgs.forEach { free($0) }
      cEnv.forEach { free($0) }
    }
    var pid: pid_t = 0
    let spawned = posix_spawn(&pid, argv[0], &actions, &attributes, cArgs, cEnv)
    guard spawned == 0 else { return .failure(SpawnFailure(message: "Dew couldn't start it (\(String(cString: strerror(spawned))))."))}
    return .success(pid)
  }

  public struct SpawnFailure: Error, Equatable { public var message: String }

  /// Every process under `root` now (with start times, so a reused pid is never taken for one), added to `seen`. Kept
  /// while the server runs: a process that leaves the group (`setsid`, a daemonising tool) is still ended by Stop.
  public static func track(_ root: pid_t, into seen: inout [pid_t: UInt64]) {
    ProcessTree.track(root, into: &seen)
  }

  /// When `pid` started (microseconds since 1970), nil once it's gone.
  public static func startTime(_ pid: pid_t) -> UInt64? { ProcessTree.startTime(pid) }

  /// Which processes still in the server's group Stop counts and signals, beyond those it tracked: only while the group
  /// was the server's when Stop began, only a member that started before Stop began or is a child of a process Dew knows
  /// (the server, a tracked one), and never again once none is left. Once the group empties its id can be taken by an
  /// unrelated process leading a group of its own; it started after Stop began, so it isn't counted, and the sweep is off.
  struct GroupSweep {
    private(set) var on: Bool
    /// When Stop began, as `startTime` gives a process's (microseconds since 1970).
    let began: UInt64

    init(on: Bool, began: UInt64) {
      self.on = on
      self.began = began
    }

    mutating func members(_ inGroup: [pid_t], startTime: (pid_t) -> UInt64?, parent: (pid_t) -> pid_t?,
                          known: (pid_t) -> Bool) -> [pid_t] {
      guard on else { return [] }
      let checked = inGroup.filter { pid in
        guard let start = startTime(pid) else { return false }
        if start < began { return true }
        return parent(pid).map(known) ?? false
      }
      if checked.isEmpty { on = false }
      return checked
    }
  }

  static func nowMicros() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1_000_000) }

  /// `pid`'s parent, nil once it's gone.
  static func parent(of pid: pid_t) -> pid_t? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : nil
  }

  /// Collects `child` (Dew's), a second at most for it to finish ending after its signals.
  static func collect(_ child: pid_t) {
    let until = Date().addingTimeInterval(1)
    repeat {
      var status: Int32 = 0
      let done = waitpid(child, &status, WNOHANG)
      if done == child || done == -1 { return }
      usleep(20_000)
    } while Date() < until
  }

  /// The processes in process group `group` that haven't exited (a zombie waiting for its parent doesn't count).
  public static func groupMembers(_ group: pid_t) -> [pid_t] {
    var buffer = [pid_t](repeating: 0, count: 1024)
    let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
    guard bytes > 0 else { return [] }
    return buffer.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 && !isZombie($0) }
  }

  private static func isZombie(_ pid: pid_t) -> Bool {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
    return info.pbi_status == UInt32(SZOMB)
  }

  /// `pid` is still the process that started at `started`.
  public static func isAlive(_ pid: pid_t, started: UInt64) -> Bool { startTime(pid) == started }

  /// Ends the server's tree: SIGINT to its group (as Ctrl-C would, so tools clean up), SIGTERM to the group and every
  /// tracked process still alive after `grace`, then SIGKILL after `grace` more. Returns once nothing of it is left (its
  /// tracked processes, and anything still in its group, a process reparented away before it was tracked too) or the
  /// last signal is sent. `reap` collects an exited child of Dew's (`waitpid`) while it waits. The group is signaled only
  /// while its leader is still the server, or a process Dew tracked (its start time checked) is still in it: a reused
  /// pid leading an unrelated group never gets a signal.
  public static func stop(group: pid_t, started: UInt64, tracked: [pid_t: UInt64], grace: TimeInterval = 3,
                          reap: (() -> Void)? = nil, collect child: pid_t? = nil) {
    // Dew's own child is collected before this returns, however it ends: one that exited just after the last check
    // would otherwise stay a zombie until Dew quits.
    defer { if let child { collect(child) } }
    var tracked = tracked
    if isAlive(group, started: started) { track(group, into: &tracked) }
    // The server's group now (its leader, or a process Dew tracked in it): what's still in it is its own too, a process
    // reparented to launchd before a tracking pass saw it included (`GroupSweep`: checked, and given up once empty).
    let groupIsTheServers = isAlive(group, started: started)
      || tracked.contains { isAlive($0.key, started: $0.value) && getpgid($0.key) == group }
    var sweep = GroupSweep(on: groupIsTheServers, began: nowMicros())
    let known = tracked
    func isKnown(_ pid: pid_t) -> Bool {
      (pid == group && isAlive(group, started: started)) || known[pid].map { isAlive(pid, started: $0) } == true
    }
    func alive() -> [pid_t] {
      var out = tracked.filter { isAlive($0.key, started: $0.value) }.map(\.key)
      if isAlive(group, started: started) { out.append(group) }
      let members = sweep.members(groupMembers(group), startTime: { startTime($0) }, parent: { parent(of: $0) },
                                  known: isKnown)
      for member in members where !out.contains(member) { out.append(member) }
      return out
    }
    func signal(_ sig: Int32) {
      // Only the server's leader or a checked member (tracked, or from the sweep) in the group lets the group be signaled.
      let living = alive()
      let groupIsOurs = isAlive(group, started: started) || living.contains { getpgid($0) == group }
      if groupIsOurs { killpg(group, sig) }
      for pid in living where pid != group || !groupIsOurs { kill(pid, sig) }
    }
    func wait(_ seconds: TimeInterval) -> Bool {
      let until = Date().addingTimeInterval(seconds)
      repeat {
        reap?()
        // Collected once more: one that exited between the collect above and this check would be left a zombie.
        if alive().isEmpty { reap?(); return true }
        usleep(50_000)
      } while Date() < until
      reap?()
      return alive().isEmpty
    }
    signal(SIGINT)
    if wait(grace) { return }
    signal(SIGTERM)
    if wait(grace) { return }
    signal(SIGKILL)
    _ = wait(1)
  }
}

/// The variables a new Terminal window would have (the person's login and interactive profile), for a dev server's
/// environment: `nvm`, `fnm`, Homebrew's PATH. Read with the person's own shell, its output to a file.
public enum LoginEnvironment {
  /// What the profile left, or nil when the shell didn't answer in `timeout`.
  public static func read(shell: String = LoginEnvironment.shell, timeout: TimeInterval = 4) -> [String: String]? {
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("dew-env-\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]),
          let handle = try? FileHandle(forWritingTo: output) else { return nil }
    defer { try? FileManager.default.removeItem(at: output) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: shell)
    process.arguments = ["-lic", "printf '\(marker)'; /usr/bin/env -0; printf '\(marker)'"]
    process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = handle
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let pid = process.processIdentifier
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if process.isRunning { kill(pid, SIGKILL) } }
    process.waitUntilExit()
    try? handle.close()
    return parse((try? Data(contentsOf: output)) ?? Data())
  }

  /// The person's login shell (the account's, not Dew's own `SHELL`, which a launcher may have set).
  public static var shell: String {
    if let entry = getpwuid(getuid()), let name = entry.pointee.pw_shell, let shell = Optional(String(cString: name)),
       FileManager.default.isExecutableFile(atPath: shell) { return shell }
    return "/bin/zsh"
  }

  static let marker = "__DEW_ENV__"

  /// The variables between the last two markers (a profile may print before and after), shell bookkeeping left out.
  static func parse(_ data: Data) -> [String: String]? {
    let text = String(decoding: data, as: UTF8.self)
    let parts = text.components(separatedBy: marker)
    guard parts.count >= 3 else { return nil }
    var out: [String: String] = [:]
    for entry in parts[parts.count - 2].split(separator: "\0") {
      guard let eq = entry.firstIndex(of: "=") else { continue }
      let name = String(entry[..<eq])
      guard !name.isEmpty, !dropped.contains(name), !name.hasPrefix("__CF"), !name.hasPrefix("XPC_") else { continue }
      out[name] = String(entry[entry.index(after: eq)...])
    }
    return out.isEmpty ? nil : out
  }

  static let dropped: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID",
                                      "ITERM_SESSION_ID", "COLORTERM"]

  /// A dev server's environment: the login shell's (or a plain one when it didn't answer), with colors on (its output
  /// goes to a file, not a terminal), and `PORT` for tools that read it when Dew knows the page's port and the profile
  /// doesn't set one.
  public static func forServer(login: [String: String]?, port: Int?) -> [String: String] {
    var env = login ?? fallback
    env["FORCE_COLOR"] = "1"
    env["CLICOLOR_FORCE"] = "1"
    env["TERM"] = "xterm-256color"
    if let port, env["PORT"] == nil { env["PORT"] = String(port) }
    return env
  }

  static var fallback: [String: String] {
    var env = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(),
               "SHELL": shell, "LANG": "en_US.UTF-8"]
    if let user = ProcessInfo.processInfo.environment["USER"] { env["USER"] = user }
    return env
  }
}
