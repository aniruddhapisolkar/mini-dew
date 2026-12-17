import AppKit
import DewCore

// The sidebar list's rows as AppKit views; the table, its controller and its drag and scroll logic are in
// TabListTable.swift. A row's content is a description the cell applies to the view it already has (a recycled cell
// keeps its row view): no view is built per configure.

/// What a row shows: the list hands it to a cell (`HostingCellView.set`) or a pinned copy (`RowHost.setFresh`).
struct RowContent {
  enum Kind {
    case page(BrowserTab, TabListSection, isSubTab: Bool, card: SidebarRow.CardEdges?)
    case folder(PageFolder, card: SidebarRow.CardEdges?)
    case sectionLabel(TabListSection, atTop: Bool)
    case createPage(TabListSection?, hidesForDrag: Bool = false)
    case divider(PageDivider, PageFolder, card: SidebarRow.CardEdges?)
    /// `workspace`: the list's (`EmptyDropArea.workspace`: whether it's Quick's own line).
    case emptyDropArea(TabListSection, workspace: Workspace?)
    case folderDropArea(PageFolder, card: SidebarRow.CardEdges)
    /// A section's anchored unit stuck or pinned on its part's edge (`makeAnchoredCopy`).
    case anchored(TabListSection, titleAtTop: Bool?, unit: Bool, line: Bool, lineAtTop: Bool, lineFollowsHeader: Bool = false, pinDrag: Bool = false, dragging: Bool = false, workspace: Workspace?)
    /// The Pinned section's end: its Tidy and Clear line (`WorkspaceActionsRow` in the list).
    case actions(Workspace, atTop: Bool)
    /// "Drop here to lock"; `taken`: only its room past a page's row, drawn empty (the page's row took its place).
    /// `workspace`: the list's (`LockDropAreaCell(workspace:)`).
    case pinDropArea(taken: Bool, workspace: Workspace?)
    /// The Agents hub's New chat and a section's label.
    case newChat
    /// "Agents at work", above New chat.
    case liveWall
    case hubHeader(AgentHubSection, count: Int)
    case notBuilt(String)
  }

  let app: AppState
  let kind: Kind
  /// A page row's title, address, favicon and load as the list's feed last took them (`SidebarRowFeed`); nil for other
  /// rows and with `DEW_ROW_UPDATES_EACH=1` (the row reads its page itself).
  var shown: RowShownFields?
  /// The window's current workspace as the cell gives it to a page row (`RowCellCurrentWorkspace`); nil for other rows
  /// and with `DEW_ROWS_AFTER_SWITCH_OLD=1` (the row reads the window's).
  var cellCurrent: RowCellCurrentWorkspace?
  /// The window's inputs as the list watches them for its page rows (`RowInputs`, the same object for every row);
  /// nil for other rows and with `DEW_ROW_INPUTS_EACH=1` (the row reads the window's).
  var inputs: RowInputs?
  /// A row with the same identity in every workspace (a section's title, the line, New Page, a drop area) starts afresh
  /// in another workspace's list: a different key, no view reused.
  var switchKey = 0
  /// A swipe preview's page row (`TabRow.drawOnly`): drawn only, observing only while its preview is on screen;
  /// false for the list's rows and with `DEW_PREVIEW_ROWS_FULL=1`. A preview's folder and divider rows are always drawn
  /// only (`FolderRow.drawOnly`): a full copy acted on the list's rename, peek and icon picker beside the real row.
  var drawOnly = false
  /// A copy VoiceOver doesn't read (`.accessibilityHidden(true)`): its host shows no children.
  var accessibilityHidden = false

