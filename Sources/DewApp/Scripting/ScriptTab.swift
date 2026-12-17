import AppKit
import DewCore

/// AppleScript's `tab` (Chrome's `CrTb`): a page, by its id, the one `dew` prints. Its specifier is `tab id "…"` of the
/// application, which stays good while the page moves between workspaces and windows.
@MainActor
@objc(DewScriptTab)
final class ScriptTab: NSObject {
  /// The page's id; nil for one a `make new tab` hasn't opened yet.
  nonisolated(unsafe) private(set) var id: UUID?
  /// `URL` given to `make new tab`, before it opens.
  private(set) var pendingURL: String?

  /// For `make new tab` (NSCreateCommand).
  override init() { super.init() }

  init(id: UUID) { self.id = id }

  /// `make new tab` opened it.
  func opened(as id: UUID) {
    self.id = id
    pendingURL = nil
  }

  nonisolated override var objectSpecifier: NSScriptObjectSpecifier? {
    guard let id else { return nil }
    return DewScripting.specifier(key: "scriptTabs", id: id.uuidString)
  }

  /// Still a page (not closed, nor being closed).
  var isOpen: Bool { page != nil }
  /// A New Page nothing has been opened in yet.
  var isFreshNewPage: Bool { page?.isFreshNewPage == true }

  private var page: TabSummary? {
    guard let id, let page = DewScripting.app?.tab(id), !page.isPendingDeletion else { return nil }
    return page
  }

  /// The page, or the command fails with AppleScript's "can't get".
  private func requirePage() throws -> TabSummary {
    guard let page else { throw DewCommands.Failure("that page is closed") }
    return page
  }

  private var browserTab: BrowserTab? { id.flatMap { DewScripting.app?.library.tab(withID: $0) } }

  // MARK: Properties

  @objc var uniqueID: String { id?.uuidString ?? "" }

  /// As the sidebar shows it: a renamed page's name, "New Page" for one with no website yet.
  @objc var title: String {
    guard let page else { return "" }
    return page.isFreshNewPage ? "New Page" : page.overriddenTitle ?? page.title
  }

  /// What a name specifier (`tab "Inbox"`) compares.
  @objc var name: String { title }

  /// The address; empty for a New Page.
  @objc(URL) var url: String {
    get { pendingURL ?? (page?.isFreshNewPage == true ? "" : page?.url?.absoluteString ?? "") }
    set {
      guard let id else { pendingURL = newValue; return }
      // A javascript: address runs in the page: asked about as `dew navigate` asks about one (Chrome gates it with execute).
      if let commands = DewScripting.commands, let url = try? commands.url(from: newValue), DewScripting.isJavaScript(url),
         let command = NSScriptCommand.current() {
        // One page at a time: Cocoa Scripting sets each page in turn, and a set that waits (suspended) for each runs
        // only the first. `execute every tab` runs a script in several.
        if let pages = command.evaluatedReceivers as? [Any], pages.count > 1 {
          return DewScripting.fail("set one page's URL to a javascript: address at a time, or run it in several with execute every tab of … javascript \"…\"",
                                   command)
        }
        return DewScripting.runAsDew(["navigate", "--tab", id.uuidString, "--", newValue], json: false, for: command) { _ in nil }
      }
      DewScripting.attempt {
        try DewScripting.requireBrowser()
        _ = try requirePage()
        DewScripting.app?.navigate(tabID: id, to: try DewScripting.url(from: newValue))
      }
    }
  }

  @objc var loading: Bool {
    guard case .loading = browserTab?.liveState.loadState else { return false }
    return true
  }

  /// Arc's: "pinned" for a pinned page.
  @objc var location: String { page?.isPinned == true ? "pinned" : "unpinned" }

  @objc var isPinned: Bool {
    get { page?.isPinned ?? false }
    set {
      guard let id else { return }
      DewScripting.attempt {
        try DewScripting.requireBrowser()
        _ = try requirePage()
        DewScripting.app?.setTabPinned([id], pinned: newValue)
      }
    }
  }

  @objc var isSide: Bool { page?.isInSideView ?? false }
  @objc var isMiniWindow: Bool { page?.isPoppedOut ?? false }

  @objc var isMuted: Bool {
    get { page?.isAudioMuted ?? false }
    set {
      guard let id else { return }
      DewScripting.attempt {
        _ = try requirePage()
        DewScripting.app?.setAudioMuted(id, muted: newValue)
      }
    }
  }

  @objc var isPlayingAudio: Bool { page?.isPlayingAudio ?? false }

  @objc var isLoaded: Bool {
    guard let tab = browserTab, let app = DewScripting.app else { return false }
    return app.runtime.browser(for: tab) != nil && !tab.liveState.isDiscarded
  }

  @objc var workspace: ScriptWorkspace? { page?.workspaceID.map { ScriptWorkspace(id: $0, window: nil) } }

  // MARK: Commands

  /// Runs `body` on the page, or fails the command (a closed page is "can't get").
  private func act(_ command: NSScriptCommand, _ body: (AppState, UUID) throws -> Void) -> Any? {
    guard let id, page != nil, let app = DewScripting.app else {
      DewScripting.fail("that page is closed", number: DewScripting.noSuchObject, command)
      return nil
    }
    DewScripting.attempt(command) { try body(app, id) }
    return nil
  }

  @objc func handlesReloadScriptCommand(_ command: NSScriptCommand) -> Any? {
    act(command) { app, id in app.reload(id, ignoringCache: false, byPerson: false) }
  }

