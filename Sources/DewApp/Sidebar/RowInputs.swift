import AppKit
import DewCore
import Observation
import ObjectiveC

/// The window-wide inputs every page row reads (`TabRow.Shown`): the favorite and the split, the palette, the
/// preferences the row goes by, the rename, Dew Agent's rename marks, keyboard navigation, the drag and Clean up's hover.
/// Watched once per window here, written only when they change, and handed to the list's page rows through their
/// content (`RowContent.inputs`), as the list hands them the current workspace (`RowCellCurrentWorkspace`).
///
/// Read by each row itself, that's about 16 inputs on six objects (the app, its sidebar, palette and preferences, Dew Agent's
/// rename marks, `FullKeyboardAccess`): each reused cell would track them all again, and the cell's old tracking stays on
/// all six until their next write (`StateObservation.cancel()` only sets a flag). Here a row tracks two to four
/// properties of this one object.
///
/// Kept in parts a row reads only when it needs them, as it read their sources: `isDragging` only on a hovered row,
/// `drag` only on a dragged one, `hoveringCleanUp` only on a page Clear closes; `pane` alone is what the load
/// fill reads. Each part is written only when it changes, so a row is told only of what it reads.
///
/// Fresh whenever a row reads it outside an observation's tracking (a cell given a page, an observation's comparison):
/// a source written since the last reading is read again first (`refreshIfStale`). Inside a tracking (where reading the
/// sources would track them on the row again) the row gets the last reading; its tracking is on this object, so the
/// refresh queued for the change (this turn, `UpdateCycle`) tells it.
///
/// `DEW_ROW_INPUTS_EACH=1` (or `DEW_ROWS_AFTER_SWITCH_OLD=1` / `DEW_ROW_LAYOUT_OLD=1`): the rows read the window's
/// inputs themselves, and read what they show once more on reuse.
@MainActor @Observable
final class RowInputs {
  /// What every page row reads, the same for all of them (settings, rename and keyboard mode — rare writes).
  struct Common: Equatable {
    var magicScheme = false
    var onlyColorLoadedTabIcons = false
    var pinnedSectionEnabled = false
    var renamingTabID: UUID?
    /// `FullKeyboardAccess.shared.isOn`.
    var keyboardNavigation = false
    /// The page rows' buttons as the person set them (`ButtonLayout.Place.pageRow`).
    var pageRow = PageRowLayout()
  }

  /// Palette accents read only by rows that draw an accent pill, pair, drag/attach outline, rename or active dots.
  /// Split from `Common` so Magic-mode page color updates never wake inactive, unhovered rows.
  struct PaletteColors: Equatable {
    var accent = NSColor.clear
    var accentAlt = NSColor.clear
    var neutralPage: NSColor?
  }

  /// The favorite and the split (the pill, the shown page, the load fill).
  struct Pane: Equatable {
    var favoriteOpen = false
    var splitShowsSide = false
  }

  /// A page dragged in the list (`app.sidebar.tabDrag`), as its dragged row reads it.
  struct Drag: Equatable {
    /// Over a slot (`draggedPosition`), and no row held (`TabDragSession.showsSlot`).
    var lit = false
    /// A row is held lit (a page's or a folder's, `TabDragSession.holdsRow`): the slot keeps its place, undrawn, so only
    /// the held row shows where the pages go.
    var held = false
    var subTab: Bool?
  }

  private(set) var common = Common()
  private(set) var palette = PaletteColors()
  private(set) var frameHighlight = NSColor.clear
  private(set) var pane = Pane()
  private(set) var isDragging = false
  private(set) var drag: Drag?
  private(set) var hoveringCleanUp = false
  /// The right panel shows Side pages (`sidePagesShow(_:)`), whichever workspace is current: a swipe's preview reads it
  /// (`PreviewLook`). Written only when it changes, so the panel's width, written on each step of a divider drag, doesn't
  /// wake it.
  private(set) var sidePagesShow = false
  /// The right panel is showing a non-split view (or an extension side panel's underlying non-split return view) that
  /// stays open across a workspace switch when no extension side panel shows on the destination (`nonSplitPanelStays(_:inAgents:)`):
  /// a swipe's preview reads it (`PreviewLook`).
  private(set) var nonSplitPanelStays = false
  /// Same for entering the Agents hub (which has no Ask Dew quick-access panel, so Ask Dew never blocks its side page).
  private(set) var nonSplitPanelStaysInAgents = false
  /// An extension side panel is currently showing (or opening) in the right panel (`extensionSidePanelActive(_:)`).
  /// Kept here so `PreviewLook` never reads `rightPanel.isShowingOrOpening` directly during a divider drag.
  private(set) var extensionSidePanelActive = false
  /// The main page whose row a dragged page held over its middle would pair with (`TabDragSession.attachTarget`): that
  /// row draws the lit dashed outline (`AttachDropOutline`). Rows don't read it: each reads its own flag
  /// (`isAttachTarget`), so a held page crossing a row's middle wakes the two rows involved, not every row in view.
  @ObservationIgnored private(set) var attachTargetID: UUID?
  /// Each row's flag, by its page's id, made as a row first reads it and kept (a row observing a flag dropped from here
  /// would never hear of its page's next turn).
  @ObservationIgnored private var attachFlags: [UUID: AttachFlag] = [:]