  /// Applies itself to `current` when it's the right kind, else makes a view.
  @MainActor func view(reusing current: NSView?) -> NSView {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cell.content", launchTally) }
    switch kind {
    case let .page(tab, section, isSubTab, card):
      if let card {
        if let carded = current as? CardedTabRow {
          carded.row.show(tab, section: section, isSubTab: isSubTab, feed: shown, cellCurrent: cellCurrent, inputs: inputs)
          carded.show(card)
          return carded
        }
        let row = TabRow(app: app, tab: tab, section: section, isSubTab: isSubTab, feed: shown, cellCurrent: cellCurrent,
                             inputs: inputs, drawOnly: drawOnly)
        return CardedTabRow(app: app, row: row, edges: card)
      }
      if let row = current as? TabRow {
        row.show(tab, section: section, isSubTab: isSubTab, feed: shown, cellCurrent: cellCurrent, inputs: inputs)
        return row
      }
      return TabRow(app: app, tab: tab, section: section, isSubTab: isSubTab, feed: shown, cellCurrent: cellCurrent,
                        inputs: inputs, drawOnly: drawOnly)
    case let .folder(folder, card):
      if let card {
        if let carded = current as? CardedFolderRow, carded.row.drawOnly == drawOnly {
          carded.row.show(folder)
          carded.show(card)
          return carded
        }
        return CardedFolderRow(app: app, row: FolderRow(app: app, folder: folder, drawOnly: drawOnly), edges: card)
      }
      if let row = current as? FolderRow, row.drawOnly == drawOnly {
        row.show(folder)
        return row
      }
      return FolderRow(app: app, folder: folder, drawOnly: drawOnly)
    case let .sectionLabel(section, atTop):
      if let label = current as? SectionLabel {
        label.show(section, atTop: atTop)
        return label
      }
      return SectionLabel(app: app, section: section, atTop: atTop)
    case let .createPage(section, hidesForDrag):
      if let row = current as? CreatePageRow {
        row.show(section, hidesForDrag: hidesForDrag)
        return row
      }
      let row = CreatePageRow(app: app, section: section)
      if hidesForDrag { row.show(section, hidesForDrag: true) }
      return row
    case let .divider(divider, folder, card):
      if let row = current as? DividerRow, row.drawOnly == drawOnly {
        row.show(divider, folder: folder, card: card)
        return row
      }
      return DividerRow(app: app, divider: divider, folder: folder, card: card, drawOnly: drawOnly)
    case let .emptyDropArea(section, workspace):
      let area = (current as? EmptyDropArea) ?? EmptyDropArea(app: app, section: section)
      area.show(section)
      area.workspace = workspace
      return area
    case let .folderDropArea(folder, card):
      if let area = current as? FolderDropArea {
        area.show(folder, card: card)
        return area
      }
      return FolderDropArea(app: app, folder: folder, card: card)
    case let .anchored(section, titleAtTop, unit, line, lineAtTop, lineFollowsHeader, pinDrag, dragging, workspace):
      let copy = (current as? AnchoredCopy) ?? AnchoredCopy(app: app)
      copy.show(section, titleAtTop: titleAtTop, unit: unit, line: line, lineAtTop: lineAtTop,
                lineFollowsHeader: lineFollowsHeader, pinDrag: pinDrag, dragging: dragging, workspace: workspace)
      return copy
    case let .actions(workspace, atTop):
      if let row = current as? ActionsListRow {
        row.show(workspace: workspace, atTop: atTop)
        return row
      }
      return ActionsListRow(app: app, workspace: workspace, atTop: atTop)
    case let .pinDropArea(taken, workspace):
      // Taken: the room left by the page's row, which took its place (`if !taken { LockDropAreaCell(workspace:) }`).
      if taken { return current.flatMap { type(of: $0) == NSView.self ? $0 : nil } ?? NSView() }
      let area = (current as? PinDropArea) ?? PinDropArea(app: app)
      area.workspace = workspace
      area.appeared()
      return area
    case .newChat, .liveWall, .hubHeader:
      // The Agents hub's rows are the private side's (`SidebarExtras.hubRow`); without it, an empty row.
      return AppExtras.sidebar?.hubRow(kind, reusing: current, app: app)
        ?? current.flatMap { type(of: $0) == NSView.self ? $0 : nil } ?? NSView()
    case .notBuilt(let what):
      Stub.notBuilt(what)
      return current.flatMap { $0 is TabRow || $0 is CardedTabRow || $0 is FolderRow || $0 is SectionLabel || $0 is CreatePageRow
        || $0 is DividerRow || $0 is CardedFolderRow || $0 is EmptyDropArea || $0 is FolderDropArea
        || $0 is ActionsListRow || $0 is PinDropArea || AppExtras.sidebar?.isHubRow($0) == true ? nil : $0 } ?? NSView()
    }
  }
}

/// The view a pinned row's copy is drawn in (`TabListContainerView.Part`).
final class RowHost: NSView, PixelRoot {
  private var content: NSView?

  /// Before it's added: sized by the list, not by its content.
  func prepare() {}

