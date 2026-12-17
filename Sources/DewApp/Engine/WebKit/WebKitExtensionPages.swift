import AppKit
import DewCore
import ObjectiveC
import WebKit

/// Routes Dew's `WebKitPageScripts` messages per `WKUserContentController` by `message.webView`,
/// registering handlers at most once per controller so shared `WKWebExtensionContext.webViewConfiguration`
/// instances never throw on duplicate handler registration.
@MainActor
final class WebKitMessageMux: NSObject, WKScriptMessageHandler {
  private static var associatedKey: UInt8 = 0

  private final class WeakHandle {
    weak var value: WebKitBrowserHandle?
    init(_ value: WebKitBrowserHandle) { self.value = value }
  }

  private var handlers: [ObjectIdentifier: WeakHandle] = [:]

  static func attach(_ page: WebKitBrowserHandle, to controller: WKUserContentController) {
    let mux: WebKitMessageMux
    if let existing = objc_getAssociatedObject(controller, &associatedKey) as? WebKitMessageMux {
      mux = existing
    } else {
      mux = WebKitMessageMux()
      objc_setAssociatedObject(controller, &associatedKey, mux, .OBJC_ASSOCIATION_RETAIN)
      for script in WebKitPageScripts.userScripts {
        controller.addUserScript(script)
      }
      controller.add(mux, contentWorld: WebKitPageScripts.world, name: WebKitPageScripts.drmHandler)
      controller.add(mux, contentWorld: WebKitPageScripts.world, name: WebKitPageScripts.mediaHandler)
      controller.add(mux, contentWorld: WebKitPageScripts.world, name: WebKitPageScripts.editHandler)
      controller.add(mux, contentWorld: WebKitPageScripts.world, name: WebKitPageScripts.sessionHandler)
      controller.add(mux, contentWorld: WebKitPageScripts.world, name: WebKitPageScripts.focusHandler)
    }
    mux.handlers[ObjectIdentifier(page.webView)] = WeakHandle(page)
  }

  static func detach(webView: WKWebView, from controller: WKUserContentController) {
    guard let mux = objc_getAssociatedObject(controller, &associatedKey) as? WebKitMessageMux else { return }
    mux.handlers.removeValue(forKey: ObjectIdentifier(webView))
  }

  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let webView = message.webView,
          let page = handlers[ObjectIdentifier(webView)]?.value else { return }
    page.handleScriptMessage(message)
  }
}

/// Hosts a WebKit extension popup (`WKWebExtension.Action.popupWebView`) or side panel (`WKWebView` using
/// `context.webViewConfiguration`) behind Dew's `BrowserHandle` contract.
@MainActor
final class WebKitExtensionPageHandle: NSObject, BrowserHandle, WKNavigationDelegate, WKUIDelegate {
  let id: BrowserID
  let profile: ProfileKind
  let view: NSView
  weak var delegate: (any BrowserHandleDelegate)?
  private(set) var state = BrowserState()
  var pageEngine: PageEngine { .webkit }
  var capabilities: PageCapabilities { .none }

  let webView: WKWebView
  private var observations: [NSKeyValueObservation] = []
  private var closed = false
  private var autoResizeMin = CGSize(width: 25, height: 25)
  private var autoResizeMax = CGSize(width: 800, height: 600)
  private var onCloseHandler: (@MainActor () -> Void)?

