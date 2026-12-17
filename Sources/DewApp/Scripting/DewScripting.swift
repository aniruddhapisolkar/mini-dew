import AppKit
import DewCore

/// Dew's AppleScript dictionary (`Resources/Dew.sdef`): Cocoa Scripting over scriptable objects that hold only an id
/// (`ScriptWindow`, `ScriptTab`, `ScriptWorkspace`, `ScriptCommandItem`) and look the thing up again on every access,
/// so a page closed meanwhile is AppleScript's "can't get" (-1728), never stale data.
///
/// A script acts for the person (a launcher they run): through the same `AppState` actions as the sidebar, the command
/// bar and `dew`, and `dew`'s own rules where it has them (`DewCommands.runnableCommand`, `url(from:)`, the page and
/// workspace lists), without `dew`'s agent sessions, page markers or waiting for the person. What reads or acts on a
/// page's content (`execute`, a `javascript:` URL) and the `dew` verb run as `dew` itself for the sender (`runAsDew`).
@MainActor
enum DewScripting {
  static var delegate: AppDelegate? { NSApp.delegate as? AppDelegate }
  static var services: AppServices? { delegate?.services }
  /// The active window's state: where Dew's actions go (`BrowserWindows`).
  static var app: AppState? { delegate?.appState }
  static var commands: DewCommands? { delegate?.dewCommands }

  /// errAEEventFailed: what a refusal comes back as, with Dew's own words.
  nonisolated static let failed = -10000
  /// errAENoSuchObject: "can't get …".
  nonisolated static let noSuchObject = -1728
  /// errAEWriteDenied: "can't set …".
  nonisolated static let cantSet = -10006

  /// Fails the command being handled (the `make`, `set` or verb that got here), with `message`.
  static func fail(_ message: String, number: Int = failed, _ command: NSScriptCommand? = NSScriptCommand.current()) {
    command?.scriptErrorNumber = number
    command?.scriptErrorString = message
  }

  /// Runs `body`; a failure (a `DewCommands.Failure`'s words) fails the command being handled.
  @discardableResult
  static func attempt<T>(_ command: NSScriptCommand? = NSScriptCommand.current(), _ body: () throws -> T) -> T? {
    do {
      return try body()
    } catch let failure as DewCommands.Failure {
      fail(failure.message, command)
    } catch {
      fail("\(error)", command)
    }
    return nil
  }

  /// Dew is ready for page and workspace changes: signed in, past its setup (`DewCommands.requireBrowser`).
  static func requireBrowser() throws {
    guard let commands else { throw DewCommands.Failure("Dew is still starting") }
    try commands.requireBrowser()
  }

  /// An address from what a script gave: an address, or words searched for, as the command bar and `dew open` read it.
  /// No `javascript:` addresses: running JavaScript is `execute`'s, which asks first.
  static func url(from text: String) throws -> URL {
    guard let commands else { throw DewCommands.Failure("Dew is still starting") }
    let url = try commands.url(from: text)
    if isJavaScript(url) {
      throw DewCommands.Failure("a new page can't start at a javascript: address; use execute … javascript in a page")
    }
    return url
  }

  static func isJavaScript(_ url: URL) -> Bool { url.scheme?.lowercased() == "javascript" }

  /// Chrome's error number for JavaScript from Apple Events being off: here, "Allow agents" off (or Not now).
  nonisolated static let javaScriptOff = 12
  /// errAEEventNotPermitted: the person didn't allow it.
  nonisolated static let notAllowed = -1743

  /// Who sent the Apple event `command` came in: the app (or agent) behind its sender, worked out from the sender's pid
  /// as the socket works out its peer's (`AgentIdentity.resolve(appleEventSender:)`).
  static func sender(of command: NSScriptCommand) -> AgentIdentity {
    AgentIdentity.resolve(appleEventSender: senderPID(of: command), in: LiveProcessTable())
  }

  nonisolated static func senderPID(of command: NSScriptCommand) -> Int32 {
    command.appleEvent?.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value ?? 0
  }

