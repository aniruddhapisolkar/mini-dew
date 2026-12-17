import AppKit
import DewCore

/// Folder peek: rest the pointer on a closed folder's or divider's row
/// for half a second and its pages show beside it, with a search field. Picking one shows that page, under the folder
/// that stays closed (a closed folder keeps the page you're on in view).
@MainActor
enum FolderPeek {
  /// Resting on a closed row this long opens its peek (about half a second).
  static let openDelay: Duration = .milliseconds(500)
  /// With a peek showing, the next closed row's follows quickly.
  static let switchDelay: Duration = .milliseconds(150)
  /// Leaving the row and the peek closes it after this, so the pointer can cross the gap between them.
  static let closeDelay: Duration = .milliseconds(300)

  /// A closed folder or divider with pages: what a peek shows.
  @MainActor
  enum Item {
    case folder(PageFolder)
    case divider(PageDivider)

    var id: UUID {
      switch self {
      case .folder(let f): f.id
      case .divider(let d): d.id
      }
    }

    var name: String {
      switch self {
      case .folder(let f): f.displayName
      case .divider(let d): d.name.isEmpty ? "Divider" : d.name
      }
    }

    /// The rows: a folder's divider names over their pages (its loose pages as they sit), a divider's pages.
    var rows: [Row] {
      switch self {
      case .folder(let folder):
        FolderLayout.sections(of: folder).flatMap { section -> [Row] in
          let pages = section.families.flatMap(\.tabs).map { Row.page($0) }
          guard let divider = section.divider, !pages.isEmpty else { return pages }
          return [.header(divider)] + pages
        }
      case .divider(let divider):
        FolderLayout.pages(under: divider).map { .page($0) }
      }
    }
  }

  /// A divider's name, or a page.
  struct Row: Identifiable {
    let id: UUID
    var divider: PageDivider?
    var page: BrowserTab?
    static func header(_ divider: PageDivider) -> Row { Row(id: divider.id, divider: divider) }
    static func page(_ page: BrowserTab) -> Row { Row(id: page.id, page: page) }
  }

  /// The closed folder or divider with pages whose row `id` is, in the current workspace.
  static func item(_ id: UUID, in app: AppState) -> Item? {
    guard let ws = app.currentWorkspace else { return nil }
    if let folder = ws.folder(withID: id) {
      return folder.isCollapsed && !FolderLayout.pages(in: folder).isEmpty ? .folder(folder) : nil
    }
    for folder in ws.folders where !folder.isCollapsed {
      if let divider = folder.dividers.first(where: { $0.id == id }) {
        return divider.isCollapsed && !FolderLayout.pages(under: divider).isEmpty ? .divider(divider) : nil
      }
    }
    return nil
  }

  /// Whether the folder or divider whose row `id` is, in the current workspace, is closed (cheap: asked on every
  /// pointer move over a folder's row, `TabListController.reconcileHover`).
  static func isClosed(_ id: UUID, in app: AppState) -> Bool {
    guard let ws = app.currentWorkspace else { return false }
    if let folder = ws.folder(withID: id) { return folder.isCollapsed }
    for folder in ws.folders where !folder.isCollapsed {
      if let divider = folder.dividers.first(where: { $0.id == id }) { return divider.isCollapsed }
    }
    return false
  }

  /// The row the pointer rests on, as the peek sees it: none while the pointer is on that row's ✓. The ✓'s tooltip
  /// comes out where the peek would, so the peek doesn't open
  /// there, and one that is open closes as if the pointer had left the row.
  private static func restedRow(_ sidebar: SidebarUIState) -> UUID? {
    sidebar.hoveredFolderItemID.flatMap { $0 == sidebar.folderButtonHoverID ? nil : $0 }
  }

