import AppKit
import DewCore

/// Task Manager (Window › Task Manager, the command bar, Dew Agent's run): each loaded page, each running extension and
/// Dew's own processes with their memory, CPU and process ID, heaviest first, refreshed every 2 s while it's on screen.
/// Pick rows, then Unload (pages stay in their list and load again when opened) or End process (the pages in it load
/// again when shown). One window for the app.
///
/// In Dew's look: the window's frame glass (`FrameBackground`, a mini-window's), the title and Settings' search field on
/// the stoplights' row, the list in one Settings card (design rule K14: primary 4.5 % with a primary 8 % edge, r10)
/// whose rows are a list page's (`SelectableRow`: 13 pt, 14 pt in, the accent at 12 % picked and 6 % hovered, hairlines
/// from the text edge), its column names the card's own small labels (12 pt semibold), and the two actions on raised
/// keys at the bottom right, one width (design rules K3, K7, G14): End process, gray until it's hovered (raspberry, a
/// danger the person didn't ask for first), and Unload, the main one.
@MainActor
final class TaskManagerWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
  private static var current: TaskManagerWindow?

  /// Opens it, or brings it to the front. One left from another account's data (it lists that account's pages) closes.
  static func show(app: AppState) {
    if let current, current.services !== app.services { closeShown() }
    if let current {
      current.window.makeKeyAndOrderFront(nil)
      current.refreshSoon()
      return
    }
    let made = TaskManagerWindow(app: app)
    current = made
    made.window.makeKeyAndOrderFront(nil)
    made.startRefreshing()
  }

  /// The one open now (tests).
  static var shown: TaskManagerWindow? { current }

  /// Closes it (an account switch: it lists the account's pages), its refreshes with it.
  static func closeShown() {
    guard let current else { return }
    current.refresher?.cancel()
    current.window.close()
    Self.current = nil
  }

  let window: NSWindow
  private let app: AppState
  private let services: AppServices
  private let root: TaskManagerView
  private var table: NSTableView { root.table }
  private var refresher: Task<Void, Never>?
  /// The list as last taken, and the rows shown (searched and sorted).
  private(set) var list: TaskList?
  private(set) var rows: [TaskList.Row] = []
  /// The picked rows, by id, kept across refreshes.
  private var pickedIDs: Set<String> = []
  private var settingRows = false
  /// The theme's light or dark, followed while it's open.
  private var appearanceObservation: StateObservation?
  /// The column the rows are sorted by, and which way: the heaviest first to start.
  private var sort: (column: TaskColumn, ascending: Bool) = (.memory, false)

  private init(app: AppState) {
    self.app = app
    self.services = app.services
    window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 520),
                      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    root = TaskManagerView(app: app)
    super.init()
    window.title = "Task Manager"
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    // An empty toolbar: the stoplights sit in the middle of a band as tall as the header row, as on Dew's own windows.
    window.toolbar = NSToolbar(identifier: "TaskManager")
    window.toolbarStyle = .unified
    window.isOpaque = false
    window.backgroundColor = .clear
    window.isReleasedWhenClosed = false
    window.minSize = NSSize(width: 680, height: 360)
    window.center()
    window.setFrameAutosaveName("TaskManager")
    window.delegate = self
    window.contentView = root
    table.dataSource = self
    table.delegate = self
    table.target = self
    table.doubleAction = #selector(openPicked)
    let menu = NSMenu()
    menu.delegate = self
    table.menu = menu
    root.search.changed = { [weak self] in self?.show() }
    root.header.sorted = { [weak self] column in self?.sort(by: column) }
    root.actions.unload = { [weak self] in self?.unloadPicked() }
    root.actions.end = { [weak self] in self?.endPicked() }
    root.header.sort = sort
    DewType.observe(self) { [weak self] in self?.restyle() }
    applyAppearance()
    appearanceObservation = StateObservation(value: { [weak app] in app?.palette.setting }, changed: { [weak self] _ in
      self?.applyAppearance()
    })
    restyle()
  }

  /// Dew's light or dark when the theme says one, else the Mac's (as the sign-in card's).
  private func applyAppearance() {
    switch app.palette.setting {
    case .light: window.appearance = NSAppearance(named: .aqua)
    case .dark: window.appearance = NSAppearance(named: .darkAqua)
    default: window.appearance = nil
    }
  }

  /// Fonts and row heights at the person's Text size (design rule T6), now and as it changes.
  private func restyle() {
    table.rowHeight = DewType.height(36)
    root.needsLayout = true
    table.reloadData()
    pick(pickedIDs)
  }

  // MARK: Refreshing

  private func startRefreshing() {
    refresher?.cancel()
    refresher = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        // Not while it's hidden behind other windows, minimized or on another desktop.
        if self.window.occlusionState.contains(.visible) { await self.refresh() }
        try? await Task.sleep(for: .seconds(2))
      }
    }
  }

  private func refreshSoon() {
    Task { @MainActor [weak self] in await self?.refresh() }
  }

  func refresh() async {
    let list = await services.taskManager.list()
    guard window.isVisible, Self.current === self else { return }
    self.list = list
    show()
  }

  /// The list, searched and sorted, with the picked rows kept.
  private func show() {
    guard let list else { return }
    let words = root.search.text.trimmingCharacters(in: .whitespacesAndNewlines)
    var shown = words.isEmpty ? list.rows : list.rows.filter { $0.label.localizedCaseInsensitiveContains(words) }
    let sort = sort
    shown.sort { a, b in
      let order = Self.order(a, b, by: sort.column)
      if order == .orderedSame { return a.id < b.id }
      return sort.ascending ? order == .orderedAscending : order == .orderedDescending
    }
    rows = shown
    // An extension's process named since (`process:<pid>` before, `extension:<id>:<pid>` now) stays picked.
    for row in list.rows where row.kind == .extensionProcess && !pickedIDs.contains(row.id) {
      if let pid = row.pids.first, pickedIDs.remove("process:\(pid)") != nil { pickedIDs.insert(row.id) }
    }
    table.reloadData()
    pick(pickedIDs)
    root.empty.isHidden = !shown.isEmpty
    let pages = list.rows.filter { $0.kind == .page }.count
    root.summary.stringValue = "Dew uses \(TaskList.memoryText(list.memoryBytes))" + (list.cpu.map { String(format: " and %.0f%% CPU", $0) } ?? "")
      + ", \(pages) \(pages == 1 ? "page" : "pages") loaded"
    updateButtons()
    root.needsLayout = true
  }

  private func sort(by column: TaskColumn) {
    // The same column again turns it round; another starts with what matters first: the heaviest, or A to Z.
    sort = sort.column == column ? (column, !sort.ascending) : (column, column == .task || column == .pid)
    root.header.sort = sort
    show()
  }

  private static func order(_ a: TaskList.Row, _ b: TaskList.Row, by column: TaskColumn) -> ComparisonResult {
    func compare<T: Comparable>(_ x: T, _ y: T) -> ComparisonResult { x == y ? .orderedSame : x < y ? .orderedAscending : .orderedDescending }
    switch column {
    case .task: return a.label.localizedCaseInsensitiveCompare(b.label)
    case .memory: return compare(a.memoryBytes, b.memoryBytes)
    case .cpu: return compare(a.cpu ?? 0, b.cpu ?? 0)
    case .energy: return compare(a.energy ?? 0, b.energy ?? 0)
    case .pid: return compare(a.pids.first ?? 0, b.pids.first ?? 0)
    }
  }

  private func pick(_ ids: Set<String>) {
    settingRows = true
    defer { settingRows = false }
    let indexes = IndexSet(rows.indices.filter { ids.contains(rows[$0].id) })
    table.selectRowIndexes(indexes, byExtendingSelection: false)
  }

  /// Picks these rows, as clicks would (tests; Dew Agent never: it acts through `dew tasks`).
  func select(_ ids: Set<String>) {
    pickedIDs = ids
    pick(ids)
    updateButtons()
  }

  private var picked: [TaskList.Row] { table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil } }

  private func updateButtons() {
    let unload = picked.contains(where: \.canUnload), end = picked.contains { $0.endTarget != nil }
    for (button, on) in [(root.unloadButton, unload), (root.endButton, end)] {
      button.isEnabled = on
      button.partsOpacity = on ? 1 : StandardButtonMetrics.disabledOpacity
    }
  }

  // MARK: Actions

  /// The picked pages unload (`TaskManager.unload`): each stays in its list and loads again when it's opened, a hidden one
  /// where it was.
  func unloadPicked() { unload(picked) }

  /// The picked rows' processes end (`TaskManager.end`): a page's main renderer, an extension's process, each only while
  /// it's still the one listed.
  func endPicked() { end(picked) }

  private func unload(_ rows: [TaskList.Row]) {
    let tabs = rows.compactMap { $0.pageID.flatMap(services.library.tab(withID:)) }
    guard !tabs.isEmpty else { return }
    services.taskManager.unload(tabs, actions: services.actions)
    refreshAfterAction()
  }

  private func end(_ rows: [TaskList.Row]) {
    let targets = rows.compactMap(\.endTarget)
    guard !targets.isEmpty, let shown = list else { return }
    // The pages the person sees in each process: one that joined it since isn't ended with it.
    let seen = Dictionary(targets.map { t in (t.pid, Set(shown.rows.filter { $0.kind == .page && $0.pids.contains(t.pid) }.compactMap(\.pageID))) },
                          uniquingKeysWith: { a, _ in a })
    let manager = services.taskManager
    Task { @MainActor [weak self] in
      await manager.end(targets, onlyHolding: seen)
      self?.refreshAfterAction()
    }
  }

  private func refreshAfterAction() {
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(400))
      await self?.refresh()
    }
  }

  /// A page's row, double-clicked or its menu's Go to page: that page in front, in its window.
  @objc private func openPicked() {
    let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
    guard rows.indices.contains(row) else { return }
    go(to: rows[row])
  }

  private func go(to row: TaskList.Row) {
    guard let tab = row.pageID.flatMap(services.library.tab(withID:)) else { return }
    services.actions.goToTab(tab)
    services.windows.showActiveWindow()
  }

  // MARK: Row menu (the system's own, design rule G1)

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    menu.autoenablesItems = false
    let clicked = table.clickedRow
    guard rows.indices.contains(clicked) else { return }
    // A right-click outside the picked rows picks that row alone, as in Finder.
    if !table.selectedRowIndexes.contains(clicked) {
      table.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
    }
    let targets = picked
    func add(_ title: String, enabled: Bool, _ action: @escaping () -> Void) {
      let target = MenuAction(action)
      let item = NSMenuItem(title: title, action: #selector(MenuAction.run), keyEquivalent: "")
      item.target = target
      item.representedObject = target
      item.isEnabled = enabled
      menu.addItem(item)
    }
    add("Unload", enabled: targets.contains(where: \.canUnload)) { [weak self] in self?.unload(targets) }
    add("End process", enabled: targets.contains { $0.endTarget != nil }) { [weak self] in self?.end(targets) }
    if targets.count == 1, let row = targets.first, row.kind == .page {
      menu.addItem(.separator())
      add("Go to page", enabled: true) { [weak self] in self?.go(to: row) }
    }
  }

  // MARK: Table

  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

  func tableViewSelectionDidChange(_ notification: Notification) {
    if !settingRows { pickedIDs = Set(picked.map(\.id)) }
    updateButtons()
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    let view = (tableView.makeView(withIdentifier: TaskRowView.identifier, owner: self) as? TaskRowView) ?? TaskRowView(frame: .zero)
    view.accent = app.palette.accent
    view.textEdge = TaskCell.textEdge
    view.isLast = row == rows.count - 1
    view.hovered = root.table.hoveredRow == row
    view.nextLit = root.table.hoveredRow == row + 1
    return view
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
    guard let identifier = tableColumn?.identifier, let column = TaskColumn(rawValue: identifier.rawValue), rows.indices.contains(index) else {
      return nil
    }
    let row = rows[index]
    switch column {
    case .task:
      let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? TaskCell) ?? TaskCell(identifier: identifier)
      let (image, isSymbol) = icon(for: row)
      cell.set(label: row.label, icon: image, symbol: isSymbol)
      return cell
    case .memory, .cpu, .energy, .pid:
      let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? NumberCell) ?? NumberCell(identifier: identifier)
      switch column {
      case .memory: cell.set(TaskList.memoryText(row))
      case .cpu: cell.set(TaskList.cpuText(row.cpu))
      case .energy: cell.set(TaskList.cpuText(row.energy))
      default: cell.set(row.pids.first.map { row.pids.count > 1 ? "\($0) +\(row.pids.count - 1)" : "\($0)" } ?? "")
      }
      return cell
    }
  }

  /// A page's favicon (the Dew mark when it has none), an extension's icon, Dew's own icon; a symbol for its helpers
  /// (`symbol`: drawn gray, at its own size in the same box).
  private func icon(for row: TaskList.Row) -> (NSImage?, symbol: Bool) {
    let side = TaskCell.iconSide
    switch row.kind {
    case .page:
      guard let tab = row.pageID.flatMap(services.library.tab(withID:)) else { return (nil, false) }
      let found = FaviconLoader.shared.rowIcon(engineImage: tab.liveState.faviconImage, faviconURL: tab.faviconURL, pageURL: tab.url,
                                               isPrivate: tab.isPrivatePage)
      if case .image(let image) = found { return (image, false) }
      return (DewMarkImage.image(points: side, appearance: window.effectiveAppearance, scale: window.backingScaleFactor)
        .map { NSImage(cgImage: $0, size: NSSize(width: side, height: side)) }, false)
    case .extensionProcess:
      if let id = row.extensionID, let image = services.extensions?.icon(id) { return (image, false) }
      return (symbol("puzzlepiece.extension"), true)
    case .browser: return (NSApp.applicationIconImage, false)
    case .gpu: return (symbol("cpu"), true)
    case .utility: return (symbol("gearshape"), true)
    case .spare: return (symbol("doc"), true)
    case .helper: return (symbol("terminal"), true)
    }
  }

  /// One symbol size for every helper's glyph (design rule I4), regular.
  private func symbol(_ name: String) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: DewType.icon(13), weight: .regular))
  }

  // MARK: Window

  func windowWillClose(_ notification: Notification) {
    refresher?.cancel()
    refresher = nil
    if Self.current === self { Self.current = nil }
  }

  func windowDidChangeOcclusionState(_ notification: Notification) {
    if window.occlusionState.contains(.visible) { refreshSoon() }
  }
}

