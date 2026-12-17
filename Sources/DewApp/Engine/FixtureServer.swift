import CryptoKit
import Foundation
import Network

/// Minimal HTTP/1.1 server for engine fixtures (Tests/Fixtures/engine), bound to loopback.
/// `127.0.0.1:<port>` and `localhost:<port>` are different origins (cross-origin popup tests).
/// Dynamic endpoints: /download, /auth (Basic), /redirect?to=, /status?code=, /slow?ms=, /echo, and a FedCM identity
/// provider (`/.well-known/web-identity`, `/fedcm/…`: the same routes as scripts/fixture-server.mjs).
final class FixtureServer: @unchecked Sendable {
  let root: URL
  private(set) var port: UInt16 = 0
  private var listener: NWListener?
  private let queue = DispatchQueue(label: "dew.fixture-server")

  init(root: URL) { self.root = root }

  var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }
  var altBaseURL: URL { URL(string: "http://localhost:\(port)")! }

  func start() throws {
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
    params.acceptLocalOnly = true
    let l = try NWListener(using: params)
    let ready = DispatchSemaphore(value: 0)
    l.stateUpdateHandler = { state in
      if case .ready = state { ready.signal() }
      if case .failed = state { ready.signal() }
    }
    l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
    l.start(queue: queue)
    _ = ready.wait(timeout: .now() + 5)
    port = l.port?.rawValue ?? 0
    listener = l
    // localhost may resolve to ::1 first; also listen on IPv6 loopback with the same port.
    let p6 = NWParameters.tcp
    p6.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv6(.loopback), port: NWEndpoint.Port(rawValue: port)!)
    if let l6 = try? NWListener(using: p6) {
      l6.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
      l6.start(queue: queue)
      listener6 = l6
    }
  }
  private var listener6: NWListener?

  func stop() {
    listener?.cancel()
    listener6?.cancel()
  }

  private func handle(_ conn: NWConnection) {
    conn.start(queue: queue)
    receive(conn, buffer: Data())
  }

  private func receive(_ conn: NWConnection, buffer: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
      guard let self else { return }
      var buf = buffer
      if let data { buf.append(data) }
      if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
        let head = String(decoding: buf[buf.startIndex..<range.lowerBound], as: UTF8.self)
        // A POST's body (FedCM's assertion and sign-in) is read before the answer: closing the connection while the
        // browser still writes it fails the request.
        let length = head.components(separatedBy: "\r\n").lazy
          .compactMap { l -> Int? in l.lowercased().hasPrefix("content-length:") ? Int(l.dropFirst(15).trimmingCharacters(in: .whitespaces)) : nil }
          .first ?? 0
        if buf.distance(from: range.upperBound, to: buf.endIndex) < length, !done, error == nil {
          self.receive(conn, buffer: buf)
          return
        }
        self.respond(conn, head: head)
        return
      }
      if done || error != nil { conn.cancel(); return }
      self.receive(conn, buffer: buf)
    }
  }

  private func respond(_ conn: NWConnection, head: String) {
    let lines = head.components(separatedBy: "\r\n")
    let parts = lines.first?.split(separator: " ") ?? []
    let target = parts.count > 1 ? String(parts[1]) : "/"
    var headers: [String: String] = [:]
    for l in lines.dropFirst() {
      if let i = l.firstIndex(of: ":") {
        headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
      }
    }
    let comps = URLComponents(string: "http://x" + target)
    let path = comps?.path ?? "/"
    let query = Dictionary((comps?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })

    func send(_ status: Int, _ reason: String, _ body: Data, _ type: String, extra: [String: String] = [:]) {
      var h = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
      for (k, v) in extra { h += "\(k): \(v)\r\n" }
      h += "\r\n"
      var out = Data(h.utf8)
      out.append(body)
      conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    if let file = served(path) {
      requestLog(path)
      send(200, "OK", file.data, file.type)
      return
    }
    if path == "/.well-known/web-identity" || path.hasPrefix("/fedcm/") {
      let host = headers["host"] ?? "localhost:\(port)"
      if let answer = fedcm(path: path, method: String(parts.first ?? "GET"), query: query, host: host,
                            cookies: Self.cookies(headers["cookie"]), origin: headers["origin"]) {
        send(answer.status, answer.status == 200 ? "OK" : "Not Found", Data(answer.body.utf8), answer.type, extra: answer.headers)
        return
      }
    }
    switch path {
    case "/download":
      let name = query["name"] ?? "fixture-download.txt"
      let size = Int(query["size"] ?? "") ?? 2048
      let body = Self.downloadBody(size: size)
      let disposition = ["Content-Disposition": "attachment; filename=\"\(name)\""]
      guard let hold = Int(query["hold"] ?? ""), hold > 0 else {
        send(200, "OK", body, "application/octet-stream", extra: disposition)
        return
      }
      // `hold` ms between the first half of the body and the rest: the download is under way meanwhile.
      var head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
      for (k, v) in disposition { head += "\(k): \(v)\r\n" }
      var first = Data((head + "\r\n").utf8)
      first.append(body.prefix(body.count / 2))
      conn.send(content: first, completion: .contentProcessed { _ in })
      queue.asyncAfter(deadline: .now() + .milliseconds(hold)) {
        conn.send(content: body.suffix(from: body.count / 2), completion: .contentProcessed { _ in conn.cancel() })
      }
    case "/auth":
      if let auth = headers["authorization"], auth.hasPrefix("Basic "),
         let decoded = Data(base64Encoded: String(auth.dropFirst(6))).map({ String(decoding: $0, as: UTF8.self) }),
         decoded == "dew:secret" {
        send(200, "OK", Data("<title>auth ok</title><p id=r>authorized</p>".utf8), "text/html")
      } else {
        send(401, "Unauthorized", Data("<title>auth required</title>".utf8), "text/html", extra: ["WWW-Authenticate": "Basic realm=\"DewFixture\""])
      }
    case "/redirect":
      send(302, "Found", Data(), "text/plain", extra: ["Location": query["to"] ?? "/"])
    case "/status":
      let code = Int(query["code"] ?? "") ?? 500
      send(code, "Status", Data("<title>status \(code)</title>".utf8), "text/html")
    case "/slow":
      let ms = Int(query["ms"] ?? "") ?? 1000
      queue.asyncAfter(deadline: .now() + .milliseconds(ms)) {
        send(200, "OK", Data("<title>slow</title><p>slow</p>".utf8), "text/html")
      }
    case "/echo":
      send(200, "OK", Data(head.utf8), "text/plain")
    default:
      var rel = path.removingPercentEncoding ?? path
      if rel.hasSuffix("/") { rel += "index.html" }
      let file = root.appendingPathComponent(String(rel.drop(while: { $0 == "/" })))
      guard file.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path),
            let data = try? Data(contentsOf: file) else {
        send(404, "Not Found", Data("<title>404</title>not found".utf8), "text/html")
        return
      }
      send(200, "OK", data, Self.mime(file.pathExtension))
    }
  }

  // MARK: FedCM identity provider

  /// Assertion errors on, and the login pop-up's delay before it signs in (`/fedcm/__mode?error=0|1&loginDelay=ms`).
  private var fedcmError = false
  private var fedcmLoginDelay = 300
  /// The account has signed in to "dew-rp" (an assertion went out): it's listed as approved there (auto re-authn).
  private var fedcmApproved = false
  /// What each login pop-up saw (`typeof IdentityProvider`: "function" in FedCM's own pop-up), oldest first.
  private var fedcmLogins: [String] = []
  func fedcmLoginsSeen() -> [String] { servedLock.withLock { fedcmLogins } }

  static func cookies(_ header: String?) -> [String: String] {
    Dictionary((header ?? "").components(separatedBy: ";").compactMap { pair -> (String, String)? in
      let kv = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1).map(String.init)
      return kv.count == 2 ? (kv[0], kv[1]) : nil
    }, uniquingKeysWith: { a, _ in a })
  }

  private struct FedCMAnswer {
    var status = 200
    var body: String
    var type = "application/json"
    var headers: [String: String] = [:]
  }

  /// The routes: the provider list, its config, the account while `dew_idp=1` is set (approved for "dew-rp" once it
  /// signed in there, until logout or `__mode?reset=1`), client metadata, the assertion (a token, or FedCM's error with a More details page), the
  /// login_url pop-up (signs in after the delay or its button, `navigator.login.setStatus('logged-in')`, then
  /// `IdentityProvider.close()`), sign-in, logout (`Set-Login: logged-out`) and forget (cookies only: a mismatch).
  private func fedcm(path: String, method: String, query: [String: String], host: String, cookies: [String: String],
                     origin: String?) -> FedCMAnswer? {
    let me = "http://\(host)"
    func json(_ object: Any, _ headers: [String: String] = [:]) -> FedCMAnswer {
      let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
      return FedCMAnswer(body: String(decoding: data, as: UTF8.self), headers: headers)
    }
    func html(_ body: String, _ headers: [String: String] = [:]) -> FedCMAnswer {
      FedCMAnswer(body: body, type: "text/html; charset=utf-8", headers: headers)
    }
    // Secure is allowed on http://localhost; FedCM's own fetches send only SameSite=None cookies.
    func cookie(_ name: String, _ value: String, _ maxAge: Int) -> String {
      "\(name)=\(value); Path=/; Max-Age=\(maxAge); SameSite=None; Secure"
    }
    switch path {
    case "/.well-known/web-identity":
      return json(["provider_urls": ["\(me)/fedcm/config.json"]])
    case "/fedcm/__mode":
      servedLock.withLock {
        if let e = query["error"] { fedcmError = e == "1" }
        if let d = query["loginDelay"].flatMap(Int.init) { fedcmLoginDelay = max(0, min(d, 60000)) }
        if query["reset"] == "1" { fedcmLogins.removeAll(); fedcmApproved = false }
      }
      return json(["error": servedLock.withLock { fedcmError }])
    case "/fedcm/config.json":
      return json(["accounts_endpoint": "/fedcm/accounts", "client_metadata_endpoint": "/fedcm/client_metadata",
                   "id_assertion_endpoint": "/fedcm/assertion", "login_url": "/fedcm/login",
                   "branding": ["background_color": "#1a73e8", "color": "#ffffff", "name": "Fixture IdP"]])
    case "/fedcm/accounts":
      guard cookies["dew_idp"] == "1" else { return json(["accounts": [Any]()]) }
      return json(["accounts": [["id": "fixture-1", "name": "Fixture Person", "given_name": "Fixture",
                                 "email": "fixture.person@example.com",
                                 "approved_clients": servedLock.withLock { fedcmApproved } ? ["dew-rp"] : [String]()]]])
    case "/fedcm/client_metadata":
      let rp = "http://127.0.0.1:\(port)"
      return json(["privacy_policy_url": "\(rp)/fedcm/privacy", "terms_of_service_url": "\(rp)/fedcm/terms"])
    case "/fedcm/privacy", "/fedcm/terms", "/fedcm/details":
      requestLog(path)
      return html("<title>\(path.dropFirst(7))</title><h1>\(path.dropFirst(7))</h1>")
    case "/fedcm/assertion" where method == "POST":
      let cors = ["Access-Control-Allow-Origin": origin ?? "http://127.0.0.1:\(port)", "Access-Control-Allow-Credentials": "true"]
      if servedLock.withLock({ fedcmError }) {
        return json(["error": ["code": "invalid_request", "url": "\(me)/fedcm/details"]], cors)
      }
      servedLock.withLock { fedcmApproved = true }
      return json(["token": "fixture-token"], cors)
    case "/fedcm/signin":
      let headers = ["Set-Cookie": cookie("dew_idp", "1", 86400), "Set-Login": "logged-in"]
      return method == "POST" ? json(["ok": true], headers) : html("<title>Signed in</title><p>Signed in.</p>", headers)
    case "/fedcm/logout", "/fedcm/forget":
      var headers = ["Set-Cookie": cookie("dew_idp", "", 0)]
      if path == "/fedcm/logout" {
        headers["Set-Login"] = "logged-out"
        servedLock.withLock { fedcmApproved = false }
      }
      return html("<title>Signed out</title><p>Signed out.</p>", headers)
    case "/fedcm/report":
      servedLock.withLock { fedcmLogins.append(query["sees"] ?? "") }
      return json(["ok": true])
    case "/fedcm/login":
      let delay = servedLock.withLock { fedcmLoginDelay }
      return html("""
        <title>Fixture IdP sign-in</title><h1>Fixture IdP</h1><p>Signing in as Fixture Person.</p>
        <button id="go">Sign in now</button>
        <script>
        let started = false;
        async function done() {
          if (started) return; started = true;
          await fetch('/fedcm/signin', {method: 'POST', credentials: 'include'});
          try { await navigator.login.setStatus('logged-in'); } catch (e) {}
          await fetch('/fedcm/report?sees=' + typeof IdentityProvider);
          if (typeof IdentityProvider !== 'undefined') IdentityProvider.close();
        }
        document.getElementById('go').onclick = done;
        setTimeout(done, \(delay));
        </script>
        """)
    default:
      return nil
    }
  }

  // Files a test serves at a path of its own (an extension's update manifest and CRX), and the requests they got.
  private let servedLock = NSLock()
  private var servedFiles: [String: (data: Data, type: String)] = [:]
  private var servedRequests: [String: Int] = [:]

  func serve(_ path: String, data: Data, type: String) {
    servedLock.withLock { servedFiles[path] = (data, type) }
  }

  /// Times `path` (a `serve`d file) was requested.
  func requests(_ path: String) -> Int { servedLock.withLock { servedRequests[path] ?? 0 } }

  private func served(_ path: String) -> (data: Data, type: String)? { servedLock.withLock { servedFiles[path] } }
  private func requestLog(_ path: String) { servedLock.withLock { servedRequests[path, default: 0] += 1 } }

  /// `/download` body: `size` bytes of A…Z.
  static func downloadBody(size: Int) -> Data { Data((0..<size).map { UInt8(truncatingIfNeeded: 65 + ($0 % 26)) }) }

  /// Size of the self-tests' flagged download: Safe Browsing treats a body of this size as dangerous (its SHA-256 is
  /// on Chromium's manual download blocklist in self-test runs, see EngineWiring).
  static let flaggedDownloadSize = 4242
  static var flaggedDownloadSHA256: String {
    SHA256.hash(data: downloadBody(size: flaggedDownloadSize)).map { String(format: "%02x", $0) }.joined()
  }

  static func mime(_ ext: String) -> String {
    switch ext.lowercased() {
    case "html", "htm": return "text/html; charset=utf-8"
    case "js", "mjs": return "text/javascript"
    case "css": return "text/css"
    case "json": return "application/json"
    case "png": return "image/png"
    case "ico": return "image/x-icon"
    case "svg": return "image/svg+xml"
    case "webm": return "video/webm"
    case "mp4": return "video/mp4"
    case "pdf": return "application/pdf"
    default: return "application/octet-stream"
    }
  }
}