  /// Counted in `rowHostsJoinedWindow`.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { SidebarCellCounters.rowHostsJoinedWindow += 1 }
  }

  /// The copy it shows is hidden from VoiceOver (`RowContent.accessibilityHidden`).
  private var hidesFromAccessibility = false

  override func accessibilityChildren() -> [Any]? { hidesFromAccessibility ? [] : super.accessibilityChildren() }

  /// Shows `content` afresh (a copy never starts out hovered).
  func setFresh(_ row: RowContent) {
    hidesFromAccessibility = row.accessibilityHidden
    content?.removeFromSuperview()
    let view = row.view(reusing: nil)
    view.frame = bounds
    view.autoresizingMask = [.width, .height]
    addSubview(view)
    content = view
  }

  /// Updates the existing view in place when compatible (e.g. stuck header entering/leaving drag mode so `+ New Page`
  /// plays its slide-out transition instead of snapping on a freshly constructed view).
  func update(_ row: RowContent) {
    hidesFromAccessibility = row.accessibilityHidden
    let view = row.view(reusing: content)
    if view !== content {
      content?.removeFromSuperview()
      view.frame = bounds
      view.autoresizingMask = [.width, .height]
      addSubview(view)
      content = view
    }
  }

  /// Empties the host when a stuck copy or drop box is hidden.
  func clear() {
    content?.removeFromSuperview()
    content = nil
    hidesFromAccessibility = false
  }
}

/// Reusable table cell holding a row's view.
final class HostingCellView: NSTableCellView, PixelRoot {
  private var content: NSView?
  /// The row it was last given (tests: `rowsMismatchFreshReading`).
  var rowID: SidebarRow.RowID?
  /// The window's current workspace as its page rows read it (`RowCellCurrentWorkspace`).
  private(set) var current = RowCellCurrentWorkspace()

  /// Its current workspace for a row it's given: the one it has if it's `workspace`, else a new one. Written, the one
  /// it has would draw the row it showed until now again (the write comes inside the list's layout pass, before the new
  /// row replaces the old one).
  func current(for workspace: Workspace?) -> RowCellCurrentWorkspace {
    if current.id != workspace?.id { current = RowCellCurrentWorkspace(workspace) }
    return current
  }

  init(identifier: NSUserInterfaceItemIdentifier) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cell.init", launchTally) }
    super.init(frame: .zero)
    self.identifier = identifier
    wantsLayer = true
    SidebarCellCounters.cellsMade += 1
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The page row it shows, on a folder's card or not.
  var pageRow: TabRow? { (content as? TabRow) ?? (content as? CardedTabRow)?.row }

  /// The switch key of the row last shown (`RowContent.switchKey`).
  private var shownKey = 0

  func set(_ row: RowContent) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cell.set", launchTally) }
    SidebarCellCounters.configures += 1
    let view = row.view(reusing: row.switchKey == shownKey ? content : nil)
    shownKey = row.switchKey
    if view !== content {
      content?.removeFromSuperview()
      content = view
      addSubview(view)
    }
    placeContent()
  }

  /// The row at the cell's bounds, where the table puts it: a row under a section's 24.5 / 32.5 pt label starts on a
  /// half point and stays there, its content laid out on a pixel grid from its own corner (`PixelRoot`). (Moved to a
  /// whole window pixel until 20 Nov, the rows sat a pixel low.)
  private func placeContent() {
    guard let content else { return }
    if content.frame != bounds { content.frame = bounds }
  }

  // Launch tally: the cell and its row joining the window (layers, tracking areas, tooltips), and its tracking areas.
  // Counted in `rowHostsJoinedWindow` (UISidebarSwitchRowsTests): the cell is what stays in the window when a switch
  // gives it its new row in place (`giveRowsInPlace`); its row view inside may be another (`set`), which has no
  // accessibility focus to render.
  override func viewDidMoveToWindow() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cell.moveToWindow", launchTally) }
    super.viewDidMoveToWindow()
    if window != nil { SidebarCellCounters.rowHostsJoinedWindow += 1 }
    placeContent()
  }

  override func updateTrackingAreas() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cell.trackingAreas", launchTally) }
    super.updateTrackingAreas()
  }

  /// What marked the cell as needing layout, by the call stack (perf harness only, nil as shipped: one check per
  /// invalidation).
  override var needsLayout: Bool {
    didSet {
      guard needsLayout, !oldValue, SidebarCellCounters.invalidations != nil else { return }
      SidebarCellCounters.invalidations?[SidebarCellCounters.stack(skipping: 2, depth: 16), default: 0] += 1
    }
  }

  /// Counted for the shell-perf trials (`SidebarCellCounters.layouts`).
  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("cell.layout", launchTally) }
    SidebarCellCounters.layouts += 1
    SidebarCellCounters.distinct?.insert(ObjectIdentifier(self))
    let t0 = CACurrentMediaTime()
    super.layout()
    placeContent()
    SidebarCellCounters.layoutMs += (CACurrentMediaTime() - t0) * 1000
    SwitchCost.add("layout.rows", ms: (CACurrentMediaTime() - t0) * 1000)
  }
}

