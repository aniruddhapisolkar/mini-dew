import AppKit
import DewCore

// The setup's import pages on `ImportSystem` / `ImportFlow`: the browsers found, and what the one picked brings,
// row by row, as the picture shows it: an Arc, Zen, Ardia or Dia sidebar split into its favorites, spaces, pinned tabs,
// folders and split views (one kind, `session`), then passwords, history and the rest.

/// A row of what comes over: one or more of the import's kinds, its words, its count and where it lands in the picture.
struct SetupImportRow: Identifiable, Equatable {
  var id: String
  /// The kinds it brings; its tick moves them together.
  var types: Set<ImportDataType>
  var symbol: String
  /// The browser's word for it ("Spaces", "Pinned tabs").
  var title: String
  /// Dew's word, when it's another ("Workspaces"); nil: the same.
  var landsAs: String?
  /// Before: what was counted; after: what came in.
  var count: String?
  /// Where it shows in the preview (its badge and ring); nil: nowhere there.
  var target: SetupImportTarget?
}

@MainActor
enum SetupImport {
  /// The browsers to offer: the system default first, then SigmaOS with its data here and the SigmaOS account the
  /// person found (in `SigmaOSSources`' order), then those with data found, then Safari (always there, its data unknown
  /// until macOS lets Dew look), then the rest installed.
  static func sources(_ flow: ImportFlow) -> [ImportBrowserOption] {
    let order = { (option: ImportBrowserOption) -> Int in
      if option.isDefault && option.hasData { return 0 }
      if option.browser.family == .sigmaOS && option.hasData { return 1 }
      if option.browser == .safari { return 3 }
      return option.hasData ? 2 : 4
    }
    return flow.browsers.enumerated().sorted { (order($0.element), $0.offset) < (order($1.element), $1.offset) }.map(\.element)
  }

  /// A browser's line under its name: what was counted, else what it can bring.
  static func detail(_ option: ImportBrowserOption) -> String {
    if let summary = option.summary, !summary.isEmpty {
      return summary.prefix(1).uppercased() + summary.dropFirst()
    }
    guard option.hasData else { return "Nothing to bring yet" }
    return option.browser.broughtLine
  }

  /// The browser's installed app (nil when it isn't).
  static func appURL(_ browser: ImportBrowser, in importer: ImportSystem) -> URL? {
    if case .image(let url, _) = importer.icon(for: browser), url.isFileURL { return url }
    return browser.bundleIdentifiers.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
  }

