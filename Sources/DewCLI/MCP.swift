import Foundation

// `dew mcp`: the stdio side of `DewMCPServer`. One JSON-RPC message per line on stdin, answers on
// stdout, nothing else ever written there; calls run side by side, each on its own connection to Dew.

/// Writes whole lines to stdout, one at a time.
final class MCPOutput: @unchecked Sendable {
  private let lock = NSLock()

  func send(_ message: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
    write(data)
  }

  /// One message, already encoded.
  func write(_ data: Data) {
    lock.lock(); defer { lock.unlock() }
    FileHandle.standardOutput.write(data + Data([0x0A]))
  }
}

/// The app's catalog (`dew catalog`): from the running Dew, else the one it saved in its profile when it last started
/// (`DewWire.catalogFileName`), so a client that starts with Dew closed (Claude Desktop starts its servers with itself)
/// gets the tools without Dew starting. Only a profile Dew has never run on starts it, to ask.
struct CatalogSource: Sendable {
  var target: DewTarget
  var timeout: TimeInterval

  var savedFile: URL { target.profile.appendingPathComponent(DewWire.catalogFileName) }

  func fetch(_ way: DewMCPServer.CatalogWay) throws -> DewCatalog {
    if way == .current, let fd = target.connectSocket() {
      defer { close(fd) }
      return try decode(target.send(request, over: fd, timeout: timeout))
    }
    if let data = try? Data(contentsOf: savedFile), let saved = try? JSONDecoder().decode(DewCatalog.self, from: data) { return saved }
    guard way == .current else { throw DewMCPServer.Failure("Dew hasn't saved its commands here yet", code: 3) }
    return try decode(target.run(request, timeout: timeout))
  }

  var request: DewRequest { DewRequest.fromTool(["catalog"], cwd: FileManager.default.currentDirectoryPath, json: true) }

  func decode(_ response: DewResponse) throws -> DewCatalog {
    guard response.exitCode == 0 else {
      if response.exitCode == 2 { throw DewMCPServer.Failure("this Dew is older than dew mcp: update it", code: 1) }
      throw DewMCPServer.Failure(response.stderr, code: response.exitCode)
    }
    guard let catalog = try? JSONDecoder().decode(DewCatalog.self, from: Data(response.stdout.utf8)) else {
      throw DewMCPServer.Failure("couldn't read Dew's list of commands", code: 1)
    }
    return catalog
  }
}

/// `dew mcp`: serves MCP on stdin and stdout; `--config` prints the settings to add to a client by hand instead.
@MainActor func mcpCommand() -> Never {
  let rest = commandArgs.dropFirst()
  if rest.contains("--help") || rest.contains("-h") { print(usage); exit(0) }
  if rest.contains("--config") {
    guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { fail("can't find this dew") }
    let tool = DewInstaller.installedLink(to: executable, in: DewInstaller.defaultDirectories()) ?? executable
    var extra: [String] = []
    if let profileOption { extra += ["--profile", expand(profileOption).path] }
    if let appOption { extra += ["--app", expand(appOption).path] }
    print(DewMCPConfig.text(tool: tool.path, arguments: extra + ["mcp"]))
    exit(0)
  }
  if let unknown = rest.first { fail("dew mcp takes no \(unknown) (dew mcp --config prints the settings for MCP clients)", code: 2) }
  serveMCP(target: target, timeout: timeout)
}

func serveMCP(target: DewTarget, timeout: TimeInterval) -> Never {
  let source = CatalogSource(target: target, timeout: timeout)
  let backend = DewMCPServer.Backend(
    catalog: { way in try source.fetch(way) },
    run: { request, timeout, cancel, heard in
      guard !cancel.isCancelled else { throw DewMCPServer.Failure("canceled") }
      let fd = try target.connectOrLaunch()
      guard cancel.attach(fd) else { close(fd); throw DewMCPServer.Failure("canceled") }
      defer { cancel.detach(); close(fd) }
      return try target.send(request, over: fd, timeout: timeout, heard: heard)
    },
    cwd: FileManager.default.currentDirectoryPath, timeout: timeout)
  let info = target.appURL.flatMap { Bundle(url: $0)?.infoDictionary }
  let version = (info?["CFBundleShortVersionString"] as? String).map { short in
    (info?["CFBundleVersion"] as? String).map { "\(short) (\($0))" } ?? short
  } ?? "development"
  let output = MCPOutput()
  let server = DewMCPServer(backend: backend, serverVersion: version, notify: { output.write($0) })
  let calls = DispatchQueue(label: "com.dewbrowser.macos.dew.mcp", qos: .userInitiated, attributes: .concurrent)
  while let line = readLine(strippingNewline: true) {
    guard !line.allSatisfy(\.isWhitespace) else { continue }
    let data = Data(line.utf8)
    guard let message = try? JSONSerialization.jsonObject(with: data) else {
      output.send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "not JSON"] as [String: Any]])
      continue
    }
    // Notifications (a cancel above all) are handled at once; requests side by side, so a long call doesn't hold the
    // others up, nor a cancel of it.
    guard let request = message as? [String: Any], request["id"] != nil else {
      if let answer = server.handle(message) { output.send(answer) }
      continue
    }
    calls.async {
      guard let message = try? JSONSerialization.jsonObject(with: data), let id = (message as? [String: Any])?["id"] else { return }
      let answer = server.handle(message)
      // A call the client canceled gets no answer.
      if server.finished(requestID: id) { return }
      if let answer { output.send(answer) }
    }
  }
  // The client closed stdin: it's done with us. Calls still running lose their connections, so Dew stops them.
  exit(0)
}
