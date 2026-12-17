import AppKit
import DewCore
import WebKit

/// Connects Dew's windows, tabs, library, history, downloads, and toasts to `WKWebExtensionController`
/// and `WebKitCompatBridge`. Attached by `AppDelegate` once `AppServices` and `ExtensionsSystem` exist.
@available(macOS 15.4, *)
@MainActor
final class WebKitExtensionHost {
  unowned let services: AppServices
  weak var extensions: SessionExtensions?

  private var windowAdapters: [ObjectIdentifier: WebKitExtensionWindowAdapter] = [:]
  private var tabAdapters: [UUID: WebKitExtensionTabAdapter] = [:]
  private var handleTabAdapters: [BrowserID: WebKitExtensionTabAdapter] = [:]

  init(services: AppServices, extensions: SessionExtensions) {
    self.services = services
    self.extensions = extensions
    extensions.host = self
  }

  var library: BrowserLibrary { services.library }
  var actions: BrowserActions { services.actions }
  var runtime: TabRuntime { services.runtime }
  var windows: BrowserWindows { services.windows }
  var downloads: DownloadsModel { services.downloads }
  var history: HistoryStore { services.history }
  var nativeMessagingDirectory: URL {
    services.dataDirectory.appendingPathComponent("Chromium/NativeMessagingHosts", isDirectory: true)
  }
  var activeAppState: AppState? { windows.active ?? windows.open.first }
  var extensionsSystem: ExtensionsSystem? { activeAppState?.extensions }

  // MARK: Adapter Lookup

  func windowAdapter(for app: AppState) -> WebKitExtensionWindowAdapter {
    let key = ObjectIdentifier(app)
    if let existing = windowAdapters[key] { return existing }
    let adapter = WebKitExtensionWindowAdapter(app: app, host: self)
    windowAdapters[key] = adapter
    return adapter
  }

  func tabAdapter(for tab: BrowserTab) -> WebKitExtensionTabAdapter {
    if let existing = tabAdapters[tab.id] { return existing }
    let adapter = WebKitExtensionTabAdapter(tab: tab, host: self)
    tabAdapters[tab.id] = adapter
    return adapter
  }

  func tabAdapter(for handle: any BrowserHandle) -> WebKitExtensionTabAdapter {
    if let tab = runtime.tab(for: handle) {
      return tabAdapter(for: tab)
    }
    if let existing = handleTabAdapters[handle.id] { return existing }
    let adapter = WebKitExtensionTabAdapter(standaloneHandle: handle, host: self)
    handleTabAdapters[handle.id] = adapter
    return adapter
  }

  func openWindows(for context: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
    let ordered: [AppState]
    if let active = windows.active {
      ordered = [active] + windows.open.filter { $0 !== active && !$0.isClosed }
    } else {
      ordered = windows.open.filter { !$0.isClosed }
    }
    return ordered.compactMap { app in
      if app.currentWorkspace?.isPrivate == true && !context.hasAccessToPrivateData {
        return nil
      }
      return windowAdapter(for: app)
    }
  }

  func focusedWindow(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
    guard let active = windows.active, !active.isClosed else { return nil }
    if active.currentWorkspace?.isPrivate == true && !context.hasAccessToPrivateData {
      return nil
    }
    return windowAdapter(for: active)
  }

  func openNewTab(
    configuration: WKWebExtension.TabConfiguration,
    context: WKWebExtensionContext
  ) -> WebKitExtensionTabAdapter? {
    let targetApp: AppState?
    if let winAdapter = configuration.window as? WebKitExtensionWindowAdapter, let app = winAdapter.app {
      targetApp = app
    } else {
      targetApp = activeAppState
    }

    let workspace = targetApp?.currentWorkspace ?? library.currentWorkspace
    if workspace?.isPrivate == true && !context.hasAccessToPrivateData {
      return nil
    }

    let url = configuration.url ?? URL(string: BrowserTab.newPageURLPrefix)!
    var parentTab: BrowserTab?
    if let parentAdapter = configuration.parentTab as? WebKitExtensionTabAdapter {
      parentTab = parentAdapter.tab
    }

    guard let tab = actions.createTab(
      in: workspace,
      url: url,
      switchToTab: configuration.shouldBeActive,
      parent: parentTab
    ) else { return nil }

    if configuration.shouldBePinned && !tab.pinned {
      actions.togglePin(tab)
    }
    if configuration.shouldBeMuted {
      runtime.browser(for: tab)?.setAudioMuted(true)
    }
    let adapter = tabAdapter(for: tab)
    noteTabOpened(tab)
    if configuration.shouldBeActive {
      noteTabActivated(tab, previous: nil)
    }
    return adapter
  }

