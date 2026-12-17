import Darwin
import Foundation
import os
import DewCore

/// The `dew` command line tool's way in: a Unix socket in the profile (`DewWire.socketPath`),
/// listening while Settings › AI › "Allow agents" is on (registered on for dev and test
/// launches), and while it's off in a Dew that asks the person to turn it on (`AgentSwitchGate`, `listensWhenOff`).
/// Only the user's own processes can connect: the socket is owner-only and each connection's peer must be this user
/// (`getpeereid`). One request line in, one response line out (after any `DewStream` and `DewNotice` lines),
/// then the connection closes; the work runs on the main actor (`DewCommands`). Who connected is the app's to decide: the
/// peer's pid (`LOCAL_PEERPID`) and its parents give the `AgentIdentity` each command runs for, never what the tool says.
@MainActor
final class DewControlServer {
  let path: String
  private let isEnabled: @MainActor () -> Bool
  private let listensWhenOff: @MainActor () -> Bool
  private var wasEnabled = false
  typealias Handler = @MainActor (DewRequest, AgentIdentity, _ stream: @escaping @Sendable (String) -> Void,
                                  _ notice: @escaping @Sendable (String) -> Void) async -> DewResponse
  private let handle: Handler
  /// Runs when the switch goes off (the socket closing or not) and when Dew quits: what watches pages for `dew` stops.
  var onStop: (@MainActor () -> Void)?
  private var listener: Int32 = -1
  private var acceptSource: DispatchSourceRead?
  private nonisolated static let queue = DispatchQueue(label: "com.dewbrowser.macos.dew", qos: .userInitiated, attributes: .concurrent)
  nonisolated static let log = Logger(subsystem: "com.dewbrowser.macos", category: "dew")

  init(profile: URL, isEnabled: @escaping @MainActor () -> Bool, listensWhenOff: @escaping @MainActor () -> Bool = { false },
       handle: @escaping Handler) {
    self.path = DewWire.socketPath(forProfile: profile)
    self.isEnabled = isEnabled
    self.listensWhenOff = listensWhenOff
    self.handle = handle
  }

  var isListening: Bool { listener >= 0 }

  /// Listens when the setting is on (or when it's off and Dew asks), stops otherwise.
  func update() {
    let enabled = isEnabled()
    defer { wasEnabled = enabled }
    if enabled || listensWhenOff() { start() } else { return stop() }
    if wasEnabled && !enabled { onStop?() }
  }

  func start() {
    guard listener < 0 else { return }
    // This copy holds the profile's lock (`ProfileLock`): a socket file left here is from a run that didn't stop.
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return Self.log.error("socket: \(errno)") }
    guard DewWire.withAddress(of: path, { bind(fd, $0, $1) }) == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
      Self.log.error("couldn't listen on the dew socket: \(errno)")
      close(fd)
      return
    }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    listener = fd
    acceptSource = Self.acceptConnections(on: fd, handle: handle)
    Self.log.notice("dew: listening")
  }

  func stop() {
    guard listener >= 0 else { return }
    acceptSource?.cancel()
    acceptSource = nil
    listener = -1
    unlink(path)
    onStop?()
    Self.log.notice("dew: stopped")
  }

  /// Accepts on the socket's queue (never the main thread's: these closures mustn't inherit its isolation).
  private nonisolated static func acceptConnections(on fd: Int32, handle: @escaping Handler) -> DispatchSourceRead {
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler {
      while true {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return }
        serve(client, handle: handle)
      }
    }
    source.setCancelHandler { close(fd) }
    source.resume()
    return source
  }

  /// Reads the request line (off the main thread), runs it on the main actor, writes the answer and closes.
  private nonisolated static func serve(_ client: Int32, handle: @escaping Handler) {
    _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
    var noSigPipe: Int32 = 1
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { close(client); return }
    var peer: pid_t = 0
    var peerSize = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &peer, &peerSize) == 0, peer > 0 else { close(client); return }
    // Stream lines, notices and the answer leave in order, one at a time.
    let writes = DispatchQueue(label: "com.dewbrowser.macos.dew.write")
    var tv = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    queue.async {
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 64 * 1024)
      while !data.contains(0x0A) {
        let n = read(client, &buffer, buffer.count)
        if n > 0 { data.append(contentsOf: buffer[0..<n]) } else if n < 0 && errno == EINTR { continue } else { break }
        if data.count > 32 * 1024 * 1024 { break }
      }
      let line = data.prefix { $0 != 0x0A }
      guard let request = try? JSONDecoder().decode(DewRequest.self, from: line) else {
        reply(DewResponse(exitCode: 2, stderr: "dew: couldn't read the command"), to: client)
        return
      }
      // Read while the tool waits: its parents are all still there.
      let caller = AgentIdentity.resolve(peer: peer, in: LiveProcessTable())
      let hangup = DispatchSource.makeReadSource(fileDescriptor: dup(client), queue: queue)
      // Only touched on `writes`: a line after the answer mustn't reach whatever reuses the descriptor.
      let answered = Flag()
      let stream: @Sendable (String) -> Void = { text in
        writes.async { if !answered.isSet { write(Self.line(DewStream(text)), to: client) } }
      }
      let notice: @Sendable (String) -> Void = { text in
        writes.async { if !answered.isSet { write(Self.line(DewNotice(text)), to: client) } }
      }
      let work = Task { @MainActor in
        let response = await handle(request, caller, stream, notice)
        writes.async {
          answered.isSet = true
          hangup.cancel()
          reply(response, to: client)
        }
      }
      // The tool gave up and left: what's still running stops, rather than clicking something after it said it failed.
      hangup.setEventHandler {
        var byte: UInt8 = 0
        guard recv(Int32(hangup.handle), &byte, 1, 0) <= 0 else { return }
        work.cancel()
        hangup.cancel()
      }
      hangup.setCancelHandler { close(Int32(hangup.handle)) }
      hangup.resume()
    }
  }

  private nonisolated static func line(_ value: some Encodable) -> Data {
    var data = (try? JSONEncoder().encode(value)) ?? Data()
    data.append(0x0A)
    return data
  }

  private nonisolated static func write(_ data: Data, to client: Int32) {
    data.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let n = Darwin.write(client, buffer.baseAddress! + offset, buffer.count - offset)
        if n <= 0 { if n < 0 && errno == EINTR { continue }; break }
        offset += n
      }
    }
  }

  private nonisolated static func reply(_ response: DewResponse, to client: Int32) {
    write(line(response), to: client)
    close(client)
  }
}

/// A yes/no for one connection, read and written on its `writes` queue only.
private final class Flag: @unchecked Sendable {
  var isSet = false
}
