import Foundation

/// What the app preview on the sign-in and setup card shows (the app's window, rebuilt at its real sizes and scaled to
/// fit): the example profile (the sign-in's), or the user's own library once an import landed or they started fresh, and
/// what a setup step marks on it (rings and badges, a toast, Lazy Search or macOS's prompt over the page, the look's tint).
public struct SetupPreviewSpec: Equatable, Sendable {
  /// An icon in the preview.
  public enum Icon: Hashable, Sendable {
    /// One of the app's bundled favicons (`signin-fav-<name>` in the asset catalog).
    case asset(String)
    /// A page's icon: the app's favicon cache for its favicon URL, else Google's service for the site.
    case site(page: URL?, favicon: URL?)
    /// Dew's own (the new page).
    case dew
  }

  /// A row of the workspace's pages.
  public indirect enum Item: Hashable, Sendable {
    case page(icon: Icon, title: String, pinned: Bool = false, selected: Bool = false, child: Bool = false)
    case folder(icon: String?, name: String, pages: [Item])
    case newPage
  }

  /// The page area: a site's picture (the example's, a render at this size), Dew's new page, or Browse in peace's
  /// made-up article with its spam ad (drawn, nothing loaded).
  public enum Page: Hashable, Sendable {
    case image(asset: String, icon: Icon, title: String)
    case newPage
    case adDemo
  }

  /// An accent ring around a part of the app a step sets up, with a badge matching its row on the left.
  public enum Highlight: Hashable, Sendable {
    /// `count`: the workspace tiles it holds (not the rail's "+").
    case favorites, workspaces(count: Int), pinned(rows: Int), folder(at: Int, pages: Int)

    /// The row's symbol, on the badge.
    public var badge: String {
      switch self {
      case .favorites: return "star.fill"
      case .workspaces: return "square.stack.3d.up.fill"
      case .pinned: return "dew.pin.fill"
      case .folder: return "folder.fill"
      }
    }

    public var isWorkspaces: Bool { if case .workspaces = self { return true } else { return false } }

    /// Where it is in the app window (`SetupPreviewSpec.windowSize`), with the workspace column.
    public var rect: CGRect { rect(row: false) }

    /// Where it is with the workspace row (`SetupPreviewSpec.workspaceRow`): the sidebar's parts 52 pt to the left and
    /// as much wider (no column), 2 pt lower (the favorites no longer center on a tile), the workspaces' ring round the
    /// title, where the row drops from.
    /// `lineRoom`: what the Pinned section's line takes above it (`SetupPreviewSpec.lineRoom(for:)`).
    public func rect(row: Bool, lineRoom: CGFloat = 0) -> CGRect {
      guard row else { return columnRect }
      if isWorkspaces { return CGRect(x: 4, y: 149.5, width: 307, height: 43) }
      let r = columnRect
      return CGRect(x: r.minX - SetupPreviewSpec.workspaceColumnRoom, y: r.minY + 2 + lineRoom,
                    width: r.width + SetupPreviewSpec.workspaceColumnRoom, height: r.height)
    }

    private var columnRect: CGRect {
      switch self {
      // Its top a little under the toolbar's icons, so its badge clears them.
      case .favorites: return CGRect(x: 58, y: 42, width: 254, height: 99)
      case let .workspaces(count):
        let tiles = CGFloat(max(1, count))
        return CGRect(x: 4, y: 42, width: 48, height: tiles * 38 + (tiles - 1) * 6 + 10)
      // 4 pt clear of the pills and the folder's card on the right, 5 pt short of the page; the folder's ring hugs its card.
      case let .pinned(rows): return CGRect(x: 56, y: 198, width: 255, height: CGFloat(rows) * 40 - 2)
      case let .folder(at, pages): return CGRect(x: 56, y: 206 + CGFloat(at) * 40, width: 255, height: 40 + CGFloat(pages) * 40 + 2)
      }
    }