  func openNewWindow(
    configuration: WKWebExtension.WindowConfiguration,
    context: WKWebExtensionContext
  ) -> WebKitExtensionWindowAdapter? {
    if configuration.shouldBePrivate && !context.hasAccessToPrivateData {
      return nil
    }
    guard let app = windows.openNewWindow(presentsSearch: false, private: configuration.shouldBePrivate) else {
      return nil
    }
    if !configuration.frame.isNull, !configuration.frame.origin.x.isNaN, !configuration.frame.origin.y.isNaN,
       !configuration.frame.size.width.isNaN, !configuration.frame.size.height.isNaN,
       let nsWindow = app.window {
      nsWindow.setFrame(configuration.frame, display: true)
    }
    if let workspace = app.currentWorkspace {
      for (idx, url) in configuration.tabURLs.enumerated() {
        if let tab = actions.createTab(in: workspace, url: url, switchToTab: idx == 0) {
          noteTabOpened(tab)
        }
      }
    }
    if configuration.shouldBeFocused {
      windows.activate(app)
      app.window?.makeKeyAndOrderFront(nil)
    }
    let adapter = windowAdapter(for: app)
    noteWindowOpened(app)
    return adapter
  }

  // MARK: Lifecycle Notifications

  func noteWindowOpened(_ app: AppState) {
    let adapter = windowAdapter(for: app)
    for controller in extensions?.allControllers ?? [] {
      controller.didOpenWindow(adapter)
    }
  }

  func noteWindowClosed(_ app: AppState) {
    let key = ObjectIdentifier(app)
    if let adapter = windowAdapters.removeValue(forKey: key) {
      for controller in extensions?.allControllers ?? [] {
        controller.didCloseWindow(adapter)
      }
    }
  }

  func noteWindowFocused(_ app: AppState?) {
    let adapter = app.map { windowAdapter(for: $0) }
    for controller in extensions?.allControllers ?? [] {
      controller.didFocusWindow(adapter)
    }
  }

  func noteTabOpened(_ tab: BrowserTab) {
    let adapter = tabAdapter(for: tab)
    for controller in extensions?.allControllers ?? [] {
      controller.didOpenTab(adapter)
    }
  }

  func noteTabClosed(_ tab: BrowserTab, windowIsClosing: Bool = false) {
    if let adapter = tabAdapters.removeValue(forKey: tab.id) {
      for controller in extensions?.allControllers ?? [] {
        controller.didCloseTab(adapter, windowIsClosing: windowIsClosing)
      }
    }
  }

  func noteTabActivated(_ tab: BrowserTab, previous: BrowserTab?) {
    let activeAdapter = tabAdapter(for: tab)
    let prevAdapter = previous.map { tabAdapter(for: $0) }
    for controller in extensions?.allControllers ?? [] {
      controller.didActivateTab(activeAdapter, previousActiveTab: prevAdapter)
    }
  }

  func noteTabPropertiesChanged(_ properties: WKWebExtension.TabChangedProperties, for handle: any BrowserHandle) {
    let adapter = tabAdapter(for: handle)
    for controller in extensions?.allControllers ?? [] {
      controller.didChangeTabProperties(properties, for: adapter)
    }
  }
}

// MARK: - Window Adapter

