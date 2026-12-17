import AppKit
import Darwin
import Foundation

/// The Dew this `dew` talks to: its app, its profile and that profile's socket, and how to reach it, starting it when the
/// rules allow. A value, so `dew mcp` can use it from its calls' threads; failures are thrown
/// (`DewToolFailure`, with the exit status), and the plain tool prints them and exits.
struct DewTarget: Sendable {
  typealias Failure = DewToolFailure

  var appURL: URL?
  var bundleID: String
  var profile: URL
  var usesDefaultProfile: Bool
  var noLaunch: Bool
  /// Where the switch that lets `dew` drive Dew is, as messages name it (`switchPlace`).
  var switchPlace = Self.publicSwitchPlace
  static let publicSwitchPlace = "Settings › Advanced › Outside agents"
  /// What that switch lets in.
  var allowed = "AI agents and the dew command"

  var socketPath: String { DewWire.socketPath(forProfile: profile) }

  var controlIsOffMessage: String { "Dew doesn't allow \(allowed) yet. Open Dew and turn on \(switchPlace), then try again." }

  /// Off, and Dew isn't open to ask: a running Dew asks the person itself (`AgentSwitchGate`), and `dew launch` opens it.
  var controlIsOffAndClosedMessage: String {
    "Dew isn't open, and AI agents are off in it. Run `dew launch` to open "
      + "Dew, then try again: Dew asks the person to allow it."
  }

  /// Dew is quitting to install an update and its new copy hasn't started yet: try again in a moment.
  static let updatingMessage = "Dew is restarting to install an update. Try again in a moment."
  /// How long a command waits for the new Dew while it updates.
  static let updatingWait: TimeInterval = 45

  /// The pid of the Dew that holds the profile (`ProfileLock` writes it into `Dew.lock`), if it's alive. Only read:
  /// taking the lock, even briefly, could make a Dew that's starting think another copy has it.
  func runningPID() -> pid_t? {
    guard let text = try? String(contentsOf: profile.appendingPathComponent(DewWire.lockFileName), encoding: .utf8),
          let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
    guard kill(pid, 0) == 0 || errno == EPERM else { return nil }
    // A reused pid: the lock is only still held while that process is a Dew.
    guard let app = NSRunningApplication(processIdentifier: pid), DewWire.isDew(bundleIdentifier: app.bundleIdentifier)
    else { return nil }
    return pid
  }

  // MARK: Socket