    /// The badge's center, on its own ring's line: the favorites' on the top edge, the workspaces' hanging from the rail's
    /// foot (in the "+"'s place), the rest on their left edge, level with the ring's middle. With the workspace row the
    /// sidebar reaches the window's edge, so the badges other than the favorites' sit on the ring's right edge instead.
    public var badgeCenter: CGPoint { badgeCenter(row: false) }

    public func badgeCenter(row: Bool, lineRoom: CGFloat = 0) -> CGPoint {
      let rect = rect(row: row, lineRoom: lineRoom)
      switch self {
      case .favorites: return CGPoint(x: rect.midX, y: rect.minY)
      case _ where row: return CGPoint(x: rect.maxX, y: rect.midY)
      case .workspaces: return CGPoint(x: rect.midX, y: rect.maxY + 13)
      default: return CGPoint(x: rect.minX - 8, y: rect.midY)
      }
    }

    /// The badge's diameter, in the window's points.
    public static let badgeSize: CGFloat = 27
  }

  /// Over the page.
  public enum Overlay: Hashable, Sendable {
    /// macOS's "change your default web browser" prompt, naming the current default (Default browser).
    case defaultBrowserAlert(current: String)
    /// macOS's real prompt is up (Default browser): the preview dims and blurs under "Answer macOS's prompt", rather
    /// than leaving a bare window, which is confusing.
    case macOSAsking
    /// The Mac's Dock along the window's foot, Dew's icon in it as picked (`AppIconController.Choice` raw value; Pick
    /// your icon).
    case dock(icon: String)
  }

  /// The app window the preview draws, in points, before it's scaled to fit.
  public static let windowSize = CGSize(width: 880, height: 860)

  /// Six favorite places; nil: an empty place.
  public var favorites: [Icon?]
  /// The workspaces' column, top to bottom (an emoji or an SF Symbol), the first one lit.
  public var workspaces: [String]
  /// The current workspace's title and icon.
  public var title: String
  public var titleIcon: String?
  public var items: [Item]
  public var page: Page
  public var highlights: [Highlight] = []
  /// Each ring gets its badge.
  public var badges = false
  /// The rings and badges in green (it landed), keeping their symbols.
  public var checkBadges = false
  /// Empty favorite places show a "+" in their well (a free spot, waiting for a pick).
  public var dashedEmpty = false
  /// The favorite place an app tile dragged over the preview lands in (Pick your apps): its app drawn there faded, the
  /// picks after it moved along to make room (`SetupPickDrop`). Nil: no drag over a place that takes it.
  public var dropSlot: Int?
  /// The sidebar with the workspace row (Classic sidebar off, as a new account's app is): no workspace column, the
  /// workspace's icon and name as its title, All workspaces and "+" in the sidebar's foot, and the Pinned section as
  /// the list has it: its pages without a lock, then its line (`WorkspaceActionsRow`). The sign-in's too.
  public var workspaceRow = false
  /// The sidebar on the window's right (`SidebarPlacement.right`, Settings › Appearance's Right tile): the page on the
  /// left, the sidebar's parts on the right with the workspace column on the outer edge, the stoplights still top left
  /// (over the page's bar, as the app's top bar has them alone there).
  public var sidebarOnRight = false
  /// The sidebar as one strip of pills across the window (`SidebarPlacement.top`, `.bottom`: Settings › Appearance's Top
  /// and Bottom tiles): the page card the window's width, the strip across its top (the stoplights at its start) or its
  /// bottom (the stoplights then stay top left, over the page's bar, as the app's title row has them). No column, foot,
  /// list rows or rings. Nil: the column (`sidebarOnRight` says which side).
  public var strip: StripEdge?
  public enum StripEdge: Hashable, Sendable {
    case top, bottom
    /// The app's placement it stands for.
    public var placement: SidebarPlacement { self == .top ? .top : .bottom }
  }