  /// The pointer moved onto or off a folder or divider row (`TabListController.reconcileHover`), or onto or off a
  /// folder row's ✓.
  // Pointer action: folder-peek
  static func hoverChanged(_ app: AppState) {
    let sidebar = app.sidebar
    sidebar.peekTask?.cancel()
    if let suppressed = sidebar.peekSuppressedID {
      if sidebar.hoveredFolderItemID == suppressed { return }
      sidebar.peekSuppressedID = nil
    }
    if let id = restedRow(sidebar), item(id, in: app) != nil {
      guard sidebar.peekItemID != id else { return }
      let delay = sidebar.peekItemID == nil ? openDelay : switchDelay
      sidebar.peekTask = Task { @MainActor [weak app] in
        try? await Task.sleep(for: delay)
        // Only while Dew is the app in front: the list tracks the pointer in the background too, and the peek takes the
        // keyboard for its search field. Not `NSApp.isActive` alone, which reads true while a panel holds the keyboard
        // over another app (`PanelKeyboard`).
        guard !Task.isCancelled, NSApp.isActive, PanelKeyboard.dewInFront, let app, restedRow(app.sidebar) == id, !app.sidebar.isDragging,
              app.sidebar.renamingFolderItemID != id, app.sidebar.iconPickerItemID == nil, item(id, in: app) != nil else { return }
        app.sidebar.peekEngaged = false
        app.sidebar.peekItemID = id
      }
    } else if sidebar.peekItemID != nil {
      scheduleClose(app)
    }
  }

  /// The pointer went into or out of the peek.
  static func pointerInPeek(_ inside: Bool, app: AppState) {
    app.sidebar.peekHovered = inside
    if inside { app.sidebar.peekTask?.cancel() } else { scheduleClose(app) }
  }

  /// Closes the peek a moment from now unless the pointer is back on its row or in it, or it was typed in.
  static func scheduleClose(_ app: AppState) {
    app.sidebar.peekTask?.cancel()
    app.sidebar.peekTask = Task { @MainActor [weak app] in
      try? await Task.sleep(for: closeDelay)
      guard !Task.isCancelled, let app else { return }
      let sidebar = app.sidebar
      guard let id = sidebar.peekItemID, !sidebar.peekHovered, !sidebar.peekEngaged, restedRow(sidebar) != id else { return }
      close(app, onRowButton: sidebar.folderButtonHoverID == id)
    }
  }

  /// Closes it. The row's hover is worked out again from where the pointer is now (it may have gone into the peek and
  /// on from there, unseen by the list), and that row gets no new peek until the pointer has left it.
  /// - Parameter onRowButton: the pointer resting on the row's ✓ closed it: the row stays hovered, its ✓ under the
  ///   pointer, and the peek comes back when the pointer goes back onto the row's name.
  static func close(_ app: AppState, onRowButton: Bool = false) {
    let sidebar = app.sidebar
    sidebar.peekTask?.cancel()
    sidebar.peekSuppressedID = onRowButton ? nil : sidebar.peekItemID
    sidebar.peekItemID = nil
    sidebar.peekHovered = false
    sidebar.peekEngaged = false
    guard !onRowButton else { return }
    sidebar.hoveredFolderItemID = nil
    DispatchQueue.main.async { [weak app] in
      guard let app else { return }
      app.dragController.tabList?.reconcileHover()
      // The pointer has left that row already (leaving closed the peek, or it is in the peek): coming back peeks. No
      // hover change clears it otherwise, and the row's next visit showed no peek.
      if app.sidebar.hoveredFolderItemID != app.sidebar.peekSuppressedID { app.sidebar.peekSuppressedID = nil }
    }
  }

  /// Shows the page: it opens under the folder, which stays closed.
  // Pointer action: folder-peek
  static func open(_ page: BrowserTab, app: AppState) {
    close(app)
    app.actions.goToTab(page)
  }

  /// Whether a folder's or divider's row shows its peek.
  static func isShown(_ id: UUID, app: AppState) -> Bool { app.sidebar.peekItemID == id && item(id, in: app) != nil }
}

/// The peek's window: borderless, clear (the bubble draws its own glass and shadow), and it takes the keyboard for the
/// search field without making Dew's window lose its place as the main one.
final class FolderPeekWindow: NSPanel {
  init() {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    animationBehavior = .none
    collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .transient]
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