  /// How long the sender waits for the answer (`keyTimeoutAttr`, in ticks): what `with timeout of …` says, two minutes
  /// for the default; nil for an event sent to wait for ever (`kNoTimeOut`, as AppleScript run inside Dew sends them),
  /// which only its sender's process ending stops.
  nonisolated static func senderTimeout(of command: NSScriptCommand) -> Duration? {
    let ticks = command.appleEvent?.attributeDescriptor(forKeyword: AEKeyword(keyTimeoutAttr))?.int32Value ?? Int32(kAEDefaultTimeout)
    switch ticks {
    case Int32(kNoTimeOut): return nil
    case ...0: return .seconds(120)
    default: return .milliseconds(Int64(ticks) * 1000 / 60)
    }
  }

  /// What ends a command `runAsDew` runs before it's done: the script giving up.
  @MainActor
  private final class Watch {
    var exit: DispatchSourceProcess?
    var deadline: Task<Void, Never>?

    func end() {
      exit?.cancel()
      exit = nil
      deadline?.cancel()
      deadline = nil
    }
  }

  /// Runs `argv` as `dew` would for the sender of `command`'s event: through `DewCommands.handle`, so behind what the
  /// socket is behind (Settings › AI › "Allow agents" and its question, the per-site card naming the caller, Stop in the
  /// agents' menu). The command waits (suspended, so Dew keeps handling events) and gets `answer`'s result (of the type
  /// the dictionary gives the command: a String for text, a descriptor for any), or `dew`'s
  /// refusal as its error: Chrome's 12 when agents are off, -1743 when the person said no.
  ///
  /// The script giving up stops it, as the socket stops a command when the tool hangs up: its process ending (Raycast
  /// ends its `osascript` after 10 s) or its event's timeout passing. Nothing then clicks or runs a script after the
  /// script was told it failed; a per-site question stays up its while, and the person's answer holds for the next run.
  static func runAsDew(_ argv: [String], json: Bool, for command: NSScriptCommand,
                       answer: @escaping @MainActor (DewResponse) -> Any?) {
    runAsDew([argv], json: json, for: command) { answer($0[0]) }
  }

  /// `runAsDew` for several `dew` commands in turn (`execute every tab …`: one per page), in the one command: the first
  /// refusal is the script's error, and the rest don't run; else `answer` gets every response, in order.
  static func runAsDew(_ steps: [[String]], json: Bool, for command: NSScriptCommand,
                       answer: @escaping @MainActor ([DewResponse]) -> Any?) {
    guard let commands else { return fail("Dew is still starting", command) }
    let caller = sender(of: command)
    command.suspendExecution()
    let watch = Watch()
    let work = Task { @MainActor in
      var responses: [DewResponse] = []
      for argv in steps {
        // The script gave up during the last page: the rest don't run (as `dew batch` stops between steps).
        if Task.isCancelled {
          watch.end()
          fail("stopped: the script stopped waiting", command)
          command.resumeExecution(withResult: nil)
          return
        }
        let request = DewRequest(argv: argv, cwd: NSHomeDirectory(), json: json)
        let response = await commands.handle(request, caller: caller, stream: { _ in }, notice: { _ in })
        if response.exitCode != 0 {
          watch.end()
          let name = argv.first ?? ""
          var message = response.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
          if message.hasPrefix("dew \(name): ") { message.removeFirst("dew \(name): ".count) }
          let number = switch response.exitCode {
          case 4: javaScriptOff
          case DewCommands.notAllowedCode: notAllowed
          default: failed
          }
          fail(message.isEmpty ? "dew \(name) failed (exit \(response.exitCode))" : message, number: number, command)
          command.resumeExecution(withResult: nil)
          return
        }
        responses.append(response)
      }
      watch.end()
      command.resumeExecution(withResult: answer(responses))
    }
    // Dew's own events (a script Dew runs in itself) have no other process to end.
    let pid = senderPID(of: command)
    if pid > 1, pid != getpid() {
      let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
      exit.setEventHandler { work.cancel() }
      exit.resume()
      watch.exit = exit
    }
    if let timeout = senderTimeout(of: command) {
      watch.deadline = Task { @MainActor in
        try? await Task.sleep(for: timeout)
        if !Task.isCancelled { work.cancel() }
      }
    }
  }

