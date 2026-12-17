import AppKit
import DewCore

// What a strip drag shows and how it's picked up, as the column's (docs/sidebar-placement.md): the pickup distance and
// the presses that start none, what the drag carries, which pill or row is held lit, the row scrolling itself under a
// pill held at its end, the carried count, and the measurements the target rules read. The strip's views (`StripPills`,
// `StripPill`, `StripDrawer`, `StripPagesList`, `StripRow`) draw from these; where the pointer lands is `StripDrag`'s.

/// A pill's, a drawer row's or a list row's pickup, as the column's rows pick up (`TabRow.mouseDragged`).
@MainActor
enum StripPickup {
  /// A press moved this far picks its pill or row up: the column's 10 pt (the strip lifted at 6).
  static let distance: CGFloat = 10

  static func passed(from start: CGPoint, to now: CGPoint) -> Bool {
    hypot(now.x - start.x, now.y - start.y) >= distance
  }

  /// A press at `start` on `entry`'s pill (at `frame`) is on a pair's side half, the half that drags the side page out
  /// of its pair (`StripDrag.moved` reads the same halves): only where the pill shows both.
  static func isSideHalf(_ entry: StripRowEntry, frame: CGRect, start: CGPoint) -> Bool {
    let main: BrowserTab?
    switch entry.kind {
    case .item(.page(let tab, _)), .item(.pinned(let tab, _)): main = tab
    default: main = nil
    }
    guard let main, main.workspace?.attachedSide(of: main) != nil else { return false }
    return frame.width >= StripPill.iconPairWidth - 1 && start.x > frame.midX
  }

  /// What the column never picks up: a thread's folder in Agents (`DragController.beginFolderDrag`: its sections follow
  /// the threads), and a divider with no page to stand for it (`TabDragSession.init(draggingDivider:)`).
  static func lifts(_ dragged: StripDragged) -> Bool {
    switch dragged {
    case .page: return true
    case .folder(let folder): return folder.workspace?.isAgents != true
    case .divider(let divider): return TabDragSession(draggingDivider: divider) != nil
    }
  }

  /// The same, and what the drag itself refuses (`StripDrag.moved`: in Agents only a thread's own pages, never its
  /// chat) and a name being typed (the column's rows pick nothing up while they're renamed: `TabRow`, `FolderRowView`):
  /// asked before a list gives way to the drag or a row lets go of its press (☰'s list faded for a drag
  /// that never began).
  static func lifts(_ dragged: StripDragged, app: AppState) -> Bool {
    guard lifts(dragged) else { return false }
    switch dragged {
    case .page(let page):
      if app.currentWorkspace?.isAgents == true, page.dewPage == .agentThread { return false }
      return app.sidebar.renamingTabID != page.id
    case .folder(let folder):
      if app.currentWorkspace?.isAgents == true { return false }
      return app.sidebar.renamingFolderItemID != folder.id
    case .divider(let divider):
      if app.currentWorkspace?.isAgents == true { return false }
      return app.sidebar.renamingFolderItemID != divider.id
    }
  }
}

/// A row or heading lifted out of ☰'s list: the one drag from off the rows that may spring a folder's drawer open (the
/// list gives way but stays for the press, so the drawer that opens takes nothing of the drag with it), so a page
/// picked from the list can be placed between a folder's pages (2026-12-06).
@MainActor
enum StripListCarry {
  private static var carried: (drag: ObjectIdentifier, entry: UUID)?

  static func began(_ drag: StripDrag) {
    carried = drag.lifted.map { (ObjectIdentifier(drag), $0.entry.id) }
  }

  static func ended() { carried = nil }

  /// `drag`'s lifted row came out of ☰'s list.
  static func carries(_ drag: StripDrag) -> Bool {
    guard let carried, carried.drag == ObjectIdentifier(drag) else { return false }
    return drag.lifted?.entry.id == carried.entry
  }

  /// The list whose row is lifted and still at its own place (`StripPagesList`'s pickup place), while it is.
  private(set) static weak var holder: StripPagesList?

  static func holds(_ list: StripPagesList?) { holder = list }

  /// `drag`'s row is still at its own place in ☰'s list (`StripDrag.moved`: aimed at nothing, handed nowhere).
  static func holdsPlace(_ drag: StripDrag) -> Bool { holder?.holdsPlace(drag) == true }

  /// `drag` is let go where its pointer is: at its own place still, the list commits what the place showed and it's
  /// over (true); anywhere else the place is left and the release is the drag's (`StripDrag.ended`).
  static func releasesAtPlace(_ drag: StripDrag, app: AppState) -> Bool { holder?.releaseAtPlace(drag) == true }

  /// A row held at its own place in ☰'s list takes a depth there and may leave its folder by the gutter, as over the
  /// column's own row. Not in Agents: a page there stays in its thread, flat (`AgentHub.accepts`).
  static func placeTakesDepth(_ page: BrowserTab) -> Bool { page.workspace?.isAgents != true }