  /// The window a strip draws, in points: wider than the column's (`windowSize`), so the pills have about the room a
  /// real window gives them (the app's own even widths, `SidebarStripItems.pillWidths`, at 880 made them icons), and the
  /// shape of Settings' tiles (130 × 69), so the whole window shows in one, the bottom strip too.
  public static let stripWindowSize = CGSize(width: 1280, height: 1280 * 69 / 130)
  /// The window drawn: `windowSize`, or `stripWindowSize` with the strip.
  public var shownWindowSize: CGSize { strip == nil ? Self.windowSize : Self.stripWindowSize }
  /// The workspace column's room in the sidebar (its tiles' pitch and the 8 pt after it), which the row gives the pages.
  public static let workspaceColumnRoom: CGFloat = 52
  /// The Pinned section's line in the list (`WorkspaceActionsRow.height`) and the room above and below it
  /// (`TabListRowMetrics.actionsRoomBelow`).
  public static let pinLineHeight: CGFloat = 22
  public static let pinLineRoomAround: CGFloat = 6

  /// With the workspace row: where the Pinned section's line goes in `items` (right before New Page, under the pinned
  /// pages), when there's anything else to be under it.
  public var pinLineIndex: Int? {
    guard workspaceRow, let index = items.firstIndex(of: .newPage),
          items.contains(where: { if case .newPage = $0 { return false } else { return true } }) else { return nil }
    return index
  }

  /// Whether pages are pinned above the line.
  public var pinsAboveLine: Bool { (pinLineIndex ?? 0) > 0 }

  /// The room the line takes in the list (at rest, "Drop here to lock" is revealed only on hover or drag).
  public var pinLineRoom: CGFloat {
    guard pinLineIndex != nil else { return 0 }
    return Self.pinLineHeight + 2 * Self.pinLineRoomAround
  }

  /// What the line moves a marked part down by: a folder under it, its room; the rest are above it or not in the list.
  public func lineRoom(for highlight: Highlight) -> CGFloat {
    guard case .folder(let at, _) = highlight, let line = pinLineIndex, at > line else { return 0 }
    return pinLineRoom
  }
  /// A white veil over the new page in light (0…1), so the step's ring reads first.
  public var pageVeil: Double = 0
  public var overlay: Overlay?
  /// The selected page's pill and the lit workspace (taken from the page), light and dark; nil: the example's rose.
  public var accent: SetupPreviewColor?
  public var accentDark: SetupPreviewColor?
  /// Magic: the window's glass takes the page's color.
  public var frameTint: SetupPreviewColor?
  /// Custom: the window's frame is the theme's (its gradient and grain), and the new page its backdrop.
  public var customTheme: CustomTheme?
  /// A glass note over the top of the page ("Imported from Arc").
  public var toast: String?
  /// The part of the window the preview fills its frame with, larger (Pick your apps: the favorites); nil: the whole window.
  /// The frame keeps its place and size.
  public var focus: CGRect?

  /// Pick your apps' `focus`: the sidebar's top, the favorites across most of it, with the stoplights over them and the
  /// workspace's title and first pages under them, the page's left edge beside them; the window's proportions, so it fills
  /// the frame.
  public static let favoritesFocus = CGRect(x: 0, y: 0, width: 372, height: 372 * windowSize.height / windowSize.width)

  /// The ad blocker is on: the article's spam ad is gone (`Page.adDemo`).
  public var adBlocked = false
  /// The blocker was the person's before the page (an import brought it): the ad shows already gone, with no pop.
  public var adBlockedAlready = false
  /// The New Page row's key, as keycaps (Browse in peace: the shortcut mode picked); nil: none shown.
  public var newPageKeys: [String]?

  public init(favorites: [Icon?], workspaces: [String], title: String, titleIcon: String?, items: [Item], page: Page) {
    self.favorites = favorites
    self.workspaces = workspaces
    self.title = title
    self.titleIcon = titleIcon
    self.items = items
    self.page = page
  }

  // MARK: The example profile

