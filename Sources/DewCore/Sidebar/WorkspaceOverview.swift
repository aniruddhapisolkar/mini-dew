import CoreGraphics
import Foundation

/// The Workspaces sheet (`Modal.workspaceOverview`), a workspace viewer that pages can be dragged between: every open
/// workspace as a card with its pages, to find a page, jump to it, or drag it onto another workspace. This is what a
/// card lists, what a search leaves of it, and where a dragged page may go; the sheet draws it
/// (`WorkspaceOverviewModalView`).
///
/// A card lists its workspace as the sidebar does (Main with its folders and dividers, then Side), but
/// with everything open: a closed folder's pages and a page's collapsed subpages show, since the sheet is for seeing
/// every page. It reads the sidebar's state and never writes it.
@MainActor
public enum WorkspaceOverview {
  // MARK: Which workspaces, which pages

  /// The workspaces with a card, in the sidebar's order: the open ones. Junk drawer has one, as a card like any other.
  public static func workspaces(in library: BrowserLibrary) -> [Workspace] {
    library.workspaces
  }

  /// A page the sheet counts and lists: open (not done and waiting for its undo), and not a New Page with nothing on it.
  public static func lists(_ tab: BrowserTab) -> Bool {
    !tab.liveState.pendingDeletion && !tab.isFreshNewPage
  }

  /// An incognito workspace's pages show only while an incognito workspace is the one shown (Lazy Search's rule: private
  /// browsing stays in private workspaces). Otherwise its card has its name and how many pages, nothing of them.
  public static func hidesPages(of workspace: Workspace, current: Workspace?) -> Bool {
    workspace.isPrivate && current?.isPrivate != true
  }

  // MARK: Cards

  public struct Row: Identifiable {
    public enum Kind {
      case page(BrowserTab)
      case folder(PageFolder, pages: Int)
      case divider(PageDivider)
      /// "Side".
      case label(TabListSection)
    }

    public let id: String
    public let kind: Kind
    public let section: TabListSection
    /// A subpage (one step in) under its page shown above it.
    public let isSubpage: Bool
    /// The folder its row sits in (a folder's own row too).
    public let folderID: UUID?
    /// This page matches the search itself, even if its workspace name also matches.
    public let isSearchMatch: Bool

    public var page: BrowserTab? { if case .page(let tab) = kind { return tab } else { return nil } }
  }

  public struct Card: Identifiable {
    public let workspace: Workspace
    public let isCurrent: Bool
    /// An incognito workspace's pages are kept back (`hidesPages`).
    public let hidesPages: Bool
    /// Its pages (`lists`), whatever the search shows.
    public let pageCount: Int
    public let rows: [Row]

    public var id: UUID { workspace.id }
    /// The pages its rows show, top to bottom.
    public var pages: [BrowserTab] { rows.compactMap(\.page) }
    public var matchingPages: [BrowserTab] { rows.compactMap { $0.isSearchMatch ? $0.page : nil } }
  }

  /// The cards, in the sidebar's order. With a `query` (page title or address, or a workspace's name; case and accents
  /// don't count), only the cards with a match, each showing its matches: a matching subpage under its page when that
  /// matches too, else on its own at the top level; a match in a folder under the folder's name. A workspace matching by
  /// name shows all its pages.
  public static func cards(in library: BrowserLibrary, current: Workspace?, query: String = "") -> [Card] {
    workspaces(in: library).compactMap { card(for: $0, current: current, query: query) }
  }

  /// `workspace`'s card without its rows: its name, how many pages, whether they're kept back. What a card in view shows
  /// before its pages are drawn (building every card's rows is what made the sheet slow to open on a big profile).
  public static func header(for workspace: Workspace, current: Workspace?) -> Card {
    Card(workspace: workspace, isCurrent: workspace === current, hidesPages: hidesPages(of: workspace, current: current),
         pageCount: workspace.tabs.filter(lists).count, rows: [])
  }

  /// How many cards `card(for:)` has built since launch (the Workspaces sheet's speed test reads it).
  public static var cardsBuilt = 0

