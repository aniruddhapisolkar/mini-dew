import Darwin
import Foundation

/// Which process serves a local port, its folder and the command that started it. Read as
/// the person, with no entitlement: `lsof` for the listener, `proc_pidinfo` for its folder and parent, `KERN_PROCARGS2`
/// for its arguments (never its environment).
public struct ServingProcess: Equatable, Sendable {
  public var pid: pid_t
  /// When it started (µs since 1970): a pid used again by another process is another server.
  public var startTime: UInt64
  /// The tool, as people call it: `vite` for `node …/.bin/vite`, `python3 -m http.server`, else the process name.
  public var tool: String
  /// Its working folder, symlinks resolved: the project.
  public var folder: URL
  /// The package manager's script or `make` target above it (`bun run dev`, `make dev`), secrets left out.
  public var script: String?
  /// Its own command line as typed in its folder (`python3 -m http.server 8000`, `npx vite`), secrets left out.
  public var ownCommand: String?
  /// It listens on every interface (`*:5173`), so other devices on the network can open it.
  public var allInterfaces: Bool

  public init(pid: pid_t, startTime: UInt64, tool: String, folder: URL, script: String?, ownCommand: String?, allInterfaces: Bool) {
    self.pid = pid; self.startTime = startTime; self.tool = tool; self.folder = folder; self.script = script
    self.ownCommand = ownCommand; self.allInterfaces = allInterfaces
  }

  /// The command that starts it again: the script it was started by; for a Node tool run directly, the project's own dev
  /// script when it has one (`bun run dev` over `npx vite`); else its own command line.
  public func command(project: LocalProject?) -> String? {
    if let script { return script }
    let nodeTool = ownCommand?.hasPrefix("npx ") == true || ownCommand?.hasPrefix("bunx ") == true
    if nodeTool, let dev = project?.devScript { return dev }
    return ownCommand ?? project?.devScript
  }
}

/// Why Dew can't name a local page's project.
public enum CantTell: Equatable, Sendable {
  /// A proxy, tunnel or container listens instead of the project (Docker, nginx, ssh…).
  case forwarded(String)
  /// macOS's AirPlay Receiver (Control Center) holds 5000 or 7000.
  case airPlay
  /// Unrelated processes listen on it.
  case several
  /// The process runs from `/`, the home folder or a system folder.
  case noProjectFolder(String)
  /// Its folder can't be read (another user's, or gone).
  case hiddenFolder(String)
}

public enum ServingAnswer: Equatable, Sendable {
  /// The process table couldn't be read in time (`lsof` timed out): nothing to say either way.
  case unknown
  case served(ServingProcess)
  case cantTell(CantTell)
  /// Nothing Dew can see listens on the port.
  case nothing
}

/// One listening socket: who, and on which address (`*:5173`, `127.0.0.1:5173`, `[::1]:5173`).
public struct PortListener: Equatable, Sendable {
  public var pid: pid_t
  public var address: String
  public init(pid: pid_t, address: String) { self.pid = pid; self.address = address }

  /// The port in its address.
  public var port: Int? { address.split(separator: ":").last.flatMap { Int($0) } }
  public var allInterfaces: Bool { address.hasPrefix("*:") || address.hasPrefix("0.0.0.0:") || address.hasPrefix("[::]:") }
}

/// The process table, as Dew reads it (a fake in tests).
public protocol ListeningTable: Sendable {
  /// Nil when the table couldn't be read in time, not "nothing listens".
  func listeners(port: Int) -> [PortListener]?
  /// Every listening TCP socket of the person's processes.
  func allListeners() -> [PortListener]
  func name(_ pid: pid_t) -> String?
  func arguments(_ pid: pid_t) -> [String]
  func workingFolder(_ pid: pid_t) -> URL?
  func parent(_ pid: pid_t) -> pid_t?
  func startTime(_ pid: pid_t) -> UInt64?
}