  /// `session`'s place for `page` held where it is, as the workspace is now and for the pages the drag has carried since
  /// its lift: the first page below it that isn't one of them (above it), else the last one above (below it), in its
  /// folder and on its side of the Pinned line, as a pickup's own first place (`TabDragSession.init`); none with no such
  /// page. (taken from a new pickup, with the selection as it had become, the place named a page the drag
  /// carried and was left as it was, by a page that had come in since.)
  static func rehome(_ session: TabDragSession, page: BrowserTab) {
    guard let list = page.workspace?.tabList(for: page), let i = list.firstIndex(where: { $0 === page }) else { return }
    let carried = Set(session.selectedTabs.map(ObjectIdentifier.init))
    let pinned = PinnedSection.contains(page)
    let membership = FolderLayout.membership(of: page)
    let neighbor: (BrowserTab) -> Bool = { !carried.contains(ObjectIdentifier($0)) && PinnedSection.contains($0) == pinned }
    let below = list.dropFirst(i + 1).first(where: neighbor)
    let above = list.prefix(i).last(where: neighbor)
    var slot: DropSlot?
    if let below, !emptyFolder(between: page, and: below) {
      slot = DropSlot(tab: below, above: true, membership: membership, pinned: pinned)
    } else if let above {
      slot = DropSlot(tab: above, above: false, membership: membership, pinned: pinned)
    }
    if session.draggedPosition != slot { session.draggedPosition = slot }
  }

  /// A folder without pages shows between Main pages `tab` and `below`, outside folders (the pickup's own rule: the page
  /// below would show the dragged page under that folder).
  private static func emptyFolder(between tab: BrowserTab, and below: BrowserTab) -> Bool {
    guard let workspace = tab.workspace, FolderLayout.isMain(tab), FolderLayout.membership(of: tab) == nil,
          workspace.folders.contains(where: { FolderLayout.pages(in: $0).isEmpty }) else { return false }
    let entries = FolderLayout.entries(of: workspace)
    guard let from = entries.firstIndex(where: { $0.families.contains { $0.root === tab } }),
          let to = entries.firstIndex(where: { $0.families.contains { $0.tabs.contains { $0 === below } } }), from < to else { return false }
    return entries[(from + 1)..<to].contains { $0.folder != nil && $0.families.isEmpty }
  }

  /// The list a row is being carried from, from its lift to the drag's end.
  static weak var source: StripPagesList?
  /// That row as it shows in its list now (in the drag's space); nil once the list is closed or the row out of sight.
  static func liveHome(of page: UUID) -> CGRect? { source?.liveHomeRect(of: page) }
  /// That row is still its list's to show: the list not closed, the drag still on (the row may be scrolled out of
  /// sight for now).
  static func homeLives(of page: UUID) -> Bool { source?.carriesHome(of: page) == true }
}

/// The press that makes the window key (`ActivatingPress`): it presses the pill or row too, and a page's or a folder's
/// drags from it, as the column's rows do; a pair's side half and a divider's heading start no drag from it
/// (`PairedSideHalf`, `DividerRow`).
@MainActor
struct StripActivatingPress {
  private var number: Int?
  private(set) var isActivating = false

  /// In `acceptsFirstMouse(for:)`.
  mutating func accepted(_ event: NSEvent?, in window: NSWindow?) {
    number = ActivatingPress.isActivating(in: window) ? event?.eventNumber : nil
  }

  /// In `mouseDown(with:)`: only that press counts.
  mutating func down(_ event: NSEvent) {
    isActivating = number != nil && number == event.eventNumber
    number = nil
  }
}

extension StripDrag {
  /// Every page the drag carries, the lifted one first: its subpages, and with Select mode on the selected pages and
  /// theirs, each once; a folder's or a divider's pages (the drag's own session's, `TabDragSession.selectedTabs`). One
  /// slot stands for them all: the others leave the rows while they're carried.
  var carriedPages: [BrowserTab] {
    guard let lifted else { return [] }
    if lifted.favorite, case .page(let tab) = lifted.dragged { return [tab] }
    return (carriedSession ?? externalSession ?? lifted.dragged.session())?.selectedTabs ?? []
  }

  /// The page whose pill or row is held lit: let go, a folder of the two (the session's `attachTarget`, which the
  /// target names only once the hold has settled).
  var heldPage: BrowserTab? {
    guard holdReady, case .folderWith(let tab)? = target else { return nil }
    return tab
  }

  /// The folder whose pill is held lit, taking what's carried at its end (the session's `folderTarget`, settled).
  var heldFolder: PageFolder? {
    guard holdReady, case .folder(let folder)? = target, carriedSession?.folderTarget === folder else { return nil }
    return folder
  }

