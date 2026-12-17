import Foundation

/// Builds the command-bar sections.
@MainActor
struct LazySearchOptionsBuilder {
  let model: LazySearchModel

  private var snapshot: LazySearchSnapshot { model.snapshot }
  private var text: String { model.text }
  private var openInSide: Bool { model.openInSide }

  func build() -> [LazySearchSection] {
    if let filter = model.filterValue, filter.hasSeparateStructure {
      switch filter {
      case .omnibox, .dataStore: return []
      case .ai: return rewordSections()
      case .history: return historySections()
      case .bookmarks(let scopeID, _): return bookmarkSections(scopeID: scopeID)
      case .newDocs: return newDocsSections()
      case .command, .commandCategory: return paletteSections(filter)
      case .agents: return agentsSections()
      case .askDew: return askDewSections()
      case .agent(let id, _): return agentScopeSections(id)
      case .app(let id, let name): return appScopeSections(id, name: name)
      }
    }
    return defaultSections()
  }

  // MARK: - Default mode

  private func defaultSections() -> [LazySearchSection] {
    let lowercased = text.lowercased()
    let isBlank = lowercased.isEmpty
    var sections: [LazySearchSection] = []

    if let omnibox = omniboxSection() { sections.append(omnibox) }

    if let site = model.siteSearch { return sections + [siteSearchSection(site)] }
    if isBlank { return sections + emptyBarSections() }
    return sections + typedSections()
  }

  // MARK: Typed: one scale for every kind (`LazySearchScoring`)

  private struct Scored {
    var score: Int
    var kind: Kind
    var option: LazySearchOption
    enum Kind: String { case goTo, favorite, page, command, workspace, folder, agent, mode }
  }

