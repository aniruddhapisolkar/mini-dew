import Foundation

/// The zoom levels Dew set on sites from Website settings (a site's Zoom, or the Default row's), by profile and host.
/// Chromium remembers a zoom per host in each profile, so a level Dew set stays for the site after its setting goes
/// back to 100 % (a Reset made while none of its pages is open) unless Dew takes back what it set itself. A person's
/// own zoom (⌘+ / ⌘− / ⌘0) is theirs: zooming by hand drops the host in that profile, and Chromium's memory of it is
/// left alone.
///
/// Keyed by the profile (the shared one, or a "separate cookies" workspace's) and the page's exact host (lowercased),
/// as Chromium keeps its levels: "www.example.com" and "example.com" are two levels there, though one row covers
/// both. Private pages aren't kept: their levels end with them. Saved, since Chromium's levels outlive a relaunch, and
/// bounded: a Default row zoom other than 100 % records every site it zooms, so the oldest go past `limit` (a site
/// dropped so keeps the level until its own setting or a ⌘0 changes it).
@MainActor
public final class SiteZoomsFromSettings {
  static let defaultsKey = "siteZoomsFromSettings"
  /// How many sites are kept, the most recently recorded.
  public static let limit = 300

  private struct Entry: Equatable {
    let key: String
    let level: Double
  }

  private let defaults: UserDefaults
  /// Oldest first.
  private var entries: [Entry]

  public init(defaults: UserDefaults) {
    self.defaults = defaults
    let saved = defaults.array(forKey: Self.defaultsKey) as? [[String: Any]] ?? []
    entries = saved.compactMap { item in
      guard let key = item["k"] as? String, let level = item["l"] as? Double else { return nil }
      return Entry(key: key, level: level)
    }
  }

  /// The level Dew set on `host` in `profile` from settings, if it's still Dew's.
  public func level(for host: String?, profile: ProfileKind) -> Double? {
    guard let key = Self.key(host, profile) else { return nil }
    return entries.last { $0.key == key }?.level
  }

  /// Dew set `level` on `host` in `profile` from settings (0 drops it: nothing of Dew's left to take back).
  public func record(_ level: Double, host: String?, profile: ProfileKind) {
    guard let key = Self.key(host, profile) else { return }
    if abs(level) <= 0.0001 { return remove(key) }
    if let current = entries.last(where: { $0.key == key }), abs(current.level - level) <= 0.0001 { return }
    var next = entries.filter { $0.key != key }
    next.append(Entry(key: key, level: level))
    if next.count > Self.limit { next.removeFirst(next.count - Self.limit) }
    update(next)
  }

  /// The person zoomed `host` in `profile` themselves: from now on its level there is theirs.
  public func drop(host: String?, profile: ProfileKind) {
    guard let key = Self.key(host, profile) else { return }
    remove(key)
  }

  /// Dew puts the page on `host` in `profile` back to 100 %: true when the level was Dew's to take back. Asked once.
  public func takeBack(host: String?, profile: ProfileKind) -> Bool {
    guard let key = Self.key(host, profile), entries.contains(where: { $0.key == key }) else { return false }
    remove(key)
    return true
  }

  private func remove(_ key: String) {
    guard entries.contains(where: { $0.key == key }) else { return }
    update(entries.filter { $0.key != key })
  }

  /// Saved only when the record changes.
  private func update(_ next: [Entry]) {
    guard next != entries else { return }
    entries = next
    defaults.set(entries.map { ["k": $0.key, "l": $0.level] as [String: Any] }, forKey: Self.defaultsKey)
  }

  private static func key(_ host: String?, _ profile: ProfileKind) -> String? {
    guard let host = host?.lowercased(), !host.isEmpty else { return nil }
    switch profile {
    case .shared: return "shared|\(host)"
    case let .isolated(id): return "isolated:\(id)|\(host)"
    case .incognito: return nil
    }
  }
}
