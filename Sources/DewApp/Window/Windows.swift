import AppKit
import DewCore

// The other windows' contents: each window's controller makes its view here (a mini-window, HTML
// fullscreen, Quick Search, the mini-window's ⌄ workspace list, the permission guide).

extension MiniWindowController {
  func makeRootView(tab: BrowserTab) -> NSView {
    MiniWindowRoot(app: app, controller: self, tab: tab)
  }
}

extension HTMLFullscreenWindowController {
  static func makeRootView(tab: BrowserTab, state: HTMLFullscreenWindowState, app: AppState, window: NSWindow) -> NSView {
    HTMLFullscreenRoot(app: app, tab: tab, state: state, window: window)
  }
}

extension QuickSearchPanel {
  func makePanelView(system: CommandSystem, app: AppState, maxHeight: CGFloat, resized: @escaping @MainActor (CGSize) -> Void,
                     closed: @escaping @MainActor () -> Void) -> NSView {
    QuickSearchPanelView(system: system, app: app, maxHeight: maxHeight, resized: resized, closed: closed)
  }
}

extension MiniWindowWorkspaceList {
  func makeListView(tab: BrowserTab, session: WorkspaceListSession) -> NSView {
    WorkspaceList(app: app, tab: tab, session: session, go: { [weak self] workspace, remember in self?.go(workspace, remember: remember) },
                      cancel: { [weak self] in self?.close() })
  }
}

extension PermissionGuide {
  func content(of panel: NSPanel) -> NSView {
    PermissionGuideContent.content(of: panel, guide: self)
  }
}

extension CommandSystem {
  /// Lays a command bar out once, detached from any window (`warmUpLazySearchViews`): the bar built at its width, its
  /// rows and their glyphs drawn, so the first ⌘T doesn't pay AppKit's first-use costs (fonts, symbol images, the text
  /// field, the glass) on top of its own.
  func layOutLazySearchOnce(_ model: LazySearchModel) {
    guard let app = env.context as? AppState else { return }
    let view = LazySearch(system: self, app: app, model: model, sessionID: nil, isWarmUp: true)
    let width = ModalLayout.dimensions(for: .lazySearch(LazySearchRequest())).width ?? 822
    view.frame = CGRect(x: 0, y: 0, width: width, height: 600)
    view.layoutSubtreeIfNeeded()
    view.frame.size.height = view.fittingHeight
    view.layoutSubtreeIfNeeded()
    view.display()
    view.dismantle()
  }
}