  /// One row's "a held page would pair with this one", observed by that row alone.
  @MainActor @Observable
  final class AttachFlag {
    fileprivate(set) var on: Bool
    init(_ on: Bool) { self.on = on }
  }

  /// A held page would pair with `pageID`'s row (`attachTargetID == pageID`), tracked on that page's own flag.
  func isAttachTarget(_ pageID: UUID) -> Bool {
    if let flag = attachFlags[pageID] { return flag.on }
    let flag = AttachFlag(attachTargetID == pageID)
    attachFlags[pageID] = flag
    return flag.on
  }

  @ObservationIgnored private weak var app: AppState?
  /// A source was written since the last reading.
  @ObservationIgnored private var stale = false
  @ObservationIgnored private var queued = false
  /// The reading whose tracking is the live one (an older one's change does nothing).
  @ObservationIgnored private var generation = 0

  static let off: Bool = SidebarDragFixes.rowsAfterSwitchOld || SidebarDragFixes.rowLayoutOld
    || ProcessInfo.processInfo.environment["DEW_ROW_INPUTS_EACH"] == "1"

  /// The window's (one per `AppState`); nil with `DEW_ROW_INPUTS_EACH=1`.
  static func of(_ app: AppState) -> RowInputs? {
    guard !off else { return nil }
    if let inputs = objc_getAssociatedObject(app, &rowInputsKey) as? RowInputs { return inputs }
    let inputs = RowInputs(app)
    objc_setAssociatedObject(app, &rowInputsKey, inputs, .OBJC_ASSOCIATION_RETAIN)
    return inputs
  }

  private init(_ app: AppState) {
    self.app = app
    read()
  }

  /// Each workspace's facts its page rows read (`RowSpace`), by workspace.
  @ObservationIgnored private var spaces: [ObjectIdentifier: RowSpace] = [:]

  /// `workspace`'s facts for its page rows (its focused pane, select mode), watched once here for all of them, fresh.
  /// Made only outside an observation's tracking (a row given a page reads it there first): made inside one, what it reads
  /// would be tracked on the row too. Nil then, for no workspace and with `DEW_ROW_FACTS_EACH=1`: the row reads the
  /// workspace itself, as before.
  func space(for workspace: Workspace?) -> RowSpace? {
    guard !RowSpace.off, let workspace else { return nil }
    let key = ObjectIdentifier(workspace)
    if let space = spaces[key], space.workspace === workspace {
      space.refreshIfStale()
      return space
    }
    guard StateObservation.trackingDepth == 0 else { return nil }
    // A workspace gone: its facts go (a new one may have its address).
    spaces = spaces.filter { $0.value.workspace != nil }
    let space = RowSpace(workspace)
    spaces[key] = space
    return space
  }

  /// Reads the sources again if one was written since: before a row reads this outside a tracking.
  func refreshIfStale() {
    guard stale, StateObservation.trackingDepth == 0 else { return }
    read()
  }

  private func markStale() {
    stale = true
    guard !queued else { return }
    queued = true
    UpdateCycle.shared.enqueue { [weak self] in
      guard let self else { return }
      self.queued = false
      // Read again even when a row already did: one read in the change's own notice (before the value is set) would
      // have read the old one.
      self.read()
    }
  }

