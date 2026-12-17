import AppKit
import DewCore

/// Google sign-in in a window of Dew's own, when the default browser is this app (`GoogleSignInSession`). The browser's
/// way back to the sign-in's listener (`isReturn`) is caught before it loads, and handed back as the answer.
@MainActor
final class GoogleBrowserSignInWindow: NSObject, NSWindowDelegate, BrowserHandleDelegate {
  private let engine: any BrowserEngine
  private(set) var window: NSWindow?
  private(set) var browser: (any BrowserHandle)?
  private var completion: ((Result<URL, any Error>) -> Void)?
  private var isReturn: (URL) -> Bool = { _ in false }

  init(engine: any BrowserEngine) { self.engine = engine }

  /// The sign-in windows showing now: the keyboard's resolver finds their pages here (no browser window owns them), so ⌘Z,
  /// ⌘C or ⌘V in one of its fields is that page's (`KeyboardFocusResolver.browserContaining`).
  private static let open = NSHashTable<GoogleBrowserSignInWindow>.weakObjects()

  /// The browser of an open sign-in window whose view holds `responder`.
  static func browser(containing responder: NSResponder) -> (any BrowserHandle)? {
    guard let view = responder as? NSView, let window = view.window else { return nil }
    for signIn in open.allObjects where signIn.window === window {
      if let browser = signIn.browser, view === browser.view || view.isDescendant(of: browser.view) { return browser }
    }
    return nil
  }

  /// `completion`: the address `isReturn` recognized, or why the window closed without one.
  func start(url: URL, over parent: NSWindow?, isReturn: @escaping (URL) -> Bool = { _ in false },
             completion: @escaping (Result<URL, any Error>) -> Void) {
    self.completion = completion
    self.isReturn = isReturn
    let window = StaysClosedWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 700),
                                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.title = "Sign in with Google — \(url.host ?? "Google")"
    window.isReleasedWhenClosed = false
    window.delegate = self
    let browser = engine.createBrowser(BrowserConfig(initialURL: nil))
    browser.delegate = self
    browser.view.frame = window.contentView!.bounds
    browser.view.autoresizingMask = [.width, .height]
    window.contentView!.addSubview(browser.view)
    self.window = window
    self.browser = browser
    Self.open.add(self)
    if let parent {
      window.setFrameOrigin(NSPoint(x: parent.frame.midX - 300, y: parent.frame.midY - 350))
    } else { window.center() }
    window.makeKeyAndOrderFront(nil)
    browser.setVisible(true)
    browser.activate()
    browser.load(url)
  }

  func cancel() { finish(.failure(DewAPIError.invalidInput("Google sign-in was canceled."))) }

  private func finish(_ result: Result<URL, any Error>) {
    guard let completion else { return }
    self.completion = nil
    Self.open.remove(self)
    browser?.delegate = nil
    browser?.setVisible(false)
    browser?.close(force: true)
    browser = nil
    window?.delegate = nil
    window?.close()
    window = nil
    completion(result)
  }

  func windowWillClose(_ notification: Notification) { cancel() }

  func browser(_ browser: any BrowserHandle, decidePolicyFor request: NavigationRequest) -> NavigationPolicy {
    guard request.isMainFrame, isReturn(request.url) else { return .allow }
    // Closing a browser during its synchronous navigation callback can re-enter Chromium. Finish on the next turn.
    Task { @MainActor [weak self] in self?.finish(.success(request.url)) }
    return .cancel
  }

  func browser(_ browser: any BrowserHandle, willOpen url: URL?, disposition: OpenDisposition,
               features: PopupFeatures, userGesture: Bool) -> OpenDecision {
    // Keep authorization steps in the same window, including redirects opened by a popup.
    guard let url else { return .block }
    Task { @MainActor [weak self] in self?.browser?.load(url) }
    return .handled
  }

  func browserDidUpdateState(_ browser: any BrowserHandle, changed: BrowserState.Fields) {
    if let host = browser.state.url?.host { window?.title = "Sign in with Google — \(host)" }
    if let error = browser.state.lastError, error.code != -3 {
      Task { @MainActor [weak self] in
        self?.finish(.failure(DewAPIError.invalidInput("Couldn't load Google sign-in. Check your connection and try again.")))
      }
    }
  }

  func browser(_ browser: any BrowserHandle, renderProcessTerminated reason: String) {
    finish(.failure(DewAPIError.invalidInput("Google sign-in closed unexpectedly. Please try again.")))
  }

  func browserDidRequestClose(_ browser: any BrowserHandle) { cancel() }
  func browserDidClose(_ browser: any BrowserHandle) { cancel() }

  func browser(_ browser: any BrowserHandle, handleKeyEvent event: NSEvent, isPreDispatch: Bool) -> Bool {
    // Chromium leaves standard editing shortcuts to AppKit. Use the same menu forwarding as ordinary pages.
    (NSApp.delegate as? AppDelegate)?.commandSystem?.handleEngineKeyEvent(event, isPreDispatch: isPreDispatch) ?? false
  }
}