public enum ServingProcesses {
  /// Process names whose working folder isn't a project's: proxies, tunnels and container runtimes.
  static let forwarders: Set<String> = [
    "com.docker.backend", "com.docker.vpnkit", "vpnkit", "docker", "Docker", "com.docker.supervisor", "Docker Desktop",
    "limactl", "colima", "OrbStack", "OrbStack Helper", "orbstack", "podman", "gvproxy", "rancher-desktop",
    "nginx", "caddy", "httpd", "traefik", "haproxy", "envoy", "ssh", "sshd", "ngrok", "cloudflared", "kubectl",
    "mutagen", "code-tunnel", "Code Helper", "Cursor Helper", "puma-dev", "valet",
  ]

  /// Who serves `port`.
  public static func serving(port: Int, table: ListeningTable) -> ServingAnswer {
    guard let listeners = table.listeners(port: port) else { return .unknown }
    guard !listeners.isEmpty else { return .nothing }
    guard let pid = oneServer(listeners.map(\.pid), table: table) else { return .cantTell(.several) }
    let rawName = table.name(pid) ?? "a process"
    if rawName == "ControlCenter", port == 5000 || port == 7000 { return .cantTell(.airPlay) }
    if forwarders.contains(rawName) { return .cantTell(.forwarded(rawName)) }
    let arguments = table.arguments(pid)
    let tool = toolName(arguments, fallback: rawName)
    guard let cwd = table.workingFolder(pid) else { return .cantTell(.hiddenFolder(tool)) }
    let folder = canonical(cwd)
    if !isProjectFolder(folder) { return .cantTell(.noProjectFolder(tool)) }
    return .served(ServingProcess(pid: pid, startTime: table.startTime(pid) ?? 0, tool: tool, folder: folder,
                                  script: startedBy(pid, folder: folder, table: table), ownCommand: ownCommand(arguments, folder: folder),
                                  allInterfaces: listeners.contains { $0.allInterfaces }))
  }

  /// A folder with its symlinks resolved, unless macOS guards it (`GuardedFolders`): resolving reads the folder's path,
  /// which can raise the guard's prompt there.
  public static func canonical(_ folder: URL) -> URL {
    GuardedFolders.place(of: folder) == nil ? folder.resolvingSymlinksInPath() : folder
  }

  /// Not a project: the root, the home folder itself, or a system folder.
  static func isProjectFolder(_ folder: URL) -> Bool {
    let path = folder.path
    let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
    if path == "/" || path == home || path == NSHomeDirectory() { return false }
    let system = ["/System", "/usr", "/bin", "/sbin", "/Applications", "/Library", "/private/var/db", "/opt/homebrew/Cellar"]
    return !system.contains { path == $0 || path.hasPrefix($0 + "/") }
  }

  /// The process that stands for `pids` listening on one port: the only one, the one the others descend from (a
  /// reloader's parent and its child, a pool's master and its workers), or, when they all run in one folder, the first
  /// of them. Nil when they're unrelated.
  static func oneServer(_ pids: [pid_t], table: ListeningTable) -> pid_t? {
    let unique = Array(Set(pids)).sorted()
    guard unique.count > 1 else { return unique.first }
    let listening = Set(unique)
    let roots = unique.filter { table.parent(of: $0).map { !listening.contains($0) } ?? true }
    if roots.count == 1, let root = roots.first, unique.allSatisfy({ $0 == root || table.descends($0, from: root) }) { return root }
    let folders = unique.map { table.workingFolder($0).map { canonical($0).path } }
    if let first = folders.first, let folder = first, folders.allSatisfy({ $0 == folder }) { return roots.first ?? unique[0] }
    return nil
  }