/// Task Manager's columns: the task, then its memory, CPU, Energy Impact and process.
enum TaskColumn: String, CaseIterable {
  case task, memory, cpu, energy, pid

  var title: String {
    switch self {
    case .task: return "Task"
    case .memory: return "Memory"
    case .cpu: return "CPU %"
    case .energy: return "Energy Impact"
    case .pid: return "Process ID"
    }
  }

  /// The number columns' widths; the task takes the rest.
  var width: CGFloat {
    switch self {
    case .task: return 0
    case .memory: return 96
    case .cpu: return 72
    case .energy: return 116
    case .pid: return 104
    }
  }
}

/// The window's content: the frame glass, the header row (title, search), the card with the column names over the
/// list, and the summary and actions under it.
@MainActor
final class TaskManagerView: NSView {
  private let app: AppState
  private let frameBackground: FrameBackground
  private let title = Label(labelWithString: "Task Manager")
  let search: PrefSearchField
  let header = TaskHeaderView()
  let table = TaskTable()
  private let scroll = NSScrollView()
  private let card = StillLayer()
  private let edge = StillShapeLayer()
  private let headerLine = StillLayer()
  let empty = Label(labelWithString: "Nothing matches")
  let summary = Label(labelWithString: "")
  let unloadButton: PromptCard.ActionButton
  let endButton: PromptCard.ActionButton
  /// What the two buttons do (the window's, set once it's made).
  final class Actions {
    var unload: (() -> Void)?
    var end: (() -> Void)?
  }
  let actions: Actions

