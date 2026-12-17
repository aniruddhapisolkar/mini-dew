import Foundation

/// A dev server Dew started, as kept in the Mac's defaults while it runs: so a server left running when Dew quit (the
/// person's choice) or when Dew crashed is Dew's again at the next launch, with its log and Stop. Never synced.
public struct DevServerRecord: Codable, Equatable, Sendable {
  public var folder: String
  public var name: String
  /// What Dew ran (the project's script, `bun run dev`).
  public var command: String
  public var port: Int?
  public var pid: Int32
  /// The process's start time (microseconds), so a reused pid is never taken for it.
  public var processStart: UInt64
  public var log: String
  public var started: Date

  public init(folder: String, name: String, command: String, port: Int?, pid: Int32, processStart: UInt64, log: String, started: Date) {
    self.folder = folder; self.name = name; self.command = command; self.port = port; self.pid = pid
    self.processStart = processStart; self.log = log; self.started = started
  }
}

/// The dev servers Dew runs, and the commands the person agreed to have Dew run (the first Start for a project shows
/// its command in full and asks; the same command in the same folder doesn't ask again).
@MainActor
public final class DevServerMemory {
  public static let limit = 60
  static let runningKey = "localProjects.devServers"
  static let agreedKey = "localProjects.agreedStarts"

  private let defaults: UserDefaults
  public private(set) var running: [DevServerRecord]
  private var agreed: [String]

  public init(defaults: UserDefaults) {
    self.defaults = defaults
    running = (defaults.data(forKey: Self.runningKey)).flatMap { try? JSONDecoder().decode([DevServerRecord].self, from: $0) } ?? []
    agreed = defaults.stringArray(forKey: Self.agreedKey) ?? []
  }

  public func started(_ record: DevServerRecord) {
    running.removeAll { $0.folder == record.folder }
    running.append(record)
    saveRunning()
  }

  public func ended(folder: String) {
    guard running.contains(where: { $0.folder == folder }) else { return }
    running.removeAll { $0.folder == folder }
    saveRunning()
  }

  /// The person agreed to Dew running `command` in `folder`.
  public func hasAgreed(_ command: String, in folder: String) -> Bool { agreed.contains(Self.agreement(command, folder)) }

  public func agree(_ command: String, in folder: String) {
    let key = Self.agreement(command, folder)
    agreed.removeAll { $0 == key }
    agreed.append(key)
    if agreed.count > Self.limit { agreed.removeFirst(agreed.count - Self.limit) }
    defaults.set(agreed, forKey: Self.agreedKey)
  }

  /// The switch went off: what was agreed is forgotten (running servers stay Dew's until they stop).
  public func forgetAgreements() {
    agreed = []
    defaults.removeObject(forKey: Self.agreedKey)
  }

  static func agreement(_ command: String, _ folder: String) -> String { folder + "\u{0}" + command }

  private func saveRunning() {
    if running.isEmpty { defaults.removeObject(forKey: Self.runningKey) }
    else if let data = try? JSONEncoder().encode(running) { defaults.set(data, forKey: Self.runningKey) }
  }

  /// At launch: the records whose process still runs (adopted again) and those whose process is gone (their logs to
  /// delete). `alive` says whether a pid is still the process that started at a time.
  public func sortAtLaunch(alive: (Int32, UInt64) -> Bool) -> (live: [DevServerRecord], gone: [DevServerRecord]) {
    let live = running.filter { alive($0.pid, $0.processStart) }
    let gone = running.filter { !alive($0.pid, $0.processStart) }
    if !gone.isEmpty {
      running = live
      saveRunning()
    }
    return (live, gone)
  }
}

/// What Start would run for a project that isn't running: its own script (`LocalProject.devScript`, `bun run dev`), in
/// its folder. Never the remembered command, which is display text. The person agrees to all of what
/// decides what runs (`agreement`): the command, the script's own text, its pre and post hooks, and the project's
/// `.npmrc` settings that change how scripts run. Any of them changing asks again.
public struct DevServerPlan: Equatable, Sendable {
  public var folder: URL
  public var root: URL?
  public var name: String
  /// What Dew types, in effect (`npm run dev`).
  public var command: String
  /// The script's own text in `package.json` (`vite --host`): what the command runs.
  public var script: String
  /// Its hooks, run around it (`predev: node scripts/check.js`).
  public var hooks: [String]
  /// The project's settings that change how scripts run, each with its file: `.npmrc: script-shell=/bin/bash`,
  /// `.yarnrc.yml: yarnPath: .yarn/releases/yarn-4.cjs` (yarn then runs that file from the repo), `bunfig.toml [run]:
  /// shell = "system"`. Nothing else in those files (a registry token) is read out.
  public var settings: [String]
  /// What last served the page, when that isn't this command (`python3 -m http.server 8000`).
  public var lastServedBy: String?
  /// The page's port: `PORT` for tools that read it, and the one server per port rule.
  public var port: Int?

  public init(folder: URL, root: URL?, name: String, command: String, script: String = "", hooks: [String] = [],
              settings: [String] = [], lastServedBy: String? = nil, port: Int?) {
    self.folder = folder; self.root = root; self.name = name; self.command = command; self.script = script
    self.hooks = hooks; self.settings = settings; self.lastServedBy = lastServedBy; self.port = port
  }