  /// What the picked browser brings, in the picture's order (favorites, workspaces, pinned pages, folders), then what has
  /// no place in it. Counts are the scan's before the import and the result's after it.
  static func rows(_ flow: ImportFlow) -> [SetupImportRow] {
    guard let browser = flow.browser else { return [] }
    // The SigmaOS account's kinds depend on its address and the passwords counted (`ImportSystem.importTypes`).
    let supported = browser == .sigmaOSAccount ? Set(flow.kinds.map(\.type)) : Set(browser.supportedTypes)
    let summary = flow.summary
    func counted(_ type: ImportDataType) -> String? { flow.kind(of: type)?.count.map(format) }
    func landed(_ value: Int, _ type: ImportDataType) -> String? { summary?.succeeded.contains(type) == true ? format(value) : nil }
    var rows: [SetupImportRow] = []
    if browser.family == .sigmaOS {
      rows += sigmaOSRows(flow, landed: landed)
    } else if supported.contains(.session) {
      if browser.importsSidebar {
        let sidebar = flow.scan?.spaces
        let tabs = sidebar?.workspaces.flatMap(\.tabs) ?? []
        // The browser's own words, with what they land as in Dew.
        let favorites = switch browser { case .zen: "Essentials"; case .ardia: "Top Apps"; default: "Favorites" }
        let spaces = browser == .ardia ? "Profiles" : "Spaces"
        rows += [
          SetupImportRow(id: "favorites", types: [.session], symbol: "star.fill", title: favorites, landsAs: "Favorites",
                         count: landed(summary?.favorites ?? 0, .session) ?? sidebar.map { format($0.favorites.count) }, target: .favorites),
          SetupImportRow(id: "spaces", types: [.session], symbol: "square.stack.3d.up.fill", title: spaces, landsAs: "Workspaces",
                         count: landed(summary?.sessionWorkspaces ?? 0, .session) ?? sidebar.map { format($0.workspaces.count) }, target: .workspaces),
          SetupImportRow(id: "pinned", types: [.session], symbol: "dew.pin.fill", title: "Pinned tabs", landsAs: "Pinned pages",
                         count: landed(summary?.pinnedPages ?? 0, .session) ?? sidebar.map { _ in format(tabs.filter(\.pinned).count) },
                         target: .pinnedPages),
          SetupImportRow(id: "folders", types: [.session], symbol: "folder.fill", title: browser == .dia ? "Tab groups" : "Folders",
                         landsAs: browser == .dia ? "Folders" : nil,
                         count: landed(summary?.folders ?? 0, .session)
                           ?? sidebar.map { _ in format(Set(tabs.compactMap { $0.folders.first }).count) }, target: .folders),
          SetupImportRow(id: "splits", types: [.session], symbol: "rectangle.split.2x1.fill", title: "Split views", landsAs: "Side pages",
                         count: landed(summary?.sidePages ?? 0, .session) ?? sidebar.map { _ in format(tabs.filter(\.displayInSideView).count) }),
        ]
      } else {
        rows += windowRows(flow, browser: browser, landed: landed)
      }
    }
    if supported.contains(.bookmarks), browser.family != .sigmaOS {
      rows.append(SetupImportRow(id: "bookmarks", types: [.bookmarks], symbol: "bookmark.fill", title: "Bookmarks", landsAs: "Bookmarks",
                                 count: landed(summary?.bookmarks ?? 0, .bookmarks) ?? counted(.bookmarks)))
    }
    // Passwords and the logins that keep sites signed in come from the same Keychain item: one row.
    let secrets = supported.intersection([.passwords, .cookies])
    if !secrets.isEmpty {
      let passwords = secrets.contains(.passwords)
      // "Passwords and logins": saved passwords and the sites' logins (cookies) are one row, counted together, so a
      // browser without saved passwords doesn't read "Passwords 0" when its logins came over.
      let landedSecrets = (summary?.succeeded.contains(.passwords) == true ? summary?.passwords ?? 0 : 0)
        + (summary?.succeeded.contains(.cookies) == true ? summary?.cookies ?? 0 : 0)
      let countedSecrets = [flow.kind(of: .passwords)?.count, flow.kind(of: .cookies)?.count].compactMap { $0 }
      rows.append(SetupImportRow(id: passwords ? "passwords" : "logins", types: secrets, symbol: "key.fill",
                                 title: passwords ? (secrets.contains(.cookies) ? "Passwords and logins" : "Passwords") : "Logins",
                                 count: passwords ? (summary?.succeeded.isDisjoint(with: secrets) == false ? format(landedSecrets)
                                                     : countedSecrets.isEmpty ? nil : format(countedSecrets.reduce(0, +)))
                                   : landed(summary?.cookies ?? 0, .cookies) ?? counted(.cookies)))
    }
    if supported.contains(.history) {
      rows.append(SetupImportRow(id: "history", types: [.history], symbol: "clock.arrow.circlepath", title: "History",
                                 count: landed(summary?.historyItems ?? 0, .history) ?? counted(.history)))
    }
    if supported.contains(.extensions), !noExtensionsCame(flow) {
      rows.append(SetupImportRow(id: "extensions", types: [.extensions], symbol: "puzzlepiece.extension.fill", title: "Extensions",
                                 count: extensionsCount(flow) ?? landed(storeExtensions(summary).count, .extensions) ?? counted(.extensions)))
    }
    return rows
  }

  /// SigmaOS's workspaces as they land (one tick for them all, as Arc's spaces: `session`), its pinned pages and Side
  /// Pages, then its tags, which become Shelves (`bookmarks`). Counted from its store before (`BrowserImportScan.sigmaOS`),
  /// from the result after. Every row shows from the start, so none moves once the store is read: Side Pages it has none
  /// of shows "–" in place of its count.
  static func sigmaOSRows(_ flow: ImportFlow, landed: (Int, ImportDataType) -> String?) -> [SetupImportRow] {
    let summary = flow.summary
    let counts = flow.scan?.sigmaOS
    let done = summary?.succeeded.contains(.session) == true
    let sidePages = done ? summary?.sidePages ?? 0 : counts?.sidePages
    var rows = [
      SetupImportRow(id: "workspaces", types: [.session], symbol: "square.stack.3d.up.fill", title: "Workspaces",
                     count: landed(summary?.workspaces ?? 0, .session) ?? counts.map { format($0.workspaces) }, target: .workspaces),
      SetupImportRow(id: "pinned", types: [.session], symbol: "dew.pin.fill", title: "Pinned pages",
                     count: landed(summary?.pinnedPages ?? 0, .session) ?? counts.map { format($0.pinnedPages) }, target: .pinnedPages),
    ]
    // The SigmaOS account has no counts before it comes over: its Side Pages show once some came.
    if flow.browser != .sigmaOSAccount || (done && (sidePages ?? 0) > 0) {
      rows.append(SetupImportRow(id: "splits", types: [.session], symbol: "rectangle.split.2x1.fill", title: "Side Pages",
                                 count: sidePages.map { $0 > 0 ? format($0) : "–" }))
    }
    rows.append(SetupImportRow(id: "tags", types: [.bookmarks], symbol: "tag.fill", title: "Tags", landsAs: "Bookmarks",
                               count: landed(summary?.shelves ?? 0, .bookmarks) ?? counts.map { format($0.tags) }))
    return rows
  }

