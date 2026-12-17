import Foundation

/// Where one browser window's sidebar and right-panel layout is saved. Each
/// window keeps its own: with a window id the keys live in that window's dictionary under `browserWindowLayouts`; without
/// one (unit tests) they're plain defaults keys, shared by every window. Values are NATIVE plist values (`Bool` /
/// `Double` / `String`), never JSON-encoded `Data`: mixing both for one key breaks its reads.
public struct ShellLayoutStore {
  public static let windowLayoutsKey = "browserWindowLayouts"

  public let defaults: UserDefaults
  /// The window whose layout this is (`AppState.windowID`, saved with the window in `browserWindows`).
  public let windowID: UUID?

  public init(defaults: UserDefaults, windowID: UUID? = nil) {
    self.defaults = defaults
    self.windowID = windowID
  }

  func bool(_ key: String) -> Bool? { (object(key) as? NSNumber)?.boolValue }
  func double(_ key: String) -> Double? { (object(key) as? NSNumber)?.doubleValue }
  func string(_ key: String) -> String? { object(key) as? String }

  func set(_ value: Bool, _ key: String) { write(value, key) }
  func set(_ value: Double, _ key: String) { write(value, key) }
  func set(_ value: String, _ key: String) { write(value, key) }
  func remove(_ key: String) { write(nil, key) }

  private func object(_ key: String) -> Any? {
    guard let windowID else { return defaults.object(forKey: key) }
    return WindowLayouts.all(in: defaults)[windowID.uuidString]?[key]
  }

  private func write(_ value: Any?, _ key: String) {
    guard let windowID else {
      if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
      return
    }
    var all = WindowLayouts.all(in: defaults)
    var layout = all[windowID.uuidString] ?? [:]
    layout[key] = value
    all[windowID.uuidString] = layout
    defaults.set(all, forKey: Self.windowLayoutsKey)
  }
}

/// The windows' saved layouts as a whole (`ShellLayoutStore` is one window's): what a new window starts with, the
/// upgrade from the one layout every window shared, and dropping the layouts of windows that are gone.
public enum WindowLayouts {
  /// The plain keys of the one shared layout (before each window kept its own; still what an id-less store uses).
  static var legacyKeys: [String] { LayoutState.DefaultsKey.all + RightPanelState.DefaultsKey.all }

  static func all(in defaults: UserDefaults) -> [String: [String: Any]] {
    defaults.dictionary(forKey: ShellLayoutStore.windowLayoutsKey) as? [String: [String: Any]] ?? [:]
  }

  /// The ids that have a saved layout.
  public static func savedIDs(in defaults: UserDefaults) -> Set<UUID> {
    Set(all(in: defaults).keys.compactMap(UUID.init(uuidString:)))
  }

  /// A new window (`target`) starts with `source`'s layout (the active window's): its sidebar as it is (as it was before
  /// focus mode, which isn't saved: `LayoutState`), small-window mode and its "was docked" included, and its right
  /// panel's width and side view, the panel closed.
  public static func copyLayout(from source: UUID, to target: UUID, in defaults: UserDefaults) {
    var all = all(in: defaults)
    var layout = all[source.uuidString] ?? [:]
    layout[RightPanelState.DefaultsKey.showing] = false
    all[target.uuidString] = layout
    defaults.set(all, forKey: ShellLayoutStore.windowLayoutsKey)
  }

  /// Upgrading from the one shared layout: each of `ids` (the windows saved without an id, now given one) starts with it,
  /// so every window comes back as it did before; then the plain keys go. A window that already has a layout keeps it.
  public static func adoptLegacyLayout(for ids: [UUID], in defaults: UserDefaults) {
    let legacy = legacyKeys.reduce(into: [String: Any]()) { layout, key in layout[key] = defaults.object(forKey: key) }
    guard !legacy.isEmpty else { return }
    var all = all(in: defaults)
    for id in ids where all[id.uuidString] == nil { all[id.uuidString] = legacy }
    defaults.set(all, forKey: ShellLayoutStore.windowLayoutsKey)
    for key in legacyKeys { defaults.removeObject(forKey: key) }
  }

  /// At launch, the saved windows' ids in their order (nil: saved before windows had ids), the first being the window that
  /// was active at quit: each nil gets a new id, which starts with the one layout every window shared
  /// (`adoptLegacyLayout`), so every window comes back as it did before. No saved windows: one new id, for the first
  /// window, with the shared layout if there is one. New ids go to `save` (the saved windows' list) before the shared
  /// layout's keys go, so a launch that ends without saving its windows (a crash) finds the same ids next time.
  public static func prepare(savedIDs: [UUID?], in defaults: UserDefaults, save: ([UUID]) -> Void) -> [UUID] {
    let ids = savedIDs.isEmpty ? [UUID()] : savedIDs.map { $0 ?? UUID() }
    let adopting = savedIDs.isEmpty ? ids : zip(savedIDs, ids).filter { $0.0 == nil }.map(\.1)
    guard !adopting.isEmpty else { return ids }
    save(ids)
    adoptLegacyLayout(for: adopting, in: defaults)
    return ids
  }

  /// Drops the layouts of every window not in `ids` (the saved and open windows).
  public static func prune(keeping ids: Set<UUID>, in defaults: UserDefaults) {
    let all = all(in: defaults)
    let kept = all.filter { UUID(uuidString: $0.key).map(ids.contains) ?? false }
    guard kept.count != all.count else { return }
    defaults.set(kept, forKey: ShellLayoutStore.windowLayoutsKey)
  }
}