extension TabListController {
  func makeCreatePageRow(_ section: TabListSection) -> RowContent {
    RowContent(app: app, kind: .createPage(section))
  }

  func makeAnchoredCopy(_ section: TabListSection, titleAtTop: Bool?, unit: Bool, line: Bool, lineAtTop: Bool,
                        lineFollowsHeader: Bool = false, pinDrag: Bool = false, dragging: Bool = false) -> RowContent {
    RowContent(app: app, kind: .anchored(section, titleAtTop: titleAtTop, unit: unit, line: line, lineAtTop: lineAtTop,
                                         lineFollowsHeader: lineFollowsHeader, pinDrag: pinDrag, dragging: dragging, workspace: workspace))
  }

  /// The copy of `section`'s label stuck on a part's top edge (Main's title over the revealed "Drop here to lock" too):
  /// VoiceOver reads the rows themselves, not their copy (`.accessibilityHidden(true)`).
  func makeSectionLabelRow(_ section: TabListSection, atTop: Bool) -> RowContent {
    var content = RowContent(app: app, kind: .sectionLabel(section, atTop: atTop))
    content.accessibilityHidden = true
    return content
  }

  /// "Drop here to lock" held in Main's stuck header while it's revealed (`stickyDrop`); nothing without a workspace.
  func makeStuckDropCopy() -> RowContent {
    guard let workspace else { return RowContent(app: app, kind: .pinDropArea(taken: true, workspace: nil)) }
    var content = RowContent(app: app, kind: .pinDropArea(taken: false, workspace: workspace))
    content.accessibilityHidden = true
    return content
  }

  /// A cell's row. A row with the same identity in every workspace (a section's title, the line with Tidy and Clear,
  /// New Page, a drop area) starts afresh in another workspace's list, as a new cell did: no state or hover carried
  /// over from the last workspace's row in the cell it reuses. `shown`: a page row's fields as the feed last took them.
  /// `current`: the window's current workspace as the cell gives it to its page rows, nil with
  /// `DEW_ROWS_AFTER_SWITCH_OLD=1`. A page row also gets the window's inputs, watched once for all of them
  /// (`RowInputs`).
  func makeRowContent(for row: SidebarRow, atTop: Bool, shown: RowShownFields?,
                      current: RowCellCurrentWorkspace?) -> RowContent {
    var content = makeRowContentKind(for: row, atTop: atTop)
    content.switchKey = row.id.tabID == nil ? generation : 0
    content.shown = shown
    content.cellCurrent = current
    if case .page = content.kind { content.inputs = RowInputs.of(app) }
    return content
  }

  private func makeRowContentKind(for row: SidebarRow, atTop: Bool) -> RowContent {
    switch row.kind {
    case .tab(let tab, let section):
      return RowContent(app: app, kind: .page(tab, section, isSubTab: AgentHub.drawsAsSubTab(tab, card: row.card), card: row.card))
    case .header(let section): return RowContent(app: app, kind: .sectionLabel(section, atTop: atTop))
    case .actions:
      // (Nothing without the list's workspace.)
      guard let workspace else { return RowContent(app: app, kind: .notBuilt("the Tidy and Clear line without a workspace")) }
      return RowContent(app: app, kind: .actions(workspace, atTop: atTop))
    case .pinDropArea(let taken): return RowContent(app: app, kind: .pinDropArea(taken: taken, workspace: workspace))
    case .createPage(let section):
      return RowContent(app: app, kind: .createPage(section, hidesForDrag: app.sidebar.tabDrag != nil))
    case .emptyDropArea(let section): return RowContent(app: app, kind: .emptyDropArea(section, workspace: workspace))
    case .folder(let folder): return RowContent(app: app, kind: .folder(folder, card: row.card))
    case .divider(let divider, let folder): return RowContent(app: app, kind: .divider(divider, folder, card: row.card))
    case .folderDropArea(let folder): return RowContent(app: app, kind: .folderDropArea(folder, card: row.card ?? .init(top: true, bottom: true)))
    case .newChat: return RowContent(app: app, kind: .newChat)
    case .liveWall: return RowContent(app: app, kind: .liveWall)
    case let .hubHeader(section, count): return RowContent(app: app, kind: .hubHeader(section, count: count))
    }
  }
}

