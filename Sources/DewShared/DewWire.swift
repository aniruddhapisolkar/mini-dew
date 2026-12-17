import CryptoKit
import Foundation

/// What the `dew` command line tool and the app say to each other (compiled into both: `DewCore` and `dew`).
///
/// A running Dew listens on a Unix socket of its profile (`socketPath(forProfile:)`), owner-only. `dew` connects, writes
/// one `DewRequest` as a line of JSON and reads one `DewResponse` line back; the app parses the arguments and does the
/// work, so the tool stays a thin pipe that never goes out of date with the app it talks to.
public enum DewWire {
  /// Socket file name inside the profile folder.
  public static let socketName = "dew.sock"

  /// `sockaddr_un.sun_path` holds 104 bytes with its terminating NUL.
  static let maxSocketPathBytes = 103

  /// Calls `body` with `path` as a socket address (`bind`, `connect`); nil when it doesn't fit.
  public static func withAddress<Result>(of path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      buffer.copyBytes(from: bytes)
      buffer[bytes.count] = 0
    }
    return withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
  }

  /// The profile's socket: `<profile>/dew.sock`, or, when that path is too long for a Unix socket, a per-profile name in
  /// the user's temporary folder (both sides compute the same one).
  public static func socketPath(forProfile profile: URL) -> String {
    let path = profile.standardizedFileURL.appendingPathComponent(socketName).path
    if path.utf8.count <= maxSocketPathBytes { return path }
    let digest = SHA256.hash(data: Data(spelling(of: profile).utf8))
    let name = "dew-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined() + ".sock"
    return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name).path
  }

  /// A profile's path the same way whether its folder exists yet or not, for the hash above: the tool works it out before
  /// starting Dew, and the app after making the folder. `standardizedFileURL` only drops `/private` from `/private/tmp`
  /// and the like for a path that exists, so the two got different names and never met.
  static func spelling(of profile: URL) -> String {
    let path = profile.standardizedFileURL.path
    for root in ["/private/tmp", "/private/var", "/private/etc"] where path == root || path.hasPrefix(root + "/") {
      return String(path.dropFirst("/private".count))
    }
    return path
  }

  /// The real app's bundle id (`LaunchOptions.productionBundleIdentifier`).
  public static let productionBundleIdentifier = "com.dewbrowser.macos"
  /// Whether an app with this bundle id is a Dew: the real app, or a dev or test copy (an id under the real app's).
  public static func isDew(bundleIdentifier: String?) -> Bool {
    guard let bundleIdentifier else { return false }
    return bundleIdentifier == productionBundleIdentifier || bundleIdentifier.hasPrefix(productionBundleIdentifier + ".")
  }

  /// "Dew" for the real app; "Dew (<id>)" for a copy with another bundle id (the folder a launch without
  /// `--user-data-dir` keeps its data in, `LaunchOptions.resolvedUserDataDirectory`).
  public static func defaultDataFolderName(bundleIdentifier: String?) -> String {
    guard let bundleIdentifier, bundleIdentifier != productionBundleIdentifier else { return "Dew" }
    return "Dew (\(bundleIdentifier))"
  }

  /// The profile's lock (`ProfileLock`), which holds the pid of the Dew that has it open.
  public static let lockFileName = "Dew.lock"

  // MARK: Restarting to update

  /// A Dew quitting to install an update leaves this mark beside its socket, holding until when (seconds since 1970):
  /// while it holds, a `dew` that finds no socket waits for the new Dew's instead of opening Dew itself, which could
  /// start the old copy in the middle of the install. The new Dew takes it down as it starts; a restart that never
  /// comes takes it down too.
  public static func updatingMarkPath(forProfile profile: URL) -> String { socketPath(forProfile: profile) + ".updating" }
  /// The longest a mark holds: the quit, the install and the new Dew's start.
  public static let updatingFor: TimeInterval = 120

  public static func markUpdating(profile: URL, until: Date) {
    try? String(until.timeIntervalSince1970).write(toFile: updatingMarkPath(forProfile: profile), atomically: true, encoding: .utf8)
  }

  /// Takes the mark down; with `onlyUntil`, only the mark that attempt wrote (a later attempt's stays).
  public static func clearUpdating(profile: URL, onlyUntil until: Date? = nil) {
    let path = updatingMarkPath(forProfile: profile)
    if let until {
      guard let text = try? String(contentsOfFile: path, encoding: .utf8), text == String(until.timeIntervalSince1970) else { return }
    }
    try? FileManager.default.removeItem(atPath: path)
  }

  /// Until when the profile's mark holds; nil when there's none, it can't be read, its time has passed, or it's further
  /// off than a mark can be (a clock set back since, or not one of Dew's): such a mark holds nothing.
  public static func updatingUntil(profile: URL, now: Date = Date()) -> Date? {
    guard let text = try? String(contentsOfFile: updatingMarkPath(forProfile: profile), encoding: .utf8),
          let seconds = TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines)), seconds.isFinite else { return nil }
    let until = Date(timeIntervalSince1970: seconds)
    // A little slack over a mark's length, for the clock stepping back a moment during the restart.
    return until > now && until <= now.addingTimeInterval(updatingFor + 30) ? until : nil
  }

  /// The app's catalog (`dew catalog`), saved in the profile at each launch, so `dew mcp` can list the tools of a Dew
  /// that isn't running without starting it.
  public static let catalogFileName = "dew-catalog.json"
  /// Its name before `dew catalog` had its own: the next save deletes it (`DewCommands.saveCatalog`).
  // lint: spelling-ok the file's old name, deleted
  public static let oldCatalogFileName = "dew-catalogue.json"

  /// The defaults key of Settings › AI "Allow agents" (`Preferences.allowCommandLineControl`).
  public static let commandLineControlKey = "allowCommandLineControl"

  /// Whether a Dew with this saved value in its default profile takes commands: off until turned on, whatever its bundle
  /// id. Only a test run in a profile of its own registers it on (`LaunchOptions.letsAgentsInUnasked`).
  public static func commandLineControlIsOn(stored: Bool?) -> Bool {
    stored ?? false
  }

  public static func defaultProfile(bundleIdentifier: String?) -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(defaultDataFolderName(bundleIdentifier: bundleIdentifier), isDirectory: true)
  }
}