  /// The window's edges to the card, and the card's to its words (design rule S1).
  static let margin: CGFloat = 16
  static let textInset: CGFloat = 14

  init(app: AppState) {
    self.app = app
    frameBackground = FrameBackground(app: app)
    search = PrefSearchField(app: app, placeholder: "Search")
    let actions = Actions()
    self.actions = actions
    unloadButton = PromptCard.ActionButton(app: app, raised: true, spec: PromptCard.Button(
      title: "Unload", role: .mainAction, testID: "taskManager.unload", shortcutEnabled: false) { actions.unload?() })
    endButton = PromptCard.ActionButton(app: app, raised: true, spec: PromptCard.Button(
      title: "End process", role: .surpriseDanger, testID: "taskManager.end", shortcutEnabled: false) { actions.end?() })
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(frameBackground)
    DewType.track(title, 15, weight: .semibold)
    addSubview(title)
    search.compact = true
    search.compactHeight = 28
    search.compactRadius = 7
    search.compactInset = 9
    search.identify("taskManager.search")
    addSubview(search)
    card.cornerRadius = 10
    card.cornerCurve = .continuous
    layer?.addSublayer(card)
    edge.fillColor = nil
    edge.lineWidth = 1
    edge.zPosition = 1
    layer?.addSublayer(edge)
    addSubview(header)
    layer?.addSublayer(headerLine)
    for column in TaskColumn.allCases {
      let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
      c.title = column.title
      if column == .task {
        c.minWidth = 160
        c.resizingMask = .autoresizingMask
      } else {
        c.width = column.width
        c.minWidth = column.width
        c.maxWidth = column.width
        c.resizingMask = []
      }
      table.addTableColumn(c)
    }
    table.headerView = nil
    table.backgroundColor = .clear
    table.usesAlternatingRowBackgroundColors = false
    table.gridStyleMask = []
    table.intercellSpacing = .zero
    table.style = .plain
    table.selectionHighlightStyle = .regular
    table.allowsMultipleSelection = true
    table.allowsEmptySelection = true
    table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
    table.focusRingType = .none  // design rule M10: the picked rows are the cue
    table.setAccessibilityLabel("Tasks")
    scroll.documentView = table
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    scroll.wantsLayer = true
    scroll.layer?.cornerRadius = 9
    scroll.layer?.cornerCurve = .continuous
    scroll.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]  // flipped: the card's bottom corners
    scroll.layer?.masksToBounds = true
    addSubview(scroll)
    empty.isHidden = true
    DewType.track(empty, 13)
    addSubview(empty)
    DewType.track(summary, 12)
    summary.lineBreakMode = .byTruncatingTail
    addSubview(summary)
    for button in [endButton, unloadButton] {
      button.showsKeys = false
      button.isEnabled = false
      button.partsOpacity = StandardButtonMetrics.disabledOpacity
      addSubview(button)
    }
    DewType.observe(self) { [weak self] in self?.needsLayout = true }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// The middle of the stoplights' row, in this view: the header row's middle.
  private var stoplightsMid: (y: CGFloat, end: CGFloat) {
    guard let window, let close = window.standardWindowButton(.closeButton), let zoom = window.standardWindowButton(.zoomButton),
          let bar = close.superview else { return (26, 84) }
    let c = convert(bar.convert(close.frame, to: nil), from: nil)
    let z = convert(bar.convert(zoom.frame, to: nil), from: nil)
    return (c.midY, z.maxX)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let m = Self.margin
    frameBackground.frame = bounds
    if let window { frameBackground.update(windowCornerRadius: WindowCorners.radius(of: window), focusGlass: false, motion: nil) }

    // The header row: the title after the stoplights, on their middle; the search field at the right edge.
    let (mid, lightsEnd) = stoplightsMid
    title.textColor = .labelColor
    let ts = title.intrinsicContentSize
    title.frame = CGRect(x: lightsEnd + 16 - 2, y: mid - ts.height / 2, width: ts.width, height: ts.height)
    let sw = min(240, max(140, bounds.width - title.frame.maxX - 2 * m))
    search.frame = CGRect(x: bounds.width - m - sw, y: mid - 14, width: sw, height: 28)
    let cardTop = max(mid * 2, search.frame.maxY + 10)

    // The actions at the bottom right, one width (design rule K3: at least 128 each), 8 pt apart; the summary at the
    // card's text edge, on their middle.
    let bh = PromptCard.ActionButton.height
    let bw = max(128, ceil(max(unloadButton.idealWidth, endButton.idealWidth)))
    let by = bounds.height - m - bh - 2  // the key's side under it
    unloadButton.frame = CGRect(x: bounds.width - m - bw, y: by, width: bw, height: bh)
    endButton.frame = CGRect(x: unloadButton.frame.minX - 8 - bw, y: by, width: bw, height: bh)
    summary.textColor = Settings.secondaryText
    let ss = summary.intrinsicContentSize
    // On the icons' left edge (the card's edge, 1 pt, then its 14 pt inset), as the rows' content starts.
    let summaryX = m + 1 + Self.textInset - 2
    summary.frame = CGRect(x: summaryX, y: by + (bh - ss.height) / 2, width: max(0, endButton.frame.minX - 16 - summaryX), height: ss.height)

    // The card: the column names over the list, a hairline between.
    let cardRect = CGRect(x: m, y: cardTop, width: bounds.width - 2 * m, height: max(0, by - 16 - cardTop))
    card.frame = cardRect
    card.backgroundColor = NSColor.labelColor.opacity(0.045).cgColor(in: appearance)
    edge.frame = bounds
    edge.path = Shapes.continuous(cardRect.insetBy(dx: 0.5, dy: 0.5), radius: 9.5)
    edge.strokeColor = NSColor.labelColor.opacity(0.08).cgColor(in: appearance)
    let hh = DewType.height(32)
    let inner = cardRect.insetBy(dx: 1, dy: 1)
    header.frame = CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: hh)
    headerLine.frame = CGRect(x: inner.minX + Self.textInset, y: header.frame.maxY, width: inner.width - 2 * Self.textInset, height: 1)
    headerLine.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
    scroll.frame = CGRect(x: inner.minX, y: headerLine.frame.maxY, width: inner.width, height: max(0, inner.maxY - headerLine.frame.maxY))
    // The columns as the table lays them out: the numbers' widths from the right, the task the rest.
    var right = inner.width
    var columns: [(TaskColumn, CGRect)] = []
    for column in TaskColumn.allCases.reversed() {
      let w = column == .task ? right : column.width
      columns.insert((column, CGRect(x: right - w, y: 0, width: w, height: hh)), at: 0)
      right -= w
    }
    header.columns = columns
    empty.textColor = Settings.secondaryText
    let es = empty.intrinsicContentSize
    empty.frame = CGRect(x: scroll.frame.midX - es.width / 2, y: scroll.frame.minY + 24, width: es.width, height: es.height)
  }
}