  /// The folder the slot stands in with no hold on it (the drag's place is in the folder, at its end: a closed folder's
  /// rim or middle, a group over it): the slot is drawn on its pill, as the column draws a closed folder's slot on its
  /// card.
  var slotFolder: PageFolder? {
    guard case .folder(let folder)? = target, heldFolder == nil else { return nil }
    return folder
  }

  /// Over the strip's + with a drag it takes (the column's New Page row, `StripSectionTarget.create`): its face lights,
  /// as the column's row does when it's the target, and coming over it ticks. The drag's own place, as it last tracked
  /// the pointer (the pointer is what's observed: the place itself isn't).
  var overMainCreate: Bool {
    _ = pointer
    return isDragging && createsAtMainStart
  }

  /// The pinned or loose page whose Subpage choice is lit: let go, what's carried is its subpage.
  var chosenSubpageParent: BrowserTab? {
    guard case .subpageOf(let tab)? = target else { return nil }
    return tab
  }

  /// The All Pages row this drag was lifted from, as it shows now (`AllPagesSourceHome.rowRect`): followed by its page
  /// through a scroll or a list made again, and gone with a list that was closed, so its old place on screen claims no
  /// release (kept as first seen, it took a drop meant for a drawer's row or the page's Side card there).
  ///
  /// Read wherever the drag or the page drag decides whose a point is, a release with no move before it too
  /// (`assessHandoff`): the list made again under a still pointer moved the row, and the release went by where it had
  /// been (2026-12-07). A row scrolled out of sight keeps its page, claiming nothing meanwhile, so it's found again
  /// when it shows; and a list shown again for a row that then goes is faded again.
  func refreshAllPagesHome() {
    guard var home = allPagesHome else { return }
    guard StripListCarry.homeLives(of: home.pageID) else {
      if home.returned { onAllPagesHomeRevealed?(false) }
      return allPagesHome = nil
    }
    let rect = StripListCarry.liveHome(of: home.pageID) ?? .null
    // The list is shown again exactly while the pointer is on the row a release there goes back to (never under a
    // drawer): read both ways whenever the row's place is, so what shows is what a release gets. (it stayed
    // shown over the Side card that took the release once the row had moved away; and with the row come back under a
    // still pointer it stayed faded, the Side card in view, while the release went back to the row.)
    // The live chooser and its approach cover any row still in the faded list (2026-12-07).
    let over = home.armed && rect.contains(pointer) && drawerRect?.contains(pointer) != true && pageOffer(at: pointer) == nil
    guard home.rowRect != rect || home.returned != over else { return }
    let flips = home.returned != over
    home.rowRect = rect
    home.returned = over
    allPagesHome = home
    if flips { onAllPagesHomeRevealed?(over) }
  }

  /// A pill or row is held lit: only it shows where the pages go. The slot keeps its room, so nothing moves under the
  /// pointer, but isn't drawn (`TabDragSession.holdsRow`, `showsSlot`).
  var holdsRow: Bool { holdReady }
}

/// A row scrolling itself under a pill held at its end, as the column's list scrolls under a page held at its edge: the
/// column's own zones, wait and speeds (`DragEdgeScroll.Tracker`: a zone scrolls once the pointer has stayed in it
/// 0.25 s, a pointer the zone came under without moving waits for a 3 pt move first, 80 to 800 points a second by how
/// deep it is), along the strip for the pills and down the list for a drawer. The rows go by under a still pointer on a
/// timer, each move tracked again by the owner's scroll (`StripDrag.retrack`).
@MainActor
final class StripEdgeScroller {
  /// The pointer along the row and the row as a part (nil: off the row, nothing scrolls), for the drag's pointer.
  private let sample: @MainActor (CGPoint) -> (position: CGFloat, part: DragEdgeScroll.Part)?
  /// Scrolls the row by that much along it; returns whether it moved.
  private let scroll: @MainActor (CGFloat) -> Bool
  /// Told as it starts and stops scrolling.
  private let changed: @MainActor (Bool) -> Void
  private var tracker = DragEdgeScroll.Tracker()
  private var velocity: CGFloat?
  private var pointer: CGPoint = .zero
  private var timer: Timer?
  private var lastTick: CFTimeInterval = 0
  private(set) var isScrolling = false

  init(sample: @escaping @MainActor (CGPoint) -> (position: CGFloat, part: DragEdgeScroll.Part)?,
       scroll: @escaping @MainActor (CGFloat) -> Bool, changed: @escaping @MainActor (Bool) -> Void) {
    self.sample = sample
    self.scroll = scroll
    self.changed = changed
  }

