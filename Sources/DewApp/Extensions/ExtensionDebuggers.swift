import AppKit
import DewCore
import Observation

/// Extensions controlling pages through `chrome.debugger`, as the engine reports them (Chromium patch 0075): which
/// extension is on which page, for the page marker (`ExtensionEdgeMarkers`, `ExtensionPageMarkers`), and the person's
/// Stop. An extension isn't an agent: nothing here is an agent's identity, session or Stop (`AgentPresence`), and nothing
/// the person sees calls it one.
///
/// Stop ends every session of that extension as Chrome's own Cancel does (the extension hears `chrome.debugger.onDetach`
/// with "canceled_by_user") and holds it off: its next attach is refused until the person resumes it. The hold isn't
/// saved; it ends when Dew quits.
@MainActor
@Observable
final class ExtensionDebuggers {
  static let shared = ExtensionDebuggers()

  /// A session, on the page it's on (nil: a target that isn't one of Dew's pages, such as a worker, a pop-up or Peek,
  /// which no tab has (its marker goes by its browser, `marks(onBrowser:)`), or a page whose browser Dew hasn't
  /// registered yet: it's matched when it is, `browserRegistered`).
  struct Session: Equatable {
    var id: Int
    var extensionID: String
    var name: String
    var browser: BrowserID?
    var tabID: UUID?
    var targetKind: String
  }

  /// An extension controlling a page, or stopped on it, as its marker shows it.
  struct Mark: Equatable {
    var extensionID: String
    var name: String
    /// Stopped: the marker says so and offers Resume.
    var stopped = false
  }

  /// The tile's status line in Extensions (`status(of:)`).
  enum Status: Equatable {
    case controls(pages: Int)
    case stopped
  }

  private(set) var sessions: [Int: Session] = [:]
  /// Extensions the person stopped: their attaches are refused until they're resumed.
  private(set) var held: Set<String> = []
  /// A stopped extension's pages: the ones it controlled when it was stopped and the ones it tried again on since, where
  /// its marker shows "Stopped | Resume". They go when it's resumed.
  private(set) var stoppedPages: [String: Set<UUID>] = [:]
  /// The same for pages no tab has, by their browser: a pop-up's or a Peek's, and one Dew hadn't registered yet when a
  /// held extension tried it (it moves to `stoppedPages` once registered, `browserRegistered`).
  private(set) var stoppedBrowsers: [String: Set<BrowserID>] = [:]
  /// Each extension's name as its sessions gave it, for a stopped marker.
  @ObservationIgnored private var names: [String: String] = [:]

  @ObservationIgnored private var controller: (any ExtensionsController)?
  @ObservationIgnored private var tabForBrowser: (@MainActor (BrowserID) -> UUID?)?

  init() {}

  /// Hooks up the engine's extensions (an account's): what the last one reported goes.
  func connect(_ controller: any ExtensionsController, tabForBrowser: @escaping @MainActor (BrowserID) -> UUID?) {
    self.controller = controller
    self.tabForBrowser = tabForBrowser
    // Another account's engine: nothing of the last one's sessions or stops carries over.
    if !sessions.isEmpty { sessions = [:] }
    if !held.isEmpty { held = [] }
    if !stoppedPages.isEmpty { stoppedPages = [:] }
    if !stoppedBrowsers.isEmpty { stoppedBrowsers = [:] }
    names = [:]
    controller.onDebuggerAttach = { [weak self] session in self?.attached(session) ?? true }
    controller.onDebuggerDetach = { [weak self] id in self?.detached(id) }
  }

  /// The engine reports sessions (an engine without the patch reports none and nothing shows).
  var reported: Bool { controller?.reportsDebuggerSessions ?? false }

  /// The extensions controlling `tabID`, one mark each, in the order they attached, then those stopped on it.
  func marks(on tabID: UUID) -> [Mark] {
    marks(where: { $0.tabID == tabID }, stoppedOn: { stoppedPages[$0]?.contains(tabID) == true })
  }

  /// The same for a page no tab has (a pop-up's, a Peek's), by its browser.
  func marks(onBrowser browser: BrowserID) -> [Mark] {
    marks(where: { $0.tabID == nil && $0.browser == browser }, stoppedOn: { stoppedBrowsers[$0]?.contains(browser) == true })
  }

  private func marks(where on: (Session) -> Bool, stoppedOn: (String) -> Bool) -> [Mark] {
    var seen = Set<String>()
    // A held extension's sessions still ending (their detach is on its way) show as stopped already.
    let active = sessions.values.filter { on($0) && !held.contains($0.extensionID) }.sorted { $0.id < $1.id }.compactMap { session -> Mark? in
      guard seen.insert(session.extensionID).inserted else { return nil }
      return Mark(extensionID: session.extensionID, name: session.name)
    }
    let stopped = Set(stoppedPages.keys).union(stoppedBrowsers.keys).filter { !seen.contains($0) && stoppedOn($0) }.sorted().map {
      Mark(extensionID: $0, name: names[$0] ?? "Extension", stopped: true)
    }
    return active + stopped
  }