@available(macOS 15.4, *)
@MainActor
final class WebKitExtensionWindowAdapter: NSObject, WKWebExtensionWindow {
  weak var app: AppState?
  weak var host: WebKitExtensionHost?

  init(app: AppState, host: WebKitExtensionHost) {
    self.app = app
    self.host = host
    super.init()
  }

  func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
    guard let app, let host, let workspace = app.currentWorkspace else { return [] }
    if workspace.isPrivate && !context.hasAccessToPrivateData { return [] }
    return workspace.tabs.map { host.tabAdapter(for: $0) }
  }

  func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
    guard let app, let host, let workspace = app.currentWorkspace else { return nil }
    if workspace.isPrivate && !context.hasAccessToPrivateData { return nil }
    guard let tab = app.focusedTab ?? workspace.activeTab ?? workspace.tabs.first else { return nil }
    return host.tabAdapter(for: tab)
  }

  func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { .normal }

  func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
    guard let nsWindow = app?.window else { return .normal }
    if nsWindow.styleMask.contains(.fullScreen) { return .fullscreen }
    if nsWindow.isMiniaturized { return .minimized }
    if nsWindow.isZoomed { return .maximized }
    return .normal
  }

  func setWindowState(_ state: WKWebExtension.WindowState, for context: WKWebExtensionContext) async throws {
    guard let nsWindow = app?.window else { return }
    switch state {
    case .minimized:
      nsWindow.miniaturize(nil)
    case .maximized:
      if nsWindow.isMiniaturized { nsWindow.deminiaturize(nil) }
      if !nsWindow.isZoomed { nsWindow.zoom(nil) }
    case .fullscreen:
      if !nsWindow.styleMask.contains(.fullScreen) { nsWindow.toggleFullScreen(nil) }
    case .normal:
      if nsWindow.isMiniaturized { nsWindow.deminiaturize(nil) }
      if nsWindow.styleMask.contains(.fullScreen) { nsWindow.toggleFullScreen(nil) }
      if nsWindow.isZoomed { nsWindow.zoom(nil) }
    @unknown default:
      break
    }
  }

  func isPrivate(for context: WKWebExtensionContext) -> Bool {
    app?.currentWorkspace?.isPrivate == true
  }

  func screenFrame(for context: WKWebExtensionContext) -> CGRect {
    app?.window?.screen?.frame ?? NSScreen.main?.frame ?? .null
  }

  func frame(for context: WKWebExtensionContext) -> CGRect {
    app?.window?.frame ?? .null
  }

  func setFrame(_ frame: CGRect, for context: WKWebExtensionContext) async throws {
    app?.window?.setFrame(frame, display: true)
  }

  func focus(for context: WKWebExtensionContext) async throws {
    guard let app, let host else { return }
    host.windows.activate(app)
    app.window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func close(for context: WKWebExtensionContext) async throws {
    app?.window?.performClose(nil)
  }
}

// MARK: - Tab Adapter

@available(macOS 15.4, *)
@MainActor
final class WebKitExtensionTabAdapter: NSObject, WKWebExtensionTab {
  weak var tab: BrowserTab?
  weak var standaloneHandle: (any BrowserHandle)?
  weak var host: WebKitExtensionHost?

  init(tab: BrowserTab, host: WebKitExtensionHost) {
    self.tab = tab
    self.host = host
    super.init()
  }

  init(standaloneHandle: any BrowserHandle, host: WebKitExtensionHost) {
    self.standaloneHandle = standaloneHandle
    self.host = host
    super.init()
  }

  private var handle: (any BrowserHandle)? {
    if let tab { return host?.runtime.browser(for: tab) }
    return standaloneHandle
  }

  private var webKitHandle: WebKitBrowserHandle? {
    handle as? WebKitBrowserHandle
  }