  /// The drag's pointer moved to `point` (the drag's space).
  func update(at point: CGPoint) {
    pointer = point
    track()
    // Ticking while the pointer is in a zone: its wait runs out under a still pointer too.
    guard tracker.isInZone else { return stopTimer() }
    guard timer == nil else { return }
    lastTick = CACurrentMediaTime()
    let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
      guard let self else { return timer.invalidate() }
      MainActor.assumeIsolated { self.tick() }
    }
    // Through the press's event tracking too.
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  /// The drag ended, or left the row for good.
  func stop() {
    stopTimer()
    tracker = DragEdgeScroll.Tracker()
    velocity = nil
    note(false)
  }

  private func track() {
    let now = CACurrentMediaTime()
    if let found = sample(pointer) {
      velocity = tracker.update(pointerY: found.position, parts: [found.part], now: now)?.velocity
    } else {
      velocity = tracker.update(pointerY: 0, parts: nil, now: now)?.velocity
    }
    note(tracker.isScrolling && velocity != nil)
  }

  private func tick() {
    let now = CACurrentMediaTime()
    let dt = min(1.0 / 30, max(0, now - lastTick))
    lastTick = now
    track()
    guard tracker.isInZone else { return stopTimer() }
    guard let velocity else { return }
    let delta = velocity * dt
    if scroll(delta) {
#if DEW_E2E
      StripFeedbackProbe.edgeScrolled += abs(delta)
#endif
    }
  }

  private func stopTimer() {
    timer?.invalidate()
    timer = nil
    if !tracker.isInZone { note(false) }
  }

  private func note(_ scrolling: Bool) {
    guard scrolling != isScrolling else { return }
    isScrolling = scrolling
    changed(scrolling)
  }
}

/// The closed group a strip drop went into (`StripLandingSnapshot`): what its landing plays into.
struct StripLanding: Equatable {
  /// The closed folder (its pill) or the closed divider (its heading in the open drawer).
  var id: UUID
  /// Its pages as the drop committed: what its pill shows until the carried pill is in.
  var countBefore: Int
}

/// What the drop is about to change, taken as it commits (`StripDrag.ended`), not as the drag began: where each carried
/// page is and what every folder and divider holds at that moment. The closed folder or divider that has carried pages
/// right after the commit which it didn't have right before it took the drop in, with the count it really had, as the
/// column's drop reads its closed row's count before it commits (`DragController.commitTabDrag`). Anything that moved
/// while the page was carried (a sync filing the carried page itself, another action) is already in the snapshot, so a
/// release that drops nothing lands nothing (worked out after the drag from where the pages had been as it
/// began, a page a sync filed mid-drag landed on a release over nothing).
///
/// Taken only when a landing can play (`plays`: the app's animations on, Reduce Motion off, the drag still the strip's),
/// and then from one reading of the workspace's layout, whatever it holds: counted folder by folder and divider by
/// divider, each count read the whole layout again, on every release (2026-12-07).
@MainActor
struct StripLandingSnapshot {
  private var pages: [BrowserTab] = []
  private var homes: [UUID: (folder: UUID?, divider: UUID?)] = [:]
  private var counts: [UUID: Int] = [:]

  init(carrying pages: [BrowserTab], in workspace: Workspace?, plays: Bool) {
    guard plays, let workspace, !pages.isEmpty, !workspace.folders.isEmpty else { return }
    self.pages = pages
    for page in pages { homes[page.id] = (FolderLayout.folder(of: page)?.id, FolderLayout.divider(of: page)?.id) }
#if DEW_E2E
    StripFeedbackProbe.landingLayouts += 1
#endif
    for entry in FolderLayout.entries(of: workspace) {
      guard case .folder(let folder, let sections) = entry else { continue }
      var total = 0
      for section in sections {
        let count = section.families.reduce(0) { $0 + $1.tabs.count }
        total += count
        if let divider = section.divider { counts[divider.id] = count }
      }
      counts[folder.id] = total
    }
  }

  /// The closed group the commit put carried pages into: a folder whose drawer isn't open (`openDrawer`: the open one
  /// shows the page arriving in its list, as an open folder plays no landing), or a closed divider in the open drawer.
  /// Only one there was before the commit (a folder the drop made has its name to type, not a landing).
  func landing(openDrawer: UUID?) -> StripLanding? {
    guard !counts.isEmpty else { return nil }
    for page in pages {
      guard let home = homes[page.id], let folder = FolderLayout.folder(of: page) else { continue }
      if folder.id != openDrawer {
        if home.folder != folder.id, let before = counts[folder.id] { return StripLanding(id: folder.id, countBefore: before) }
      } else if let divider = FolderLayout.divider(of: page), divider.isCollapsed, home.divider != divider.id,
                let before = counts[divider.id] {
        return StripLanding(id: divider.id, countBefore: before)
      }
    }
    return nil
  }
}