  /// The tool behind a runtime, from its arguments: `node …/vite` is "vite", `python3 -m http.server` is
  /// "python3 -m http.server"; else the process's name.
  public static func toolName(_ arguments: [String], fallback: String) -> String {
    guard arguments.count > 1 else { return fallback }
    let runtime = base(arguments[0])
    if ["node", "bun", "deno"].contains(runtime), let script = arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) {
      return packageTool(script) ?? base(script)
    }
    if runtime.lowercased().hasPrefix("python"), let module = arguments.firstIndex(of: "-m"), module + 1 < arguments.count {
      // macOS's own Python runs as `…/Python.app/Contents/MacOS/Python`, typed as `python3`.
      return "\(runtime == "Python" ? "python3" : runtime.lowercased()) -m \(arguments[module + 1])"
    }
    return fallback
  }

  /// The package a script path belongs to: `…/node_modules/.bin/vite` and `…/node_modules/vite/bin/vite.js` are "vite"
  /// (scoped packages keep their scope: `@11ty/eleventy`).
  static func packageTool(_ script: String) -> String? {
    let parts = script.split(separator: "/").map(String.init)
    if let bin = parts.firstIndex(of: ".bin"), bin + 1 < parts.count { return parts[bin + 1] }
    if let modules = parts.lastIndex(of: "node_modules"), modules + 1 < parts.count {
      let name = parts[modules + 1]
      if name.hasPrefix("@"), modules + 2 < parts.count { return name + "/" + parts[modules + 2] }
      return name
    }
    return nil
  }

  static func base(_ path: String) -> String { (path as NSString).lastPathComponent }

  // MARK: The command

  /// A package manager's script or `make` target above the server, run in the server's own folder: `bun run dev`. One
  /// run elsewhere (a workspace root's `pnpm run dev` above `apps/web`'s server) isn't this folder's command.
  static func startedBy(_ pid: pid_t, folder: URL, table: ListeningTable) -> String? {
    var current = pid
    for _ in 0..<8 {
      if let cwd = table.workingFolder(current), canonical(cwd).path == folder.path,
         let run = packageManagerRun(table.arguments(current)) ?? makeRun(table.arguments(current)) { return run }
      guard let up = table.parent(of: current), up > 1 else { return nil }
      current = up
    }
    return nil
  }

  /// `npm run dev`, `pnpm dev`, `yarn start`, `bun run dev` (run as `node …/npm-cli.js run dev` too), written as
  /// `<manager> run <script>` (`npm start` as is), with what follows redacted.
  static func packageManagerRun(_ arguments: [String]) -> String? {
    var args = arguments
    if let first = args.first, base(first) == "node", args.count > 1 { args.removeFirst() }
    guard let first = args.first else { return nil }
    let managers = ["npm": "npm", "npm-cli.js": "npm", "pnpm": "pnpm", "pnpm.cjs": "pnpm", "pnpm.js": "pnpm",
                    "yarn": "yarn", "yarn.js": "yarn", "yarn.cjs": "yarn", "bun": "bun"]
    guard let manager = managers[base(first)] else { return nil }
    let rest = Array(args.dropFirst())
    guard let verb = rest.first else { return nil }
    let notScripts: Set<String> = ["install", "i", "add", "x", "exec", "dlx", "create", "init", "ci", "link", "remove", "update", "upgrade"]
    var script: String
    var after: ArraySlice<String>
    if verb == "run" || verb == "run-script" {
      guard rest.count > 1 else { return nil }
      script = rest[1]
      after = rest.dropFirst(2)
    } else if manager == "npm" {
      guard verb == "start" else { return nil }
      return line(["npm", "start"], redacted(Array(rest.dropFirst())))
    } else if !verb.hasPrefix("-"), !notScripts.contains(verb), !verb.contains("/"), !verb.contains(".") {
      script = verb
      after = rest.dropFirst()
    } else {
      return nil
    }
    script = script.trimmingCharacters(in: .whitespaces)
    guard !script.isEmpty else { return nil }
    return line([manager, "run", script], redacted(Array(after)))
  }

  /// `make dev`.
  static func makeRun(_ arguments: [String]) -> String? {
    guard let first = arguments.first, ["make", "gmake"].contains(base(first)), arguments.count > 1 else { return nil }
    return line(["make"], redacted(Array(arguments.dropFirst())))
  }

  /// The server's own command line, as typed in its folder: the executable's name, paths in the folder relative to it,
  /// a Node tool as `npx <tool>` (`bunx` for Bun), secrets left out.
  static func ownCommand(_ arguments: [String], folder: URL) -> String? {
    guard let first = arguments.first else { return nil }
    var runtime = base(first)
    // macOS's own Python runs as `…/Python.app/Contents/MacOS/Python`, typed as `python3`.
    if runtime == "Python" { runtime = "python3" }
    var rest = Array(arguments.dropFirst())
    var head = [runtime]
    if ["node", "bun"].contains(runtime), let index = rest.firstIndex(where: { !$0.hasPrefix("-") }),
       let tool = packageTool(rest[index]) {
      head = [runtime == "bun" ? "bunx" : "npx", tool]
      rest = Array(rest[(index + 1)...])
    }
    let shown = rest.map { relative($0, to: folder) }
    let command = line(head, redacted(shown))
    return command.count > 200 ? nil : command
  }

  /// A path in `folder` relative to it (`./bin/dev`), the home folder as `~`.
  static func relative(_ argument: String, to folder: URL) -> String {
    guard argument.hasPrefix("/") else { return argument }
    let prefix = folder.path + "/"
    if argument.hasPrefix(prefix) { return "./" + argument.dropFirst(prefix.count) }
    let home = NSHomeDirectory() + "/"
    if argument.hasPrefix(home) { return "~/" + argument.dropFirst(home.count) }
    return argument
  }

  /// What stands for a value left out.
  static let hidden = "…"

  /// Arguments with secrets left out, as shown and copied: a secret flag's value (`--token …`, `--api-key=…`,
  /// `PASSWORD=…`, `DewRedaction.isSecret`), a password in an address (`postgres://…@db/x`, `DewRedaction.url`), a
  /// credential header (`Authorization: …`) and anything after `Bearer` or `Basic`. Line breaks and other control
  /// characters become spaces, so a paste is one line.
  static func redacted(_ arguments: [String]) -> [String] {
    var out: [String] = []
    var hideNext = false
    for raw in arguments {
      let argument = String(raw.map { $0.isNewline || ($0.unicodeScalars.first.map { CharacterSet.controlCharacters.contains($0) } ?? false) ? " " : $0 })
      if hideNext { out.append(hidden); hideNext = false; continue }
      if argument.hasPrefix("-"), !argument.contains("=") {
        out.append(argument)
        hideNext = DewRedaction.isSecret(argument.trimmingCharacters(in: CharacterSet(charactersIn: "-")))
        continue
      }
      if let eq = argument.firstIndex(of: "="), !argument[..<eq].contains(" "), !argument[..<eq].contains(":") {
        let name = argument[..<eq].trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        out.append(DewRedaction.isSecret(name) ? "\(argument[...eq])\(hidden)" : "\(argument[...eq])\(value(String(argument[argument.index(after: eq)...])))")
        continue
      }
      out.append(value(argument))
    }
    return out
  }

  /// A value with the secrets inside it left out.
  static func value(_ text: String) -> String {
    var text = text
    // `Authorization: Bearer abc`, `Cookie: a=b`, `X-Api-Key: k`: the header's value.
    if let colon = text.firstIndex(of: ":"), !text[..<colon].contains("/"), !text[..<colon].contains(" "),
       DewRedaction.isSecret(String(text[..<colon])), !text.contains("://") {
      return "\(text[...colon]) \(hidden)"
    }
    if text.contains("://") {
      text = DewRedaction.url(text).replacingOccurrences(of: DewRedaction.placeholder, with: hidden)
    }
    // A token after its scheme, wherever it is.
    for scheme in ["bearer ", "basic ", "token "] {
      if let range = text.range(of: scheme, options: .caseInsensitive) {
        text = text[..<range.upperBound] + hidden
      }
    }
    return text
  }

  /// `words` and `arguments` as one line a shell reads back as they are: a word with anything but letters, digits and
  /// `-_./:=@%+,~…` is single-quoted.
  static func line(_ words: [String], _ arguments: [String]) -> String {
    (words + arguments).map(shellWord).joined(separator: " ")
  }

  static func shellWord(_ word: String) -> String {
    let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:=@%+,~…")
    if !word.isEmpty, word.unicodeScalars.allSatisfy({ safe.contains($0) }) { return word }
    // `~/` stays outside the quotes, where the shell still reads it as the home folder.
    if word.hasPrefix("~/") { return "~/" + quoted(String(word.dropFirst(2))) }
    return quoted(word)
  }

  static func quoted(_ word: String) -> String { "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

extension ListeningTable {
  func parent(of pid: pid_t) -> pid_t? { parent(pid) }

  func descends(_ pid: pid_t, from ancestor: pid_t) -> Bool {
    var current = pid
    for _ in 0..<16 {
      guard let up = parent(current), up > 1 else { return false }
      if up == ancestor { return true }
      current = up
    }
    return false
  }
}

/// The Mac's process table, read as the person.
public struct SystemListeningTable: ListeningTable {
  public init() {}

  public func listeners(port: Int) -> [PortListener]? { lsof(["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpn"]) }
  public func allListeners() -> [PortListener] { lsof(["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"]) ?? [] }

  /// `lsof -F pn`: a `p<pid>` line, then an `n<address>` line for each of its sockets. Two seconds at most; nil past
  /// that or when it can't run (lsof exits 1 when nothing matches: that's an empty list).
  func lsof(_ arguments: [String]) -> [PortListener]? {
    guard let result = ProcessRun.run("/usr/sbin/lsof", arguments, timeout: 2) else { return nil }
    return Self.parse(String(decoding: result.output, as: UTF8.self))
  }

  static func parse(_ output: String) -> [PortListener] {
    var result: [PortListener] = []
    var pid: pid_t?
    for line in output.split(separator: "\n") {
      if line.hasPrefix("p") { pid = pid_t(line.dropFirst()) } else if line.hasPrefix("n"), let pid {
        let address = String(line.dropFirst())
        if !result.contains(PortListener(pid: pid, address: address)) { result.append(PortListener(pid: pid, address: address)) }
      }
    }
    return result
  }

  public func name(_ pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: 256)
    guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return String(cString: buffer)
  }

  /// A process's arguments (`KERN_PROCARGS2`: the count, the executable's path, padding, then argv; the environment that
  /// follows is never read). Empty when it can't be read.
  public func arguments(_ pid: pid_t) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
    let count = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
    var index = MemoryLayout<Int32>.size
    while index < size, buffer[index] != 0 { index += 1 }
    while index < size, buffer[index] == 0 { index += 1 }
    var arguments: [String] = []
    while index < size, arguments.count < Int(count) {
      let start = index
      while index < size, buffer[index] != 0 { index += 1 }
      arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
      index += 1
    }
    return arguments
  }

  public func workingFolder(_ pid: pid_t) -> URL? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    let path = withUnsafePointer(to: info.pvi_cdir.vip_path) {
      $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
    }
    return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
  }

  private func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
  }

  public func parent(_ pid: pid_t) -> pid_t? { bsdInfo(pid).map { pid_t($0.pbi_ppid) } }

  public func startTime(_ pid: pid_t) -> UInt64? {
    bsdInfo(pid).map { UInt64($0.pbi_start_tvsec) * 1_000_000 + UInt64($0.pbi_start_tvusec) }
  }
}
