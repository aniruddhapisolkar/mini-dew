import Foundation

/// Where the workspaces an import made came from ("Chrome window 2", "Arc: Design"), kept on this Mac so setup can say
/// it later ("40 from Chrome window 1"), after a relaunch too: the import's summary lives only in memory. A workspace's
/// title may change since; this doesn't.
public struct ImportSourcesStore: Sendable {
  public let url: URL

  public init(userDataDirectory: URL) {
    url = userDataDirectory.appendingPathComponent("import-sources.json")
  }

  public func load() -> [UUID: String] {
    guard let data = try? Data(contentsOf: url), let stored = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
    return Dictionary(stored.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { a, _ in a })
  }

  /// Adds an import's workspaces (a later import of the same workspace keeps the first source).
  public func add(_ sources: [UUID: String]) {
    guard !sources.isEmpty else { return }
    let all = load().merging(sources) { first, _ in first }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let stored = Dictionary(uniqueKeysWithValues: all.map { ($0.key.uuidString, $0.value) })
    try? JSONEncoder().encode(stored).write(to: url, options: .atomic)
  }

  /// "Chrome window 1" as it is (it names the browser); otherwise the browser, then the workspace ("Arc: Design").
  public static func label(for title: String?, browser: String) -> String {
    let title = title ?? ""
    if title.isEmpty { return browser }
    if title == "Favorites" || title == "More favorites" { return "\(browser) favorites" }
    return title.localizedCaseInsensitiveContains(browser) ? title : "\(browser): \(title)"
  }
}

/// Which source space each imported workspace came from ("dia:Default/<space id>"), kept on this Mac so importing the
/// same browser again adds a space's new pages to the workspace made of it (`BrowserImportApplier.earlierSpaces`), even
/// after it was renamed there or here.
public struct ImportSpacesStore: Sendable {
  public let url: URL

  public init(userDataDirectory: URL) {
    url = userDataDirectory.appendingPathComponent("import-spaces.json")
  }

  public func load() -> [UUID: String] {
    guard let data = try? Data(contentsOf: url), let stored = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
    return Dictionary(stored.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { a, _ in a })
  }

  /// Adds an import's new workspaces. A space has one: a new one made of it (its old one archived, moved to another
  /// profile or deleted) takes over, so restoring the old one doesn't split the space's next pages between the two.
  public func add(_ spaces: [UUID: String]) {
    guard !spaces.isEmpty else { return }
    let taken = Set(spaces.values)
    let all = load().filter { !taken.contains($0.value) }.merging(spaces) { _, new in new }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let stored = Dictionary(uniqueKeysWithValues: all.map { ($0.key.uuidString, $0.value) })
    try? JSONEncoder().encode(stored).write(to: url, options: .atomic)
  }
}
