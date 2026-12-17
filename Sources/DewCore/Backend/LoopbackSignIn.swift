import Foundation
import Network

/// A sign-in that comes back to this Mac through the browser (Apple's in Safari, Google's): Dew's server sends the
/// browser on to a listener here, `http://127.0.0.1:<port>/<provider>-return`, the port named in
/// `state=<port>.<secret>`. The server keeps nothing, so an answer can only reach the Mac that asked; `state`'s secret
/// keeps a request from anything else out.
@MainActor
final class LoopbackSignIn<Answer: Sendable> {
  typealias Completion = @MainActor (Result<Answer, any Error>) -> Void
  /// The answer in a request to the listener (`GET /apple-return?state=…`), or nil when the request isn't this
  /// sign-in's (another path, another secret).
  typealias Parse = @Sendable (_ requestLine: String, _ secret: String) -> Result<Answer, any Error>?

  private let secret = GoogleSignIn.makeVerifier()
  private let parse: Parse
  private let couldNotStart: String
  private let timedOut: String
  /// The browser's page once the answer came, and once it stopped (Apple's and Google's by default; T3 Code's own words
  /// for its connection).
  private let pages: (finishing: String, stopped: String)?
  private var listener: NWListener?
  private var completion: Completion?
  private var returned: (@MainActor () -> Void)?
  private var timeout: Task<Void, Never>?
  /// Waits out the timeout (tests hold it).
  private let sleep: @Sendable (TimeInterval) async -> Void
  /// The listener's port, once it listens.
  private(set) var port: UInt16?

  init(parse: @escaping Parse, couldNotStart: String, timedOut: String, pages: (finishing: String, stopped: String)? = nil,
       sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
    self.parse = parse
    self.couldNotStart = couldNotStart
    self.timedOut = timedOut
    self.pages = pages
    self.sleep = sleep
  }

  /// Listens, then hands `open` the page `page` makes for this sign-in's `state` (nil: it can't start). An answer,
  /// `fail` or the timeout calls `completion` once; `returned` is called first when the answer came to the listener
  /// (not on `fail`, the timeout or `take`).
  func start(timeout seconds: TimeInterval, page: @escaping @MainActor (_ state: String) -> URL?,
             open: @escaping @MainActor (URL) -> Void, returned: @escaping @MainActor () -> Void, completion: @escaping Completion) {
    self.completion = completion
    self.returned = returned
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
    parameters.acceptLocalOnly = true
    guard let listener = try? NWListener(using: parameters) else { return fail(couldNotStart) }
    self.listener = listener
    let secret = secret, parse = parse, pages = pages
    listener.newConnectionHandler = { [weak self] connection in
      connection.start(queue: .global(qos: .userInitiated))
      Self.receive(connection, buffer: Data(), secret: secret, parse: parse, pages: pages) { answer in
        Task { @MainActor in
          guard let self, self.completion != nil else { return }
          self.returned?()
          self.finish(answer)
        }
      }
    }
    listener.stateUpdateHandler = { [weak self] state in
      Task { @MainActor in
        guard let self, self.completion != nil else { return }
        switch state {
        case .ready:
          guard let port = self.listener?.port?.rawValue, let url = page("\(port).\(secret)") else { return self.fail(self.couldNotStart) }
          self.port = port
          open(url)
        case .failed:
          self.fail(self.couldNotStart)
        default:
          break
        }
      }
    }
    listener.start(queue: .global(qos: .userInitiated))
    let sleep = sleep
    self.timeout = Task { [weak self] in
      await sleep(seconds)
      guard !Task.isCancelled, let self else { return }
      self.fail(self.timedOut)
    }
  }

  /// Whether `url` is an address of this sign-in's listener (a window that loads the answer itself catches it there).
  func isListenerAddress(_ url: URL) -> Bool {
    guard let port, url.scheme == "http", url.host == "127.0.0.1" else { return false }
    return url.port == Int(port)
  }

  /// An answer that reached Dew another way: Dew's own sign-in window caught the browser on its way to the listener.
  /// False when it isn't this sign-in's (the sign-in keeps waiting).
  @discardableResult
  func take(_ url: URL) -> Bool {
    guard completion != nil, isListenerAddress(url), let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
    let target = components.percentEncodedPath + (components.percentEncodedQuery.map { "?" + $0 } ?? "")
    guard let answer = parse("GET \(target) HTTP/1.1", secret) else { return false }
    finish(answer)
    return true
  }

  func fail(_ message: String) { finish(.failure(DewAPIError.invalidInput(message))) }

  private func finish(_ answer: Result<Answer, any Error>) {
    guard let completion else { return }
    self.completion = nil
    timeout?.cancel()
    listener?.cancel()
    listener = nil
    completion(answer)
  }

  private nonisolated static func receive(_ connection: NWConnection, buffer: Data, secret: String, parse: @escaping Parse,
                                          pages: (finishing: String, stopped: String)?,
                                          answer: @escaping @Sendable (Result<Answer, any Error>) -> Void) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, done, error in
      var buffer = buffer
      if let data { buffer.append(data) }
      if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
        let line = String(decoding: buffer.prefix { $0 != 13 }, as: UTF8.self)
        switch parse(line, secret) {
        case .some(.success(let found)):
          respond(connection, status: "200 OK", page: pages?.finishing ?? AppleReturnPage.finishing)
          answer(.success(found))
        case .some(.failure(let error)):
          respond(connection, status: "200 OK", page: pages?.stopped ?? AppleReturnPage.stopped)
          answer(.failure(error))
        case .none:
          // Not this sign-in's answer (a favicon, a stray request): the sign-in keeps waiting.
          respond(connection, status: "404 Not Found", page: "")
        }
      } else if done || error != nil || buffer.count > 32 * 1024 {
        connection.cancel()
      } else {
        receive(connection, buffer: buffer, secret: secret, parse: parse, pages: pages, answer: answer)
      }
    }
  }

  private nonisolated static func respond(_ connection: NWConnection, status: String, page: String) {
    let body = Data(page.utf8)
    let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
    connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
  }

  /// The query of a request to the listener at `path`, when its `state` carries `secret`; nil otherwise.
  nonisolated static func fields(requestLine: String, path: String, secret: String) -> [String: String]? {
    let parts = requestLine.split(separator: " ")
    guard parts.count == 3, parts[0] == "GET",
          let components = URLComponents(string: "http://127.0.0.1" + parts[1].replacingOccurrences(of: "+", with: "%20")),
          components.path == path else { return nil }
    let fields = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }
    guard fields["state"]?.split(separator: ".").last.map(String.init) == secret else { return nil }
    return fields
  }
}