  /// A browser of windows and tabs (Chrome, Brave, Edge, Firefox, Safari …), told the way Arc's sidebar is, as clearly
  /// as Arc's or Dia's: its windows become workspaces, pinned
  /// tabs pinned pages, tab groups folders, a split view's second page a side page (`BrowserImporter.windowWorkspaces`).
  /// One tick for them all, as Arc's rows (one kind, `session`). Counted from the scan (`BrowserImportScan.windows`)
  /// before, from the result after; a row the browser has none of is left out once that's known (Pinned tabs and Tab
  /// groups show before the count, Split views only with some, and tab groups only where the browser has them).
  static func windowRows(_ flow: ImportFlow, browser: ImportBrowser,
                         landed: (Int, ImportDataType) -> String?) -> [SetupImportRow] {
    let summary = flow.summary
    let windows = flow.scan?.windows
    let tabs = windows?.flatMap(\.tabs) ?? []
    let done = summary?.succeeded.contains(.session) == true
    // Known: counted before, or what came in after.
    func known(_ before: Int?, _ after: Int) -> Int? { done ? after : before }
    let pinned = known(windows.map { _ in tabs.filter(\.pinned).count }, summary?.pinnedPages ?? 0)
    let groups = known(windows.map { ws in ws.reduce(0) { $0 + Set($1.tabs.compactMap(\.folders.first)).count } }, summary?.folders ?? 0)
    let splits = known(windows.map { _ in tabs.filter(\.displayInSideView).count }, summary?.sidePages ?? 0)
    var rows = [SetupImportRow(id: "tabs", types: [.session], symbol: "macwindow.on.rectangle", title: "Windows", landsAs: "Workspaces",
                               count: landed(summary?.sessionWorkspaces ?? 0, .session) ?? windows.map { format($0.count) }, target: .workspaces)]
    if pinned != 0 {
      rows.append(SetupImportRow(id: "pinned", types: [.session], symbol: "dew.pin.fill", title: "Pinned tabs", landsAs: "Pinned pages",
                                 count: pinned.map(format), target: .pinnedPages))
    }
    if browser.family == .chromium, groups != 0 {
      rows.append(SetupImportRow(id: "folders", types: [.session], symbol: "folder.fill", title: "Tab groups", landsAs: "Folders",
                                 count: groups.map(format), target: .folders))
    }
    if let splits, splits > 0 {
      rows.append(SetupImportRow(id: "splits", types: [.session], symbol: "rectangle.split.2x1.fill", title: "Split views",
                                 landsAs: "Side pages", count: format(splits)))
    }
    return rows
  }

  /// All tried and none came over (none on the store, or each denied or cut off): no Extensions row rather than "0".
  static func noExtensionsCame(_ flow: ImportFlow) -> Bool {
    // Only ones from folders: they're under "From folders on your Mac", ticked one by one.
    if let summary = flow.summary, summary.succeeded.contains(.extensions), storeExtensions(summary).isEmpty { return true }
    guard let installer = flow.installer, installer.addedCount == 0, installer.awaitingApproval.isEmpty else { return false }
    return installer.isFinished || installer.handledCount == installer.total
  }

  /// The import's Web Store extensions (the row's), not the ones from folders.
  static func storeExtensions(_ summary: BrowserImportSummary?) -> [ImportedExtension] {
    (summary?.extensions ?? []).filter { !$0.isFromFolder }
  }

  /// Once the import is over its extensions install behind the setup: "Adding 2 of 6", then how many came in.
  static func extensionsCount(_ flow: ImportFlow) -> String? {
    guard let installer = flow.installer else { return nil }
    if installer.isFinished || installer.handledCount == installer.total { return format(installer.addedCount) }
    return "Adding \(format(installer.handledCount + 1)) of \(format(installer.total))"
  }

  /// The SigmaOS account's box in What comes over, where this Mac's SigmaOS has its heads-up: where it comes from.
  static func sigmaOSAccountCallout(_ found: SigmaOSAccountListing?) -> (title: String, detail: String) {
    let from = found?.lastUsed.map { "Its last session, from \(ImportSystem.shortDate($0))" } ?? "Its last session"
    return ("From your SigmaOS account", "\(from).")
  }

  /// What the setup ticks when a browser is picked: everything it has, its extensions too (they install by themselves).
  static func initialTypes(_ browser: ImportBrowser) -> [ImportDataType] {
    browser.supportedTypes
  }

  static func format(_ n: Int) -> String { n.formatted(.number) }
}