  func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
    guard let tab, let host, let workspace = tab.workspace else { return nil }
    if workspace.isPrivate && !context.hasAccessToPrivateData { return nil }
    guard let app = host.windows.window(showing: workspace) ?? host.activeAppState else { return nil }
    return host.windowAdapter(for: app)
  }

  func indexInWindow(for context: WKWebExtensionContext) -> Int {
    guard let tab, let workspace = tab.workspace else { return NSNotFound }
    return workspace.tabs.firstIndex(where: { $0 === tab }) ?? NSNotFound
  }

  func parentTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
    guard let tab, let parent = tab.parent, let host else { return nil }
    return host.tabAdapter(for: parent)
  }

  func webView(for context: WKWebExtensionContext) -> WKWebView? {
    webKitHandle?.webView
  }

  func title(for context: WKWebExtensionContext) -> String? {
    let title = handle?.state.title ?? tab?.title ?? ""
    return title.isEmpty ? nil : title
  }

  func isPinned(for context: WKWebExtensionContext) -> Bool {
    tab?.pinned ?? false
  }

  func setPinned(_ pinned: Bool, for context: WKWebExtensionContext) async throws {
    guard let tab, let host, tab.pinned != pinned else { return }
    host.actions.togglePin(tab)
  }

  func isPlayingAudio(for context: WKWebExtensionContext) -> Bool {
    handle?.state.isAudible ?? false
  }

  func isMuted(for context: WKWebExtensionContext) -> Bool {
    handle?.state.isMuted ?? false
  }

  func setMuted(_ muted: Bool, for context: WKWebExtensionContext) async throws {
    handle?.setAudioMuted(muted)
  }

  func size(for context: WKWebExtensionContext) -> CGSize {
    webKitHandle?.webView.bounds.size ?? CGSize(width: 1200, height: 800)
  }

  func zoomFactor(for context: WKWebExtensionContext) -> Double {
    Double(webKitHandle?.webView.pageZoom ?? 1.0)
  }

  func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext) async throws {
    webKitHandle?.webView.pageZoom = zoomFactor
  }

  func url(for context: WKWebExtensionContext) -> URL? {
    handle?.addresses.url ?? handle?.state.url ?? tab?.url
  }

  func pendingURL(for context: WKWebExtensionContext) -> URL? {
    handle?.addresses.pending
  }

  func isLoadingComplete(for context: WKWebExtensionContext) -> Bool {
    !(handle?.state.isLoading ?? false)
  }

  func loadURL(_ url: URL, for context: WKWebExtensionContext) async throws {
    if let handle {
      handle.load(url)
    } else if let tab, let host {
      host.runtime.navigate(tab, to: url)
    }
  }

  func reload(fromOrigin: Bool, for context: WKWebExtensionContext) async throws {
    handle?.reload(ignoringCache: fromOrigin)
  }

  func goBack(for context: WKWebExtensionContext) async throws {
    handle?.goBack()
  }

  func goForward(for context: WKWebExtensionContext) async throws {
    handle?.goForward()
  }

  func activate(for context: WKWebExtensionContext) async throws {
    guard let tab, let host else { return }
    host.actions.goToTab(tab, userInitiated: false, inItsWindow: true)
  }

  func isSelected(for context: WKWebExtensionContext) -> Bool {
    guard let tab, let workspace = tab.workspace else { return false }
    if let app = host?.windows.window(showing: workspace) {
      return app.focusedTab === tab
    }
    return workspace.activeTab === tab
  }

  func duplicate(using configuration: WKWebExtension.TabConfiguration, for context: WKWebExtensionContext) async throws -> (any WKWebExtensionTab)? {
    guard let tab, let host else { return nil }
    let targetWorkspace = (configuration.window as? WebKitExtensionWindowAdapter)?.app?.currentWorkspace ?? tab.workspace
    guard let dup = host.actions.duplicateTab(tab, in: targetWorkspace, switchToTab: configuration.shouldBeActive) else {
      return nil
    }
    return host.tabAdapter(for: dup)
  }

  func close(for context: WKWebExtensionContext) async throws {
    guard let tab, let host else { return }
    host.actions.removingTab(tab, userInitiated: false, canUndo: false)
  }

  func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool {
    true
  }
}