  /// `workspace`'s card; nil when a `query` leaves nothing of it.
  public static func card(for workspace: Workspace, current: Workspace?, query: String = "") -> Card? {
    cardsBuilt += 1
    let query = Query(query)
    let listed = workspace.tabs.filter(lists)
    let isCurrent = workspace === current
    if hidesPages(of: workspace, current: current) {
      guard query.isEmpty || query.matches(workspace.displayTitle) else { return nil }
      return Card(workspace: workspace, isCurrent: isCurrent, hidesPages: true, pageCount: listed.count, rows: [])
    }
    // Its own name matches: all of it shows.
    let filter = !query.isEmpty && !query.matches(workspace.displayTitle)
    var rows: [Row] = []

    for entry in FolderLayout.entries(of: workspace, excluding: { !lists($0) }) {
      switch entry {
      case .page(let family):
        rows += pageRows(family.tabs, section: .main, folder: nil, query: query, filter: filter)
      case .folder(let folder, let sections):
        var inFolder: [Row] = []
        for section in sections {
          let pages = section.families.flatMap { pageRows($0.tabs, section: .main, folder: folder, query: query, filter: filter) }
          if let divider = section.divider, !filter || !pages.isEmpty {
            inFolder.append(Row(id: "divider.\(divider.id.uuidString)", kind: .divider(divider), section: .main, isSubpage: false,
                                folderID: folder.id, isSearchMatch: false))
          }
          inFolder += pages
        }
        guard !filter || !inFolder.isEmpty else { continue }
        let count = sections.reduce(0) { $0 + $1.families.count }
        rows.append(Row(id: "folder.\(folder.id.uuidString)", kind: .folder(folder, pages: count), section: .main, isSubpage: false,
                        folderID: folder.id, isSearchMatch: false))
        rows += inFolder
      }
    }

    let side = families(listed.filter(\.displayInSideView))
      .flatMap { pageRows($0, section: .side, folder: nil, query: query, filter: filter) }
    if !side.isEmpty {
      rows.append(Row(id: "label.side", kind: .label(.side), section: .side, isSubpage: false, folderID: nil,
                      isSearchMatch: false))
      rows += side
    }

    guard !filter || rows.contains(where: { $0.page != nil }) else { return nil }
    return Card(workspace: workspace, isCurrent: isCurrent, hidesPages: false, pageCount: listed.count, rows: rows)
  }

  /// `list` (pages in order, each one's subpages after it) as pages with their subpages.
  private static func families(_ list: [BrowserTab]) -> [[BrowserTab]] {
    let members = Set(list.map(ObjectIdentifier.init))
    var out: [[BrowserTab]] = []
    for tab in list {
      if let parent = tab.parent, members.contains(ObjectIdentifier(parent)), !out.isEmpty {
        out[out.count - 1].append(tab)
      } else {
        out.append([tab])
      }
    }
    return out
  }

  /// A page and its subpages as rows. When filtering, only the matches show: a matching subpage whose page doesn't match
  /// stands on its own at the top level, like any top-level page, its page not shown; under a page that matches, it
  /// stays its subpage. Subpages nest one level (`BrowserTab.parent`), so that's all the nesting there is to keep.
  private static func pageRows(_ family: [BrowserTab], section: TabListSection, folder: PageFolder?, query: Query, filter: Bool) -> [Row] {
    guard let root = family.first else { return [] }
    func row(_ tab: BrowserTab, isSubpage: Bool, isSearchMatch: Bool = false) -> Row {
      Row(id: tab.id.uuidString, kind: .page(tab), section: section, isSubpage: isSubpage, folderID: folder?.id,
          isSearchMatch: isSearchMatch)
    }
    guard !query.isEmpty else { return family.map { row($0, isSubpage: $0 !== root) } }
    let rootMatches = matches(root, query)
    let rootShown = !filter || rootMatches
    var rows = rootShown ? [row(root, isSubpage: false, isSearchMatch: rootMatches)] : []
    for tab in family.dropFirst() {
      let match = matches(tab, query)
      if !filter || match { rows.append(row(tab, isSubpage: rootShown, isSearchMatch: match)) }
    }
    return rows
  }