/// The card's column names (12 pt semibold): a click sorts by one, again turns it round. The sorted one is a step
/// stronger, with a chevron after it saying which way.
@MainActor
final class TaskHeaderView: NSView {
  var columns: [(TaskColumn, CGRect)] = [] { didSet { needsLayout = true } }
  var sort: (column: TaskColumn, ascending: Bool) = (.memory, false) { didSet { needsLayout = true } }
  var sorted: ((TaskColumn) -> Void)?
  private var labels: [TaskColumn: Label] = [:]
  private let chevron = StillLayer()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    chevron.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(chevron)
    for column in TaskColumn.allCases {
      let label = Label(labelWithString: column.title)
      DewType.track(label, 12, weight: .semibold)
      label.setAccessibilityRole(.button)
      label.setAccessibilityLabel("Sort by \(column.title)")
      addSubview(label)
      labels[column] = label
    }
    Pointer.region(self) { [weak self] point in self?.column(at: point) != nil }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The column whose name is under `point` (its words, 6 pt round them).
  private func column(at point: NSPoint) -> TaskColumn? {
    TaskColumn.allCases.first { labels[$0]?.frame.insetBy(dx: -6, dy: -6).contains(point) ?? false }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let inset = TaskManagerView.textInset
    for (column, rect) in columns {
      guard let label = labels[column] else { continue }
      let on = column == sort.column
      label.textColor = on ? Settings.groupLabelText : Settings.secondaryText
      let s = label.intrinsicContentSize
      let y = (bounds.height - s.height) / 2
      if column == .task {
        label.frame = CGRect(x: rect.minX + TaskCell.textEdge - 2, y: y, width: s.width, height: s.height)
      } else {
        // Over the numbers' right edge; the sorted one's chevron goes before it, so the words stay on that edge.
        label.frame = CGRect(x: rect.maxX - inset + 2 - s.width, y: y, width: s.width, height: s.height)
      }
      guard on, let c = SymbolImages.image(sort.ascending ? "chevron.up" : "chevron.down", pointSize: DewType.icon(9), weight: .semibold,
                                           color: Settings.groupLabelText, appearance: appearance, scale: scale) else { continue }
      c.apply(to: chevron)
      let x = column == .task ? label.frame.maxX + 2 : label.frame.minX + 2 - 4 - c.size.width
      chevron.frame = CGRect(x: x, y: label.frame.midY - c.size.height / 2, width: c.size.width, height: c.size.height)
    }
  }

