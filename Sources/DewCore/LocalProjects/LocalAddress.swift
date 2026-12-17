import Darwin
import Foundation

/// A page served from this Mac: `localhost`, a loopback address, `*.localhost`, `*.test`
/// or `0.0.0.0`, over http(s). Its port is what Dew looks up, and its key is what Dew remembers a project by.
public struct LocalAddress: Hashable, Sendable {
  /// The host as typed, lowercased (`localhost`, `127.0.0.1`, `app.localhost`).
  public var host: String
  public var port: Int

  /// `url`'s local address, or nil for any other page.
  public init?(_ url: URL?) {
    guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          var host = url.host()?.lowercased(), !host.isEmpty else { return nil }
    if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
    guard Self.isLocal(host) else { return nil }
    self.host = host
    port = url.port ?? (scheme == "https" ? 443 : 80)
  }

  public init(host: String, port: Int) {
    self.host = host.lowercased()
    self.port = port
  }

  /// A host that resolves to this Mac by convention.
  static func isLocal(_ host: String) -> Bool {
    if host == "localhost" || host == "::1" || host == "0.0.0.0" { return true }
    if host.hasSuffix(".localhost") || host.hasSuffix(".test") { return true }
    let parts = host.split(separator: ".")
    return parts.count == 4 && parts.first == "127" && parts.allSatisfy { UInt8($0) != nil }
  }

  /// Loopback names that reach the same listeners: `localhost:5173`, `127.0.0.1:5173` and `[::1]:5173` are one page.
  public var isLoopback: Bool { host == "localhost" || host == "::1" || host == "0.0.0.0" || host.hasPrefix("127.") }

  /// What a project is remembered by: the port for loopback names, the host and port for named ones (`app.localhost`,
  /// `shop.test`, where one proxy serves several projects on one port).
  public var key: String { isLoopback ? "loopback:\(port)" : "\(host):\(port)" }

  /// Whether `host` resolves to this Mac (`getaddrinfo`): a `*.test` name can point at another machine, whose server
  /// isn't the one listening here.
  public static func resolvesToLoopback(_ host: String) -> Bool { resolvesToLoopback(host, timeout: 1) }

  /// A name that takes longer than `timeout` to resolve (no resolver answering) counts as not this Mac's, so the looks'
  /// queue isn't held.
  public static func resolvesToLoopback(_ host: String, timeout: TimeInterval) -> Bool {
    let answer = ResolveAnswer()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
      answer.set(resolvesNow(host))
      done.signal()
    }
    guard done.wait(timeout: .now() + timeout) == .success else { return false }
    return answer.value
  }

  static func resolvesNow(_ host: String) -> Bool {
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    var list: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return false }
    defer { freeaddrinfo(list) }
    for entry in sequence(first: first, next: { $0.pointee.ai_next }) {
      guard let address = entry.pointee.ai_addr else { continue }
      if address.pointee.sa_family == sa_family_t(AF_INET) {
        let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        if UInt32(bigEndian: ip) >> 24 != 127 { return false }
      } else if address.pointee.sa_family == sa_family_t(AF_INET6) {
        var loopback = in6addr_loopback
        let same = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
          withUnsafeBytes(of: &loopback) { a in withUnsafeBytes(of: pointer.pointee.sin6_addr) { b in a.elementsEqual(b) } }
        }
        if !same { return false }
      }
    }
    return true
  }

  /// As the card and the refused page write it: `localhost:5173`, `shop.test`.
  public var label: String {
    let defaultPort = port == 80 || port == 443
    let shown = host == "::1" ? "[::1]" : host
    return defaultPort ? shown : "\(shown):\(port)"
  }
}

private final class ResolveAnswer: @unchecked Sendable {
  private let lock = NSLock()
  private var answer = false
  func set(_ value: Bool) { lock.lock(); answer = value; lock.unlock() }
  var value: Bool { lock.lock(); defer { lock.unlock() }; return answer }
}