/// `makeAnchoredCopy`: the part's title stuck above (`titleAtTop`), then the section's line when it has one, then its
/// New Page button; hidden from VoiceOver, which reads the rows themselves.
@MainActor
final class AnchoredCopy: NSView {
  private let app: AppState
  private var title: SectionLabel?
  /// Main's Tidy and Clear line, or Side's line over its pinned pages.
  private var lineView: NSView?
  private var create: CreatePageRow?
  private var titleAtTop: Bool?
  private var unit = true
  private var line = false
  private var lineAtTop = false
  private var lineFollowsHeader = false
  private var pinDrag = false
  private var dragging = false
  private var section: TabListSection = .main

  init(app: AppState) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("anchoredCopy.init", launchTally) }
    self.app = app
    super.init(frame: .zero)
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// (`.accessibilityHidden(true)`: VoiceOver reads the rows themselves, not their copy.)
  override func accessibilityChildren() -> [Any]? { [] }

  func show(_ section: TabListSection, titleAtTop: Bool?, unit: Bool, line: Bool, lineAtTop: Bool,
            lineFollowsHeader: Bool = false, pinDrag: Bool = false, dragging: Bool = false, workspace: Workspace?) {
    self.section = section
    self.titleAtTop = titleAtTop
    self.unit = unit
    self.line = line
    self.lineAtTop = lineAtTop
    self.lineFollowsHeader = lineFollowsHeader
    self.pinDrag = pinDrag
    self.dragging = dragging
    if let titleAtTop {
      if let title { title.show(section, atTop: titleAtTop) } else {
        let view = SectionLabel(app: app, section: section, atTop: titleAtTop)
        addSubview(view)
        title = view
      }
    } else {
      title?.removeFromSuperview()
      title = nil
    }
    // (Main's line only with the list's workspace; during an eligible drag it morphs in-place into PinDropArea.)
    if unit, line, section == .main, let workspace {
      if pinDrag {
        if let area = lineView as? PinDropArea {
          area.workspace = workspace
        } else {
          lineView?.removeFromSuperview()
          let area = PinDropArea(app: app)
          area.workspace = workspace
          addSubview(area)
          lineView = area
        }
      } else if let row = lineView as? ActionsListRow {
        row.show(workspace: workspace, atTop: lineAtTop)
      } else {
        lineView?.removeFromSuperview()
        let row = ActionsListRow(app: app, workspace: workspace, atTop: lineAtTop)
        addSubview(row)
        lineView = row
      }
    } else {
      lineView?.removeFromSuperview()
      lineView = nil
    }
    if unit {
      if let create { create.show(section, hidesForDrag: dragging) } else {
        let view = CreatePageRow(app: app, section: section)
        if dragging { view.show(section, hidesForDrag: true) }
        addSubview(view)
        create = view
      }
    } else {
      create?.removeFromSuperview()
      create = nil
    }
    needsLayout = true
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("anchoredCopy.layout", launchTally) }
    super.layout()
    var y: CGFloat = 0
    if let title, let titleAtTop {
      let h = TabListRowMetrics.dividerHeight(atTop: titleAtTop)
      title.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
      y += h
    }
    if let lineView {
      let h = pinDrag
        ? TabListRowMetrics.inPlacePinDropHeight(atTop: lineAtTop, followsHeader: lineFollowsHeader, hasCreatePage: create != nil)
        : TabListRowMetrics.actionsRowHeight(atTop: lineAtTop, followsHeader: lineFollowsHeader)
      lineView.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
      y += h
    }
    let createH = pinDrag ? TabListRowMetrics.mainDragStripHeight(atTop: lineAtTop) : RowSize.pitch
    create?.frame = CGRect(x: 0, y: y, width: bounds.width, height: createH)
  }
}

/// The empty drop area's height: the rows take the same `TabListRowMetrics.emptyDropAreaHeight` through
/// `TabListController`; shared E2E suites read it by this name.
enum EmptyTabsDropAreaView {
  @MainActor
  static func height(for section: TabListSection, width: CGFloat, icon: Bool = false, quick: Bool = false,
                     quickKeys: String? = nil) -> CGFloat {
    TabListRowMetrics.emptyDropAreaHeight(for: section, width: width, icon: icon, quick: quick, quickKeys: quickKeys)
  }
}