  /// Reads every source, tracking them (once, here, for all the rows), and writes each part that changed.
  private func read() {
    guard let app else { return }
    stale = false
    generation &+= 1
    let mine = generation
    if ViewCounts.isOn { ViewCounts.fires["RowInputs.read", default: 0] += 1 }
    let now = withObservationTracking { Self.sources(app) } onChange: { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == mine else { return }
        self.markStale()
      }
    }
    if common != now.common { common = now.common }
    if palette != now.palette { palette = now.palette }
    if frameHighlight != now.frameHighlight { frameHighlight = now.frameHighlight }
    if pane != now.pane { pane = now.pane }
    let dragEnded = isDragging && !now.isDragging
    if isDragging != now.isDragging { isDragging = now.isDragging }
    if drag != now.drag { drag = now.drag }
    if hoveringCleanUp != now.hoveringCleanUp { hoveringCleanUp = now.hoveringCleanUp }
    if sidePagesShow != now.sidePagesShow { sidePagesShow = now.sidePagesShow }
    if nonSplitPanelStays != now.nonSplitPanelStays { nonSplitPanelStays = now.nonSplitPanelStays }
    if nonSplitPanelStaysInAgents != now.nonSplitPanelStaysInAgents { nonSplitPanelStaysInAgents = now.nonSplitPanelStaysInAgents }
    if extensionSidePanelActive != now.extensionSidePanelActive { extensionSidePanelActive = now.extensionSidePanelActive }
    if attachTargetID != now.attachTargetID {
      if let old = attachTargetID { attachFlags[old]?.on = false }
      attachTargetID = now.attachTargetID
      if let new = now.attachTargetID { attachFlags[new]?.on = true }
    }
    // A drag's end: flags of pages that are gone (closed, done) go; the rest stay, so no live row loses its flag.
    if dragEnded { attachFlags = attachFlags.filter { id, flag in flag.on || app.library.tab(withID: id) != nil } }
  }

  /// The sources, read as `TabRow.Shown` reads them.
  private static func sources(_ app: AppState) -> (common: Common, palette: PaletteColors, frameHighlight: NSColor,
                                                   pane: Pane, isDragging: Bool, drag: Drag?, hoveringCleanUp: Bool,
                                                   attachTargetID: UUID?, sidePagesShow: Bool,
                                                   nonSplitPanelStays: Bool, nonSplitPanelStaysInAgents: Bool,
                                                   extensionSidePanelActive: Bool) {
    let appPalette = app.palette
    var common = Common()
    common.magicScheme = app.effectiveTheme.setting == .magic
    common.onlyColorLoadedTabIcons = app.preferences.onlyColorLoadedTabIcons
    common.pinnedSectionEnabled = app.preferences.pinnedSectionEnabled
    common.renamingTabID = app.sidebar.renamingTabID
    common.keyboardNavigation = FullKeyboardAccess.shared.isOn
    common.pageRow = PageRowLayout(app.preferences.buttonLayout)
    let palette = PaletteColors(accent: appPalette.accent, accentAlt: appPalette.accentAlt, neutralPage: appPalette.neutralSelection?.page)
    let frameHighlight = appPalette.frameHighlight
    let pane = Pane(favoriteOpen: app.activeFavorite != nil, splitShowsSide: app.splitScreenWillShowSideTab)
    let session = app.sidebar.tabDrag
    let drag = session.map {
      Drag(lit: $0.showsSlot, held: ($0.draggedPosition != nil && $0.holdsRow) || $0.hoveredTarget == .pinnedSection,
           subTab: $0.draggedIsSubTab)
    }
    return (common, palette, frameHighlight, pane, app.sidebar.isDragging, drag, app.sidebar.hoveringCleanUp, session?.attachTarget?.id,
            sidePagesShow(app), nonSplitPanelStays(app, inAgents: false), nonSplitPanelStays(app, inAgents: true),
            extensionSidePanelActive(app))
  }

  /// The right panel is open (or opening) on Side pages, not a hover peek (`AppState.splitScreenWillShowSideTab`
  /// without the current workspace's Side page).
  static func sidePagesShow(_ app: AppState) -> Bool {
    let panel = app.rightPanel
    return panel.isShowingOrOpening && !panel.showHover && panel.sideViewType == .sideWebView
  }

  /// A non-split right panel (Downloads, Extensions, Cheat Sheet, extension popup, or Ask Dew when it won't
  /// auto-collapse) — or an extension side panel's underlying non-split return view — stays open across a workspace
  /// switch when no extension side panel shows on the destination. In the Agents hub, Ask Dew always closes on entry.
  static func nonSplitPanelStays(_ app: AppState, inAgents: Bool = false) -> Bool {
    app.rightPanel.nonSplitPanelStaysOnSwitch(
      enteringAgents: inAgents,
      autoCollapseAskDew: app.preferences.autoCollapseAskDew,
      holdsAskDewOpen: app.holdsAskDewOpen,
      extensionSidePanelShowsOnDestination: false
    )
  }

  /// An extension side panel is currently showing (or opening) in the right panel, not a hover peek.
  static func extensionSidePanelActive(_ app: AppState) -> Bool {
    let panel = app.rightPanel
    return panel.isShowingOrOpening && !panel.showHover && panel.extensionSidePanelID != nil
  }
}

nonisolated(unsafe) private var rowInputsKey: UInt8 = 0

