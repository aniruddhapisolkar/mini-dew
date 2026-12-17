import AppKit
import DewCore
import WebKit

/// "Continue with Apple": Apple's sign-in page in a small window (or the welcome card's slot). The page posts its answer
/// to the Services ID's registered address; the post is canceled here and read instead, so it never leaves the Mac. Its
/// ID token (with this sign-in's nonce) goes to Dew's server.
@MainActor
final class AppleSignInWindow: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
  private let config: DewBackendConfig
  private var window: NSWindow?
  private var webView: WKWebView?
  var embeddedWebView: WKWebView? { webView }
  private var completion: ((Result<AppleSignInResponse.Identity, any Error>) -> Void)?
  private let nonce = AppleSignInResponse.makeNonce()

  init(config: DewBackendConfig) {
    self.config = config
  }

  func start(over parent: NSWindow?, embedded: Bool = false, completion: @escaping (Result<AppleSignInResponse.Identity, any Error>) -> Void) {
    self.completion = completion
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 600), configuration: configuration)
    webView.navigationDelegate = self
    webView.uiDelegate = self
    self.webView = webView
    if embedded {
      webView.load(URLRequest(url: config.appleAuthorizeRequestURL(nonceHash: nonce.hash)))
      return
    }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 600), styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
    window.title = "Sign in with Apple"
    window.contentView = webView
    window.isReleasedWhenClosed = false
    window.delegate = self
    if let parent {
      let f = parent.frame
      window.setFrameOrigin(NSPoint(x: f.midX - 250, y: f.midY - 300))
    } else {
      window.center()
    }
    self.window = window
    window.makeKeyAndOrderFront(nil)
    webView.load(URLRequest(url: config.appleAuthorizeRequestURL(nonceHash: nonce.hash)))
  }

  func cancel() { finish(.failure(DewAPIError.invalidInput("Apple sign-in was canceled."))) }

  private func finish(_ result: Result<AppleSignInResponse.Identity, any Error>) {
    guard let completion else { return }
    self.completion = nil
    webView?.stopLoading()
    window?.delegate = nil
    window?.close()
    window = nil
    webView = nil
    completion(result)
  }

  private func isRedirect(_ url: URL?) -> Bool {
    guard let url else { return false }
    let target = config.appleRedirectURL
    return url.scheme == target.scheme && url.host(percentEncoded: false) == target.host(percentEncoded: false) && url.port == target.port && url.path == target.path
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
               decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
    guard isRedirect(navigationAction.request.url) else { return decisionHandler(.allow) }
    decisionHandler(.cancel)
    guard let body = navigationAction.request.httpBody, var identity = AppleSignInResponse.parse(formBody: body) else {
      finish(.failure(DewAPIError.invalidInput("Apple sign-in didn't finish. Try again, or continue with email.")))
      return
    }
    identity.nonce = nonce.raw
    finish(.success(identity))
  }

  /// Apple opens some steps as popups: keep them in this window.
  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction,
               windowFeatures: WKWindowFeatures) -> WKWebView? {
    webView.load(navigationAction.request)
    return nil
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
    navigationFailed(error)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
    navigationFailed(error)
  }

  private func navigationFailed(_ error: any Error) {
    guard (error as NSError).code != NSURLErrorCancelled else { return }
    finish(.failure(DewAPIError.invalidInput("Couldn't load Apple sign-in. Check your connection and try again, or continue with email.")))
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    finish(.failure(DewAPIError.invalidInput("Apple sign-in closed unexpectedly. Try again, or continue with email.")))
  }

  func windowWillClose(_ notification: Notification) {
    if completion != nil { cancel() }
  }
}

/// "Continue with Google" (`GoogleBrowserSignIn`): Dew's server's start page in the default browser, where the person
/// is most likely signed in to Google already, or in a window of Dew's own when the default browser is this app (opening
/// it there would put a tab in this Dew). Either way the answer is Google's code, for the server to exchange.
@MainActor
final class GoogleSignInSession {
  private let flow: GoogleBrowserSignIn
  /// Nil: the default browser decides (`opensInDew`). Tests pick.
  private let inDew: Bool?
  private var browserWindow: GoogleBrowserSignInWindow?

  init(config: DewBackendConfig, inDew: Bool? = nil) {
    flow = GoogleBrowserSignIn(config: config)
    self.inDew = inDew
  }

  func start(over window: NSWindow?) async throws -> GoogleSignIn.Grant {
    defer { browserWindow = nil }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        flow.start(open: { [weak self] url in self?.open(url, over: window) }, returned: {
          // The browser is in front and the rest happens here. `NSApp.activate()` is refused from behind (`requestActivation`).
          AppActivation.activate(ignoringOtherApps: true)
        }, completion: { [weak self] result in
          self?.browserWindow?.cancel()
          continuation.resume(with: result)
        })
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.cancel() }
    }
  }

  private func open(_ url: URL, over window: NSWindow?) {
    if inDew ?? Self.opensInDew(url) {
      guard let engine = (NSApp.delegate as? AppDelegate)?.engine else {
        return flow.fail("Couldn't open Google sign-in. Try again, or continue with email.")
      }
      let browser = GoogleBrowserSignInWindow(engine: engine)
      browserWindow = browser
      let flow = flow
      browser.start(url: url, over: window, isReturn: { flow.isReturn($0) }) { result in
        switch result {
        case .success(let answer):
          if !flow.take(answer) { flow.fail("Google sign-in didn't finish. Try again, or continue with email.") }
        case .failure(let error):
          // Closed, or Google's page couldn't load: the window's own words.
          guard case .invalidInput(let message)? = error as? DewAPIError else {
            return flow.fail("Google sign-in didn't finish. Try again, or continue with email.")
          }
          flow.fail(message)
        }
      }
      return
    }
    let flow = flow
    NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
      guard error != nil else { return }
      Task { @MainActor in flow.fail("Couldn't open your browser. Try again, or continue with email.") }
    }
  }

  /// The default browser is this very app (`GoogleBrowserSignIn.opensInOwnWindow`).
  static func opensInDew(_ url: URL) -> Bool {
    GoogleBrowserSignIn.opensInOwnWindow(
      defaultBrowser: NSWorkspace.shared.urlForApplication(toOpen: url).flatMap { Bundle(url: $0)?.bundleIdentifier },
      this: Bundle.main.bundleIdentifier)
  }

  func cancel() {
    flow.cancel()
    browserWindow?.cancel()
  }
}
