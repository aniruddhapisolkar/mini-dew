import Foundation

/// Live sync's doorbell: one Convex query (`live:doorbell {token}`) subscribed with
/// Convex's own Swift client (`ConvexMobile`, housed in the lazily loaded `DewSync.framework` so cold launch never maps
/// static `libconvexmobile.a` before `main()`). Convex runs the query again, and sends the new answer, whenever the
/// account's sync row changes: a push from another Mac rings here within the same second, and an idle Mac costs no
/// function calls.
///
/// A refused token ends it (`onRefused`); another error resubscribes after a backoff (1 s to a minute). The service polls
/// while it isn't connected.
@MainActor
public protocol ConvexDoorbellDriver: AnyObject {
  func connect(deploymentURL: String, onSocketConnectedChange: @escaping @MainActor (Bool) -> Void)
  func subscribe(
    query: String,
    token: String,
    onRing: @escaping @MainActor (ConvexDoorbell.Ring) -> Void,
    onFailure: @escaping @MainActor (ConvexDoorbell.Failure) -> Void
  )
  func stop()
}

public protocol ConvexDoorbellDriverFactory: AnyObject, Sendable {
  @MainActor func makeDriver() -> any ConvexDoorbellDriver
}

@MainActor
public final class ConvexDoorbell {
  public struct Ring: Sendable, Equatable, Decodable {
    public var epoch: Int
    public var seq: Int
    /// The account's sync format (`LiveSyncFormat`); 0 from a server from before it.
    public var format: Int

    public init(epoch: Int, seq: Int, format: Int = 0) {
      self.epoch = epoch
      self.seq = seq
      self.format = format
    }

    private enum Keys: String, CodingKey { case epoch, seq, format }

    /// Convex numbers are doubles (`12` may come as `12.0`).
    public init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: Keys.self)
      epoch = Int(try c.decode(Double.self, forKey: .epoch))
      seq = Int(try c.decode(Double.self, forKey: .seq))
      format = Int(try c.decodeIfPresent(Double.self, forKey: .format) ?? 0)
    }
  }

  public enum Failure: Sendable, Equatable {
    case convex(String)
    case server(String)
    case internalError(String)
  }

  public let deployment: URL
  public let query: String
  private let token: String
  public var onRing: (@MainActor (Ring) -> Void)?
  /// The token was refused: the doorbell stops (the app checks in, which signs out if it must).
  public var onRefused: (@MainActor () -> Void)?
  /// Connected and answered, or not (the service polls meanwhile).
  public var onConnectedChange: (@MainActor (Bool) -> Void)?

  private var driver: (any ConvexDoorbellDriver)?
  private var retry: Task<Void, Never>?
  private var attempt = 0
  private var answered = false
  private var socketUp = false
  public private(set) var isConnected = false {
    didSet { if oldValue != isConnected { onConnectedChange?(isConnected) } }
  }

  private static var cachedFactory: (any ConvexDoorbellDriverFactory)?
  /// Convex's client in memory (unit tests): every doorbell made meanwhile subscribes through it.
  static var factoryForTests: (any ConvexDoorbellDriverFactory)?
  private static var attemptedLoad = false

  public init(deployment: URL, query: String, token: String) {
    self.deployment = deployment
    self.query = query
    self.token = token
  }

  public func start() {
    guard driver == nil, let driver = Self.loadDriverFactory()?.makeDriver() else { return }
    self.driver = driver
    driver.connect(deploymentURL: deployment.absoluteString) { [weak self] connected in
      guard let self else { return }
      self.socketUp = connected
      self.isConnected = self.socketUp && self.answered
    }
    subscribe()
  }

  public func stop() {
    retry?.cancel()
    retry = nil
    driver?.stop()
    driver = nil
    answered = false
    socketUp = false
    isConnected = false
  }

  private func subscribe() {
    guard let driver else { return }
    driver.subscribe(
      query: query,
      token: token,
      onRing: { [weak self] ring in
        guard let self else { return }
        self.attempt = 0
        self.answered = true
        self.isConnected = self.socketUp
        self.onRing?(ring)
      },
      onFailure: { [weak self] failure in
        self?.failed(failure)
      }
    )
  }

  private func failed(_ failure: Failure) {
    answered = false
    isConnected = false
    if Self.isRefusal(failure) {
      stop()
      onRefused?()
      return
    }
    attempt += 1
    let delay = Self.backoff(attempt: attempt)
    retry = Task { [weak self] in
      do { try await Task.sleep(for: delay) } catch { return }
      self?.subscribe()
    }
  }

  /// Lazily loads `DewSync.framework` from `Dew.app/Contents/Frameworks` (or alongside `DewCore.framework` under xctest).
  static func loadDriverFactory() -> (any ConvexDoorbellDriverFactory)? {
    if let factoryForTests { return factoryForTests }
    if let cachedFactory { return cachedFactory }
    if attemptedLoad { return nil }
    attemptedLoad = true
    if let factory = instantiateFactory() {
      cachedFactory = factory
      return factory
    }
    let candidates = candidateFrameworkURLs()
    for url in candidates {
      guard FileManager.default.fileExists(atPath: url.path),
            let bundle = Bundle(url: url) else { continue }
      do {
        try bundle.loadAndReturnError()
      } catch {
        NSLog("Dew: couldn't load DewSync.framework at %@: %@", url.path, String(describing: error))
        continue
      }
      if let factory = instantiateFactory() {
        cachedFactory = factory
        return factory
      }
      NSLog("Dew: loaded DewSync.framework at %@ but DewSyncDoorbellFactory did not resolve (cls=%@)",
            url.path, String(describing: NSClassFromString("DewSyncDoorbellFactory")))
    }
    NSLog("Dew: DewSync.framework unavailable (tried: %@)", candidates.map(\.path).joined(separator: ", "))
    return nil
  }

  private static func instantiateFactory() -> (any ConvexDoorbellDriverFactory)? {
    guard let cls = NSClassFromString("DewSyncDoorbellFactory") as? NSObject.Type else { return nil }
    return cls.init() as? any ConvexDoorbellDriverFactory
  }

  private static func candidateFrameworkURLs() -> [URL] {
    var urls: [URL] = []
    if let frameworks = Bundle.main.privateFrameworksURL {
      urls.append(frameworks.appendingPathComponent("DewSync.framework", isDirectory: true))
    }
    let sibling = Bundle(for: ConvexDoorbell.self).bundleURL
      .deletingLastPathComponent()
      .appendingPathComponent("DewSync.framework", isDirectory: true)
    if !urls.contains(sibling) { urls.append(sibling) }
    return urls
  }

  /// The query's `requireSession` refused the token (`lib/errors.ts`: a 401 or 403 in the error).
  public nonisolated static func isRefusal(_ failure: Failure) -> Bool {
    let text: String
    switch failure {
    case .convex(let data): text = data
    case .server(let msg): text = msg
    case .internalError: return false
    }
    return text.contains("\"status\":401") || text.contains("\"status\":403") || text.contains("unauthorized")
  }

  /// 1, 2, 4… seconds, up to a minute, with up to a quarter more at random.
  nonisolated static func backoff(attempt: Int) -> Duration {
    let base = min(60.0, pow(2.0, Double(max(0, attempt - 1))))
    return .milliseconds(Int(base * 1000 * Double.random(in: 1...1.25)))
  }
}