  // MARK: Search

  /// A search: its words as typed, compared without case or accents.
  public struct Query {
    public let text: String
    public init(_ text: String) { self.text = text.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var isEmpty: Bool { text.isEmpty }
    public func matches(_ string: String?) -> Bool {
      guard let string, !string.isEmpty else { return false }
      return string.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
  }

  /// The row's title (a Dew Agent report's, else the page's), or its address.
  private static func matches(_ tab: BrowserTab, _ query: Query) -> Bool {
    query.matches(title(of: tab)) || query.matches(tab.url?.absoluteString)
  }

  /// A page's title on its row, as the sidebar shows it (a Dew Agent report's title first).
  public static func title(of tab: BrowserTab) -> String {
    tab.liveState.pageReport?.title ?? tab.titleForTabRow
  }

  // MARK: Moving a page

  public enum DropVerdict: Equatable, Sendable {
    case allowed
    /// Its own workspace: nothing to do.
    case sameWorkspace
    /// Pages don't cross between incognito and normal workspaces (`BrowserActions.canMove`).
    case incognitoBoundary
    /// Agents takes no page a person moves there (`Workspace.isMoveTarget`).
    case notATarget
    /// The page can't be moved from here (closed meanwhile), or the workspace is gone (deleted, archived).
    case unavailable
  }

  /// A page that can be dragged, or moved from its menu: open in a workspace.
  public static func canMove(_ tab: BrowserTab) -> Bool {
    tab.workspace != nil && !tab.isFavorite && !tab.liveState.pendingDeletion
  }

  /// Whether `tab` may be moved to `target`, looked up again when the page is dropped: the page or the workspace may
  /// have gone since the drag began (done on another Mac, archived).
  public static func verdict(moving tab: BrowserTab, to target: Workspace, in library: BrowserLibrary) -> DropVerdict {
    guard canMove(tab), let source = tab.workspace, library.workspaces.contains(source),
          library.workspaces.contains(target), target.archivedTimestamp == nil else { return .unavailable }
    if source === target { return .sameWorkspace }
    if !target.isMoveTarget { return .notATarget }
    if (tab.isPrivatePage || library.agentThreadSourceIsPrivate(tab)) != target.isPrivate { return .incognitoBoundary }
    // Junk drawer takes pages (those without a home yet).
    return .allowed
  }

  /// The workspaces a page's menu offers ("Move to"), for a normal or an incognito page, in the sidebar's order: the
  /// ones with a card that `verdict` allows for such a page, but Agents (`Workspace.isMoveTarget`); its own is left out
  /// where the menu is built.
  public static func moveTargets(in library: BrowserLibrary, incognito: Bool) -> [Workspace] {
    moveTargets(among: workspaces(in: library), incognito: incognito)
  }

  /// `moveTargets(in:incognito:)` from the cards' workspaces already listed (`workspaces(in:)`).
  public static func moveTargets(among workspaces: [Workspace], incognito: Bool) -> [Workspace] {
    workspaces.filter { $0.isPrivate == incognito && $0.isMoveTarget }
  }

  /// The pages a move of `tab` takes: itself and its open subpages in the same part of the list (`BrowserActions.moveTab`
  /// leaves a split-screen subpage behind), in the list's order.
  public static func movingPages(_ tab: BrowserTab) -> [BrowserTab] {
    let subpages = tab.childTabs.filter { !$0.liveState.pendingDeletion && !$0.displayInSideView }
    guard let workspace = tab.workspace else { return [tab] + subpages }
    let order = Dictionary(workspace.tabs.enumerated().map { (ObjectIdentifier($0.element), $0.offset) }, uniquingKeysWith: { a, _ in a })
    return [tab] + subpages.sorted { (order[ObjectIdentifier($0)] ?? 0) < (order[ObjectIdentifier($1)] ?? 0) }
  }

  // MARK: The strip's opening

  /// Where the sheet's strip opens: scrolled to `offset` (its content's x at the strip's left edge) so the card at
  /// `current` is centered, clamped at both ends as a scroll view clamps; and the cards it shows there, by index.
  public struct StripOpening: Equatable, Sendable {
    public var offset: CGFloat
    public var inView: [Int]
    /// The scrollable room (content less strip); 0 when everything fits.
    public var room: CGFloat
  }

  /// `count` cards of `cardWidth`, `spacing` apart, `inset` inside the strip's content at each end, in a strip
  /// `stripWidth` wide, opening on the card at `current`.
  public static func stripOpening(count: Int, current: Int, stripWidth: CGFloat, inset: CGFloat, cardWidth: CGFloat,
                                  spacing: CGFloat) -> StripOpening {
    guard count > 0, stripWidth > 0 else { return StripOpening(offset: 0, inView: [], room: 0) }
    let pitch = cardWidth + spacing
    let content = inset * 2 + CGFloat(count) * cardWidth + CGFloat(count - 1) * spacing
    let room = max(0, content - stripWidth)
    let index = min(max(current, 0), count - 1)
    let center = inset + CGFloat(index) * pitch + cardWidth / 2
    let offset = min(max(0, center - stripWidth / 2), room)
    return StripOpening(offset: offset, inView: inView(count: count, offset: offset, stripWidth: stripWidth, inset: inset,
                                                       cardWidth: cardWidth, spacing: spacing), room: room)
  }

  /// The cards (by index) a strip scrolled to `offset` shows, any part of them.
  public static func inView(count: Int, offset: CGFloat, stripWidth: CGFloat, inset: CGFloat, cardWidth: CGFloat,
                            spacing: CGFloat) -> [Int] {
    guard count > 0, stripWidth > 0 else { return [] }
    let pitch = cardWidth + spacing
    return (0..<count).filter { i in
      let x = inset + CGFloat(i) * pitch - offset
      return x + cardWidth > 0 && x < stripWidth
    }
  }

  /// The cards the sheet wants drawn while its strip moves: the ones in view, the two after
  /// them in the direction of travel (`towardEnd`: toward the strip's end) and the one before them on the other side.
  public struct StripDemand: Equatable, Sendable {
    public var inView: [Int]
    public var ahead: [Int]
    public var behind: [Int]
    public init(inView: [Int], ahead: [Int], behind: [Int]) {
      self.inView = inView
      self.ahead = ahead
      self.behind = behind
    }
  }

  public static func stripDemand(count: Int, offset: CGFloat, stripWidth: CGFloat, inset: CGFloat, cardWidth: CGFloat,
                                 spacing: CGFloat, towardEnd: Bool) -> StripDemand {
    let shown = inView(count: count, offset: offset, stripWidth: stripWidth, inset: inset, cardWidth: cardWidth, spacing: spacing)
    guard let first = shown.first, let last = shown.last else { return StripDemand(inView: [], ahead: [], behind: []) }
    let after = [last + 1, last + 2].filter { $0 < count }
    let before = [first - 1, first - 2].filter { $0 >= 0 }
    return towardEnd
      ? StripDemand(inView: shown, ahead: after, behind: Array(before.prefix(1)))
      : StripDemand(inView: shown, ahead: before, behind: Array(after.prefix(1)))
  }

  // MARK: The opening's fan

  /// One card's part in the opening's fan, the others sliding out from under the current card, in the middle, like a
  /// hand of cards: it starts `dx` along the strip from its place (right under this window's card) and slides to its
  /// place, `delay` after the slide's start, over `duration`. `ring` is how many cards it is from this window's card; a
  /// nearer card is drawn over a farther one.
  public struct FanSlide: Equatable, Sendable {
    public var index: Int
    public var dx: CGFloat
    public var ring: Int
    public var delay: Double
    public var duration: Double
  }

  /// The slide's timing: the nearest ring over 240 ms, 30 ms more for each ring out (they travel
  /// further) up to 320 ms, each ring starting 18 ms after the one inside it.
  public static let fanDuration: Double = 0.24
  public static let fanDurationPerRing: Double = 0.03
  public static let fanLongestDuration: Double = 0.32
  public static let fanRingDelay: Double = 0.018

  /// The fan for a strip opening at `opening` on the card at `current`: the other cards it shows, each starting under
  /// that card. The opening centers it unless that would scroll past an end, so at the strip's first card (or last) the
  /// whole fan goes one way, and a card cut by the strip's edge comes out too. Nearest first.
  public static func fan(opening: StripOpening, current: Int, cardWidth: CGFloat, spacing: CGFloat) -> [FanSlide] {
    let pitch = cardWidth + spacing
    return opening.inView.filter { $0 != current }
      .map { index in
        let ring = abs(index - current)
        return FanSlide(index: index, dx: CGFloat(current - index) * pitch, ring: ring,
                        delay: Double(ring - 1) * fanRingDelay,
                        duration: min(fanLongestDuration, fanDuration + Double(ring - 1) * fanDurationPerRing))
      }
      .sorted { ($0.ring, $0.index) < ($1.ring, $1.index) }
  }

  /// When the whole fan has ended: its last card's delay and duration.
  public static func fanLength(_ fan: [FanSlide]) -> Double {
    fan.map { $0.delay + $0.duration }.max() ?? 0
  }

  // MARK: The drag, in the sheet

  /// The card under the dragged page: the one whose frame holds `point` (frames and point in one coordinate space).
  public static func card(at point: CGPoint, frames: [UUID: CGRect]) -> UUID? {
    frames.first { $0.value.contains(point) }?.key
  }

  /// How close to the strip's side edges a held page scrolls it (a card at a time).
  public static let edgeScrollBand: CGFloat = 56
  /// How long the page is held there before the strip moves, and between two cards.
  public static let edgeScrollDelay: Double = 0.25
  public static let edgeScrollInterval: Double = 0.3

  /// Which way a page held at `x` scrolls the strip, between its `minX` and `maxX`: -1 toward its start, 1 toward its
  /// end, 0 in the middle.
  public static func edgeScrollDirection(at x: CGFloat, minX: CGFloat, maxX: CGFloat) -> Int {
    let band = min(edgeScrollBand, (maxX - minX) / 3)
    guard band > 0 else { return 0 }
    if x < minX + band { return -1 }
    if x > maxX - band { return 1 }
    return 0
  }

  /// The card the strip brings in next that way: toward its end, the first one (in `order`) not wholly in view on that
  /// side; toward its start, the last one. Nil at the strip's end. `frames`: the cards' frames, in `minX`/`maxX`'s space.
  public static func edgeScrollTarget(direction: Int, order: [UUID], frames: [UUID: CGRect], minX: CGFloat, maxX: CGFloat) -> UUID? {
    if direction > 0 { return order.first { id in frames[id].map { $0.maxX > maxX + 0.5 } ?? false } }
    if direction < 0 { return order.last { id in frames[id].map { $0.minX < minX - 0.5 } ?? false } }
    return nil
  }

  // MARK: Keys

  /// The card a key goes to (the sheet's keys pick a workspace, not a page, as a click does), among the cards shown
  /// (`cards`, in the strip's order): the one before or after the highlighted
  /// one at `at`, or with none highlighted the window's own workspace's card (the raised one, so the first key moves off
  /// it), stopping at the strip's ends. The first card when nothing is highlighted and this workspace has no card. Nil
  /// with no card.
  public static func cardKey(from at: Int?, cards: [UUID], current: UUID?, forward: Bool) -> Int? {
    guard !cards.isEmpty else { return nil }
    let from = at.flatMap { cards.indices.contains($0) ? $0 : nil } ?? current.flatMap { cards.firstIndex(of: $0) }
    guard let from else { return 0 }
    return min(max(from + (forward ? 1 : -1), 0), cards.count - 1)
  }
}