/// The landing a strip drag's drop committed (`StripDrag.ended`), until what shows it takes it: the strip's row for a pill
/// it carries (`StripRow.endCarry`), the shared drag for its own preview (a page's title, a favorite:
/// `StripDrag.commitExternal`).
@MainActor
enum StripCommittedLanding {
  private static var notes: [ObjectIdentifier: StripLanding] = [:]

  static func note(_ landing: StripLanding?, for drag: StripDrag) { notes[ObjectIdentifier(drag)] = landing }

  static func take(_ drag: StripDrag) -> StripLanding? { notes.removeValue(forKey: ObjectIdentifier(drag)) }
}

/// The strip's landings in flight, whoever flies them (the strip's row its carried pill, the shared drag its own
/// preview): each has its own number. The count its pill holds back is let go by that landing alone, and its icon lands
/// it once. One that begins ends the one still on its way, landed, as the column's preview ends the gulp before
/// (the shared preview's landing went by the folder alone, so a pill dropped after a title let its count go
/// early, or lost its bounce to a drop into another folder).
@MainActor
enum StripLandings {
  /// A window's own: its landing still on its way, and its shared preview's landings by folder or divider.
  private struct Window {
    var pending: (serial: Int, dropIn: FolderDropIn)?
    var shared: [UUID: [Int]] = [:]
    /// The column's own flights a strip landing ended, landed, by folder or divider: each one's own end does nothing.
    var superseded: [UUID: Int] = [:]
  }

  private static var serial = 0
  /// By the window's sidebar state (`AppState.sidebar`, each window's own): a landing in one window never ends, or is
  /// ended against, another window's (kept for all windows together, a drop in a second window landed the
  /// first window's flight in the second's state, and the first window's pill kept its count held back).
  private static var windows: [ObjectIdentifier: Window] = [:]

  /// `took`'s landing begins in `sidebar`'s window: its pill shows the count from before until it lands. Returns its
  /// number, for `land`.
  static func begin(_ took: StripLanding, in sidebar: SidebarUIState) -> Int {
    let key = ObjectIdentifier(sidebar)
    if windows[key]?.pending == nil, let held = sidebar.dropIn {
      // A count held back by none of the strip's landings: the column's own flight, begun before the window showed the
      // strip, still on its way. It's landed now, as any landing ends the one before, and its own end then finds it
      // done: going by the folder alone, it let go of the count this landing holds (2026-12-07).
      sidebar.dropIn = nil
      sidebar.dropInLandings[held.itemID, default: 0] += 1
      windows[key, default: Window()].superseded[held.itemID, default: 0] += 1
    }
    landPending(in: sidebar)
    serial += 1
    let dropIn = FolderDropIn(itemID: took.id, countBefore: took.countBefore)
    windows[ObjectIdentifier(sidebar), default: Window()].pending = (serial, dropIn)
    sidebar.dropIn = dropIn
#if DEW_E2E
    StripFeedbackProbe.landings.append(took.id)
#endif
    return serial
  }

  /// The page is in: the icon's bounce, the glow and the count, unless a later landing in its window ended this one
  /// already.
  static func land(_ landing: Int, in sidebar: SidebarUIState) {
    guard windows[ObjectIdentifier(sidebar)]?.pending?.serial == landing else { return }
    landPending(in: sidebar)
  }

  /// The shared drag's preview on its way into `took` (`DragController.landPreview`): its landing's number is kept by the
  /// folder or divider, in the order they began, for `landShared`.
  static func beginShared(_ took: StripLanding, in sidebar: SidebarUIState) {
    let number = begin(took, in: sidebar)
    windows[ObjectIdentifier(sidebar), default: Window()].shared[took.id, default: []].append(number)
  }

  /// The shared preview is in `id`'s icon (`DragController.landDropIn`): the strip's landing it flew, if it was one
  /// (false: one of the column's own).
  static func landShared(into id: UUID, in sidebar: SidebarUIState) -> Bool {
    let key = ObjectIdentifier(sidebar)
    if let ended = windows[key]?.superseded[id], ended > 0 {
      windows[key]?.superseded[id] = ended > 1 ? ended - 1 : nil
      return true
    }
    guard var numbers = windows[key]?.shared[id], !numbers.isEmpty else { return false }
    let number = numbers.removeFirst()
    windows[key]?.shared[id] = numbers.isEmpty ? nil : numbers
    land(number, in: sidebar)
    return true
  }

  private static func landPending(in sidebar: SidebarUIState) {
    let key = ObjectIdentifier(sidebar)
    guard let landing = windows[key]?.pending else { return }
    windows[key]?.pending = nil
    if windows[key]?.shared.isEmpty == true, windows[key]?.superseded.isEmpty == true { windows[key] = nil }
    if sidebar.dropIn == landing.dropIn { sidebar.dropIn = nil }
    sidebar.dropInLandings[landing.dropIn.itemID, default: 0] += 1
#if DEW_E2E
    StripFeedbackProbe.landed += 1
#endif
  }
}