  /// Back and forward do nothing with nowhere to go, as in Chrome.
  @objc func handlesGoBackScriptCommand(_ command: NSScriptCommand) -> Any? {
    act(command) { app, id in app.goBack(id) }
  }

  @objc func handlesGoForwardScriptCommand(_ command: NSScriptCommand) -> Any? {
    act(command) { app, id in app.goForward(id) }
  }

  @objc func handlesStopScriptCommand(_ command: NSScriptCommand) -> Any? {
    // As the top bar's ✕: "Stopped loading <host>" is noted, as everywhere else.
    act(command) { app, _ in if let tab = browserTab { app.runtime.stop(tab) } }
  }

  /// As the page's ✕: Undo brings it back.
  @objc func handlesCloseScriptCommand(_ command: NSCloseCommand) -> Any? {
    act(command) { app, id in
      try DewScripting.requireBrowser()
      app.closeTab(id, source: .commandLine, stackUndo: false, userInitiated: true, canUndo: true)
    }
  }

  /// `execute … javascript "…"` in this one page (`ExecuteScriptCommand`).
  @objc func handlesExecuteJavascriptScriptCommand(_ command: NSScriptCommand) -> Any? {
    ExecuteScriptCommand.run([self], several: false, for: command)
  }

  /// Goes to the page, as a click on it in the sidebar or `dew go`: its workspace comes forward with it (in the window
  /// that shows it, if one does).
  @objc func handlesSelectScriptCommand(_ command: NSScriptCommand) -> Any? {
    act(command) { app, id in
      try DewScripting.requireBrowser()
      app.goToTab(id)
    }
  }
}

/// `execute … javascript "…"`: runs it in the page and returns its result as AppleScript values (`AppleScriptValue`;
/// promises are awaited); in several pages (`execute every tab of window 1 …`), in each in turn, with a list of their
/// results, as Chrome answers. Each is `dew js --tab <page>` for the sender: behind "Allow agents" and the per-site
/// question, which names the app that sent it.
///
/// One page is its handler's (`ScriptTab.handlesExecuteJavascriptScriptCommand`, which also takes Arc's `tell active tab
/// … execute javascript`). Several are the command's own: Cocoa Scripting would run the page's handler for each, and a
/// handler that suspends the command once per page takes Dew down. So the command takes the pages off its receivers and
/// runs them all in its default implementation, in one suspension.
@objc(DewExecuteScriptCommand)
final class ExecuteScriptCommand: NSScriptCommand {
  /// The pages, when there are several.
  nonisolated(unsafe) private var pages: [Any]?

  override func execute() -> Any? {
    // An array, even one page (`tabs whose …`) or none, is a list's worth: Chrome answers with a list then.
    if let several = evaluatedReceivers as? [Any] {
      pages = several
      receiversSpecifier = nil
    }
    return super.execute()
  }

  override func performDefaultImplementation() -> Any? {
    nonisolated(unsafe) let command = self
    // No page matched (`tabs whose URL contains "…"`): nothing to run, and an empty list, as Chrome answers.
    if pages?.isEmpty == true { return NSAppleEventDescriptor.list() }
    nonisolated(unsafe) let pages = pages ?? []
    // An answer when nothing needed running (only New Pages): a descriptor, made and read on the main thread.
    nonisolated(unsafe) var answer: Any?
    MainActor.assumeIsolated {
      answer = Self.run(pages.compactMap { $0 as? ScriptTab }, several: true, for: command)
    }
    return answer
  }

  /// Runs `script` in `tabs` for `command`'s sender. A fresh New Page has no site to ask about and nothing to run in: it
  /// answers missing value, without asking (Chrome runs scripts in its new tab page; Raycast's tab search runs one in
  /// every page and would list none). Returns the answer when nothing needed running, else nil (the command resumes).
  @MainActor
  static func run(_ tabs: [ScriptTab], several: Bool, for command: NSScriptCommand) -> Any? {
    guard !tabs.isEmpty else {
      DewScripting.fail("tell execute the page to run it in (execute active tab of front window javascript \"…\")", command)
      return nil
    }
    guard let script = command.evaluatedArguments?["javascript"] as? String, !script.isEmpty else {
      DewScripting.fail("give execute the JavaScript to run (execute … javascript \"…\")", command)
      return nil
    }
    // Each page's id, or nil for a New Page.
    var pages: [UUID?] = []
    for tab in tabs {
      guard let id = tab.id, tab.isOpen else {
        DewScripting.fail("that page is closed", number: DewScripting.noSuchObject, command)
        return nil
      }
      pages.append(tab.isFreshNewPage ? nil : id)
    }
    let answer: @MainActor ([DewResponse]) -> Any? = { responses in
      var ran = responses.makeIterator()
      let values = pages.map { page -> NSAppleEventDescriptor in
        guard page != nil, let response = ran.next() else { return AppleScriptValue.descriptor(for: NSNull()) }
        return AppleScriptValue.descriptor(fromJSON: response.stdout) ?? NSAppleEventDescriptor(string: response.stdout)
      }
      guard several else { return values.first }
      let list = NSAppleEventDescriptor.list()
      for (index, value) in values.enumerated() { list.insert(value, at: index + 1) }
      return list
    }
    let steps = pages.compactMap { $0 }.map { ["js", "--tab", $0.uuidString, "--", script] }
    if steps.isEmpty { return answer([]) }
    DewScripting.runAsDew(steps, json: true, for: command, answer: answer)
    return nil
  }
}