  // Pointer action: none — a click sorts by the column under it (its name)
  override func mouseUp(with event: NSEvent) {
    if let column = column(at: convert(event.locationInWindow, from: nil)) { sorted?(column) }
  }
}

/// The list: a table without the system's header or highlight; the row under the pointer lights (`TaskRowView`).
@MainActor
final class TaskTable: NSTableView {
  private(set) var hoveredRow = -1
  private var tracking: NSTrackingArea?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  private func hover(_ row: Int) {
    guard row != hoveredRow else { return }
    let old = hoveredRow
    hoveredRow = row
    for k in [old, row] where k >= 0 && k < numberOfRows {
      (rowView(atRow: k, makeIfNecessary: false) as? TaskRowView)?.hovered = k == row
      // The row above loses its hairline over a lit row.
      if k > 0 { (rowView(atRow: k - 1, makeIfNecessary: false) as? TaskRowView)?.nextLit = k == row }
    }
  }

  // Pointer action: none — the hover look
  override func mouseMoved(with event: NSEvent) {
    super.mouseMoved(with: event)
    hover(row(at: convert(event.locationInWindow, from: nil)))
  }

  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    hover(-1)
  }

  override func reloadData() {
    super.reloadData()
    // The rows are made again: the one under the pointer is read again where it is.
    hoveredRow = -1
    guard let window else { return }
    let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
    if visibleRect.contains(point) { hover(row(at: point)) }
  }
}