  /// What the person agrees to: everything that decides what runs.
  public var agreement: String { ([command, script] + hooks + settings).joined(separator: "\n") }

  /// The `.npmrc` keys that change how a script runs.
  static let runSettings: Set<String> = ["script-shell", "shell", "node-options", "ignore-scripts", "scripts-prepend-node-path",
                                         "enable-pre-post-scripts", "node-linker"]

  /// The remembered project's folder read again (blocking: off the main thread). Nil, so no Start, when the folder is
  /// gone, when macOS guards it and the person hasn't let Dew read it, or when it has no dev script.
  public static func make(_ remembered: RememberedProject, port: Int?, files: ProjectFiles, mayRead: Bool) -> DevServerPlan? {
    var plan = make(folder: remembered.folderURL, port: port, files: files, mayRead: mayRead)
    // Said when Start's command isn't what served the page last (a clone looked at with `python3 -m http.server`).
    if let plan0 = plan, remembered.command != plan0.command { plan?.lastServedBy = remembered.command ?? remembered.tool }
    return plan
  }

  /// `folder`'s plan as its files say now (Run reads it again, so what runs is what was shown).
  public static func make(folder: URL, port: Int?, files: ProjectFiles, mayRead: Bool) -> DevServerPlan? {
    // The guard first: even a look at whether the folder exists would have macOS ask.
    guard GuardedFolders.place(of: folder) == nil || mayRead else { return nil }
    guard files.exists(folder) else { return nil }
    let project = ProjectReader.read(folder, files: files, readFiles: true, allowGuarded: mayRead)
    guard let command = project.devScript, let name = command.split(separator: " ").last.map(String.init),
          let data = files.contents(folder.appendingPathComponent("package.json")),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let scripts = json["scripts"] as? [String: Any], let script = scripts[name] as? String else { return nil }
    let hooks = ["pre\(name)", "post\(name)"].compactMap { hook in (scripts[hook] as? String).map { "\(hook): \($0)" } }
    return DevServerPlan(folder: folder, root: project.root, name: project.name, command: command, script: script, hooks: hooks,
                         settings: runSettings(folder, root: project.root, files: files), port: port)
  }

  /// The run settings from the folder up to its work tree's root (four folders at most), nearest first: `.npmrc`'s
  /// (npm, pnpm), `.yarnrc.yml`'s `yarnPath`, and `bunfig.toml`'s `[run]` table and top-level `preload`.
  static func runSettings(_ folder: URL, root: URL?, files: ProjectFiles) -> [String] {
    var out: [String] = []
    var seen = Set<String>()
    func add(_ file: String, _ key: String, _ line: String) {
      guard seen.insert(file + " " + key).inserted else { return }
      out.append("\(file): \(line)")
    }
    var dir = folder
    for _ in 0..<4 {
      if let text = files.contents(dir.appendingPathComponent(".npmrc")).map({ String(decoding: $0, as: UTF8.self) }) {
        for raw in text.split(whereSeparator: \.isNewline) {
          let line = raw.trimmingCharacters(in: .whitespaces)
          guard !line.hasPrefix("#"), !line.hasPrefix(";"), let eq = line.firstIndex(of: "=") else { continue }
          let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
          guard runSettings.contains(key) else { continue }
          add(".npmrc", key, "\(key)=\(line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces))")
        }
      }
      if let text = files.contents(dir.appendingPathComponent(".yarnrc.yml")).map({ String(decoding: $0, as: UTF8.self) }) {
        // Top-level keys only (not indented).
        for raw in text.split(whereSeparator: \.isNewline) where raw.hasPrefix("yarnPath:") {
          add(".yarnrc.yml", "yarnPath", raw.trimmingCharacters(in: .whitespaces))
        }
      }
      if let text = files.contents(dir.appendingPathComponent("bunfig.toml")).map({ String(decoding: $0, as: UTF8.self) }) {
        var table = ""
        var pending: (key: String, line: String)?
        for raw in text.split(whereSeparator: \.isNewline) {
          let line = raw.trimmingCharacters(in: .whitespaces)
          if var open = pending {
            // A value over several lines (`preload = [`…`]`).
            open.line += " " + line
            pending = line.contains("]") ? nil : open
            if pending == nil { add(table.isEmpty ? "bunfig.toml" : "bunfig.toml [\(table)]", open.key, open.line) }
            continue
          }
          if line.hasPrefix("[") { table = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")); continue }
          guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
          let key = line[..<eq].trimmingCharacters(in: .whitespaces)
          guard (table == "run" && ["shell", "preload", "bun", "silent"].contains(key)) || (table.isEmpty && key == "preload") else { continue }
          if line.contains("["), !line.contains("]") { pending = (key, line); continue }
          add(table.isEmpty ? "bunfig.toml" : "bunfig.toml [\(table)]", key, line)
        }
      }
      if let root, dir.standardizedFileURL.path == root.standardizedFileURL.path { break }
      let up = dir.deletingLastPathComponent()
      if up.path == dir.path || up.path == NSHomeDirectory() { break }
      dir = up
    }
    return out
  }
}