  init(
    id: BrowserID,
    profile: ProfileKind,
    webView: WKWebView,
    onClose: (@MainActor () -> Void)? = nil
  ) {
    self.id = id
    self.profile = profile
    self.webView = webView
    self.onCloseHandler = onClose
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 480))
    container.wantsLayer = true
    webView.frame = container.bounds
    webView.autoresizingMask = [.width, .height]
    webView.allowsMagnification = true
    container.addSubview(webView)
    self.view = container
    super.init()
    if webView.navigationDelegate == nil { webView.navigationDelegate = self }
    if webView.uiDelegate == nil { webView.uiDelegate = self }
    observe()
  }

  private func observe() {
    func watch<V>(_ path: KeyPath<WKWebView, V>, _ fields: BrowserState.Fields) {
      observations.append(webView.observe(path, options: [.initial, .new]) { [weak self] _, _ in
        MainActor.assumeIsolated { self?.refresh(fields) }
      })
    }
    watch(\.title, .title)
    watch(\.url, .url)
    watch(\.isLoading, .loading)
    watch(\.estimatedProgress, .loading)
    watch(\.canGoBack, .navigation)
    watch(\.canGoForward, .navigation)
  }

  private func refresh(_ changed: BrowserState.Fields) {
    guard !closed else { return }
    state.url = webView.url
    state.documentURL = webView.url
    state.title = webView.title ?? ""
    state.isLoading = webView.isLoading
    state.progress = webView.estimatedProgress
    state.canGoBack = webView.canGoBack
    state.canGoForward = webView.canGoForward
    delegate?.browserDidUpdateState(self, changed: changed)
    if changed.contains(.loading), !webView.isLoading {
      measurePreferredSize()
    }
  }

  private func measurePreferredSize() {
    let script = """
    (() => {
      const d = document.documentElement, b = document.body;
      const w = Math.max(d ? d.scrollWidth : 0, b ? b.scrollWidth : 0);
      const h = Math.max(d ? d.scrollHeight : 0, b ? b.scrollHeight : 0);
      return JSON.stringify([w, h]);
    })();
    """
    webView.evaluateJavaScript(script) { [weak self] value, _ in
      MainActor.assumeIsolated {
        guard let self, !self.closed,
              let text = value as? String,
              let data = text.data(using: .utf8),
              let nums = try? JSONDecoder().decode([Double].self, from: data),
              nums.count == 2 else { return }
        let raw = CGSize(width: nums[0], height: nums[1])
        guard raw.width > 0 || raw.height > 0 else { return }
        let clamped = CGSize(
          width: min(max(raw.width, self.autoResizeMin.width), self.autoResizeMax.width),
          height: min(max(raw.height, self.autoResizeMin.height), self.autoResizeMax.height)
        )
        if self.state.preferredContentSize != clamped {
          self.state.preferredContentSize = clamped
          self.delegate?.browserDidUpdateState(self, changed: .preferredSize)
        }
      }
    }
  }

  func setAutoResize(minimum: CGSize, maximum: CGSize) {
    autoResizeMin = minimum
    autoResizeMax = maximum
    if let existing = state.preferredContentSize {
      let clamped = CGSize(
        width: min(max(existing.width, minimum.width), maximum.width),
        height: min(max(existing.height, minimum.height), maximum.height)
      )
      if clamped != existing {
        state.preferredContentSize = clamped
        delegate?.browserDidUpdateState(self, changed: .preferredSize)
      }
    }
  }

  func load(_ url: URL) {
    guard !closed else { return }
    webView.load(URLRequest(url: url))
  }

  func goBack() { webView.goBack() }
  func goForward() { webView.goForward() }
  func goToHistoryOffset(_ offset: Int) {
    if let item = webView.backForwardList.item(at: offset) { webView.go(to: item) }
  }

  func navigationHistory() async -> [NavigationEntry] {
    let list = webView.backForwardList
    var entries: [NavigationEntry] = list.backList.enumerated().map {
      NavigationEntry(offset: $0.offset - list.backList.count, url: $0.element.url, title: $0.element.title ?? $0.element.url.absoluteString)
    }
    if let current = list.currentItem {
      entries.append(NavigationEntry(offset: 0, url: current.url, title: current.title ?? current.url.absoluteString))
    }
    entries += list.forwardList.enumerated().map {
      NavigationEntry(offset: $0.offset + 1, url: $0.element.url, title: $0.element.title ?? $0.element.url.absoluteString)
    }
    return entries
  }

  func reload(ignoringCache: Bool) {
    if ignoringCache { webView.reloadFromOrigin() } else { webView.reload() }
  }

  func stopLoading() { webView.stopLoading() }
  func setVisible(_ visible: Bool) { webView.isHidden = !visible }
  func activate() {}
  func focusContent() { view.window?.makeFirstResponder(webView) }
  func setIgnoresMouseMoves(_ ignore: Bool) {}
  func exitFullscreen() {}
  func find(_ text: String, forward: Bool, matchCase: Bool, findNext: Bool) {}
  func stopFinding(clearSelection: Bool) {}
  func setZoomLevel(_ level: Double) { webView.pageZoom = pow(1.2, level) }
  func setAudioMuted(_ muted: Bool) {}
  func mediaControl(_ action: MediaControlAction) {}

  func evaluateJavaScript(_ script: String) async throws -> String? {
    try await evaluateJavaScript(script, userGesture: false)
  }

  func evaluateJavaScript(_ script: String, userGesture: Bool) async throws -> String? {
    let value = try await webView.callAsyncJavaScript(
      "const v = await (0, eval)(s); return v === undefined ? null : JSON.stringify(v);",
      arguments: ["s": script],
      in: nil,
      contentWorld: .page
    )
    return value as? String
  }

  func showDevTools() {}
  func printPage() {}
  func viewSource() {}
  func togglePictureInPicture() {}
  func captureSnapshot() async -> NSImage? { nil }

  func close(force: Bool) {
    guard !closed else { return }
    closed = true
    observations.removeAll()
    webView.stopLoading()
    onCloseHandler?()
    onCloseHandler = nil
    webView.removeFromSuperview()
    delegate?.browserDidClose(self)
  }

  // MARK: Delegates

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    guard let url = navigationAction.request.url else {
      decisionHandler(.allow)
      return
    }
    // External links clicked inside an extension popup/side panel open as Dew tabs.
    let scheme = url.scheme?.lowercased()
    if scheme == "http" || scheme == "https" {
      if navigationAction.navigationType == .linkActivated || navigationAction.targetFrame == nil {
        _ = delegate?.browser(
          self,
          willOpen: url,
          disposition: .newForegroundTab,
          features: PopupFeatures(),
          userGesture: navigationAction.navigationType == .linkActivated
        )
        decisionHandler(.cancel)
        return
      }
    }
    decisionHandler(.allow)
  }

  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if let url = navigationAction.request.url {
      _ = delegate?.browser(
        self,
        willOpen: url,
        disposition: .newForegroundTab,
        features: PopupFeatures(),
        userGesture: true
      )
    }
    return nil
  }

  func webViewDidClose(_ webView: WKWebView) {
    delegate?.browserDidRequestClose(self)
  }
}
