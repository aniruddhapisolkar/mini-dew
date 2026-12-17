import AppKit
import DewCore

/// AppleScript's `window` (Chrome's `cwin`): a browser window, by its window number. It shows one workspace at a time, so
/// its `tabs` are that workspace's pages and its `active tab` is the main page there. Dew's actions go to the active
/// window (`BrowserWindows`), so a change to another window (another page, workspace or new page in it) brings that
/// window forward first.
@MainActor
@objc(DewScriptWindow)
final class ScriptWindow: NSObject {
  /// The window's number; nil for one a `make new window` hasn't opened yet.
  nonisolated(unsafe) private(set) var number: Int?
  private weak var state: AppState?
  /// `mode` given to `make new window`, before it opens.
  private var pendingMode: String?

  /// For `make new window` (NSCreateCommand).
  override init() { super.init() }

  init(_ state: AppState, number: Int) {
    self.state = state
    self.number = number
  }

  /// The open browser windows, front to back.
  static func all() -> [ScriptWindow] {
    guard let services = DewScripting.services else { return [] }
    let windows = services.windows.open.compactMap { state -> (AppState, NSWindow)? in
      guard !state.isClosed, let window = services.windows.controller(of: state)?.window else { return nil }
      return (state, window)
    }
    let order = NSApp.orderedWindows
    return windows.sorted { (order.firstIndex(of: $0.1) ?? .max) < (order.firstIndex(of: $1.1) ?? .max) }
      .map { ScriptWindow($0.0, number: $0.1.windowNumber) }
  }

  nonisolated override var objectSpecifier: NSScriptObjectSpecifier? {
    guard let number else { return nil }
    return DewScripting.specifier(key: "scriptWindows", id: "\(number)")
  }

  private var window: NSWindow? {
    guard let state, !state.isClosed else { return nil }
    return DewScripting.services?.windows.controller(of: state)?.window
  }

  var isActiveWindow: Bool { state.map { $0 === DewScripting.services?.windows.active } ?? false }

  /// Makes it the active window, in front, before a change that Dew's actions make there.
  private func prepare() throws -> AppState {
    try DewScripting.requireBrowser()
    guard let state, !state.isClosed else { throw DewCommands.Failure("that window is closed") }
    if !isActiveWindow { DewScripting.services?.windows.bringForward(state) }
    return state
  }

  // MARK: Properties

  @objc var uniqueID: String { number.map(String.init) ?? "" }

  @objc var title: String { state?.currentWorkspace?.displayTitle ?? "Dew" }
  /// What a name specifier (`window "Work"`) compares.
  @objc var name: String { title }

  /// The NSWindow's own scripting keys (CocoaStandard's), read and set through it.
  private func windowValue(_ key: String) -> Any? { window?.value(forKey: key) }
  private func setWindowValue(_ value: Any?, _ key: String) {
    guard let window else { return DewScripting.fail("that window is closed") }
    window.setValue(value, forKey: key)
  }

  @objc var orderedIndex: Int {
    get { window?.orderedIndex ?? 0 }
    // 1 brings it forward as a click on it would: the active window too, which Dew's actions follow.
    set {
      guard let state, let window else { return DewScripting.fail("that window is closed") }
      if newValue <= 1 { DewScripting.services?.windows.bringForward(state) } else { window.orderedIndex = newValue }
    }
  }

  /// `set bounds` keeps the window at least its minimum (`MainWindow.contentMinSize`), its top-left corner where the
  /// script put it: AppKit's setter, like `setFrame`, takes any size, and a minimum only stops a drag. Smaller, the
  /// window's page card had no room left (a 0-wide card broke the layout).
  @objc var boundsAsQDRect: Any? {
    get { windowValue("boundsAsQDRect") }
    set {
      guard let window, let data = newValue as? Data else { return setWindowValue(newValue, "boundsAsQDRect") }
      let minimum = window.frameRect(forContentRect: NSRect(origin: .zero, size: window.contentMinSize)).size
      setWindowValue(Self.qdRect(data, atLeast: minimum), "boundsAsQDRect")
    }
  }

  /// A QuickDraw rect (`bounds`: top, left, bottom, right, 16-bit) grown to `minimum` from its top-left corner.
  static func qdRect(_ data: Data, atLeast minimum: CGSize) -> Data {
    guard data.count == 4 * MemoryLayout<Int16>.size else { return data }
    var edges = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    let (top, left) = (Int(edges[0]), Int(edges[1]))
    edges[2] = Int16(clamping: max(Int(edges[2]), top + Int(minimum.height.rounded(.up))))
    edges[3] = Int16(clamping: max(Int(edges[3]), left + Int(minimum.width.rounded(.up))))
    return edges.withUnsafeBytes { Data($0) }
  }
  @objc var hasCloseBox: Bool { window?.styleMask.contains(.closable) ?? false }
  @objc var isMiniaturizable: Bool { window?.styleMask.contains(.miniaturizable) ?? false }
  @objc var isMiniaturized: Bool {
    get { window?.isMiniaturized ?? false }
    set { newValue ? window?.miniaturize(nil) : window?.deminiaturize(nil) }
  }
  @objc var isResizable: Bool { window?.styleMask.contains(.resizable) ?? false }
  @objc var isVisible: Bool {
    get { window?.isVisible ?? false }
    set { setWindowValue(newValue, "isVisible") }
  }
  @objc var isZoomable: Bool { window?.styleMask.contains(.resizable) ?? false }
  @objc var isZoomed: Bool {
    get { window?.isZoomed ?? false }
    set { if window?.isZoomed != newValue { window?.zoom(nil) } }
  }

