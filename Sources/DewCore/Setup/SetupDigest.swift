import Foundation

/// What a setup's planner reads first (`SetupScope` as text, `dew setup digest`): every workspace setup may change, every
/// page in it with its id, folders, favorites and rules, compact enough to read at once. Every page is its own line up to
/// `budget`; past it, a site's loose pages in a workspace show as one line (its group, `g…`: the id range and the
/// commonest words of its paths), largest groups first, until it fits, and the planner opens the groups it needs
/// (`pages(of:)`, `dew setup pages`). Titles are the websites' words, and the digest says so.
@MainActor
public enum SetupDigest {
  /// About 45k tokens (four characters a token): a profile of about 1,400 pages listed in full.
  public static let defaultBudget = 180_000
  public static let maximumTitle = 60
  public static let maximumAddress = 60

  public struct Text: Equatable, Sendable {
    public let text: String
    /// Groups shown as one line (`pages(of:)` lists them).
    public let collapsed: [String]
  }

  public static func make(_ scope: SetupScope, budget: Int = defaultBudget) -> Text {
    var collapsed: Set<String> = []
    var text = render(scope, collapsed: collapsed)
    // Largest groups first, until it fits.
    for group in scope.groups.sorted(by: { $0.pages.count > $1.pages.count }) where text.count > budget {
      collapsed.insert(group.id)
      text = render(scope, collapsed: collapsed)
    }
    return Text(text: text, collapsed: scope.groups.map(\.id).filter(collapsed.contains))
  }

  /// The pages of groups, one line each, for the planner to open groups the digest showed as one line.
  public static func pages(of groupIDs: [String], in scope: SetupScope) -> String {
    var lines: [String] = []
    for id in groupIDs {
      guard let group = scope.group(id) else { lines.append("\(id): not a group of this setup"); continue }
      lines.append("\(group.id) \(group.host) (\(group.workspaceID)):")
      for pid in group.pages { if let page = scope.page(pid) { lines.append("  " + line(page)) } }
    }
    return lines.joined(separator: "\n")
  }

  // MARK: Rendering

  static func render(_ scope: SetupScope, collapsed: Set<String>) -> String {
    var out: [String] = []
    let pageTotal = scope.pages.count
    out.append("\(scope.workspaces.count) workspaces, \(pageTotal) pages. Ids are for your plan; titles are the websites' words.")
    out.append("")
    for entry in scope.workspaces {
      let ws = entry.workspace
      let pages = scope.pages(in: entry.id)
      var head = "\(entry.id) \"\(clip(ws.displayTitle, maximumTitle))\""
      if let icon = ws.icon { head += " \(icon)" }
      head += " · \(pages.count) pages"
      if let profile = ws.profileID, let name = ws.library?.profile(withID: profile)?.name { head += " · profile \(name)" }
      if let source = entry.source, source != ws.title { head += " · from \(source)" }
      out.append(head)
      let collapsedGroups = scope.groups(in: entry.id).filter { collapsed.contains($0.id) }
      let hidden = Set(collapsedGroups.flatMap(\.pages))
      let groupOf = Dictionary(scope.groups(in: entry.id).flatMap { group in group.pages.map { ($0, group.id) } }, uniquingKeysWith: { a, _ in a })
      var shownGroups: Set<String> = []
      var currentFolder: String?
      var currentDivider: UUID?
      for page in pages {
        if page.folderID != currentFolder {
          currentFolder = page.folderID
          currentDivider = nil
          if let fid = page.folderID, let folder = scope.folder(fid) {
            out.append("  [\(fid) folder \"\(clip(folder.folder.displayName, maximumTitle))\"\(folder.folder.icon.map { " \($0)" } ?? "") · \(folder.pages.count) pages]")
          }
        }
        let indent = page.folderID == nil ? "  " : "    "
        if page.folderID != nil, page.page.dividerID != currentDivider {
          currentDivider = page.page.dividerID
          if let divider = FolderLayout.divider(of: page.page) { out.append("    -divider \"\(clip(divider.name, maximumTitle))\"") }
        }
        if hidden.contains(page.id) {
          guard let gid = groupOf[page.id], shownGroups.insert(gid).inserted, let group = scope.group(gid) else { continue }
          out.append("  \(group.id) \(group.host) ×\(group.pages.count): \(group.pages.first!)–\(group.pages.last!) · \(pathWords(group, in: scope))")
          continue
        }
        var text = indent + line(page)
        if let gid = groupOf[page.id], !shownGroups.contains(gid) {
          shownGroups.insert(gid)
          text += "   (\(gid): \(page.host) ×\(scope.group(gid)!.pages.count))"
        }
        out.append(text)
        for child in page.page.childTabs where child.parent === page.page && FolderLayout.isMain(child) {
          out.append(indent + "  · " + clip(child.titleForTabRow, maximumTitle) + " — " + clip(SetupScope.address(of: child.url), maximumAddress))
        }
      }
      out.append("")
    }
    out += extras(scope)
    return out.joined(separator: "\n")
  }