/// One `dew` invocation: its arguments (without the tool's own options) and where it ran, so relative paths
/// (`dew screenshot shot.png`) mean what they mean in the shell.
public struct DewRequest: Codable, Sendable, Equatable {
  public var argv: [String]
  public var cwd: String
  /// `--json`: machine-readable output.
  public var json: Bool
  /// How long the tool waits for the answer, in seconds (its `--timeout`), so work that runs long (`dew batch`) can stop
  /// in time to answer. Nil from a client that doesn't say.
  public var timeout: Double?
  /// Who sent it, when it isn't a shell: `agentToolClient` for a call through `dew mcp`, which the app holds to what an
  /// agent may do (`DewCommands.refuseForAgent`).
  public var client: String?
  /// The shell's variables `dew connect` reads (`connectVariables`): where agents keep their settings, and the PATH. Only
  /// sent for `connect` and `disconnect`.
  public var environment: [String: String]?
  /// The agent session the command belongs to (`DEW_SESSION`); a `--session` in `argv` wins.
  public var session: String?
  /// `session` came from `DEW_SESSION` in the caller's environment, not a `--session` it gave: how a person hands a
  /// session to an agent (`DewCommands.claimSession`). Nil from an older tool: an argument.
  public var sessionFromEnvironment: Bool?

  public static let agentToolClient = "mcp"
  public static let connectVariables = ["PATH", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "XDG_CONFIG_HOME"]

  public init(argv: [String], cwd: String, json: Bool, timeout: Double? = nil, client: String? = nil,
              environment: [String: String]? = nil, session: String? = nil) {
    self.argv = argv; self.cwd = cwd; self.json = json; self.timeout = timeout; self.client = client
    self.environment = environment; self.session = session
  }

  /// What `dew` sends, from a shell or for `dew mcp`: the one place for what the tool fills in itself. The session is
  /// the tool's `DEW_SESSION` unless the caller passes one.
  public static func fromTool(_ argv: [String], cwd: String, json: Bool, timeout: Double? = nil, client: String? = nil,
                              session: String? = nil,
                              environment: [String: String] = ProcessInfo.processInfo.environment) -> DewRequest {
    let connects = ["connect", "disconnect"].contains(argv.first?.lowercased() ?? "")
    let fromEnvironment = session == nil ? environment["DEW_SESSION"].flatMap { $0.isEmpty ? nil : $0 } : nil
    var request = DewRequest(argv: argv, cwd: cwd, json: json, timeout: timeout, client: client,
                             environment: connects ? environment.filter { connectVariables.contains($0.key) } : nil,
                             session: session ?? fromEnvironment)
    request.sessionFromEnvironment = fromEnvironment != nil ? true : nil
    return request
  }
}

/// The app's answer: what to print, and the exit status.
public struct DewResponse: Codable, Sendable, Equatable {
  public var exitCode: Int32
  public var stdout: String
  public var stderr: String

  public init(exitCode: Int32 = 0, stdout: String = "", stderr: String = "") {
    self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr
  }
}

/// Output the app sends while a command runs (`dew console --follow`), before its answer: the tool prints it to stdout
/// as it comes. Only the last line is the `DewResponse`. An empty one only keeps the connection from timing out.
public struct DewStream: Codable, Sendable, Equatable {
  public var stream: String

  public init(_ stream: String) { self.stream = stream }
}

/// A line the app may send before its answer, which the tool prints to stderr at once: what a command is waiting for
/// ("waiting for the person to let Claude Code control github.com"), so someone watching the agent's terminal sees it.
/// Only the last line is the `DewResponse`.
public struct DewNotice: Codable, Sendable, Equatable {
  public var notice: String

  public init(_ notice: String) { self.notice = notice }
}