/// The carried pill's way into a closed folder's or divider's icon, frame by frame (`FolderGulpPath`: its middle
/// straight to the icon, slow at first and quickening, shrinking about it to `endScale`; whole until `fadeFrom`, then
/// fading out), aimed at where `target` says the icon is now (in the pill's superview). The pill goes at its end.
///
/// The flight is its own from start to end: its timer keeps it, so nothing that lets go of it mid-way can leave its pill
/// on screen, and `landed` (the icon's bounce, the count) is this flight's alone, run once, `landsAt` of the way through
/// (`FolderDropIn.landsAt`). A landing that begins before this one is over ends it at once, landed, as the column's
/// preview ends the gulp before (`DragPreviewPanel.gulp`, `stopGulp(landing:)`; 2026-12-07: a second landing let go of
/// the first flight, whose pill stayed where it was).
@MainActor
final class StripLandingFlight {
  private let pill: NSView
  private let duration: TimeInterval
  private let landsAt: Double
  private let target: @MainActor () -> CGPoint?
  private var landed: (@MainActor () -> Void)?
  private var timer: Timer?
  private var began: CFTimeInterval = 0
  private var origin: CGPoint = .zero
  private var end: CGPoint = .zero
  /// Still on its way (its pill on screen).
  private(set) var isFlying = false

  init(_ pill: NSView, duration: TimeInterval, landsAt: Double, target: @escaping @MainActor () -> CGPoint?,
       landed: @escaping @MainActor () -> Void) {
    self.pill = pill
    // motion: the gulp's length, scaled where it's called (`StripRow.landCarried`)
    self.duration = duration
    self.landsAt = landsAt
    self.target = target
    self.landed = landed
  }

  func start() {
    guard duration > 0, timer == nil, !isFlying else { return finish() }
    isFlying = true
    origin = CGPoint(x: pill.frame.midX, y: pill.frame.midY)
    end = target() ?? origin
    began = CACurrentMediaTime()
    // (Held by its timer until it's over.)
    let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
      MainActor.assumeIsolated { self.tick() }
    }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
    tick()
  }

  /// Over now: landed if it hadn't yet, its pill gone.
  func finish() {
    timer?.invalidate()
    timer = nil
    isFlying = false
    land()
    pill.removeFromSuperview()
  }

  private func land() {
    let landed = self.landed
    self.landed = nil
    landed?()
  }

  private func tick() {
    guard pill.superview != nil, let layer = pill.layer else { return finish() }
    let t = min(1, (CACurrentMediaTime() - began) / duration)
    if t >= landsAt { land() }
    end = target() ?? end
    let middle = FolderGulpPath.pivot(from: origin, to: end, at: t)
    let scale = FolderGulpPath.scale(at: t)
    // Scaled about its middle (the layer scales about its anchor), its middle on its way.
    let anchor = CGPoint(x: pill.bounds.width * (0.5 - layer.anchorPoint.x), y: pill.bounds.height * (0.5 - layer.anchorPoint.y))
    var transform = CATransform3DMakeScale(scale, scale, 1)
    transform.m41 = middle.x - origin.x + (1 - scale) * anchor.x
    transform.m42 = middle.y - origin.y + (1 - scale) * anchor.y
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.transform = transform
    layer.opacity = Float(FolderGulpPath.opacity(at: t))
    CATransaction.commit()
    if t >= 1 { finish() }
  }
}

/// The raised look of a card the drag carries beside its pill (the stack behind it, a divider's icon): the app's own
/// raised recipe (`Emboss`, design rule G2: the light along its top and right, the shadow outside it falling under it,
/// none above), never a shadow all round.
@MainActor
final class StripCarriedCardEdges {
  private let emboss = Emboss()

  /// Under and over what `view` draws (its fill, its subviews).
  func install(in view: NSView) {
    guard let layer = view.layer, emboss.shadow.superlayer == nil else { return }
    emboss.shadow.zPosition = -1
    emboss.light.zPosition = 1
    layer.addSublayer(emboss.shadow)
    layer.addSublayer(emboss.light)
  }

  func update(in view: NSView) {
    emboss.update(rect: view.bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: view.effectiveAppearance.isDark, isOn: true,
                  scale: view.window?.backingScaleFactor)
  }
}

/// What the carried pill stands for when it's more than one page: a card behind it and the count on its corner, as the
/// column's carried row shows them (`TabDragPreview`: the stack 5 pt out, a 20 pt accent badge on the card's edge). The
/// card goes under the carried pill and the badge over it.
@MainActor
final class StripCarriedCount {
  private let stack = StackCard()
  private let badge = DragCountBadge()
  private let app: AppState
  private(set) var count = 0