  /// The sign-in's example profile: six favorites, three pinned pages, a folder of a trip, a subpage, Airbnb's page. New Page
  /// right under the pinned pages with the Pinned section on, last with Classic sidebar on (as the list shows it).
  @MainActor public static var example: SetupPreviewSpec {
    guard !PinnedSection.isEnabled else { return pinnedSectionExample }
    var spec = pinnedSectionExample
    spec.items.removeAll { $0 == .newPage }
    spec.items.append(.newPage)
    return spec
  }

  private static let pinnedSectionExample = SetupPreviewSpec(
    favorites: ["gmail", "calendar", "slack", "notion", "figma", "spotify"].map { .asset($0) },
    workspaces: ["🏠", "💼", "📚"],
    title: "Home",
    titleIcon: "🏠",
    items: [
      .page(icon: .asset("chatgpt"), title: "ChatGPT", pinned: true),
      .page(icon: .asset("youtube"), title: "YouTube", pinned: true),
      .page(icon: .asset("pinterest"), title: "Pinterest", pinned: true),
      // New Page right under the pinned pages, as in the app (`PinnedSection`).
      .newPage,
      .folder(icon: "✈️", name: "Lisbon trip", pages: [
        .page(icon: .asset("airbnb"), title: "Lisbon · Stays · Airbnb", selected: true),
        .page(icon: .asset("flights"), title: "SFO → LIS · Google Flights"),
        .page(icon: .asset("timeout"), title: "51 best things to do in Lisbon"),
      ]),
      .page(icon: .asset("verge"), title: "The Verge"),
      .page(icon: .asset("nytcooking"), title: "NYT Cooking"),
      .page(icon: .asset("nytcooking"), title: "Pastéis de nata", child: true),
      .page(icon: .asset("unsplash"), title: "Unsplash"),
    ],
    page: .image(asset: "signin-page-airbnb", icon: .asset("airbnb"), title: "Airbnb | Lisbon - Vacation Rentals & Places to Stay"))

  // MARK: The user's library

  /// The user's library as the preview shows it: the current workspace's pages (its folders, pinned pages and subpages),
  /// its favorites, the workspaces' icons, and Dew's new page in the page area.
  /// `excludingFavorites`: favorites left out (Pick your apps' own, shown as picks instead).
  @MainActor
  public static func library(_ library: BrowserLibrary, excludingFavorites excluded: Set<UUID> = []) -> SetupPreviewSpec {
    let current = library.currentWorkspace ?? library.workspaces.first { !$0.isSpecial && $0.archivedTimestamp == nil }
    let shown = library.workspaces.filter { !$0.isSpecial && $0.archivedTimestamp == nil }
    // The current one first (it's the lit tile), then the others in order: at most the column's four.
    let ordered = (current.map { [$0] } ?? []) + shown.filter { $0 !== current }
    let workspaces = ordered.prefix(4).map { workspaceIcon($0) }
    let favorites = library.favorites(for: current).filter { !excluded.contains($0.id) }.prefix(BrowserLibrary.defaultFavoriteLimit)
      .map { Icon?.some(icon(of: $0)) }
    // The Pinned section (pinned pages and pinned folders), New Page, then the rest, as the list shows them
    // (`PinnedSection`).
    var pinned: [Item] = [], rest: [Item] = []
    if let current {
      let primary = current.primaryTab
      for entry in FolderLayout.entries(of: current) {
        var items: [Item] = []
        switch entry {
        case .page(let family):
          items += family.tabs.filter { !$0.isNewPage }.map { page($0, selected: $0 === primary) }
        case .folder(let folder, let sections):
          let pages = sections.flatMap(\.families).flatMap(\.tabs).filter { !$0.isNewPage }.map { page($0, selected: $0 === primary) }
          items.append(.folder(icon: folder.icon, name: folder.name, pages: pages))
        }
        if PinnedSection.holds(entry) { pinned += items } else { rest += items }
      }
    }
    // What fits above the window's bottom edge (the rows start at 198.5 of 860, 40 each; a folder's card adds a little).
    // (With Classic sidebar on, as before the Pinned section: the list's own order, New Page last.)
    let items = PinnedSection.isEnabled ? fitting(pinned + [.newPage] + rest, height: 640) : fitting(pinned + rest, height: 600) + [.newPage]
    return SetupPreviewSpec(favorites: favorites + Array(repeating: nil, count: max(0, BrowserLibrary.defaultFavoriteLimit - favorites.count)),
                            workspaces: workspaces.isEmpty ? ["🏠"] : Array(workspaces),
                            title: current?.displayTitle ?? "Home",
                            titleIcon: current.map { workspaceIcon($0) },
                            items: items,
                            page: .newPage)
  }