/// A row: the accent at 12 % picked and 6 % under the pointer, as a list page's (`SelectableRow`), on a squircle 6 pt in
/// from the card's sides and 2 pt from the row's (r8, design rule R2: a picked row in a list), and a hairline under it from
/// the text edge (design rule G7), none under the last nor beside a lit row.
@MainActor
final class TaskRowView: NSTableRowView {
  static let identifier = NSUserInterfaceItemIdentifier("taskManager.row")
  /// The lit squircle's inset: from the card's sides (the row is 1 pt inside its edge), and from the row's top and bottom.
  static let pillInset = CGSize(width: 5, height: 2)
  var accent: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
  var textEdge: CGFloat = 0 { didSet { needsDisplay = true } }
  var isLast = false { didSet { needsDisplay = true } }
  var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
  /// The row under this one is lit (picked or under the pointer): no hairline between them.
  var nextLit = false { didSet { if nextLit != oldValue { needsDisplay = true } } }

  override init(frame: NSRect) {
    super.init(frame: frame)
    identifier = Self.identifier
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Its words keep their own colors when it's picked (not the system's white on blue).
  override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

  private func fillPill(_ alpha: CGFloat) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    let rect = bounds.insetBy(dx: Self.pillInset.width, dy: Self.pillInset.height)
    context.addPath(Shapes.continuous(rect, radius: 8))
    context.setFillColor(accent.withAlphaComponent(alpha).cgColor)
    context.fillPath()
  }

  override func drawBackground(in dirtyRect: NSRect) {
    if hovered, !isSelected { fillPill(0.06) }
    guard !isLast, !isSelected, !hovered, !isNextRowSelected, !nextLit else { return }
    NSColor.labelColor.withAlphaComponent(0.07).setFill()
    NSRect(x: textEdge, y: isFlipped ? bounds.maxY - 1 : bounds.minY, width: bounds.width - textEdge - TaskManagerView.textInset, height: 1).fill()
  }

  override func drawSelection(in dirtyRect: NSRect) { fillPill(0.12) }
}