  final class StackCard: NSView {
    let edges = StripCarriedCardEdges()
    /// Its fill (the frame's color, as the carried pill's): drawn for the appearance it's in, so it follows a change.
    var fill: NSColor? { didSet { if fill != oldValue { needsLayout = true } } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func layout() {
      super.layout()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer?.backgroundColor = fill?.cgColor(in: effectiveAppearance)
      CATransaction.commit()
      edges.update(in: self)
    }
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }
  }

  init(app: AppState) {
    self.app = app
    stack.wantsLayer = true
    stack.layer?.zPosition = 9
    stack.layer?.cornerCurve = .continuous
    stack.layer?.cornerRadius = Metrics.tabRowCornerRadius
    stack.edges.install(in: stack)
    badge.layer?.zPosition = 11
    ViewAnchors.tag(badge, "strip.draggedCount")
  }

  /// Round the carried pill at `pill` (in `host`): the card behind it, the badge on its trailing top corner.
  func show(_ count: Int, round pill: CGRect, in host: NSView) {
    self.count = count
    if stack.superview !== host { host.addSubview(stack) }
    if badge.superview !== host { host.addSubview(badge) }
    let d = TabDragPreviewLayout.badgeDiameter
    let offset = TabDragPreviewLayout.rowStackOffset
    let appearance = host.effectiveAppearance
    stack.frame = pill.offsetBy(dx: offset, dy: offset)
    stack.fill = app.palette.background
    stack.needsLayout = true
    // Kept inside the strip's own height (the carried pill rides near its top).
    badge.frame = CGRect(x: pill.maxX - d / 2, y: max(0, pill.minY - d / 3), width: d, height: d)
    badge.show(count: count, background: app.palette.background, accent: app.palette.accent, appearance: appearance)
#if DEW_E2E
    StripFeedbackProbe.carriedCount = count
#endif
  }

  func remove() {
    stack.removeFromSuperview()
    badge.removeFromSuperview()
#if DEW_E2E
    StripFeedbackProbe.carriedCount = 0
#endif
  }
}

/// A divider carried by its heading: its icon on the carried pill's card (`StripPill.lifted`'s look), an icon's size, as
/// a folder's pill is carried.
@MainActor
final class StripCarriedDivider: NSView {
  private let symbol: StripPagesList.Symbol
  private let app: AppState
  private let edges = StripCarriedCardEdges()

  init(app: AppState, divider: PageDivider) {
    self.app = app
    symbol = StripPagesList.Symbol(icon: divider.icon, fallback: PageDivider.defaultSymbol, tint: app.palette.accent)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(symbol)
    edges.install(in: self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    symbol.frame = CGRect(x: ((bounds.width - 16) / 2).rounded(), y: ((bounds.height - 16) / 2).rounded(), width: 16, height: 16)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.backgroundColor = app.palette.background.cgColor(in: appearance)
    layer?.cornerRadius = Metrics.tabRowCornerRadius
    layer?.cornerCurve = .continuous
    CATransaction.commit()
    edges.update(in: self)
  }
}

/// A pill or row held lit by what's carried (a page held for a folder of the two, a folder taking it in): the folder
/// card a held row turns into in the column, solid, the accent at 16 % with a 1.5 pt line of it
/// (`TabRow.layoutAttachOutline`), never the dashed outline a slot has.
@MainActor
final class StripHeldOutline {
  let layer = StillShapeLayer()

  init() {
    layer.lineWidth = 1.5
    layer.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "hidden": NSNull(), "bounds": NSNull(),
                     "position": NSNull()]
    layer.isHidden = true
  }

  func update(_ shows: Bool, in bounds: CGRect, accent: NSColor, appearance: NSAppearance) {
    layer.isHidden = !shows
    guard shows else { return }
    layer.frame = bounds
    layer.path = Shapes.continuous(bounds.insetBy(dx: 0.75, dy: 0.75), radius: Metrics.tabRowCornerRadius - 0.75)
    layer.fillColor = accent.opacity(0.16).cgColor(in: appearance)
    layer.strokeColor = accent.cgColor(in: appearance)
  }
}

/// An open folder without pages, while something is dragged: "Drop pages here" in a dashed outline, lit while what's
/// carried is over the drawer, as the column's open empty folder shows it (`FolderDropArea`).
@MainActor
final class StripFolderDropArea: NSView {
  private let outline = DropOutline()
  private let text = Label(labelWithString: "Drop pages here")
  private var lit = false
  private var accent: NSColor = .controlAccentColor

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(outline.layer)
    addSubview(text)
    isHidden = true
    ViewAnchors.tag(self, "strip.drawer.dropArea")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }
  /// Lit, for the strip's E2E.
  var isLit: Bool { lit }

  func show(lit: Bool, accent: NSColor) {
    guard lit != self.lit || accent != self.accent else { return }
    self.lit = lit
    self.accent = accent
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    outline.update(bounds, in: bounds, color: accent, lit: lit, appearance: effectiveAppearance)
    text.attributedStringValue = NSAttributedString(string: "Drop pages here", attributes: [
      .font: DewType.font(12, weight: .medium), .foregroundColor: accent.highlighted(.mild),
    ])
    let size = text.intrinsicContentSize
    text.frame = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: min(size.width, bounds.width),
                        height: size.height)
  }
}

