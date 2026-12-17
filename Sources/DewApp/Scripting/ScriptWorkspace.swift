import AppKit
import DewCore

/// AppleScript's `workspace` (synonym `space`, with Arc's class code): a sidebar workspace, by its id, the one `dew`
/// prints. Reached through a window (`workspaces of window 2`, Arc's `spaces of window 2`), `focus` shows it there.
@MainActor
@objc(DewScriptWorkspace)
final class ScriptWorkspace: NSObject {
  /// The workspace's id; nil for one a `make new workspace` hasn't made yet.
  nonisolated(unsafe) private(set) var id: UUID?
  /// The window it was reached through, which `focus` shows it in.
  private weak var window: AppState?
  private var pendingTitle: String?
  private var pendingIcon: String?

  /// For `make new workspace` (NSCreateCommand).
  override init() { super.init() }

  init(id: UUID, window: AppState?) {
    self.id = id
    self.window = window
  }

  /// The sidebar's workspaces, in its order.
  static func all(window: AppState?) -> [ScriptWorkspace] {
    (DewScripting.app?.sidebarWorkspaces ?? []).map { ScriptWorkspace(id: $0.id, window: window) }
  }

  nonisolated override var objectSpecifier: NSScriptObjectSpecifier? {
    guard let id else { return nil }
    return DewScripting.specifier(key: "scriptWorkspaces", id: id.uuidString)
  }

  private var model: Workspace? { id.flatMap { DewScripting.app?.library.workspace(withID: $0) } }

  private func requireModel() throws -> Workspace {
    guard let model else { throw DewCommands.Failure("that workspace is gone") }
    return model
  }

  // MARK: Properties

  @objc var uniqueID: String { id?.uuidString ?? "" }

  @objc var title: String {
    get { pendingTitle ?? model?.displayTitle ?? "" }
    set {
      guard id != nil else { pendingTitle = newValue; return }
      DewScripting.attempt {
        try DewScripting.requireBrowser()
        let model = try requireModel()
        guard !newValue.trimmingCharacters(in: .whitespaces).isEmpty else { throw DewCommands.Failure("a workspace's title can't be empty") }
        DewScripting.app?.actions.editWorkspace(model, title: newValue)
      }
    }
  }

  @objc var icon: String {
    get { pendingIcon ?? model?.icon ?? "" }
    set {
      guard id != nil else { pendingIcon = newValue; return }
      DewScripting.attempt {
        try DewScripting.requireBrowser()
        DewScripting.app?.actions.editWorkspace(try requireModel(), icon: newValue)
      }
    }
  }

  /// What a name specifier (`space "Work"`, `workspace "Work"`) compares.
  @objc var name: String { title }

  @objc var isPrivate: Bool { model?.isPrivate ?? false }
  /// `temporary`, kept for scripts that read it: an incognito workspace that closes once its last page goes (quick
  /// workspaces aren't temporary: Quick is one inbox).
  @objc var isTemporary: Bool { model?.closesWhenEmpty ?? false }

  /// Its pages, in sidebar order.
  @objc var tabs: [ScriptTab] {
    guard let id, let app = DewScripting.app else { return [] }
    return app.pages(inWorkspace: id).map { ScriptTab(id: $0.id) }
  }

  @objc(valueInTabsWithUniqueID:)
  func valueInTabs(withUniqueID id: Any) -> ScriptTab? {
    tabs.first { $0.uniqueID == "\(id)" }
  }

  // MARK: Making

  /// `make new workspace`: in the sidebar, without going to it ("New Workspace" without a title).
  func create() {
    DewScripting.attempt {
      try DewScripting.requireBrowser()
      let title = pendingTitle.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
      guard let app = DewScripting.app,
            let id = app.createWorkspace(title: title.isEmpty ? "New Workspace" : title, icon: pendingIcon ?? "",
                                         isPrivate: false, switchTo: false)
      else { throw DewCommands.Failure("couldn't make a workspace") }
      self.id = id
      pendingTitle = nil
      pendingIcon = nil
    }
  }

  /// `make new tab at workspace "X" with properties {URL:…}`: a page there, in front only if the workspace is.
  @objc(insertInTabs:)
  func insertInTabs(_ tab: ScriptTab) {
    DewScripting.attempt {
      try DewScripting.requireBrowser()
      let model = try requireModel()
      guard let app = DewScripting.app else { throw DewCommands.Failure("Dew has no window yet") }
      guard let text = tab.pendingURL else {
        throw DewCommands.Failure("give a page made in a workspace its URL (with properties {URL:\"…\"})")
      }
      let inFront = app.currentWorkspace === model
      guard let id = app.createTab(url: try DewScripting.url(from: text),
                                   options: TabOpenOptions(switchToTab: inFront, createLast: true, workspaceID: model.id))
      else { throw DewCommands.Failure("couldn't open the page") }
      tab.opened(as: id)
    }
  }

  @objc(insertInTabs:atIndex:)
  func insertInTabs(_ tab: ScriptTab, at index: Int) { insertInTabs(tab) }

  // MARK: Commands

  /// Shows it, as a click on it in the sidebar: in the window it was reached through (brought forward), else the front
  /// window. One another window shows already brings that window forward.
  @objc func handlesFocusScriptCommand(_ command: NSScriptCommand) -> Any? {
    DewScripting.attempt(command) {
      try DewScripting.requireBrowser()
      let model = try requireModel()
      if let window, !window.isClosed, window !== DewScripting.services?.windows.active {
        DewScripting.services?.windows.bringForward(window)
      }
      DewScripting.app?.goToWorkspace(model.id, opensNewPage: false)
    }
    return nil
  }
}