  @MainActor
  private static func page(_ tab: BrowserTab, selected: Bool) -> Item {
    .page(icon: icon(of: tab), title: tab.titleForTabRow, pinned: tab.pinned, selected: selected, child: tab.isSubTab)
  }

  @MainActor
  private static func icon(of tab: BrowserTab) -> Icon {
    if BrowserTab.isInternal(tab.url) { return .dew }
    // A page that never loaded (just imported) has no icon of its own yet: a well-known site's bundled one, else the
    // site's from Google's service (the app's favicon cache).
    if tab.faviconURL == nil, let name = bundledFavicon(for: tab.url) { return .asset(name) }
    return .site(page: tab.url, favicon: tab.faviconURL)
  }

  /// The bundled favicon (`signin-fav-<name>`) for a well-known site's address; Google's service gives some of these
  /// only its own "G" (Gmail, Calendar) or nothing (WhatsApp Web).
  public static func bundledFavicon(for url: URL?) -> String? {
    guard var host = url?.host()?.lowercased() else { return nil }
    if host.hasPrefix("www.") { host.removeFirst(4) }
    return bundledFavicons[host]
  }

  static let bundledFavicons: [String: String] = [
    "mail.google.com": "gmail", "calendar.google.com": "calendar", "web.whatsapp.com": "whatsapp", "whatsapp.com": "whatsapp",
    "open.spotify.com": "spotify", "spotify.com": "spotify", "youtube.com": "youtube", "chatgpt.com": "chatgpt",
    "app.slack.com": "slack", "slack.com": "slack", "notion.so": "notion", "notion.com": "notion", "figma.com": "figma",
    "linear.app": "linear", "github.com": "github", "x.com": "x", "twitter.com": "x", "instagram.com": "instagram",
    "theverge.com": "verge", "cooking.nytimes.com": "nytcooking", "airbnb.com": "airbnb", "pinterest.com": "pinterest",
    "discord.com": "discord", "google.com": "google", "perplexity.ai": "perplexity", "unsplash.com": "unsplash",
    "duckduckgo.com": "duckduckgo", "bing.com": "bing",
  ]

  @MainActor
  private static func workspaceIcon(_ workspace: Workspace) -> String {
    switch workspace.workspaceIcon {
    case .symbolOrEmoji(let value): return value
    case .image(_, let fallback), .favicon(_, let fallback): return fallback
    }
  }

  /// The items whose rows fit in `height` points.
  static func fitting(_ items: [Item], height: CGFloat) -> [Item] {
    var used: CGFloat = 0
    var out: [Item] = []
    for item in items {
      switch item {
      case .page, .newPage:
        guard used + 40 <= height else { return out }
        used += 40
        out.append(item)
      case .folder(let icon, let name, let pages):
        guard used + 40 + 6 <= height else { return out }
        let room = Int((height - used - 40 - 6) / 40)
        let kept = Array(pages.prefix(room))
        used += 40 + 6 + CGFloat(kept.count) * 40
        out.append(.folder(icon: icon, name: name, pages: kept))
      }
    }
    return out
  }

  // MARK: What a step marks