/// A row menu item's action as a closure.
private final class MenuAction: NSObject {
  let action: () -> Void
  init(_ action: @escaping () -> Void) { self.action = action }
  @objc func run() { action() }
}

/// The Task column's cell: the icon in a 16 pt box 14 pt in (a page's favicon and an extension's icon filling it, a
/// helper's symbol centered in it, gray), then what it is, 13 pt, 10 pt after (as a list page's row).
@MainActor
final class TaskCell: NSTableCellView {
  static var iconSide: CGFloat { DewType.icon(16) }
  /// Where the words start: 14 pt in, the 16 pt icon box, 10 pt.
  static var textEdge: CGFloat { TaskManagerView.textInset + iconSide + 10 }
  private let icon = NSImageView()
  private let label = Label(labelWithString: "")

  init(identifier: NSUserInterfaceItemIdentifier) {
    super.init(frame: .zero)
    self.identifier = identifier
    label.lineBreakMode = .byTruncatingTail
    addSubview(icon)
    addSubview(label)
    imageView = icon
    textField = label
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func set(label text: String, icon image: NSImage?, symbol: Bool) {
    label.font = DewType.font(13)
    label.stringValue = text
    label.textColor = .labelColor
    icon.image = image
    icon.imageScaling = symbol ? .scaleNone : .scaleProportionallyUpOrDown
    icon.contentTintColor = symbol ? Settings.secondaryText : nil
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let side = Self.iconSide
    icon.frame = CGRect(x: TaskManagerView.textInset, y: (bounds.height - side) / 2, width: side, height: side)
    let ls = label.intrinsicContentSize
    let x = Self.textEdge - 2
    label.frame = CGRect(x: x, y: (bounds.height - ls.height) / 2, width: max(0, min(ls.width, bounds.width - x - 8)), height: ls.height)
  }
}

/// A number column's cell: right-aligned on the column's edge, 14 pt in, in even-width digits, gray (design rule C15).
@MainActor
final class NumberCell: NSTableCellView {
  private let label = Label(labelWithString: "")

  init(identifier: NSUserInterfaceItemIdentifier) {
    super.init(frame: .zero)
    self.identifier = identifier
    label.alignment = .right
    addSubview(label)
    textField = label
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func set(_ text: String) {
    label.font = DewType.font(13, design: .monospacedDigit)
    label.textColor = Settings.secondaryText
    label.stringValue = text
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let ls = label.intrinsicContentSize
    label.frame = CGRect(x: bounds.width - TaskManagerView.textInset + 2 - ls.width, y: (bounds.height - ls.height) / 2, width: ls.width,
                         height: ls.height)
  }
}