  private func typedSections() -> [LazySearchSection] {
    let walkthroughPages = snapshot.walkthroughOnPagesStep
    var scored: [Scored] = []

    if let goTo = goToText() {
      let isAddress = URL.isWebsite(addressText) || URL.isLocalPath(addressText)
      let rank = snapshot.domains.firstIndex(of: goTo)
      let score = LazySearchScoring.goToScore(typedIsAddress: isAddress, domainRank: rank)
      scored.append(Scored(score: max(score, 1), kind: .goTo, option: goToOption(goTo)))
    }
    let pages = walkthroughPages ? [] : scoredPages()
    do {
      scored += scoredCommands().map { Scored(score: $0.score, kind: .command, option: commandOption($0.command, section: "Commands")) }
    }
    if !walkthroughPages {
      for workspace in snapshot.visibleWorkspaces {
        let score = LazySearchScoring.workspaceScore(title: workspace.title, query: text)
        if score > 0 { scored.append(Scored(score: score, kind: .workspace, option: workspaceOption(workspace, section: "Workspaces"))) }
      }
    }
    // ⌥⌘N's bar: the current workspace's favorites by name or site (picked, the favorite itself pops out, not a copy).
    for favorite in matchingFavorites() {
      let named = favorite.rowTitle.lowercased().hasPrefix(text.lowercased().trimmingCharacters(in: .whitespaces))
      scored.append(Scored(score: named ? 905 : 760, kind: .favorite, option: favoriteOption(favorite)))
    }
    if !walkthroughPages {
      for folder in matchingFolders() {
        // A folder named shows in its group, this workspace's first, never above Search: opening a folder is rarely what
        // a typed word is for, and several share a word ("Design", "Design reading").
        let score = min(LazySearchScoring.workspaceScore(title: folder.name, query: text), LazySearchScoring.leadThreshold - 20)
        scored.append(Scored(score: max(score, 420), kind: .folder, option: folderOption(folder, section: "Folders")))
      }
    }
    for agent in snapshot.agents where agent.isAsking || agent.isWorking {
      let score = LazySearchScoring.agentScore(name: agent.name, query: text)
      if score > 0 { scored.append(Scored(score: score, kind: .agent, option: agentOption(agent, section: "Agents"))) }
    }
    // An open page the typing points at leads (switching to it first), unless what's typed names something you named or
    // a command by its name: "gam" is the Gaming workspace before gamespot.com's open page.
    // A command counts when it's about what's typed: its name starts with it, or is it plus one word ("settings" → Dew
    // Settings; "linear" isn't New Linear issue, and the open Linear page leads).
    let typedWords = max(1, text.split(whereSeparator: SearchTokens.isSeparator).count)
    let named = scored.filter { item in
      switch item.kind {
      case .workspace, .agent, .favorite: return item.score >= 900
      case .command: return item.score >= 877 && item.option.title.split(whereSeparator: SearchTokens.isSeparator).count <= typedWords + 1
      default: return false
      }
    }.map(\.score).max()
    // A site you visit a lot, completing in gray (Go to, top 40), isn't overtaken by an open page of another site whose
    // title only starts alike ("ama" → amazon.com, not an open "Amazing…" page). An open page of that site, or one
    // named by its own site, still is.
    let familiarSite = scored.first { $0.kind == .goTo && $0.score >= 920 }?.option.url?.host().flatMap { FavoriteCatalog.normalizedHost($0) }
    scored += pages.map { page in
      let otherSite = familiarSite.map { site in FavoriteCatalog.normalizedHost(page.hit.url.host()) != site && !page.bySite } ?? false
      var score = page.switchTo && named == nil && !otherSite ? max(page.score, LazySearchScoring.switchToOpenPage) : page.score
      // …and stays under it, however exactly its title says the word ("Research notes" under the Research workspace).
      if let named { score = min(score, named - 1) }
      return Scored(score: score, kind: .page, option: topHitOption(page.hit, section: "Pages"))
    }
    let modeRows = modeOptions()
    scored = LazySearchRanking.stableSorted(scored) { $0.score > $1.score }

    // The top rows are the same three, in the same order, whatever the text seems to be for, so ⏎ never does what a
    // guess picked (sending to Dew Agent what was meant to open a page):
    // 1. the web: Go to the address typed or completed in gray, else Search;
    // 2. after Go to, that site's page already open elsewhere, to jump to (`jumpOption`);
    // 3. under a search, Ask Dew (second: a search has no page to jump to). Not for a web page.
    // Only an open page whose title is what's typed, whole, goes above them (`openPageNamed`): its name is no guess.
    // Everything else (pages, workspaces, commands…) comes after.
    var top: [LazySearchOption] = []
    // "/", "*" and "#" are a mode's key, not something to look up: their mode comes first ("/" → every command).
    let typed = text.trimmingCharacters(in: .whitespaces)
    let symbolMode = ["/", "*", "#"].contains(typed) ? modeRows.first(where: \.leads) : nil
    if let symbolMode { top.append(symbolMode.option) }
    // Nobody searches a full address ("https://…", as ⌘L shows the page's): Go to alone.
    let fullAddress = addressText.contains("://") && URL.isWebsite(addressText)
    let search = searchSection().options
    // The open pages to jump to on top: the one named, then Go to's site's.
    var jumps: [LazySearchOption] = []
    if symbolMode == nil, !walkthroughPages, let named = openPageNamed() {
      top.append(named)
      jumps.append(named)
    }
    let goTo = goToText()
    if let goTo {
      top.append(goToOption(goTo))
      if !walkthroughPages, let jump = jumpOption(to: goTo), !jumps.contains(where: { $0.id == jump.id }) {
        top.append(jump)
        jumps.append(jump)
      }
    } else if let first = search.first {
      top.append(first)
    }
    // Ask Dew only under a search: not for a web page, an
    // address typed or a site completing in gray, nor for a folder on the Mac or a mode's key.
    if model.canAskDew, goTo == nil, symbolMode == nil { top.append(askDewOption()) }

    var sections: [LazySearchSection] = [section("", top)]
    // Search under Go to ("git" completing to github.com still searches "git"), up to two live search suggestions,
    // an extension's own search, and the modes named by what's typed ("youtube", "agen", "yt") with ⇥ on their right:
    // how Site Search, Agents and Ask Dew are found without knowing their keyword. A keyword typed in full opens its
    // mode with ⇥.
    var more: [LazySearchOption] = []
    if goTo != nil, !fullAddress, let first = search.first {
      more.append(first)
    }
    if !fullAddress, symbolMode == nil {
      more += searchSuggestionOptions(excluding: goTo)
    }
    if !fullAddress { more += search.dropFirst() }
    // (Nor Ask Dew's mode for a web page: "ask" completing to ask.com.)
    more += modeRows.filter { $0.option.id != symbolMode?.option.id && !(goTo != nil && $0.option.id == "Mode|ask") }.map(\.option)
    if !more.isEmpty { sections.append(section("", more)) }
    // (A page to jump to is listed once, on top: not again in Pages, nor another page of its workspace or a closed page
    // with its title, which read as the same row.)
    let jumpTabs: [(option: LazySearchOption, tab: TabSummary)] = jumps.compactMap { jump in
      if case .historyItem(_, let id?, _) = jump.action, let tab = snapshot.tabByID[id] { return (jump, tab) }
      return nil
    }
    func normalized(_ title: String) -> String { title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
    let rest = scored.filter { item in
      switch item.kind {
      case .goTo, .mode: return false
      case .page:
        guard case .historyItem(_, let id, _) = item.option.action else { return true }
        return jumpTabs.allSatisfy { jump, jumpTab in
          guard normalized(item.option.title) == normalized(jump.title) else { return id != jumpTab.id }
          // Same title: a closed page, or an open one of the jump page's workspace (or the page itself), is that row again.
          return id.map { $0 != jumpTab.id && snapshot.tabByID[$0]?.workspaceID != jumpTab.workspaceID } ?? false
        }
      default: return true
      }
    }

    do {
      // Named groups, ordered by their best row. (Commands keep the row a command named outright had above Search: "shortcuts"
      // still lists Site Search settings after the cheat sheet and the rest.)
      let groups: [(Scored.Kind, String, Int)] = [
        (.favorite, "Favorites", 3), (.page, "Pages", 4), (.agent, "Agents", 3), (.command, "Commands", 4),
        (.workspace, "Workspaces", 2), (.folder, "Folders", 3),
      ]
      var byTitle: [String: (best: Int, rows: [LazySearchOption])] = [:]
      var order: [String] = []
      // Two pages of a site at most, so "youtube" doesn't list a wall of identical "(208) YouTube" rows. The page
      // to jump to on top is one of them.
      var perSite: [String: Int] = [:]
      for jump in jumps { if let host = FavoriteCatalog.normalizedHost(jump.url?.host()) { perSite[host, default: 0] += 1 } }
      let pageRows = rest.filter { item in
        guard item.kind == .page, let host = FavoriteCatalog.normalizedHost(item.option.url?.host()) else { return true }
        perSite[host, default: 0] += 1
        return perSite[host]! <= 2
      }
      for (kind, title, cap) in groups {
        let rows = pageRows.filter { $0.kind == kind }.prefix(cap)
        guard let best = rows.first?.score else { continue }
        if byTitle[title] == nil { order.append(title); byTitle[title] = (best, []) }
        byTitle[title]!.best = max(byTitle[title]!.best, best)
        byTitle[title]!.rows += rows.map { relabel($0.option, section: title) }
      }
      for title in order.sorted(by: { byTitle[$0]!.best > byTitle[$1]!.best }) {
        sections.append(section(title, byTitle[title]!.rows))
      }
    }

    // Main's rows: pages you read (Hindsight), settings with Dew's Help, your reports. None goes
    // above the top rows. (Answers worked out on the Mac show over the bar: `LazySearchModel.answerAboveBar`.)
    if !walkthroughPages, let read = readSection(shown: Set(sections.flatMap(\.options).compactMap(\.url))) {
      // Under the pages the text named (else under Search).
      let under = sections.lastIndex { $0.title == "Pages" } ?? sections.lastIndex { $0.title.isEmpty }
      sections.insert(read, at: under.map { $0 + 1 } ?? sections.count)
    }
    let settings = model.settingRows
    if !settings.isEmpty {
      let commands = sections.firstIndex { $0.title == "Commands" }
      // An exact command match (e.g. "new page" → "New page") stays ahead of a setting whose title contains it.
      let exactCommand = commands.flatMap { sections[$0].options.first }.map { normalized($0.title) == normalized(text) } == true
      let index = commands.map { exactCommand ? $0 + 1 : $0 } ?? sections.count
      sections.insert(section("Settings", settings.map(settingOption)), at: index)
      // Not for a web page, as Ask Dew isn't ("youtube" completing to youtube.com, though it names a setting).
      if model.canAskDew, goTo == nil {
        let after = max(index, sections.firstIndex { $0.title == "Commands" } ?? index) + 1
        sections.insert(section("Help", [LazySearchOption(
          id: "Help|ask", action: .askHelp, title: "Ask Dew's Help about “\(text.trimmingCharacters(in: .whitespaces))”",
          icon: .custom(DewMark.symbol), iconTint: .dewAgent)]), at: min(after, sections.count))
      }
    }
    let reports = matchingReports(LazySearchRanking.topHitTerms(text))
    if !reports.isEmpty { sections.append(section("Your reports", reports)) }
    return sections
  }

  /// The words that ask for reports by title ("report sync", "dew sync"): without one, an everyday word like "sync" lists
  /// no reports. Dropped before titles are matched.
  static let reportWords: Set<Substring> = ["report", "reports", "bug", "bugs", "dew"]

  /// A typed code's name as the server reads it (its `normalizeCode`): "DEW", "DEW-" or "DEW "
  /// dropped only in front (D, E and W are code characters too: DEW-DEWX), I and L read as 1, O as 0. "7K2M".
  static func codeName(_ text: String, dropsDew: Bool = true) -> String {
    var body = Substring(text.uppercased())
    if dropsDew, body.hasPrefix("DEW") {
      body = body.dropFirst(3)
      if let next = body.first, next == "-" || next.isWhitespace { body = body.dropFirst() }
    }
    return String(body).replacingOccurrences(of: "I", with: "1").replacingOccurrences(of: "L", with: "1")
      .replacingOccurrences(of: "O", with: "0")
  }

  /// The person's reports, three at most: the one whose code is typed ("DEW-7K2M", "dew 7k2m", "7K2M", "DEW-7K2O" for
  /// 7K20; "DEW-12" from before codes) first, then, newest first, when the text says "report", "bug" or "dew", those
  /// whose title has every other typed word ("report sync"). "dew" or "report" alone lists none.
  /// "DEW-7K2M Sync stops after the Mac sleeps – Fixed in 0.0.41".
  func matchingReports(_ terms: [Substring]) -> [LazySearchOption] {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    guard trimmed.count >= 2, !terms.isEmpty else { return [] }
    let words = terms.filter { !Self.reportWords.contains($0) }
    let asksReports = words.count < terms.count
    // A typed code: the whole text, or with "report", "bug" or "dew" around it ("report DEW-7K2M", "7K2M bug"), each
    // word of what's left too. Read as the server reads one (its `normalizeCode`).
    var typed = [Self.codeName(trimmed)]
    if asksReports {
      let rest = trimmed.split(whereSeparator: \.isWhitespace)
        .filter { !Self.reportWords.contains(Substring($0.lowercased())) }
      typed.append(Self.codeName(rest.joined(separator: " ")))
      typed += words.map { Self.codeName(String($0), dropsDew: false) }
    }
    let codes = Set(typed.filter { $0.count >= 2 })
    let byCode = codes.isEmpty ? [] : snapshot.reports.filter { codes.contains($0.codeName) }
    // The newest three title matches, kept in one pass: "report s" matches nearly every report, and sorting them all
    // was most of a keystroke's cost with 500 (LazySearchReportsTimingTests).
    var byTitle: [LazySearchSnapshot.ReportSummary] = []
    if asksReports, !words.isEmpty {
      let found = Set(byCode.map(\.code))
      for report in snapshot.reports where !found.contains(report.code) && report.tokens.matches(words) {
        let at = byTitle.firstIndex { $0.createdAt < report.createdAt } ?? byTitle.count
        guard at < 3 else { continue }
        byTitle.insert(report, at: at)
        if byTitle.count > 3 { byTitle.removeLast() }
      }
    }
    return (byCode + byTitle).prefix(3).map { report in
      LazySearchOption(id: "Your reports|\(report.code)", action: .report(report.code), title: "\(report.code) \(report.title)",
                       subtitle: "– \(report.status)", icon: .symbol(report.isIdea ? "lightbulb" : "exclamationmark.bubble"))
    }
  }

  /// The same row under another section name (ids are "section|payload"; a row moved to the lead or the calm list
  /// keeps one id per place).
  // (Every direction names its groups: a "Page" or "Command" on each row's right reads noisier than 12 pt group names.)
  private func relabel(_ option: LazySearchOption, section: String) -> LazySearchOption {
    var option = option
    if let bar = option.id.firstIndex(of: "|") { option.id = section + option.id[bar...] }
    return option
  }

  /// Pages that match, best first, one row per destination: open pages, saved pages and history together, so a much
  /// better page from history isn't hidden behind three open ones.
  private func scoredPages() -> [(hit: LazySearchSnapshot.TopHit, score: Int, switchTo: Bool, bySite: Bool)] {
    let terms = LazySearchRanking.topHitTerms(text)
    guard !terms.isEmpty else { return [] }
    let compact = terms.joined()
    let compactUTF8 = Array(compact.utf8)
    let termsUTF8 = terms.map { Array($0.utf8) }
    // A site's path typed or Tab-completed ("notes.example.net/Guide/"): its pages still match by their address.
    let address = LazySearchScoring.AddressPrefix(text)
    var found: [(key: String, score: Int, precise: Bool)] = []
    // Open pages the typing names by their site or their title's start: the page to switch to.
    var strongOpen = Set<String>()
    var bySite = Set<String>()
    for candidate in snapshot.tabCandidates {
      let match = LazySearchScoring.pageMatch(candidate, terms: terms, compact: compact, compactUTF8: compactUTF8, termsUTF8: termsUTF8,
                                              address: address)
      // As a search box's autofill does, from the first letters, so an early match is at the top already: its site from
      // 2 letters, its title's words from 3 (each typed word starting one).
      // A workspace, agent or command named alike still comes first (`typedSections`).
      let pointsAt = (match == .site && compact.count >= 2) || (match >= .words && compact.count >= 3)
      if candidate.isOpenTab, pointsAt || LazySearchScoring.isPrecise(candidate, terms: terms) { strongOpen.insert(candidate.key) }
      if match == .site { bySite.insert(candidate.key) }
      if match != .none {
        found.append((candidate.key, LazySearchScoring.pageScore(candidate, match: match), LazySearchScoring.isPrecise(candidate, terms: terms)))
      }
    }
    // Saved pages (★) that aren't open: one candidate per address, lifted a little (`isSaved`).
    // A saved page that's open is offered as its tab above; one also in history is one row (the same destination).
    // At most 40 matches a keystroke, inside words only in the first 3,000, as history.
    var fromShelves = 0
    let openTabByKey = snapshot.openTabByKey
    for (index, candidate) in snapshot.shelf.candidates.enumerated() where openTabByKey[snapshot.shelf.candidateKeys[index]] == nil {
      let match = LazySearchScoring.pageMatch(candidate, terms: terms, compact: compact, compactUTF8: compactUTF8, termsUTF8: termsUTF8,
                                              allowInside: index < 3000, address: address)
      guard match != .none else { continue }
      found.append((candidate.key, LazySearchScoring.pageScore(candidate, match: match), LazySearchScoring.isPrecise(candidate, terms: terms)))
      fromShelves += 1
      if fromShelves >= 40 { break }
    }
    // History is sorted by use: the first matches are the likeliest. Stop after 40 so a keystroke stays cheap, and look
    // inside words only in the 3,000 most used pages (scanning every page's words for a substring cost a keystroke
    // about 60 ms on 21,000 pages).
    var fromHistory = 0
    let saved = snapshot.shelf.pathByKey
    for (index, candidate) in snapshot.historyCandidates.enumerated() {
      let match = LazySearchScoring.pageMatch(candidate, terms: terms, compact: compact, compactUTF8: compactUTF8, termsUTF8: termsUTF8,
                                              allowInside: index < 3000, address: address)
      guard match != .none else { continue }
      var score = LazySearchScoring.pageScore(candidate, match: match)
      // A visited page on Shelves takes the saved lift here too: its history row outscores its Shelves row (which has
      // no visits) and is the one kept, so without it the page would lose the saved lift.
      if !saved.isEmpty, let url = candidate.url, saved[ShelfItem.addressKey(url)] != nil { score += 15 }
      // (An address-only match stays under every title or site match, saved or not.)
      if match == .address { score = min(score, LazySearchScoring.addressMatchCap) }
      found.append((candidate.key, score, LazySearchScoring.isPrecise(candidate, terms: terms)))
      fromHistory += 1
      if fromHistory >= 40 { break }
    }
    // A specific query that names one page exactly: that page leads. Several such pages: each gains a little.
    var preciseCount = 0
    for item in found where item.precise { preciseCount += 1 }
    // Named, not just mentioned: two words, or one word only one or two pages have ("brightwater"). A common word
    // ("settings", "history") is in many titles; there a command named so should win.
    let named = terms.count >= 2 || found.count <= 2
    let preciseBonus = preciseCount == 1 && named ? 120 : 40
    for i in found.indices where found[i].precise {
      found[i].score += preciseBonus
      // An open page named exactly ("ada park", "marlowe reacts") leads too: switching to it beats searching for
      // it.
      if named && found[i].key.hasPrefix("t") { found[i].score += 90 }
    }
    let sorted = LazySearchRanking.stableSorted(found) { $0.score > $1.score }
    var seen = Set<String>()
    var titles = Set<String>()
    var out: [(hit: LazySearchSnapshot.TopHit, score: Int, switchTo: Bool, bySite: Bool)] = []
    // Typing what names an open page: switching to it comes first, a new page or a search second.
    // So such a page leads above Go to (920) and Search.
    // The best of them leads (its match, then how much it's used): one row, whatever else matches.
    let switchLeads = compact.count >= 2
    for (key, score, _) in sorted {
      guard let hit = snapshot.topHit(forKey: key) else { continue }
      // (Not the page in front: there's nothing to switch to.)
      let switchable = hit.tab.map { $0.id != snapshot.primaryTabID && $0.id != snapshot.secondaryTabID } ?? false
      // (Marked here; `typedSections` lifts it to `switchToOpenPage` unless something you named matches by name.)
      let switchTo = switchLeads && strongOpen.contains(key) && switchable
      var score = score
      // The page in front never leads, however much it's used: Enter would leave you where you are.
      if let tab = hit.tab, !switchable, tab.id == snapshot.primaryTabID || tab.id == snapshot.secondaryTabID {
        score = min(score, LazySearchScoring.leadThreshold - 1)
      }
      if hit.tab == nil, model.removedPageURLs.contains(hit.url) { continue }
      let destination = hit.tab.map { "tab:\($0.id.uuidString)" } ?? hit.url.absoluteString
      guard seen.insert(destination).inserted else { continue }
      // A closed page with the title of one already listed is the same page under another address.
      if hit.tab == nil, titles.contains(hit.title.lowercased()) { continue }
      if hit.tab == nil { titles.insert(hit.title.lowercased()) }
      // Two open pages of one workspace with one title read as the same row twice: the first stays.
      if let tab = hit.tab, !titles.insert("\(tab.workspaceID?.uuidString ?? "")|\(hit.title.lowercased())").inserted { continue }
      out.append((hit: hit, score: score, switchTo: switchTo, bySite: bySite.contains(key)))
      if out.count >= 16 { break }
    }
    // A closed page with the title of an open one listed is that page under another address: the open one stays.
    func normalized(_ title: String) -> String { title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
    let openTitles = Set(out.filter { $0.hit.tab != nil }.map { normalized($0.hit.title) })
    return Array(out.filter { $0.hit.tab != nil || !openTitles.contains(normalized($0.hit.title)) }.prefix(12))
  }

  private func scoredCommands() -> [(command: LazySearchSnapshot.CommandRowSnapshot, score: Int)] {
    let query = LazySearchScoring.Query(text)
    return snapshot.commands.compactMap { command in
      // A command that can't run here isn't offered while typing (a dimmed "Pin page as favorite" reads as broken); ⌘K's
      // full list still shows it.
      guard !command.row.disabled else { return nil }
      let score = LazySearchScoring.commandScore(
        titleTokens: command.titleTokens, keywordTokens: command.tokens, query: query,
        disabled: command.row.disabled, priority: command.row.priority?.rawValue ?? 0)
      return score > 0 ? (command: command, score: score) : nil
    }
  }

  // MARK: Empty bar

  /// The bar opened empty: the page you were last on first (Enter takes you back, like Ctrl-Tab), then recent pages,
  /// agents asking or at work, what's playing, and recent workspaces, each shown once. Tab or ⌘K lists every command.
  private func emptyBarSections() -> [LazySearchSection] {
    guard !snapshot.walkthroughOnPagesStep else { return [] }
    var sections: [LazySearchSection] = []
    var shownTabs = Set<UUID>()
    // Paste and Go: something was just copied. The row says so without reading it (macOS asks before an app reads the
    // clipboard); picked, a link opens and text is searched. Not in private browsing (what's copied would be sent).
    if snapshot.freshCopy, !model.isPrivate {
      sections.append(section("", [LazySearchOption(
        id: "Paste|go", action: .pasteAndGo, title: "Paste and go", subtitle: "– open the link or search the text you copied",
        icon: .symbol("doc.on.clipboard"))]))
    }
    // Agents first, only while one asks something or is at work: one asking is stuck until you look. One group, not
    // "Agents" and "Agents at work", which read as the same group twice.
    let active = snapshot.agents.filter { $0.isAsking || $0.isWorking }
    let agents = !active.isEmpty
    if agents {
      sections.append(section("Agents", active.prefix(3).map { agentOption($0, section: "Agents") }))
    }
    // With agents listed the bar stays short, so it doesn't run past the card: two recent pages, no workspaces
    // (typing a name still finds them). Keep only the top K in one pass (avoids filtering/sorting 1,700+ tabs on ⌘T).
    let recentLimit = agents ? 2 : 3
    var recent: [TabSummary] = []
    recent.reserveCapacity(recentLimit + 1)
    func considerRecent(_ tab: TabSummary) {
      guard tab.id != snapshot.primaryTabID, tab.id != snapshot.secondaryTabID, !tab.isNewPage,
            let accessed = tab.lastAccessed else { return }
      if recent.count == recentLimit, !(accessed > recent[recentLimit - 1].lastAccessed!) { return }
      var i = recent.count
      while i > 0, accessed > recent[i - 1].lastAccessed! { i -= 1 }
      recent.insert(tab, at: i)
      if recent.count > recentLimit { recent.removeLast() }
    }
    for tab in snapshot.tabs where tab.workspaceID.flatMap({ snapshot.workspaceByID[$0] }) != nil { considerRecent(tab) }
    for tab in snapshot.recentlyClosedTabs { considerRecent(tab) }
    shownTabs.formUnion(recent.map(\.id))
    if !recent.isEmpty { sections.append(section("Recent pages", recent.map { recentPageOption($0, section: "Recent pages") })) }
    // The page in front playing isn't listed: Enter would take you where you are.
    let inFront = Set([snapshot.primaryTabID, snapshot.secondaryTabID].compactMap { $0 })
    if var media = activeMediaSection(excluding: shownTabs.union(inFront), withMute: false) {
      // The group's name says it's playing: the title alone, since "– currently playing" and a speaker would make it
      // the longest row.
      media.options = media.options.map { var option = $0; option.subtitle = nil; option.subtitleIcon = nil; return option }
      sections.append(media)
    }
    if !agents {
      let others = snapshot.visibleWorkspaces.filter { $0.id != snapshot.currentWorkspaceID }
      let byRecent = others.filter { $0.lastAccessed != nil }.sorted { $0.lastAccessed! > $1.lastAccessed! }
      let workspaces = (byRecent + others.filter { $0.lastAccessed == nil }).prefix(3)
      if !workspaces.isEmpty {
        sections.append(section("Workspaces", workspaces.map { workspace in
          var option = workspaceOption(workspace, section: "Workspaces")
          if let accessed = workspace.lastAccessed { option.subtitle = "– \(RelativeTime.full(accessed, now: model.env.now()))" }
          return option
        }))
      }
    }
    sections.append(section("", emptyBarCommands()))
    return withSuggestion(sections)
  }

  /// A suggestion (`Suggestions`): one quiet row, right under the bar's first row (the page you
  /// were last on, Paste and go, an agent asking), never first: the highlight starts on the first row, so ⏎ and ⌘⏎ keep
  /// doing what they did. What ⏎ does shows on it when highlighted, ⌘⏎ never again, its ✕ not now. At
  /// most one a day; never in incognito.
  private func withSuggestion(_ sections: [LazySearchSection]) -> [LazySearchSection] {
    guard let s = snapshot.suggestion, !model.isPrivate, let first = sections.first, let lead = first.options.first else { return sections }
    var row = LazySearchOption(id: "Suggestion|\(s.id)", action: .suggestion(id: s.id), secondaryAction: .neverSuggest, title: s.title,
                               subtitle: s.detail.map { "– \($0)" }, icon: .symbol(s.icon), rightText: "Suggestion")
    row.verb = s.actionTitle
    // Untitled (the empty bar shows no group names): its id is its row's, never the same as the rest's.
    let head = section("", [lead])
    var rest = first
    rest.options = Array(first.options.dropFirst())
    return [head, section("", [row]), rest].filter { !$0.options.isEmpty } + sections.dropFirst()
  }

  /// The two commands always on the empty bar: every command (Tab opens it too), and customer
  /// support.
  private func emptyBarCommands() -> [LazySearchOption] {
    var all = LazySearchOption(id: "Start|commands", action: .enterMode(.filter(.command)), title: "Commands",
                               subtitle: "every Dew command", icon: .symbol("square.2.stack.3d"), style: .command)
    all.verb = "Open"
    var rows = [all]
    if let report = snapshot.commands.first(where: { $0.id == .openFeedbackForm }) {
      var support = commandOption(report, section: "Start")
      support.title = "Customer support"
      support.subtitle = "ask the Dew team, or tell us what went wrong"
      support.keycaps = nil
      rows.append(support)
    }
    return rows
  }

  // MARK: Site Search

  private func siteSearchSection(_ site: SiteSearch) -> LazySearchSection {
    let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let page = URL(string: site.engine.searchURLTemplate.replacingOccurrences(of: "[searchTerms]", with: ""))
    let icon: IconSpec = model.isPrivate ? .symbol("magnifyingglass") : page.map { .favicon(page: $0, fallback: "magnifyingglass") } ?? .symbol("magnifyingglass")
    return section("", [LazySearchOption(
      id: "Site|\(site.keyword)", action: .search(query: query), title: query.isEmpty ? "Search \(site.name)" : query,
      subtitle: "– on \(site.name)", icon: icon, disabled: query.isEmpty)])
  }

  // MARK: Modes

  /// Modes named by what's typed: a Site Search ("yt", "youtube" → Search YouTube), Agents, Ask Dew, Commands ("/").
  /// Two at most. `leads`: the typed text is the mode's keyword, 3 letters or more ("wiki", "agents", "ask"), or "/".
  private func modeOptions() -> [(option: LazySearchOption, leads: Bool)] {
    let typed = text.lowercased().trimmingCharacters(in: .whitespaces)
    guard !typed.isEmpty, model.omniboxExtension == nil else { return [] }
    var out: [(option: LazySearchOption, leads: Bool)] = []
    // Dew's modes by name from 4 letters ("agen" finds Agents), a site or app from 3: "air" matches Airtable.
    // Their keywords ("ask", "agents") open them outright.
    func add(_ id: String, _ title: String, _ subtitle: String, _ icon: IconSpec, tint: IconTint? = nil, mode: LazySearchMode,
             keywords: [String], names: [String], namedFrom: Int = 3, mayLead: Bool = true) {
      let exact = !typed.contains(" ") && keywords.contains(typed)
      let named = typed.count >= namedFrom && names.contains { $0.hasPrefix(typed) }
      guard exact || named else { return }
      // (Command-style rows put the "– " before their subtitle themselves.)
      var option = LazySearchOption(id: "Mode|\(id)", action: .enterMode(mode), title: title, subtitle: subtitle, icon: icon,
                                    iconTint: tint, style: .command)
      option.verb = "Open"
      out.append((option, mayLead && exact && (typed.count >= 3 || ["/", "*", "#"].contains(typed))))
    }
    if typed == "/" {
      add("commands", "Commands", "every Dew command", .symbol("square.2.stack.3d"), mode: .filter(.command), keywords: ["/"], names: [])
    }
    // ★ Bookmarks: "*" (as "/" for Commands), "#" (where tags were, since tags became shelves),
    // "bookmarks", "shelves"; and a shelf or folder by its own name, from 3 letters ("reci" → Recipes ⇥). On this Mac
    // only, so in private browsing too.
    if !snapshot.shelvedPages.isEmpty {
      add("bookmarks", "Bookmarks", "your shelves", .symbol("star.fill"), mode: .filter(.bookmarks(scopeID: nil, path: nil)),
          keywords: ["*", "#", "bookmarks", "shelves"], names: ["bookmarks", "shelves"], namedFrom: 4)
    }
    if !model.isPrivate {
      add("agents", "Agents", "what your agents are doing", .symbol("cursorarrow.rays"), mode: .filter(.agents),
          keywords: ["agents", "agent"], names: ["agents"], namedFrom: 4)
      if snapshot.askDewOn {
        add("ask", "Ask Dew", "about this page", .custom(DewMark.symbol), tint: .dewAgent, mode: .filter(.askDew),
            keywords: LazySearchModel.askModeKeywords, names: LazySearchModel.askModeNames, namedFrom: 4)
      }
      // Web apps you've been to (the favorite catalog's), by name: their places, search and actions ("Slack ⇥").
      if typed.count >= 3 {
        for app in FavoriteCatalog.all where app.name.lowercased().hasPrefix(typed) || app.keywords.contains(typed) {
          guard model.visitedAppIDs.contains(app.id) else { continue }
          let scope = AppScopes.scope(for: app.id)
          let what = scope.kinds == ["Page"] ? "pages you've been to" : scope.kinds.map(Self.plural).joined(separator: ", ")
          add("app:\(app.id)", app.name, what, .favicon(page: app.url, fallback: "app"), mode: .filter(.app(id: app.id, name: app.name)),
              keywords: [], names: [app.name.lowercased()])
        }
      }
    }
    // Site Search, in private browsing too: nothing typed in it leaves the Mac until Enter opens the site's search in
    // the private page, as a search would. (There with no icon: it would ask Google's favicon service.)
    let hasSpace = typed.contains(" ")
    for (site, lowerName) in model.modeSiteSearches {
      // Shipped and learned names are often words ("the", "best", "home", "book"): by name from 5 letters. Only the
      // matching ones go further (about 275 sites a keystroke).
      let namedFrom = site.category == nil ? 3 : 5
      guard (!hasSpace && site.keyword == typed) || (typed.count >= namedFrom && lowerName.hasPrefix(typed)) else { continue }
      let page = URL(string: site.engine.searchURLTemplate.replacingOccurrences(of: "[searchTerms]", with: ""))
      // (A web app's own row covers its name: only its keyword here. No app rows in private browsing.)
      let appRow = !model.isPrivate && (AppScopes.app(for: page).map { model.visitedAppIDs.contains($0.id) } ?? false)
      let icon: IconSpec = model.isPrivate ? .symbol("magnifyingglass") : page.map { .favicon(page: $0, fallback: "magnifyingglass") } ?? .symbol("magnifyingglass")
      add("site:\(site.keyword)", "Search \(site.name)", "Site Search · \(site.keyword)", icon, mode: .site(site),
          keywords: [site.keyword], names: appRow ? [] : [lowerName], namedFrom: namedFrom,
          // A keyword of the shipped list is often a word ("nature", "target"): typed, Return still searches it.
          mayLead: site.category == nil)
    }
    // A shelf or folder named, last and one at most: a "YouTube" folder never pushes Search YouTube or
    // the GitHub app out of the two places. Its exact name first, else the first that starts so.
    if typed.count >= 3, !snapshot.shelvedPages.isEmpty {
      let named = snapshot.shelfPlaces.filter { $0.name.lowercased().hasPrefix(typed) && (snapshot.shelfPageCounts[$0.id] ?? 0) > 0 }
      if let place = named.first(where: { $0.name.lowercased() == typed }) ?? named.first {
        let count = snapshot.shelfPageCounts[place.id] ?? 0
        add("place:\(place.id)", place.path, "\(place.isShelf ? "shelf" : "folder") · \(count) \("page".pluralize(count: count))",
            Self.placeIcon(place.icon), mode: .filter(.bookmarks(scopeID: place.id, path: place.path)), keywords: [],
            names: [place.name.lowercased()])
      }
    }
    return Array(out.sorted { $0.leads && !$1.leads }.prefix(2))
  }

  // MARK: Agents mode

  /// Every agent seen lately (asking, at work, idle, stopped), each with what it's doing; Enter shows its page, ⌘⏎
  /// stops it (its commands are refused until resumed) or resumes it. None yet: how to connect one.
  private func agentsSections() -> [LazySearchSection] {
    let query = text.lowercased().trimmingCharacters(in: .whitespaces)
    let agents = snapshot.agents.filter { query.isEmpty || $0.name.lowercased().contains(query) || $0.status.lowercased().contains(query) }
    guard !agents.isEmpty else {
      return [section("", [LazySearchOption(
        id: "Agents|none", action: .settings(.agentAccess), title: query.isEmpty ? "No agent has used Dew lately" : "No agent named so",
        subtitle: "– connect Claude Code, Codex and others in Settings", icon: .symbol("cursorarrow.rays"))])]
    }
    return [section("", agents.map { agent in
      var option = agentOption(agent, section: "Agents")
      option.secondaryAction = agent.isStopped ? .resumeAgent : .stopAgent
      return option
    })]
  }

  // MARK: One web app

  /// One app's scope ("Slack ›"): the places you've been in it, grouped by kind (each row says its kind), its own search
  /// for what's typed, and its actions. Picked, a row opens in the app's favorite here, else a new page; a place already
  /// open in a page here jumps to it (`openInApp`). "· open": open in the favorite or a page of the bar's workspace.
  private func appScopeSections(_ appID: String, name: String) -> [LazySearchSection] {
    let scope = AppScopes.scope(for: appID)
    let places = model.appPlaces(appID)
    let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let terms = query.lowercased().split(omittingEmptySubsequences: true, whereSeparator: SearchTokens.isSeparator)
    func row(_ place: AppPlace) -> LazySearchOption {
      var subtitle = place.detail.map { "– \($0)" }
      if place.isOpen { subtitle = (subtitle.map { $0 + " · " } ?? "– ") + "open" }
      return LazySearchOption(
        id: "\(place.kind)|place:\(place.url.absoluteString)", action: .openInApp(url: place.url, appID: appID), title: place.name,
        subtitle: subtitle, icon: model.isPrivate ? .symbol("globe") : .favicon(page: place.url, fallback: "globe"), url: place.url)
    }
    // Matching: every typed word starts a word of the place's name or where it is (not exact-only on earlier words, so
    // "north general" matches "general" in "Northwind" or "North").
    let matched = terms.isEmpty ? places : places.filter { place in
      let tokens = SearchTokens("\(place.name) \(place.detail ?? "")".lowercased()).tokens
      return terms.allSatisfy { term in tokens.contains { $0.hasPrefix(term) } }
    }
    var sections: [LazySearchSection] = []
    var kinds = scope.kinds
    for kind in matched.map(\.kind) where !kinds.contains(kind) { kinds.append(kind) }
    if terms.isEmpty {
      // Each kind's most used, a few of each, so a workspace with many channels still shows its DMs.
      for kind in kinds {
        let rows = matched.filter { $0.kind == kind }.prefix(kind == kinds.first && kinds.count > 1 ? 4 : 5).map(row)
        if !rows.isEmpty { sections.append(section(kind, rows)) }
      }
    } else {
      // Best match first, whatever its kind: grouped by kind in the order of each kind's best.
      // In Slack, keep Channels/DMs/Workspaces ahead of App bots so a matching channel isn't beaten by an App DM.
      let ranked = appID == "slack"
        ? LazySearchRanking.stableSorted(matched) { ($0.kind == "App" ? 1 : 0) < ($1.kind == "App" ? 1 : 0) }
        : matched
      let ordered = Array(ranked.prefix(12))
      var order: [String] = []
      for place in ordered where !order.contains(place.kind) { order.append(place.kind) }
      for kind in order { sections.append(section(kind, ordered.filter { $0.kind == kind }.map(row))) }
    }
    var more: [LazySearchOption] = []
    if !query.isEmpty, let template = scope.search, let url = SearchNavigation.url(for: query, engine: .custom(template), forceSearch: true) {
      more.append(LazySearchOption(id: "Search|app:\(appID)", action: .openInApp(url: url, appID: appID), title: query,
                                   subtitle: AppScopes.app(id: appID)?.category == .ai ? "– ask \(name)" : "– search \(name)",
                                   icon: .symbol(AppScopes.app(id: appID)?.category == .ai ? "bubble.left" : "magnifyingglass"), url: url))
    }
    for action in scope.actions where terms.isEmpty || SearchTokens(action.title.lowercased()).matches(terms) {
      more.append(LazySearchOption(id: "Action|\(action.url.absoluteString)", action: .openInApp(url: action.url, appID: appID),
                                   title: action.title, icon: .symbol(action.symbol), url: action.url))
    }
    if !more.isEmpty { sections.append(section("Action", more)) }
    if sections.isEmpty {
      sections.append(section("", [LazySearchOption(
        id: "App|none", action: query.isEmpty ? .goTo(AppScopes.app(id: appID)?.url.absoluteString ?? "") : .search(query: query),
        title: query.isEmpty ? "Open \(name)" : query, subtitle: query.isEmpty ? "– no places of it in your history yet" : "– on \(snapshot.searchEngine.name)",
        icon: .symbol(query.isEmpty ? "arrow.up.right.square" : "magnifyingglass"))]))
    }
    return sections
  }

  /// A kind's plural, lowercased, for an app's row ("channels, DMs", "categories").
  static func plural(_ kind: String) -> String {
    if kind == kind.uppercased() { return kind + "s" }
    let lower = kind.lowercased()
    if lower.hasSuffix("y"), let before = lower.dropLast().last, !"aeiou".contains(before) { return lower.dropLast() + "ies" }
    if lower.hasSuffix("s") || lower.hasSuffix("x") || lower.hasSuffix("ch") || lower.hasSuffix("sh") { return lower + "es" }
    return lower + "s"
  }

  // MARK: One agent

  /// One agent's scope (Tab on its row): asking, what's typed is the reply (Enter) or why it can't be done; its page; Stop
  /// or Resume.
  private func agentScopeSections(_ id: String) -> [LazySearchSection] {
    guard let agent = snapshot.agents.first(where: { $0.id == id }) else {
      return [section("", [LazySearchOption(id: "Agent|gone", action: .enterMode(.filter(.agents)), title: "This agent has gone quiet",
                                            subtitle: "– see every agent", icon: .symbol("cursorarrow.rays"))])]
    }
    let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let logo: IconSpec = agent.logo.map { .asset($0) } ?? .symbol("cursorarrow.rays")
    var rows: [LazySearchOption] = []
    if agent.isAsking {
      let question = agent.status.hasPrefix("asks: ") ? String(agent.status.dropFirst(6)) : agent.status
      rows.append(LazySearchOption(
        id: "Agent|done", action: .answerAgent(id: id, done: true, reply: typed.isEmpty || !agent.allowsReply ? nil : typed),
        title: typed.isEmpty || !agent.allowsReply ? "Done" : typed, subtitle: "– answers “\(question)”", icon: logo))
      rows.append(LazySearchOption(
        id: "Agent|cant", action: .answerAgent(id: id, done: false, reply: typed.isEmpty ? nil : typed),
        title: "Can't", subtitle: typed.isEmpty ? "– tell \(agent.name) it can't be done" : "– with “\(typed)”", icon: .symbol("hand.raised")))
    }
    if let tab = agent.tabID {
      rows.append(LazySearchOption(id: "Agent|page", action: .tab(id: tab, pendingDeletion: false), title: "Show its page",
                                   subtitle: snapshot.tabByID[tab].map { "– \($0.rowTitle)" }, icon: .symbol("macwindow")))
    }
    rows.append(LazySearchOption(id: "Agent|stop", action: .stopAgent(id: id, stop: !agent.isStopped),
                                 title: agent.isStopped ? "Resume \(agent.name)" : "Stop \(agent.name)",
                                 subtitle: agent.isStopped ? "– let it use Dew again" : "– refuse its commands until you resume it",
                                 icon: .symbol(agent.isStopped ? "play.circle" : "stop.circle")))
    return [section("", rows)]
  }

  // MARK: Ask Dew mode

  /// Ask Dew mode: what's typed goes to Dew Agent about the page in front (Enter). Empty: what Dew Agent can do with the page.
  private func askDewSections() -> [LazySearchSection] {
    let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else {
      var rows = snapshot.commands.filter { [.summarizeMainPage].contains($0.id) && !$0.row.disabled }.map { commandOption($0, section: "Dew Agent") }
      rows.append(LazySearchOption(id: "Dew Agent|reword", action: .optionFilter(.ai), title: "Reword or translate this page",
                                   icon: .custom(DewMark.symbol), iconTint: .dewAgent, style: .command))
      return [section("With this page", rows)]
    }
    let onPage = snapshot.primaryTabID.flatMap { snapshot.tabByID[$0] }.map { !$0.isNewPage } ?? false
    let rows = [LazySearchOption(id: "Dew Agent|ask", action: .ask(query: query), title: query,
                                 subtitle: onPage ? "– about this page" : "– Ask Dew", icon: .custom(DewMark.symbol), iconTint: .dewAgent)]
    return [section("", rows)]
  }

  // MARK: Agents

  /// An agent driving Dew (`dew` from Claude Code, Codex…): its question or what it's on; Enter shows its page.
  private func agentOption(_ agent: LazySearchAgent, section: String) -> LazySearchOption {
    // No page to show (idle, stopped): Enter opens what it may do (Settings › AI › Agent access).
    let action: LazySearchAction = agent.tabID.map { .tab(id: $0, pendingDeletion: false) } ?? .settings(.agentAccess)
    var option = LazySearchOption(
      id: "\(section)|agent:\(agent.id)", action: action, title: agent.name, subtitle: "– \(agent.status)",
      icon: agent.logo.map { .asset($0) } ?? .symbol(agent.isAsking ? "questionmark.bubble" : "cursorarrow.rays"))
    option.verb = agent.isAsking ? "Answer" : agent.tabID != nil ? "Show" : "Access"
    return option
  }

  private func section(_ title: String, _ options: [LazySearchOption]) -> LazySearchSection {
    LazySearchSection(title: title, options: options)
  }

  /// "Go to" text: a known domain offered inline, a website, or a local path ending in "/".
  private func goToText() -> String? {
    if let suggestion = model.currentAutocompleteSuggestion, snapshot.domainSet.contains(suggestion) { return suggestion }
    if URL.isWebsite(addressText) || URL.isLocalPath(addressText) { return addressText }
    return nil
  }

  /// What's typed as an address: without the spaces or line break around it ("example.com " pasted is Go to, not a
  /// search for it).
  private var addressText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

  private func goToOption(_ urlString: String) -> LazySearchOption {
    let websiteURL = urlString.components(separatedBy: "://").count == 1 ? "https://\(urlString)" : urlString
    let url = URL(string: websiteURL)
    // In private browsing the typed site isn't sent to Google's favicon service.
    let icon: IconSpec = model.isPrivate ? .symbol("globe") : url.map { .favicon(page: $0, fallback: "globe") } ?? .symbol("globe")
    return LazySearchOption(id: "Go to|\(urlString)", action: .goTo(urlString), title: urlString, icon: icon, url: url)
  }

  /// The second of the top rows after Go to: that site's page already open, to jump to instead of opening it again. Not
  /// the page in front or the one the bar edits (⏎ would leave you where you are), one closing, one in an archived
  /// workspace or in none (it would open as a copy here), or a search's results on that site ("google.com" isn't a Google search page), unless that's what's
  /// typed. A private page only for a bar opening into private browsing. A path typed or completed ("github.com/apple/")
  /// keeps its pages; a port ("localhost:3000") its own server's,
  /// and no port the site's usual one. In an incognito workspace only its own pages: another workspace's would open here
  /// as a copy, not jump. The address itself open comes first, then this workspace's, then the one used last.
  private func jumpOption(to goTo: String) -> LazySearchOption? {
    // Where Go to goes ("example.com:443/app" is http there). A folder on the Mac has no site.
    guard URL.isWebsite(goTo), let target = SearchNavigation.url(for: goTo, engine: snapshot.searchEngine, forceSearch: false),
          let site = FavoriteCatalog.normalizedHost(target.host()) else { return nil }
    // A port given only when it isn't the scheme's own (80, 443).
    func port(_ url: URL) -> Int? {
      guard let port = url.port else { return nil }
      let scheme = url.scheme?.lowercased()
      return (scheme == "http" && port == 80) || (scheme == "https" && port == 443) ? nil : port
    }
    let targetPort = port(target)
    let path = target.path.lowercased()
    let typedPath = path.count > 1 ? path : nil
    let typedSearch = LazySearchScoring.isSearchResultsPage(target)
    // The same address: the site in any case, its path, query and fragment as written, a "/" at the end or not.
    func key(_ url: URL) -> String {
      var rest = (FavoriteCatalog.normalizedHost(url.host()) ?? "") + url.path
      while rest.hasSuffix("/") { rest.removeLast() }
      return rest + (url.query.map { "?" + $0 } ?? "") + (url.fragment.map { "#" + $0 } ?? "")
    }
    let exact = key(target)
    var best: (hit: LazySearchSnapshot.TopHit, rank: (Int, Int, Date))?
    for candidate in snapshot.tabCandidates {
      // (The site first: most open pages aren't of it.)
      guard FavoriteCatalog.normalizedHost(candidate.url?.host()) == site, let hit = snapshot.topHit(forKey: candidate.key),
            let tab = hit.tab, canJump(to: tab),
            FavoriteCatalog.normalizedHost(hit.url.host()) == site, port(hit.url) == targetPort else { continue }
      if let typedPath, !hit.url.path.lowercased().hasPrefix(typedPath) { continue }
      // A search's results only as typed: "google.com/search?q=dogs" isn't the cats results open.
      if LazySearchScoring.isSearchResultsPage(hit.url), !typedSearch || key(hit.url) != exact { continue }
      let rank = (key(hit.url) == exact ? 1 : 0, tab.workspaceID == model.destinationWorkspaceID ? 1 : 0, tab.lastAccessed ?? .distantPast)
      if best.map({ rank > $0.rank }) ?? true { best = (hit, rank) }
    }
    return best.map { topHitOption($0.hit, section: "Jump") }
  }

  /// An open page a top row may jump to: not the page in front or the one the bar edits (⏎ would leave you where you
  /// are), one closing, one in an archived workspace or in none (it would open as a copy here). A private page only for
  /// a bar opening into private browsing: elsewhere it isn't offered at all.
  private func canJump(to tab: TabSummary) -> Bool {
    guard tab.id != snapshot.primaryTabID, tab.id != snapshot.secondaryTabID, tab.id != model.targetTabID,
          tab.timeDeleted == nil, !tab.isPendingDeletion, !snapshot.pendingTabIDs.contains(tab.id), !model.opensHere(tab),
          let workspace = tab.workspaceID.flatMap({ snapshot.workspaceByID[$0] }), workspace.archivedAt == nil else { return false }
    return !(tab.isPrivate || workspace.isPrivate) || model.opensIntoPrivate
  }

  /// The open page whose title is what's typed, whole ("page two" → the tour's Page two): the first top row, above Go
  /// to and Search, so ⏎ goes to it and the engine's completion ("page two publishing") never takes ⏎ from it. A title
  /// only starting alike stays with the pages. The title as it reads, in any case ("X", "🎈🎉", "STRASSE" for "Straße"),
  /// among every open page ⏎ may jump to, before the pages' own one-row-per-title and count limits (one in front, or
  /// closing, with that title hides no other). Of several so titled, this workspace's, then the one used last. Not for
  /// an address or a folder typed: Go to stays first, whatever a page's title says ("https://example.com/docs" on
  /// another site).
  private func openPageNamed() -> LazySearchOption? {
    guard !addressText.isEmpty, !URL.isWebsite(addressText), !URL.isLocalPath(addressText) else { return nil }
    func named(_ title: String) -> Bool {
      title.trimmingCharacters(in: .whitespacesAndNewlines).compare(addressText, options: .caseInsensitive) == .orderedSame
    }
    var best: (hit: LazySearchSnapshot.TopHit, rank: (Int, Date))?
    for candidate in snapshot.tabCandidates where named(candidate.title) {
      guard let hit = snapshot.topHit(forKey: candidate.key), let tab = hit.tab, named(hit.title), canJump(to: tab) else { continue }
      let rank = (tab.workspaceID == model.destinationWorkspaceID ? 1 : 0, tab.lastAccessed ?? .distantPast)
      if best.map({ rank > $0.rank }) ?? true { best = (hit, rank) }
    }
    return best.map { topHitOption($0.hit, section: "Jump") }
  }

  private var searchEngineIcon: IconSpec {
    if case .custom = snapshot.searchEngine { return .symbol("magnifyingglass") }
    return snapshot.searchEngine.icon
  }

  private func searchSection() -> LazySearchSection {
    let engine = snapshot.searchEngine
    let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var options = [LazySearchOption(
      id: "Search|query", action: .search(query: query), title: query.isEmpty ? "Start typing" : query,
      subtitle: "– on \(engine.name)", icon: searchEngineIcon, disabled: query.isEmpty)]
    // No extension omnibox in private browsing: the extension would get what's typed.
    if model.omniboxExtension == nil, !model.isPrivate {
      for ext in snapshot.extensions where ext.omniboxKeyword != nil {
        options.append(LazySearchOption(
          id: "Search|omnibox:\(ext.id)", action: .optionFilter(.omnibox(extensionID: ext.id, name: ext.name)), title: query,
          subtitle: "– on \(ext.name)", icon: ext.iconURL.map { .image($0, fallback: "magnifyingglass") } ?? .symbol("magnifyingglass")))
      }
    }
    return section("Search", options)
  }

  /// Up to `LazySearchModel.searchSuggestionLimit` search-engine suggestions for the typed query, skipping blanks,
  /// duplicates, the exact query itself, and any site already shown as Go to.
  private func searchSuggestionOptions(excluding goTo: String?) -> [LazySearchOption] {
    let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty, !model.isPrivate, model.omniboxExtension == nil, model.siteSearch == nil,
          model.filterValue == nil, !URL.isLocalPath(addressText) else { return [] }
    let icon = searchEngineIcon
    var seen: Set<String> = [query.lowercased()]
    if let goTo { seen.insert(goTo.lowercased()) }
    var out: [LazySearchOption] = []
    for raw in model.searchSuggestions {
      let suggestion = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      let key = suggestion.lowercased()
      guard !suggestion.isEmpty, seen.insert(key).inserted else { continue }
      out.append(LazySearchOption(
        id: "Search|suggestion:\(key)", action: .search(query: suggestion), title: suggestion,
        icon: icon, isSearchSuggestion: true))
      if out.count >= LazySearchModel.searchSuggestionLimit { break }
    }
    return out
  }

  private func omniboxSection() -> LazySearchSection? {
    guard let ext = model.omniboxExtension else { return nil }
    let icon: IconSpec = ext.iconURL.map { .image($0, fallback: "magnifyingglass") } ?? .symbol("magnifyingglass")
    let result = model.omniboxResult
    var options: [LazySearchOption] = result.suggestions.enumerated().map { index, suggestion in
      var title = suggestion.content
      var subtitle: String?
      if ext.name == "Bookface" {
        let components = suggestion.description.strip(prefix: "(").split(separator: ")", maxSplits: 1)
        if components.count == 2 {
          title = String(components[1]).trimmingCharacters(in: .whitespaces)
          subtitle = "– " + String(components[0])
        }
      }
      return LazySearchOption(id: "\(ext.name)|\(index)", action: .omnibox(extensionID: ext.id, name: ext.name, text: suggestion.content),
                              title: title, subtitle: subtitle, icon: icon)
    }
    if let description = result.defaultDescription {
      options.insert(LazySearchOption(id: "\(ext.name)|default", action: .omnibox(extensionID: ext.id, name: ext.name, text: text),
                                      title: description, icon: icon), at: 0)
    }
    if options.count > 4, !model.showAllOmniboxResults {
      options = Array(options.prefix(4))
      options.append(LazySearchOption(id: "\(ext.name)|showAll", action: .optionFilter(.omnibox(extensionID: ext.id, name: ext.name)),
                                      title: "Show all results", icon: .symbol("ellipsis"), style: .command))
    }
    return section(ext.name, options)
  }

  // MARK: Pages

  private func topHitOption(_ hit: LazySearchSnapshot.TopHit, section: String) -> LazySearchOption {
    var subtitle = ""
    var subtitleIcon: IconSpec?
    let tab = hit.tab
    let pending = tab.map { $0.isPendingDeletion || snapshot.pendingTabIDs.contains($0.id) } ?? false
    if let tab {
      if let timeDeleted = tab.timeDeleted {
        subtitle = "– done \(RelativeTime.full(timeDeleted, now: model.env.now())) "
      } else if let workspace = tab.workspaceID.flatMap({ snapshot.workspaceByID[$0] }) {
        if workspace.id == snapshot.currentWorkspaceID {
          subtitle = "– already open here"
        } else {
          // The workspace's name only: its emoji after the text would be one more icon style in the row.
          subtitle = "– already open in \(workspace.title)"
        }
      }
      if tab.isPlayingAudio { subtitleIcon = .symbol(tab.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill") }
    }
    return LazySearchOption(
      id: "\(section)|\(tab.map { "tab:\($0.id.uuidString)" } ?? hit.url.absoluteString)",
      action: .historyItem(url: hit.url, openTabID: tab?.id, pendingDeletion: pending),
      secondaryAction: tab != nil ? .duplicate : nil, title: hit.title, subtitle: subtitle, subtitleIcon: subtitleIcon,
      icon: Self.pageIcon(favicon: tab?.faviconURL ?? hit.entry?.faviconURL, page: hit.url, isPrivate: tab?.isPrivate == true),
      url: hit.url, shelfPath: snapshot.shelfPath(for: hit.url))
  }

  // MARK: Bookmarks (★)

  nonisolated static func placeIcon(_ name: String) -> IconSpec { DewSymbol(rawValue: name).map { .custom($0.rawValue) } ?? .symbol(name) }

  /// A shelf or folder as a row: Enter or Tab steps into it (the mode's chip then names it, "Recipes › Baking").
  private func placeOption(_ place: ShelfPlace, section: String, showsPath: Bool) -> LazySearchOption {
    let count = snapshot.shelfPageCounts[place.id] ?? 0
    var option = LazySearchOption(
      id: "\(section)|place:\(place.id)", action: .enterMode(.filter(.bookmarks(scopeID: place.id, path: place.path))),
      title: showsPath ? place.path : place.name, subtitle: "– \(count) \("page".pluralize(count: count))", icon: Self.placeIcon(place.icon))
    option.verb = "Open"
    return option
  }

  /// ★ Bookmarks, everywhere or inside one shelf or folder (`scopeID`): its shelves or folders first (Enter or Tab steps
  /// into one, ⌫ on an empty field steps back out), then its pages in the cards' order under their path. Typed words
  /// narrow both: a place by its own name (any depth under the scope, with its path), a page by its title or site. A
  /// page's ✕ takes it off Shelves (Undo in the toast). At most `bookmarkLimit` page rows.
  private func bookmarkSections(scopeID: String?) -> [LazySearchSection] {
    let terms = LazySearchRanking.topHitTerms(text)
    var sections: [LazySearchSection] = []
    // Places: the scope's own children while nothing is typed; any place under it named by what's typed.
    let under = snapshot.shelfPlaces(under: scopeID)
    let places = terms.isEmpty
      ? under.filter { $0.parentID == scopeID || (scopeID == nil && $0.isShelf) }
      : under.filter { SearchTokens($0.name.lowercased()).matches(terms) }
    let shown = places.filter { (snapshot.shelfPageCounts[$0.id] ?? 0) > 0 || $0.isShelf && $0.id != ShelfItem.unsortedID }
    // Each row says its kind on its right, as an app's places do ("Channel"): "Shelf", "Folder".
    let listed = Array(shown.prefix(terms.isEmpty ? 40 : 6))
    for (kind, isShelf) in [("Shelf", true), ("Folder", false)] {
      let rows = listed.filter { $0.isShelf == isShelf }.map { placeOption($0, section: kind, showsPath: !terms.isEmpty) }
      if !rows.isEmpty { sections.append(section(kind, rows)) }
    }
    // Pages, one section per path (a section's id is its title: places sharing a path share one). A
    // path that reads like a place section ("Shelf", "Folder": a shelf named so) gets an invisible mark, so the two never
    // share an id.
    var sectionIndex: [String: Int] = [:]
    var rows = 0
    for (index, shelved) in snapshot.shelvedPages.enumerated() {
      guard rows < Self.bookmarkLimit else { break }
      if let scopeID, !shelved.placeIDs.contains(scopeID) { continue }
      if !terms.isEmpty {
        let tokens = snapshot.shelvedPageTokens[index]
        guard tokens.title.matches(terms) || tokens.host.matches(terms) else { continue }
      }
      if model.removedShelfItemIDs.contains(shelved.page.id) { continue }
      let title = ["Shelf", "Folder"].contains(shelved.pathText) ? shelved.pathText + "\u{200B}" : shelved.pathText
      let option = shelvedPageOption(index, section: title)
      if let at = sectionIndex[title] { sections[at].options.append(option) } else {
        sectionIndex[title] = sections.count
        sections.append(section(title, [option]))
      }
      rows += 1
    }
    if sections.isEmpty {
      sections.append(section("", [LazySearchOption(
        id: "Bookmarks|none", action: terms.isEmpty ? .command(.showShelves) : .search(query: text), title: terms.isEmpty ? "Nothing saved here yet" : text,
        subtitle: terms.isEmpty ? ShortcutSentences.bookmarksEmpty(keys: model.env.shortcuts.saveGlyphs) : "– on \(snapshot.searchEngine.name)",
        icon: .symbol(terms.isEmpty ? "star" : "magnifyingglass"))]))
    }
    return sections
  }

  static let bookmarkLimit = 100

  private func shelvedPageOption(_ index: Int, section: String) -> LazySearchOption {
    let shelved = snapshot.shelvedPages[index]
    let url = shelved.page.url!
    let tabID = snapshot.openTabByKey[ShelfItem.addressKey(url)]
    let tab = tabID.flatMap { snapshot.tabByID[$0] }
    var subtitle: String?
    if let tab, let workspace = tab.workspaceID.flatMap({ snapshot.workspaceByID[$0] }) {
      subtitle = workspace.id == snapshot.currentWorkspaceID ? "– already open here" : "– already open in \(workspace.title)"
    } else if shelved.isUnsorted {
      subtitle = "– kept \(RelativeTime.full(shelved.page.addedAt, now: model.env.now()))"
    }
    var option = LazySearchOption(
      id: "\(section)|shelf:\(shelved.page.id)", action: .historyItem(url: url, openTabID: tabID, pendingDeletion: false),
      secondaryAction: tabID != nil ? .duplicate : nil, title: shelved.page.displayTitle, subtitle: subtitle,
      icon: Self.pageIcon(favicon: tab?.faviconURL, page: url, isPrivate: tab?.isPrivate == true), url: url)
    option.shelfItemID = shelved.page.id
    return option
  }

  // MARK: Rows

  /// A page's icon, else the Dew mark (`DewMark.symbol`). A private page's is its own favicon (from this Mac
  /// only) or the mark: its site isn't sent to Google's favicon service.
  nonisolated static func pageIcon(favicon: URL?, page: URL?, isPrivate: Bool = false) -> IconSpec {
    let mark = DewMark.symbol
    if let favicon { return .image(favicon, fallback: mark) }
    if !isPrivate, let page, page.host != nil { return .favicon(page: page, fallback: mark) }
    return .symbol(mark)
  }

  /// Folders whose name has every typed word (only while typing), the current workspace's first; at most 3.
  private func matchingFolders() -> [FolderSummary] {
    let terms = text.lowercased().split(separator: " ", omittingEmptySubsequences: true)
    guard !terms.isEmpty else { return [] }
    let matching = snapshot.folders.filter { folder in
      let name = folder.name.lowercased()
      return terms.allSatisfy { name.contains($0) }
    }
    let here = matching.filter { $0.workspaceID == snapshot.currentWorkspaceID }
    return Array((here + matching.filter { $0.workspaceID != snapshot.currentWorkspaceID }).prefix(3))
  }

  private func folderOption(_ folder: FolderSummary, section: String) -> LazySearchOption {
    let pages = "\(folder.pageCount) page".pluralize(count: folder.pageCount)
    let place = folder.workspaceID == snapshot.currentWorkspaceID ? "" : snapshot.workspaceByID[folder.workspaceID].map { " in \($0.title)" } ?? ""
    return LazySearchOption(
      id: "\(section)|folder:\(folder.id.uuidString)", action: .folder(folder.id), title: folder.name,
      subtitle: "– \(pages)\(place)", icon: .symbol(folder.icon ?? "folder"))
  }

  private func workspaceOption(_ workspace: WorkspaceSummary, section: String) -> LazySearchOption {
    let count = workspace.tabCount
    return LazySearchOption(
      id: "\(section)|ws:\(workspace.id.uuidString)", action: .workspace(workspace.id), title: workspace.title,
      subtitle: "– \(count > 0 ? "\(count) open" : "Zero") page".pluralize(count: count), icon: workspace.iconSpec)
  }

  /// ⌥⌘N's bar only (the main window shows the favorites' tiles): up to 3 of the current workspace's favorites matching
  /// what's typed, by name or site.
  private func matchingFavorites() -> [TabSummary] {
    let query = text.lowercased().trimmingCharacters(in: .whitespaces)
    guard model.opensInMiniWindow, !query.isEmpty else { return [] }
    return Array(snapshot.favorites.filter { favorite in
      favorite.rowTitle.lowercased().contains(query) || (favorite.url?.host()?.lowercased().contains(query) ?? false)
    }.prefix(3))
  }

  private func favoriteOption(_ favorite: TabSummary) -> LazySearchOption {
    LazySearchOption(
      id: "Favorites|applet:\(favorite.id.uuidString)", action: .favorite(favorite.id), title: favorite.rowTitle, subtitle: "– Favorite",
      icon: Self.pageIcon(favicon: favorite.faviconURL, page: favorite.url, isPrivate: favorite.isPrivate), url: favorite.url)
  }

  private func activeMediaSection(excluding shown: Set<UUID> = [], withMute: Bool = true) -> LazySearchSection? {
    let visibleIDs = Set(snapshot.visibleWorkspaces.map(\.id))
    let playing = snapshot.tabs.filter { $0.isPlayingAudio && ($0.workspaceID.map(visibleIDs.contains) ?? false) && !shown.contains($0.id) }
    guard !playing.isEmpty,
          let mute = snapshot.commands.first(where: { $0.row.title == "Mute all pages currently playing audio" }) else { return nil }
    var options = playing.map { tab in
      LazySearchOption(
        id: "Playing|tab:\(tab.id.uuidString)", action: .tab(id: tab.id, pendingDeletion: tab.isPendingDeletion), secondaryAction: .duplicate,
        title: tab.rowTitle, subtitle: tab.isAudioMuted ? "– muted" : "– currently playing",
        subtitleIcon: .symbol(tab.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"),
        icon: Self.pageIcon(favicon: tab.faviconURL, page: tab.url, isPrivate: tab.isPrivate), url: tab.url)
    }
    if withMute, playing.contains(where: { !$0.isAudioMuted }) { options.append(commandOption(mute, section: "Playing")) }
    return section("Playing", options)
  }

  private func recentPageOption(_ tab: TabSummary, section: String = "Recent Pages") -> LazySearchOption {
    let now = model.env.now()
    let subtitle: String
    let subtitleIcon: IconSpec? = nil
    let pending = tab.isPendingDeletion || snapshot.pendingTabIDs.contains(tab.id)
    if let timeDeleted = tab.timeDeleted {
      subtitle = "– done \(RelativeTime.full(timeDeleted, now: now)) "
    } else {
      var workspacePart = ""
      if !pending {
        let workspace = tab.workspaceID.flatMap { snapshot.workspaceByID[$0] }
        workspacePart = "in \(workspace?.title ?? "")"
      }
      subtitle = "– \(tab.lastAccessed.map { RelativeTime.full($0, now: now) } ?? "recently") \(workspacePart)"
    }
    return LazySearchOption(
      id: "\(section)|tab:\(tab.id.uuidString)", action: .tab(id: tab.id, pendingDeletion: pending), secondaryAction: .duplicate,
      title: tab.rowTitle, subtitle: subtitle, subtitleIcon: subtitleIcon,
      icon: Self.pageIcon(favicon: tab.faviconURL, page: tab.url, isPrivate: tab.isPrivate),
      url: tab.url)
  }

  private func commandOption(_ command: LazySearchSnapshot.CommandRowSnapshot, section: String) -> LazySearchOption {
    let row = command.row
    // "Lock page – <the page's whole title>": the page is the one in front, its title a long gray line that says
    // nothing. The command alone.
    let pageTitles = [snapshot.primaryTabID, snapshot.secondaryTabID].compactMap { snapshot.frontTab($0)?.title }
    // (Some commands shorten the title, "… workflows / X": the start is what's compared.)
    let repeatsPage = row.subtitle.map { subtitle in
      let start = subtitle.trimmingCharacters(in: CharacterSet(charactersIn: "–- ")).prefix(24)
      return start.count >= 8 && pageTitles.contains { $0.hasPrefix(start) }
    } ?? false
    // Dew Agent's own commands carry its icon, as the Ask Dew row does: the Dew mark means Dew Agent does it.
    // (Ask Dew, Reword and Summarize all carry it, in Dew Agent's purple.) The person's own icon for it stays as they
    // chose it (`CommandRow.iconChosen`).
    let dewAgent = !row.iconChosen && (Self.dewAgentCommands.contains(command.id) || row.icon == .custom(DewMark.symbol))
    return LazySearchOption(
      id: "\(section)|cmd:\(command.id.rawValue)", action: .command(command.id), title: row.title,
      subtitle: repeatsPage ? nil : row.subtitle, subtitleIcon: repeatsPage ? nil : row.subtitleIcon,
      icon: dewAgent ? .custom(DewMark.symbol) : row.icon, iconTint: dewAgent ? .dewAgent : nil, disabled: row.disabled, keycaps: command.keycaps.isEmpty ? nil : command.keycaps,
      style: .command, newFeature: row.newFeature, shiftOption: row.shiftOption, category: row.category, priority: row.priority,
      rightText: row.rightText)
  }

  /// "Ask Dew", with the page it'd go with: ⏎ asks Dew what's typed. Always the row after the web's (and a page to
  /// jump to), never first.
  private func askDewOption() -> LazySearchOption {
    LazySearchOption(id: "Dew Agent|ask", action: .askDew, title: "Ask Dew", subtitle: model.askDewSubtitle,
                     icon: .custom(DewMark.symbol), iconTint: .dewAgent)
  }

  /// A setting and its value now; its verb says what ⏎ does. When the text isn't what the person typed (another agent's,
  /// or what the bar opened with), the row only opens Settings there: a setting is the person's to change.
  private func settingOption(_ row: LazySearchSettings.Row) -> LazySearchOption {
    let mayChange = !model.textNotTypedByPerson
    return LazySearchOption(id: "Settings|\(row.key)", action: .setting(key: row.key, value: mayChange ? row.target : nil,
                                                                     verb: mayChange ? row.verb : "Open"), title: row.title,
                     subtitle: "– \(row.shown)", icon: .symbol(row.key == "theme" ? "circle.lefthalf.filled" : "slider.horizontal.3"))
  }

  static let dewAgentCommands: Set<CommandID> = [.summarizeMainPage, .summarizeSidePage]

  // MARK: - Filters

  /// First rows of the empty Command Line (⌘K), in this order.
  static let pinnedPaletteCommands: [CommandID] = [.toggleCheatSheet, .openFeedbackForm]

  private func paletteSections(_ filter: LazySearchFilter) -> [LazySearchSection] {
    let lowercased = text.lowercased()
    let terms = lowercased.split(omittingEmptySubsequences: true, whereSeparator: SearchTokens.isSeparator)
    var matched = lowercased.isEmpty ? snapshot.commands : snapshot.commands.filter { $0.tokens.matches(terms) }
    if case .commandCategory(let category) = filter { matched = matched.filter { $0.row.category == category } }
    if openInSide { matched = matched.filter(\.row.shiftOption) }

    var sections: [LazySearchSection] = []
    if filter == .command, lowercased.isEmpty, !openInSide {
      // The cheat sheet and feedback commands: the Command Line (the top bar's ⌘) opens on them.
      let pinned = Self.pinnedPaletteCommands.compactMap { id in snapshot.commands.first { $0.id == id } }
      if !pinned.isEmpty { sections.append(section("Suggested", pinned.map { commandOption($0, section: "Suggested") })) }
    }
    if filter == .command {
      let newFeatures = snapshot.commands.filter { $0.row.newFeature && (lowercased.isEmpty || $0.titleTokens.matches(terms)) }
      if !newFeatures.isEmpty {
        sections.append(section("New Features", newFeatures.filter { !openInSide || $0.row.shiftOption }
          .map { commandOption($0, section: "New Features") }))
      }
    }
    for category in CommandCategory.allCases {
      let title = category.sectionTitle
      let commands = matched.filter { $0.row.category == category }
      if model.expandedCategories.contains(category) || filter == .commandCategory(category) {
        sections.append(section(title, commands.map { commandOption($0, section: title) }))
      } else if !commands.isEmpty {
        var options = commands.prefix(commands.count < 5 ? commands.count : 4).map { commandOption($0, section: title) }
        if commands.count >= 5 {
          options.append(LazySearchOption(id: "\(title)|showMore", action: .optionFilter(.commandCategory(category)), title: "Show more",
                                          icon: .symbol("ellipsis"), style: .command, category: category))
        }
        sections.append(section(title, options))
      }
    }
    return sections
  }

  private func newDocsSections() -> [LazySearchSection] {
    let lowercased = text.lowercased()
    let terms = lowercased.split(separator: " ", omittingEmptySubsequences: true)
    let matched = snapshot.commands.filter {
      $0.row.category == .webAppActions && (lowercased.isEmpty || $0.tokens.matches(terms)) && $0.row.shiftOption == openInSide
    }
    var byCategory: [QuickCreateCommand.Category: [LazySearchSnapshot.CommandRowSnapshot]] = [:]
    for command in matched {
      let category = QuickCreateCommand.allCases.first { $0.commandTitle == command.row.title }?.category ?? .dew
      byCategory[category, default: []].append(command)
    }
    return QuickCreateCommand.Category.allCases.compactMap { category in
      guard let commands = byCategory[category], !commands.isEmpty else { return nil }
      return section(category.title, commands.map { commandOption($0, section: category.title) })
    }
  }

  private func historySections() -> [LazySearchSection] {
    let (groups, allFound, folded) = LazySearchRanking.groupHistoryVisits(model.visitInputList, matching: text, max: model.maxHistoryOptions)
    model.setHistoryAllFound(allFound)
    let visits = model.visitList
    model.setFoldedHistoryURLs(Dictionary(folded.map { (visits[$0.key].url, $0.value) }, uniquingKeysWith: +))
    var sections = groups.map { day, inputs in
      let title = RelativeTime.historyDay(day)
      return section(title, inputs.map { input in
        let visit = visits[input.payload]
        let site = Self.historySite(visit.url)
        return LazySearchOption(
          // By address, not list position: a removed row's neighbors keep their identity and glide up.
          id: "\(title)|\(visit.url.absoluteString)", action: .historyVisit(url: visit.url), title: visit.title.isEmpty ? site : visit.title,
          subtitle: site, icon: Self.pageIcon(favicon: visit.faviconURL, page: visit.url), url: visit.url,
          style: .history, rightText: RelativeTime.historyTime(visit.visitDate))
      })
    }
    guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return sections }
    if model.keepsPageText {
      // Hindsight: pages whose words match, under the ones found by title or address (once each).
      let shown = Set(groups.flatMap { $0.1.map { visits[$0.payload].url } })
      let rows = model.keptHits.filter { !shown.contains($0.url) && !model.removedPageURLs.contains($0.url) }.map { hit in
        let site = Self.historySite(hit.url)
        return LazySearchOption(id: LazySearchModel.keptRowIDPrefix + hit.url.absoluteString, action: .historyVisit(url: hit.url), title: hit.title.isEmpty ? site : hit.title,
                                subtitle: hit.snippet.isEmpty ? site : hit.snippet, icon: Self.pageIcon(favicon: nil, page: hit.url),
                                url: hit.url, style: .history, rightText: RelativeTime.full(hit.capturedAt), fromHindsight: true)
      }
      if !rows.isEmpty { sections.append(section(LazySearchModel.keptSectionTitle, rows)) }
    } else if groups.isEmpty, model.hasHindsight {
      sections.append(section("", [LazySearchOption(
        id: "hindsight|setUp", action: .setUpHindsight, title: "Search page text",
        subtitle: "Hindsight finds pages you've read by what they said. Turn it on in Settings.", icon: .symbol("text.magnifyingglass"))]))
    }
    return sections
  }


  /// "From pages you read": what Hindsight kept whose words match, under Top Hits, a page Top Hits lists left out.
  /// Pages with every word come first, then pages with some.
  private func readSection(shown: Set<URL>) -> LazySearchSection? {
    guard model.filterValue == nil, model.keepsPageText, model.keptSearchLimit != nil else { return nil }
    // A page removed with ⌥⌘⌫ (or ⌘⌫) or its ✕ leaves here too: Hindsight still has its words, and the row stayed (the key
    // was taken and nothing left).
    let rows = model.keptHits.filter { !shown.contains($0.url) && !model.removedPageURLs.contains($0.url) }
      .prefix(LazySearchModel.readLimit).map { hit in
      let site = Self.historySite(hit.url)
      return LazySearchOption(
        id: "\(LazySearchModel.readSectionTitle)|\(hit.url.absoluteString)", action: .historyVisit(url: hit.url),
        title: hit.title.isEmpty ? site : hit.title, subtitle: site, icon: Self.pageIcon(favicon: nil, page: hit.url, isPrivate: model.isPrivate),
        url: hit.url, style: .passage, rightText: RelativeTime.full(hit.capturedAt, now: model.env.now()), passage: hit.snippet,
        fromHindsight: true)
    }
    return rows.isEmpty ? nil : section(LazySearchModel.readSectionTitle, Array(rows))
  }

  /// The site after a History row's title: the host without "www." (a file's name for a file).
  static func historySite(_ url: URL) -> String {
    guard let host = url.host(), !host.isEmpty else { return url.isFileURL ? url.lastPathComponent : url.absoluteString }
    return host.strip(prefix: "www.")
  }

  private func rewordSections() -> [LazySearchSection] {
    let secondary = openInSide
    let tab = secondary ? snapshot.secondaryTabID.flatMap { snapshot.tabByID[$0] } : snapshot.primaryTabID.flatMap { snapshot.tabByID[$0] }
    let tabTitle = tab.map { $0.overriddenTitle ?? $0.title }
    func row(_ section: String, _ prompt: String, title: String? = nil, subtitle: String? = nil, icon: IconSpec? = nil) -> LazySearchOption {
      LazySearchOption(
        id: "\(section)|\(title ?? "prompt")", action: .reword(prompt: prompt, inSide: secondary), title: title ?? "Reword this webpage: \(prompt)",
        subtitle: subtitle, icon: icon ?? .custom(DewMark.symbol), iconTint: .dewAgent, disabled: prompt.isEmpty, newFeature: true)
    }
    return [
      section("Reword", [
        row("Reword", text, title: text.isEmpty ? "Start typing" : nil,
            subtitle: text.isEmpty ? nil : "– this will edit the content of \(tabTitle ?? "this webpage")"),
        row("Reword", "shorter and simpler", title: "Make it simpler", icon: .symbol("👌")),
      ]),
      section("Translate", [
        row("Translate", "in English", title: "Translate this page to English", icon: .symbol("🇬🇧")),
        row("Translate", "in French", title: "Translate this page to French", icon: .symbol("🇫🇷")),
        row("Translate", "in Spanish", title: "Translate this page to Spanish", icon: .symbol("🇪🇸")),
        row("Translate", "in Hindi", title: "Translate this page to Hindi", icon: .symbol("🇮🇳")),
      ]),
    ]
  }
}