  /// The extension's pages under control: its sessions' pages, each once.
  func pages(of extensionID: String) -> Set<UUID> {
    Set(sessions.values.filter { $0.extensionID == extensionID }.compactMap(\.tabID))
  }

  /// Its sessions' pages that no tab has (pop-ups, Peeks), by their browser.
  private func browsers(of extensionID: String) -> Set<BrowserID> {
    Set(sessions.values.filter { $0.extensionID == extensionID && $0.tabID == nil }.compactMap(\.browser))
  }

  /// Whether the extension can control pages at all (Chrome's "debugger" permission): only then does its Extensions tile
  /// say what it controls, and its menu offer Stop and Resume. Every other extension's tile and menu stay as they are.
  static func canDebug(_ info: ExtensionInfo) -> Bool { info.apiPermissions.contains("debugger") }

  /// What its Extensions tile says: nil while it neither controls a page nor is stopped.
  func status(of extensionID: String) -> Status? {
    if held.contains(extensionID) { return .stopped }
    let count = pages(of: extensionID).count + browsers(of: extensionID).count
    return count > 0 ? .controls(pages: count) : nil
  }

  /// Asked inside the engine's attach: answered at once, refused while the extension is held (its page then shows it
  /// stopped there).
  func attached(_ session: ExtensionDebuggerSession) -> Bool {
    if !session.name.isEmpty { names[session.extensionID] = session.name }
    let tabID = session.browser.flatMap { tabForBrowser?($0) }
    guard !held.contains(session.extensionID) else {
      if let tabID {
        markStopped(session.extensionID, on: tabID)
      } else if let browser = session.browser {
        markStopped(session.extensionID, onBrowser: browser)
      }
      return false
    }
    sessions[session.id] = Session(id: session.id, extensionID: session.extensionID, name: session.name, browser: session.browser,
                                   tabID: tabID, targetKind: session.targetKind)
    return true
  }

  /// Dew registered `browser` for page `tab` (one the extension just opened, or a pop-up or Peek kept as a page): its
  /// sessions find the page, and a stopped marker there moves to it.
  func browserRegistered(_ browser: BrowserID, tab: UUID) {
    for session in sessions.values where session.browser == browser && session.tabID != tab {
      sessions[session.id]?.tabID = tab
    }
    for (extensionID, browsers) in stoppedBrowsers where browsers.contains(browser) {
      stoppedBrowsers[extensionID]?.remove(browser)
      markStopped(extensionID, on: tab)
    }
  }

  private func markStopped(_ extensionID: String, on tabID: UUID) {
    if stoppedPages[extensionID]?.contains(tabID) != true { stoppedPages[extensionID, default: []].insert(tabID) }
  }

  private func markStopped(_ extensionID: String, onBrowser browser: BrowserID) {
    if stoppedBrowsers[extensionID]?.contains(browser) != true { stoppedBrowsers[extensionID, default: []].insert(browser) }
  }

  /// Chrome's installed list is `installed`: an extension that left it (Dew's Uninstall, another Mac's through sync,
  /// dew://extensions) takes its stop and its stopped markers with it.
  func keep(installed: Set<String>) {
    for gone in held.union(stoppedPages.keys).union(stoppedBrowsers.keys).union(names.keys).subtracting(installed) {
      resume(gone)
      names[gone] = nil
    }
  }

  func detached(_ id: Int) {
    if sessions[id] != nil { sessions[id] = nil }
  }

  /// The person's Stop: every session of the extension ends, and it's held off until `resume`.
  func stop(_ extensionID: String) {
    held.insert(extensionID)
    stoppedPages[extensionID, default: []].formUnion(pages(of: extensionID))
    let browsers = browsers(of: extensionID)
    if !browsers.isEmpty { stoppedBrowsers[extensionID, default: []].formUnion(browsers) }
    for session in sessions.values where session.extensionID == extensionID {
      if controller?.detachDebugger(session.id) != true {
        // Gone already (its detach is on its way): nothing to end.
        sessions[session.id] = nil
      }
    }
  }

  /// Lets a stopped extension attach again.
  func resume(_ extensionID: String) {
    if held.contains(extensionID) { held.remove(extensionID) }
    if stoppedPages[extensionID] != nil { stoppedPages[extensionID] = nil }
    if stoppedBrowsers[extensionID] != nil { stoppedBrowsers[extensionID] = nil }
  }

  func isHeld(_ extensionID: String) -> Bool { held.contains(extensionID) }
}