/// One workspace's facts its page rows read (`TabRow.Shown`), as plain values written only when they change:
/// whether its side pane has the keyboard (`liveState.focusedOn`) and its select mode's pages (`liveState.selection`).
///
/// Each row read those on the workspace itself, so a write of either woke every row of the workspace, the same value too:
/// ⌘T and a page shown write `focusedOn = .primary` as it already is (`BrowserActions.goToTab`), and a drop or a folder
/// move writes `selection = []` to an empty selection. Each woken row read its ~30 inputs again to find nothing changed.
/// Now that write wakes this one reading, and a row is told only when the value changes. Only the rows in a pane read
/// the focused pane at all (`TabRow.activeInList`): what the rows show changes only for those.
///
/// Read as `RowInputs` is: fresh outside a tracking (`refreshIfStale`), as last read inside one, the refresh queued
/// for the change (this turn, `UpdateCycle`) telling the rows.
///
/// `DEW_ROW_FACTS_EACH=1` (or `DEW_ROW_INPUTS_EACH=1`, the lane's earlier switch): the rows read the workspace, as before.
@MainActor @Observable
final class RowSpace {
  /// The side pane has the keyboard (`focusedOn == .secondary`).
  private(set) var focusSecondary = false
  /// Select mode's pages, by identity (`selection`; empty: not in select mode).
  private(set) var selection: Set<ObjectIdentifier> = []
  /// Its pairs (`Workspace.attachedSide(of:)`): each main page's id with its side page's, none in Agents. A row reads
  /// its own page's entry (`side(of:)`), so pairing or separating two pages wakes the rows once, here, and no row scans the
  /// workspace's pages itself.
  private(set) var pairs: [UUID: UUID] = [:]

  @ObservationIgnored private(set) weak var workspace: Workspace?
  /// The side pages in `pairs`, by their main page's id.
  @ObservationIgnored private var pairPages: [UUID: BrowserTab] = [:]

  /// The side page attached to `main` (read from `pairs`, which tracks the change).
  func side(of main: BrowserTab) -> BrowserTab? {
    guard let id = pairs[main.id], let side = pairPages[main.id], side.id == id else { return nil }
    return side
  }
  /// The selected pages themselves, kept so no identity in `selection` is a new page's while it's listed.
  @ObservationIgnored private var selected: [BrowserTab] = []
  @ObservationIgnored private var stale = false
  @ObservationIgnored private var queued = false
  @ObservationIgnored private var generation = 0

  static let off = RowInputs.off || ProcessInfo.processInfo.environment["DEW_ROW_FACTS_EACH"] == "1"

  init(_ workspace: Workspace) {
    self.workspace = workspace
    read()
  }

  /// Reads the workspace again if it was written since: before a row reads this outside a tracking.
  func refreshIfStale() {
    guard stale, StateObservation.trackingDepth == 0 else { return }
    read()
  }

  private func markStale() {
    stale = true
    guard !queued else { return }
    queued = true
    UpdateCycle.shared.enqueue { [weak self] in
      guard let self else { return }
      self.queued = false
      self.read()
    }
  }

  /// Reads the workspace, tracking it (once, here, for all its rows), and writes each value that changed.
  private func read() {
    guard let workspace else { return }
    stale = false
    generation &+= 1
    let mine = generation
    if ViewCounts.isOn { ViewCounts.fires["RowSpace.read", default: 0] += 1 }
    let now = withObservationTracking {
      (workspace.liveState.focusedOn == .secondary, workspace.liveState.selection, Self.pairs(of: workspace))
    } onChange: { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == mine else { return }
        self.markStale()
      }
    }
    if focusSecondary != now.0 { focusSecondary = now.0 }
    let ids = Set(now.1.map { ObjectIdentifier($0) })
    if selection != ids { selection = ids }
    selected = now.1
    pairPages = now.2
    let pairIDs = now.2.mapValues(\.id)
    if pairs != pairIDs { pairs = pairIDs }
  }

  /// Each main page's side page (`Workspace.attachedSide(of:)`: the first side page in the workspace's order attached to
  /// it, not being closed), by the main page's id: none in Agents. One pass over the pages for the side pages, one for the
  /// main pages they name.
  static func pairs(of workspace: Workspace) -> [UUID: BrowserTab] {
    guard !workspace.isAgents else { return [:] }
    let tabs = workspace.tabs
    var firstSide: [UUID: BrowserTab] = [:]
    for tab in tabs where tab.displayInSideView {
      guard let id = tab.attachedToID, firstSide[id] == nil, !tab.liveState.pendingDeletion else { continue }
      firstSide[id] = tab
    }
    guard !firstSide.isEmpty else { return [:] }
    var pairs: [UUID: BrowserTab] = [:]
    for main in tabs where !main.displayInSideView {
      if let side = firstSide[main.id] { pairs[main.id] = side }
    }
    return pairs
  }
}