  func connectSocket() -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    guard DewWire.withAddress(of: socketPath, { connect(fd, $0, $1) }) == 0 else { close(fd); return nil }
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    return fd
  }

  /// Sends `request` and reads the answer: its last line. Lines before it (`DewLine`: a notice of what the app waits for,
  /// or a streamed part of the answer) go to `heard` as they come.
  func send(_ request: DewRequest, over fd: Int32, timeout: TimeInterval, heard: ((DewLine) -> Void)? = nil) throws -> DewResponse {
    var data = (try? JSONEncoder().encode(request)) ?? Data()
    data.append(0x0A)
    let written = data.withUnsafeBytes { buffer -> Bool in
      var offset = 0
      while offset < buffer.count {
        let n = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
        if n <= 0 { return false }
        offset += n
      }
      return true
    }
    guard written else { throw Failure("couldn't send the command to Dew (\(String(cString: strerror(errno))))") }
    // Zero in both means no timeout at all.
    let whole = timeout.rounded(.down)
    var tv = timeval(tv_sec: Int(whole), tv_usec: max(Int32((timeout - whole) * 1_000_000), whole == 0 ? 1000 : 0))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var received = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let n = read(fd, &buffer, buffer.count)
      if n > 0 {
        received.append(contentsOf: buffer[0..<n])
        while let newline = received.firstIndex(of: 0x0A) {
          guard let line = DewLine(received[received.startIndex..<newline]) else { break }
          heard?(line)
          received.removeSubrange(received.startIndex...newline)
        }
        continue
      }
      if n == 0 { break }
      if errno == EINTR { continue }
      if errno == EAGAIN || errno == EWOULDBLOCK { throw Failure("Dew didn't answer within \(timeout) s (--timeout)") }
      throw Failure("lost the connection to Dew (\(String(cString: strerror(errno))))")
    }
    guard let response = try? JSONDecoder().decode(DewResponse.self, from: received) else {
      throw Failure("Dew closed the connection without an answer")
    }
    return response
  }

  // MARK: Starting Dew

  func launch(foreground: Bool) throws {
    guard let appURL else { throw Failure("couldn't find Dew.app; pass --app /path/to/Dew.app", code: 3) }
    var arguments = ["open"]
    if !foreground { arguments.append("-g") }
    if !usesDefaultProfile { arguments.append("-n") }
    arguments += ["-a", appURL.path, "--args"]
    if !foreground { arguments.append("--background") }
    if !usesDefaultProfile {
      try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
      arguments += ["--user-data-dir=\(profile.path)", "--settings-in-profile"]
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = arguments
    // `dew mcp` speaks on stdout: nothing else may write there.
    process.standardOutput = FileHandle.standardError
    do { try process.run() } catch { throw Failure("couldn't start Dew: \(error.localizedDescription)", code: 3) }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw Failure("couldn't start Dew (open exited \(process.terminationStatus))", code: 3) }
  }

  /// While Dew quits to install an update (`DewWire.updatingUntil`): the new Dew's socket, waited for up to
  /// `updatingWait` (a monotonic clock), Dew never opened meanwhile. Nil with no mark, or once it went with no new Dew
  /// listening: the usual rules decide then. Throws once the wait is up with the mark still holding.
  func waitThroughUpdate() throws -> Int32? {
    guard DewWire.updatingUntil(profile: profile) != nil else { return nil }
    let started = DispatchTime.now().uptimeNanoseconds
    while DewWire.updatingUntil(profile: profile) != nil {
      if let fd = connectSocket() { return fd }
      if Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000 > Self.updatingWait {
        throw Failure(Self.updatingMessage, code: 3)
      }
      usleep(100_000)
    }
    return connectSocket()
  }

  /// The profile's saved switch says no: there's no use starting Dew or waiting for it. Read, not asked of the app, so
  /// this works with Dew closed. Another profile's settings are readable only when kept in its folder
  /// (`--settings-in-profile`); unknown doesn't count as off.
  func commandLineControlIsOff() -> Bool {
    guard appURL != nil else { return false }
    if usesDefaultProfile {
      let stored = CFPreferencesCopyAppValue(DewWire.commandLineControlKey as CFString, bundleID as CFString) as? Bool
      return !DewWire.commandLineControlIsOn(stored: stored)
    }
    guard let data = try? Data(contentsOf: profile.appendingPathComponent("settings.plist")),
          let settings = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
    return settings[DewWire.commandLineControlKey] as? Bool == false
  }

  /// Connects, starting Dew first when allowed; waits for it to listen. With the switch off a running Dew still listens,
  /// to ask the person (`AgentSwitchGate`), but a closed one isn't started for that: `dew launch` opens it.
  func connectOrLaunch(justLaunched: Bool = false) throws -> Int32 {
    if let fd = connectSocket() { return fd }
    if let fd = try waitThroughUpdate() { return fd }
    let pid = runningPID()
    // No Dew now: a mark written since the first look (the old Dew quit meanwhile) is waited through before any other
    // rule answers or opens Dew.
    if pid == nil, let fd = try waitThroughUpdate() { return fd }
    if pid == nil && !justLaunched && commandLineControlIsOff() { throw Failure(controlIsOffAndClosedMessage, code: 4) }
    var launched = justLaunched
    if pid == nil && !launched {
      guard !noLaunch else { throw Failure("Dew isn't running on \(profile.path) (--no-launch)", code: 3) }
      guard usesDefaultProfile else {
        throw Failure("no Dew is running on \(profile.path). Start it (scripts/dev-app.sh for a dev instance, or dew launch --profile …)", code: 3)
      }
      try launch(foreground: false)
      launched = true
    }
    // A Dew that is starting gets time to listen. After that the switch may be off (its saved value can't always be read,
    // or was changed just now), but that's not certain, so the message doesn't say it is.
    let upFor = pid.flatMap { NSRunningApplication(processIdentifier: $0)?.launchDate }.map { Date().timeIntervalSince($0) } ?? 0
    let grace: TimeInterval = launched ? 45 : max(0, 15 - upFor)
    let started = Date()
    while Date().timeIntervalSince(started) < grace + 0.5 {
      if let fd = connectSocket() { return fd }
      usleep(100_000)
    }
    if launched && runningPID() == nil { throw Failure("Dew didn't start (\(appURL?.path ?? "no app"))", code: 3) }
    // Off in a Dew that doesn't ask (a dev copy, a test run, an older Dew): the person turns it on.
    if commandLineControlIsOff() { throw Failure(controlIsOffMessage, code: 4) }
    throw Failure("""
      Dew is running but isn't taking commands at \(socketPath). Check that \(switchPlace) is on, then \
      try again.
      """, code: 4)
  }

  /// One request, start to answer.
  func run(_ request: DewRequest, timeout: TimeInterval, launching: Bool = true) throws -> DewResponse {
    guard let fd = launching ? try connectOrLaunch() : connectSocket() else { throw Failure("Dew isn't running", code: 3) }
    defer { close(fd) }
    return try send(request, over: fd, timeout: timeout)
  }
}