  /// Rings (with badges) around where `targets` land in this spec: the workspaces, the favorites, the pinned pages at the
  /// top of the list, the first folder.
  public func highlights(for targets: Set<SetupImportTarget>) -> [Highlight] {
    var out: [Highlight] = []
    if targets.contains(.workspaces) { out.append(.workspaces(count: workspaces.count)) }
    if targets.contains(.favorites) { out.append(.favorites) }
    if targets.contains(.pinnedPages) {
      let pinned = items.prefix { if case .page(_, _, true, _, _) = $0 { return true } else { return false } }.count
      if pinned > 0 { out.append(.pinned(rows: pinned)) }
    }
    if targets.contains(.folders), let index = items.firstIndex(where: { if case .folder = $0 { return true } else { return false } }),
       case .folder(_, _, let pages) = items[index] {
      // Rows above it are pages (a folder above would sit higher): its place in rows.
      out.append(.folder(at: index, pages: pages.count))
    }
    return out
  }

  /// Browse in peace's made-up article on the page (`Page.adDemo`), and its row the selected one in the list, just above
  /// New Page; the other rows stay as on the other steps: the sidebar and the page name the same page. Only the picture:
  /// no tab is made.
  public func showingArticle(title: String, icon: Icon) -> SetupPreviewSpec {
    func deselected(_ item: Item) -> Item {
      switch item {
      case let .page(icon, title, pinned, _, child): return .page(icon: icon, title: title, pinned: pinned, selected: false, child: child)
      case let .folder(icon, name, pages): return .folder(icon: icon, name: name, pages: pages.map(deselected))
      case .newPage: return .newPage
      }
    }
    var spec = self
    spec.page = .adDemo
    spec.items = items.map(deselected)
    let article = Item.page(icon: icon, title: title, selected: true)
    spec.items.insert(article, at: spec.items.firstIndex(of: .newPage) ?? 0)
    return spec
  }

  /// The favorites with `picks` filling the empty places after the ones already there (Pick your apps).
  public func withFavorites(adding picks: [Icon]) -> SetupPreviewSpec {
    var spec = self
    let existing = favorites.compactMap { $0 }
    let all = (existing + picks).prefix(BrowserLibrary.defaultFavoriteLimit).map { Icon?.some($0) }
    spec.favorites = all + Array(repeating: nil, count: max(0, BrowserLibrary.defaultFavoriteLimit - all.count))
    return spec
  }
}

/// Pick your apps: an app tile dropped on one of the preview's six favorite places. The places hold the favorites already
/// there (not setup's), then the picks in order, then the free ones. Dropped on a pick's place, the app goes there and
/// the picks from it on move along one; on a free place, it goes after the last pick (the sidebar has no gaps), the
/// first free place. A pick already made moves to where it's dropped. Refused (nil): a place holding a favorite that was
/// there before setup, a place outside the six, or a new pick with no place left.
public enum SetupPickDrop {
  /// The picks with `id` dropped on `slot`, and the place it lands in; `places` is how many places the picks have.
  public static func place(_ id: String, onSlot slot: Int, picks: [String], places: Int,
                           slots: Int = BrowserLibrary.defaultFavoriteLimit) -> (picks: [String], slot: Int)? {
    let existing = max(0, slots - places)
    guard slot >= existing, slot < slots else { return nil }
    var rest = picks.filter { $0 != id }
    guard rest.count < places else { return nil }
    let at = min(slot - existing, rest.count)
    rest.insert(id, at: at)
    return (rest, existing + at)
  }
}

/// Browse in peace's shortcut cards: a new page is Space in Modern (Lazy Search, which opens it) and ⌘T in Classic,
/// each the key that mode's hints show (`ShortcutStore.hintShortcut`).
public enum SetupShortcutExample {
  public static let does = "New page"

  /// The command whose key the card shows in `mode`.
  public static func command(_ mode: ShortcutMappingMode) -> CommandID {
    mode == .modern ? .lazySearch : .newPage
  }

  /// The example's key in `mode`.
  public static func shortcut(_ mode: ShortcutMappingMode) -> Shortcut {
    mode == .modern ? Shortcut(.space) : Shortcut("t", .command)
  }

  /// Its keycaps, as the card shows them.
  public static func keys(_ mode: ShortcutMappingMode) -> [String] {
    mode == .modern ? ["space"] : ["⌘", "T"]
  }
}