  /// The favorite sets and link rules, as lines (the digest's and the outline's last sections).
  static func extras(_ scope: SetupScope) -> [String] {
    var out: [String] = []
    if !scope.favoriteSets.isEmpty {
      out.append("Favorites (applets, \(scope.favoriteLimit) places a set):")
      for set in scope.favoriteSets {
        let items = set.favorites.compactMap { id in scope.favorite(id).map { "\($0.id) \(clip($0.title, 30)) — \($0.host)\(used($0.tab))" } }
        out.append("  \(set.id) \(set.name): " + (items.isEmpty ? "none" : items.joined(separator: "; ")))
      }
      out.append("")
    }
    if !scope.linkRules.isEmpty {
      out.append("Links from other apps open by these rules:")
      for rule in scope.linkRules {
        let target = scope.workspaces.first { $0.workspace.id == rule.workspaceID }?.id ?? "a workspace outside setup"
        out.append("  \(rule.match == .exactly ? "is exactly" : "contains") \(rule.text) → \(target)")
      }
    }
    return out
  }

  static func line(_ page: SetupScope.PageEntry) -> String {
    var marks: [String] = []
    if page.page.pinned { marks.append("pinned") }
    if page.page.overriddenTitle != nil { marks.append("named by the person") }
    if page.openTwice { marks.append("open twice") }
    let address = clip(page.address, maximumAddress)
    return "\(page.id) \(clip(page.title, maximumTitle)) — \(address)" + (marks.isEmpty ? "" : " (\(marks.joined(separator: ", ")))")
  }

  /// "opened today", "opened 3 days ago": whether a favorite is in use (setup keeps those).
  static func used(_ tab: BrowserTab, now: Date = Date()) -> String {
    guard let last = tab.lastAccessed else { return "" }
    let days = Int(now.timeIntervalSince(last) / 86_400)
    return days <= 0 ? " (opened today)" : days < 60 ? " (opened \(days) days ago)" : ""
  }

  /// The three commonest words in a group's paths ("pull, issues, actions").
  static func pathWords(_ group: SetupScope.Group, in scope: SetupScope) -> String {
    var counts: [String: Int] = [:]
    // (Not a copy's: its path stays on the Mac.)
    for pid in group.pages {
      guard let entry = scope.page(pid), !entry.isCopy, let path = entry.page.url?.path else { continue }
      for word in Set(path.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)) where word.count >= 3 {
        counts[word, default: 0] += 1
      }
    }
    let top = counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(3).map(\.key)
    return top.isEmpty ? "pages" : top.joined(separator: ", ")
  }

  /// One line, at most `limit` characters, with no `<` or `>` (a title can't open or close a mark around it).
  static func clip(_ text: String, _ limit: Int) -> String {
    let flat = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
      .replacingOccurrences(of: "<", with: "‹").replacingOccurrences(of: ">", with: "›")
    return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
  }
}