  /// The application's class description, which every object specifier here starts from.
  nonisolated static var applicationDescription: NSScriptClassDescription? {
    NSScriptClassDescription(for: DewApplication.self)
  }

  /// `<class> id "<id>"` of the application, under the application's `key` element.
  nonisolated static func specifier(key: String, id: String) -> NSScriptObjectSpecifier? {
    guard let app = applicationDescription else { return nil }
    return NSUniqueIDSpecifier(containerClassDescription: app, containerSpecifier: nil, key: key, uniqueID: id)
  }
}

/// The application's elements (`Dew.sdef`: windows, tabs, workspaces, commands). NSApplication's scripting reads them by
/// key-value coding on the application object itself.
extension DewApplication {
  @objc var scriptWindows: [ScriptWindow] { ScriptWindow.all() }

  @objc(valueInScriptWindowsWithUniqueID:)
  func valueInScriptWindows(withUniqueID id: Any) -> ScriptWindow? {
    ScriptWindow.all().first { $0.uniqueID == "\(id)" }
  }

  /// `make new window`: File › New Window, without the command bar (or a private one, `mode` "incognito").
  @objc(insertInScriptWindows:)
  func insertInScriptWindows(_ window: ScriptWindow) {
    window.open()
  }

  @objc(insertInScriptWindows:atIndex:)
  func insertInScriptWindows(_ window: ScriptWindow, at index: Int) {
    window.open()
  }

  /// Every page, in every sidebar workspace, in sidebar order.
  @objc var scriptTabs: [ScriptTab] {
    guard let app = DewScripting.app else { return [] }
    return app.sidebarWorkspaces.flatMap { app.pages(inWorkspace: $0.id) }.map { ScriptTab(id: $0.id) }
  }

  @objc(valueInScriptTabsWithUniqueID:)
  func valueInScriptTabs(withUniqueID id: Any) -> ScriptTab? {
    guard let uuid = UUID(uuidString: "\(id)"), let page = DewScripting.app?.tab(uuid), !page.isPendingDeletion else { return nil }
    return ScriptTab(id: uuid)
  }

  /// `make new tab` told to the application: a page in the front window (Arc's form; Chrome's tells a window).
  @objc(insertInScriptTabs:)
  func insertInScriptTabs(_ tab: ScriptTab) {
    guard let window = ScriptWindow.all().first(where: \.isActiveWindow) ?? ScriptWindow.all().first else {
      return DewScripting.fail("Dew has no window open")
    }
    window.insertInTabs(tab)
  }

  @objc(insertInScriptTabs:atIndex:)
  func insertInScriptTabs(_ tab: ScriptTab, at index: Int) {
    insertInScriptTabs(tab)
  }

  @objc var scriptWorkspaces: [ScriptWorkspace] { ScriptWorkspace.all(window: nil) }

  @objc(valueInScriptWorkspacesWithUniqueID:)
  func valueInScriptWorkspaces(withUniqueID id: Any) -> ScriptWorkspace? {
    // The sidebar's, as `workspaces` lists them: not one of Dew's hidden ones.
    guard let uuid = UUID(uuidString: "\(id)"), DewScripting.app?.sidebarWorkspaces.contains(where: { $0.id == uuid }) == true else { return nil }
    return ScriptWorkspace(id: uuid, window: nil)
  }

  @objc(valueInScriptWorkspacesWithName:)
  func valueInScriptWorkspaces(withName name: String) -> ScriptWorkspace? {
    scriptWorkspaces.first { $0.title == name }
  }

  /// `make new workspace with properties {title:…, icon:…}`.
  @objc(insertInScriptWorkspaces:)
  func insertInScriptWorkspaces(_ workspace: ScriptWorkspace) {
    workspace.create()
  }

  @objc(insertInScriptWorkspaces:atIndex:)
  func insertInScriptWorkspaces(_ workspace: ScriptWorkspace, at index: Int) {
    workspace.create()
  }

  @objc var scriptCommands: [ScriptCommandItem] { ScriptCommandItem.all() }

  @objc(valueInScriptCommandsWithUniqueID:)
  func valueInScriptCommands(withUniqueID id: Any) -> ScriptCommandItem? {
    ScriptCommandItem.all().first { $0.uniqueID == "\(id)" }
  }
}
