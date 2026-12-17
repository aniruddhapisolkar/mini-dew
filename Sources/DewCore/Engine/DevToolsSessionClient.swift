import Foundation

/// Calls by id over a page's own DevTools session (`BrowserHandle.openDevToolsSession`), and the targets it attached
/// (frames from other processes, flat): for Dew's own steps that need a frame's session, which `devToolsMethod` (the
/// page's top document only) doesn't reach. Dew's, never a client's: nothing here is forwarded anywhere.
@MainActor
public final class DevToolsSessionClient {
  public struct Failure: Error, CustomStringConvertible {
    public var description: String
  }

  /// A target the session attached: its session, target id (a frame's id for a frame), type and address.
  public struct Attached: Equatable, Sendable {
    public var session: String
    public var targetID: String
    public var type: String
    public var url: String
  }

  private var session: (any PageDevToolsSession)?
  private var nextID = 1
  /// An answer's `result`, carried across the continuation (JSON from the engine, read on the main actor only).
  private struct Reply: @unchecked Sendable { var result: [String: Any] }
  private var waiting: [Int: CheckedContinuation<Reply, Error>] = [:]
  public private(set) var attached: [Attached] = []
  /// Who waits for a target to attach (`target(_:within:)`), by its id.
  private var targetWaiters: [String: [CheckedContinuation<Attached?, Never>]] = [:]

  public init() {}

  /// The page's own session, by the session the engine opened (`open(on:)`).
  public var sessionID: String? { session?.sessionID }

  /// Opens a session on `browser` and attaches its frames from other processes (as they come, flat). A page's own session
  /// can't attach a frame by its id (`Target.attachToTarget` is the browser session's): auto-attach it is.
  public func open(on browser: any BrowserHandle) async throws {
    let opened = try await browser.openDevToolsSession { [weak self] data in self?.receive(data) }
    session = opened
    _ = try await call("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true])
  }

  /// One command, on the page (`target` nil) or a target it attached; its `result`, or a failure with the error.
  @discardableResult
  public func call(_ method: String, _ params: [String: Any] = [:], target: String? = nil,
                   timeout: Duration = .seconds(5)) async throws -> [String: Any] {
    guard let session else { throw Failure(description: "no session") }
    nextID += 1
    let id = nextID
    var message: [String: Any] = ["id": id, "method": method, "params": params]
    message["sessionId"] = target ?? session.sessionID
    let data = try JSONSerialization.data(withJSONObject: message)
    let timer = Task { @MainActor [weak self] in
      try? await Task.sleep(for: timeout)
      self?.waiting.removeValue(forKey: id)?.resume(throwing: Failure(description: "\(method) didn't answer"))
    }
    defer { timer.cancel() }
    let reply = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Reply, Error>) in
      waiting[id] = done
      if !session.send(data) { waiting.removeValue(forKey: id)?.resume(throwing: Failure(description: "the page is gone")) }
    }
    return reply.result
  }

  /// The frames of an attached target from other processes, attached too (a frame inside a frame).
  public func attachFrames(of target: String) async throws {
    try await call("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true], target: target)
  }

  /// The attached target with this id, as soon as it attaches, within `timeout` (nil after).
  public func target(_ id: String, within timeout: Duration) async -> Attached? {
    if let found = attached.first(where: { $0.targetID == id }) { return found }
    let timer = Task { @MainActor [weak self] in
      try? await Task.sleep(for: timeout)
      for waiter in self?.targetWaiters.removeValue(forKey: id) ?? [] { waiter.resume(returning: nil) }
    }
    defer { timer.cancel() }
    return await withCheckedContinuation { targetWaiters[id, default: []].append($0) }
  }

  public func close() {
    session?.close()
    session = nil
    for (_, done) in waiting { done.resume(throwing: Failure(description: "closed")) }
    waiting = [:]
    for (_, waiters) in targetWaiters { waiters.forEach { $0.resume(returning: nil) } }
    targetWaiters = [:]
  }

  private func receive(_ data: Data) {
    guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
    if let id = message["id"] as? Int, let done = waiting.removeValue(forKey: id) {
      if let error = message["error"] as? [String: Any] {
        done.resume(throwing: Failure(description: error["message"] as? String ?? "error"))
      } else {
        done.resume(returning: Reply(result: message["result"] as? [String: Any] ?? [:]))
      }
      return
    }
    guard let method = message["method"] as? String, let params = message["params"] as? [String: Any] else { return }
    switch method {
    case "Target.attachedToTarget":
      guard let child = params["sessionId"] as? String, let info = params["targetInfo"] as? [String: Any] else { return }
      let target = Attached(session: child, targetID: info["targetId"] as? String ?? "", type: info["type"] as? String ?? "",
                            url: info["url"] as? String ?? "")
      attached.append(target)
      for waiter in targetWaiters.removeValue(forKey: target.targetID) ?? [] { waiter.resume(returning: target) }
    case "Target.targetInfoChanged":
      guard let info = params["targetInfo"] as? [String: Any], let id = info["targetId"] as? String,
            let index = attached.firstIndex(where: { $0.targetID == id }) else { return }
      attached[index].url = info["url"] as? String ?? attached[index].url
    case "Target.detachedFromTarget":
      guard let child = params["sessionId"] as? String else { return }
      attached.removeAll { $0.session == child }
    default:
      return
    }
  }
}
