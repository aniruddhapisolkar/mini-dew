import Foundation

/// One typed rule of the DRM list (`docs/drm/drm-sites.json`, compiled by scripts/generate-drm-routes.py into
/// `DRMRouteList`): a host, how it matches, and a plain path prefix (nil: any path).
public struct DRMRouteRule: Sendable, Hashable {
  public enum Match: Sendable, Hashable {
    /// The host or a label-bounded subdomain of it (`www.netflix.com` for `netflix.com`, never `notnetflix.com`).
    case suffix
    /// The host only.
    case exact
  }
  public let host: String
  public let match: Match
  /// Case-sensitive, compared with the URL's path as encoded (`/gp/video/`); nil for any path.
  public let pathPrefix: String?
  /// The row's service, for logs and the switch's reason.
  public let service: String

  public init(host: String, match: Match, pathPrefix: String?, service: String) {
    self.host = host
    self.match = match
    self.pathPrefix = pathPrefix
    self.service = service
  }
}

/// What a URL matched in the DRM list.
public struct DRMRouteMatch: Sendable, Equatable {
  public let service: String
  /// The rule's host (a site key for the funnel's saved failure and the cookie port).
  public let ruleHost: String
}

/// The DRM list's lookup: two frozen tables keyed by ASCII host, built once on the first lookup with the
/// feature on. A lookup is at most L+1 hash probes (L: the most labels in any rule host) and, per hit, a few prefix
/// compares; its cost doesn't depend on the list's size. Nothing is fetched at runtime.
///
/// Normalizing: only http and https; the host lowercased, as IDNA ASCII, without a trailing dot; a non-default port never
/// matches; the path as encoded (`/` when empty); query and fragment ignored (a fragment change is no request).
public final class DRMRouteMatcher: Sendable {
  private struct Entry: Sendable {
    let pathPrefix: String?
    let match: DRMRouteMatch
  }
  private let exact: [Substring: [Entry]]
  private let suffix: [Substring: [Entry]]
  private let maxLabels: Int
  /// Hosts an E2E run adds (`TestLaunch.drmRouteHosts`, `e2eHosts`): `host` (any port) or `host:port`, any path, http
  /// too. Empty outside the harness.
  private let testHosts: Set<String>
#if DEW_E2E
  /// Fixture hosts a running E2E suite adds and takes away (`webkit-routing`), as `testHosts`.
  nonisolated(unsafe) public static var e2eHosts: Set<String> = []
#endif

  public init(rules: [DRMRouteRule], testHosts: [String] = []) {
    var exact: [Substring: [Entry]] = [:], suffix: [Substring: [Entry]] = [:]
    var maxLabels = 0
    for rule in rules {
      let key = Substring(rule.host.lowercased())
      let entry = Entry(pathPrefix: rule.pathPrefix, match: DRMRouteMatch(service: rule.service, ruleHost: rule.host))
      switch rule.match {
      case .exact: exact[key, default: []].append(entry)
      case .suffix: suffix[key, default: []].append(entry)
      }
      maxLabels = max(maxLabels, key.split(separator: ".").count)
    }
    self.exact = exact
    self.suffix = suffix
    self.maxLabels = maxLabels
    self.testHosts = Set(testHosts.map { $0.lowercased() })
  }

  /// The shipped list (`DRMRouteList`) plus an E2E run's fixture hosts, built on its first use.
  public static let shipped = DRMRouteMatcher(rules: DRMRouteList.rules, testHosts: TestLaunch.drmRouteHosts)

  /// The rule `url` matches, or nil. Works on the host's UTF-8 bytes (no per-character walk) and reads the path only
  /// for a host that has a rule with a prefix.
  public func match(_ url: URL) -> DRMRouteMatch? {
    guard let scheme = url.scheme, let rawHost = url.host, !rawHost.isEmpty else { return nil }
    let isHTTPS: Bool
    switch scheme.utf8.count {
    case 5 where scheme.caseInsensitiveCompare("https") == .orderedSame: isHTTPS = true
    case 4 where scheme.caseInsensitiveCompare("http") == .orderedSame: isHTTPS = false
    default: return nil
    }
    var host = rawHost
    var ascii = true, upper = false
    for byte in host.utf8 {
      if byte >= 0x80 { ascii = false; break }
      if byte >= 0x41 && byte <= 0x5A { upper = true }
    }
    if !ascii {
      guard let converted = PublicSuffixList.asciiHost(host.lowercased()) else { return nil }
      host = converted
    } else if upper {
      host = host.lowercased()
    }
    while host.utf8.last == 0x2E { host.removeLast() }
    if let hit = fixtureMatch(host: host, port: url.port) { return hit }
    if let port = url.port, port != (isHTTPS ? 443 : 80) { return nil }
    var path: String?
    let whole = Substring(host)
    if let hit = Self.first(exact[whole], url: url, path: &path) { return hit }
    // The last k labels, k = 1…L: label-bounded, so `notnetflix.com` never reaches `netflix.com`.
    var labels = 0
    var end = host.utf8.endIndex
    while labels < maxLabels {
      guard let dot = host.utf8[..<end].lastIndex(of: 0x2E) else {
        return Self.first(suffix[whole], url: url, path: &path)  // the whole host is the last candidate
      }
      labels += 1
      if let hit = Self.first(suffix[host[host.utf8.index(after: dot)...]], url: url, path: &path) { return hit }
      end = dot
    }
    return nil
  }

  private func fixtureMatch(host: String, port: Int?) -> DRMRouteMatch? {
    var hosts = testHosts
#if DEW_E2E
    hosts.formUnion(Self.e2eHosts)
#endif
    guard !hosts.isEmpty else { return nil }
    if hosts.contains(host) || port.map({ hosts.contains("\(host):\($0)") }) == true {
      return DRMRouteMatch(service: "E2E fixture", ruleHost: host)
    }
    return nil
  }

  /// The first entry whose prefix the path has; the path (as encoded, `/` when empty) is read once, on the first prefix.
  private static func first(_ entries: [Entry]?, url: URL, path: inout String?) -> DRMRouteMatch? {
    guard let entries else { return nil }
    for entry in entries {
      guard let prefix = entry.pathPrefix else { return entry.match }
      if path == nil {
        let encoded = url.path(percentEncoded: true)
        path = encoded.isEmpty ? "/" : encoded
      }
      if path!.hasPrefix(prefix) { return entry.match }
    }
    return nil
  }
}