/// A folder's or a divider's heading picked up, in a drawer or ☰'s list: a press moved `StripPickup.distance` lifts the
/// folder with its pages, or the divider with its pages (`StripDragged.divider`), as the column's folder and divider
/// rows are picked up (`FolderRowView`, `DividerRow`); the strip's drag takes it from there.
@MainActor
final class StripGroupPress {
  private let app: AppState
  weak var drag: StripDrag?
  weak var space: NSView?
  /// As a heading is lifted out of ☰'s list (the list gives way), and as its drag ends (the list closes).
  var lifted: (() -> Void)?
  var ended: (() -> Void)?
  private var press: (start: CGPoint, cancels: Int)?
  private var activating = StripActivatingPress()

  init(app: AppState) { self.app = app }

  private func point(_ event: NSEvent) -> CGPoint { space?.convert(event.locationInWindow, from: nil) ?? .zero }

  func accepted(_ event: NSEvent?, in window: NSWindow?) { activating.accepted(event, in: window) }

  func down(_ event: NSEvent) {
    activating.down(event)
    guard let drag else { return }
    press = (point(event), drag.cancels)
  }

  /// The entry that stands for what's carried: the folder's own pill, or the divider's (its first page stands for it,
  /// as the column's `TabDragSession.draggingTab` does).
  private func entry(for dragged: StripDragged) -> StripRowEntry? {
    switch dragged {
    case .page: return nil
    case .folder(let folder):
      guard let workspace = folder.workspace,
            let item = SidebarStripItems.items(for: workspace).first(where: { $0.id == folder.id }) else { return nil }
      return StripRowEntry(kind: .item(item), gapBefore: -1, gapAfter: -1)
    case .divider(let divider): return StripRowEntry(divider: divider)
    }
  }

  /// Returns whether the press is now a drag.
  func dragged(_ event: NSEvent, from view: NSView, carrying dragged: StripDragged) -> Bool {
    guard let press, let drag, let space, press.cancels == drag.cancels, let entry = entry(for: dragged) else { return false }
    let now = point(event)
    if drag.lifted == nil {
      // The column's pickup: 10 pt, no drag already on, nothing it never picks up; a divider's never from the press that
      // made the window key (`DividerRow`).
      guard !app.sidebar.isDragging, StripPickup.passed(from: press.start, to: now), StripPickup.lifts(dragged, app: app) else { return false }
      if case .divider = dragged, activating.isActivating { return false }
    } else if drag.lifted?.entry.id != entry.id {
      return false
    }
    let lifting = drag.lifted == nil
    drag.app = app
    drag.moved(entry, frame: space.convert(view.bounds, from: view), from: .drawer, start: press.start, to: now, app: app)
    // Only a drag that really began makes the list give way.
    guard drag.lifted?.entry.id == entry.id else { return false }
    if lifting { lifted?() }
    return true
  }

  /// Returns whether the release ended a drag.
  func up(_ event: NSEvent, carrying dragged: StripDragged) -> Bool {
    defer { press = nil }
    guard press != nil, let drag, let lifted = drag.lifted, lifted.dragged == dragged else { return false }
    let ended = drag.ended(app: app, at: point(event))
    self.ended?()
    return ended
  }
}

#if DEW_E2E
/// E2E: what the strip's drag feedback did (a trackpad's tick and a pushed cursor can't be seen from outside).
@MainActor
enum StripFeedbackProbe {
  /// Ticks fired by strip drags so far (`DragController.hapticCount`'s kin).
  static var haptics = 0
  /// The closed hand is pushed for a strip drag.
  static var closedHand = false
  /// Points the rows have scrolled themselves under held pills so far.
  static var edgeScrolled: CGFloat = 0
  /// Drops that went into a folder's pill and played its landing, by folder.
  static var landings: [UUID] = []
  /// The count the carried pill shows (0: one page, no badge).
  static var carriedCount = 0
  /// The strip's + is lit as the drag's place (`StripDrag.overMainCreate`).
  static var createLit = false
  /// Rows of ☰'s list picked up and held at their own place (`StripPagesList.PickUpHold`).
  static var listHolds = 0
  /// Landings that came to their end (the icon's bounce, the count), each once.
  static var landed = 0
  /// Landings that began while the one before was still on its way.
  static var overlapped = 0
  /// Times a release read the workspace's layout for a landing (`StripLandingSnapshot`): once at most, and not at all
  /// when none can play.
  static var landingLayouts = 0
}
#endif