  /// The pages of the workspace the window shows, in sidebar order.
  @objc var tabs: [ScriptTab] {
    guard let state, let workspace = state.currentWorkspace else { return [] }
    return state.pages(inWorkspace: workspace.id).map { ScriptTab(id: $0.id) }
  }

  @objc var activeTab: ScriptTab? {
    get { state?.primaryTabID.map { ScriptTab(id: $0) } }
    set {
      guard let id = newValue?.id else { return DewScripting.fail("that isn't a page", number: DewScripting.cantSet) }
      DewScripting.attempt { try prepare().goToTab(id) }
    }
  }

  /// 1-based, among `tabs`; 0 when the main page isn't one of them (a New Page in the command bar, a favorite).
  @objc var activeTabIndex: Int {
    get {
      guard let id = state?.primaryTabID, let index = tabs.firstIndex(where: { $0.id == id }) else { return 0 }
      return index + 1
    }
    set {
      let pages = tabs
      guard newValue >= 1, newValue <= pages.count, let id = pages[newValue - 1].id else {
        return DewScripting.fail("no tab \(newValue) in that window (it has \(pages.count))", number: DewScripting.cantSet)
      }
      DewScripting.attempt { try prepare().goToTab(id) }
    }
  }

  @objc var mode: String {
    get { pendingMode ?? (state?.currentWorkspace?.isPrivate == true ? "incognito" : "normal") }
    set {
      guard number == nil else {
        return DewScripting.fail("a window's mode can be set only when making it (make new window with properties {mode:\"incognito\"})",
                                 number: DewScripting.cantSet)
      }
      guard ["normal", "incognito"].contains(newValue) else {
        return DewScripting.fail("mode is \"normal\" or \"incognito\"", number: DewScripting.cantSet)
      }
      pendingMode = newValue
    }
  }

  /// Arc's: settable only when making a window, as `mode` is.
  @objc var isIncognito: Bool {
    get { pendingMode.map { $0 == "incognito" } ?? state?.currentWorkspace?.isPrivate ?? false }
    set { mode = newValue ? "incognito" : "normal" }
  }

  @objc var activeWorkspace: ScriptWorkspace? {
    get { state?.currentWorkspace.map { ScriptWorkspace(id: $0.id, window: state) } }
    set {
      guard let id = newValue?.id else { return DewScripting.fail("that isn't a workspace", number: DewScripting.cantSet) }
      DewScripting.attempt { try prepare().goToWorkspace(id, opensNewPage: false) }
    }
  }

  @objc var sideTab: ScriptTab? { state?.secondaryTabID.map { ScriptTab(id: $0) } }

  /// Every workspace, as Arc's window lists its spaces: focusing one shows it in this window.
  @objc var workspaces: [ScriptWorkspace] { ScriptWorkspace.all(window: state) }

  @objc(valueInWorkspacesWithUniqueID:)
  func valueInWorkspaces(withUniqueID id: Any) -> ScriptWorkspace? {
    workspaces.first { $0.uniqueID == "\(id)" }
  }

  @objc(valueInWorkspacesWithName:)
  func valueInWorkspaces(withName name: String) -> ScriptWorkspace? {
    workspaces.first { $0.title == name }
  }

  @objc(valueInTabsWithUniqueID:)
  func valueInTabs(withUniqueID id: Any) -> ScriptTab? {
    tabs.first { $0.uniqueID == "\(id)" }
  }

  // MARK: Making and closing

  /// `make new tab` in this window: a page in front in its workspace, at the address given (`URL`), else a New Page.
  /// Dew puts new pages where the sidebar does, whatever index a script asks for.
  @objc(insertInTabs:)
  func insertInTabs(_ tab: ScriptTab) {
    DewScripting.attempt {
      let state = try prepare()
      guard let workspace = state.currentWorkspace else { throw DewCommands.Failure("that window shows no workspace") }
      let id: UUID?
      if let text = tab.pendingURL {
        id = state.createTab(url: try DewScripting.url(from: text),
                             options: TabOpenOptions(switchToTab: true, createLast: true, workspaceID: workspace.id))
      } else {
        id = state.newPage(inSide: false)
      }
      guard let id else { throw DewCommands.Failure("couldn't open the page") }
      tab.opened(as: id)
    }
  }

  @objc(insertInTabs:atIndex:)
  func insertInTabs(_ tab: ScriptTab, at index: Int) { insertInTabs(tab) }

  /// `make new window`: File › New Window without the command bar; "incognito" on a new private workspace.
  func open() {
    DewScripting.attempt {
      try DewScripting.requireBrowser()
      guard let services = DewScripting.services,
            let state = services.windows.openNewWindow(presentsSearch: false, private: pendingMode == "incognito"),
            let window = services.windows.controller(of: state)?.window else { throw DewCommands.Failure("couldn't open a window") }
      self.state = state
      number = window.windowNumber
      pendingMode = nil
    }
  }

  @objc func handlesCloseScriptCommand(_ command: NSCloseCommand) -> Any? {
    guard let window else {
      DewScripting.fail("that window is closed", number: DewScripting.noSuchObject, command)
      return nil
    }
    window.performClose(nil)
    return nil
  }
}
