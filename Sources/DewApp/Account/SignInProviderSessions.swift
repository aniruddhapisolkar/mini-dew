import AppKit
import DewCore
import Observation
import WebKit

// The sign-in's providers, kept alive while it shows (SignInModalView.swift draws the sign-in): kept apart so the app (docs/app-ui.md) shares them.

/// Keeps the Apple window / Google session alive while the modal shows.
@MainActor
@Observable
final class SignInProviders {
  private(set) var isWorking = false
  private(set) var appleWebView: WKWebView?
  private(set) var isWaitingForSafari = false
  private var appleWindow: AppleSignInWindow?
  /// Apple's page is open, on the card or in its own sheet (not Safari's: `isWaitingForSafari`).
  var isSigningInWithApple: Bool { appleWindow != nil }
  private var appleInSafari: AppleBrowserSignIn?
  private var googleSession: GoogleSignInSession?

  func apple(config: DewBackendConfig, over window: NSWindow?, embedded: Bool = false,
             completion: @escaping @MainActor (Result<AppleSignInResponse.Identity, any Error>) -> Void) {
    guard !isWorking else { return }
    isWorking = true
    if config.appleBrowserReturnURL != nil { return appleThroughSafari(config: config, completion: completion) }
    let flow = AppleSignInWindow(config: config)
    appleWindow = flow
    flow.start(over: window, embedded: embedded) { [weak self] result in
      self?.appleWindow = nil
      self?.appleWebView = nil
      self?.isWorking = false
      completion(result)
    }
    if embedded { appleWebView = flow.embeddedWebView }
  }

  /// Safari by name, not the default browser: Dew is often the default, and Safari is where Apple offers Touch ID.
  private func appleThroughSafari(config: DewBackendConfig, completion: @escaping @MainActor (Result<AppleSignInResponse.Identity, any Error>) -> Void) {
    let flow = AppleBrowserSignIn(config: config)
    appleInSafari = flow
    isWaitingForSafari = true
    flow.start(open: { url in
      guard let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else {
        return flow.fail("Couldn't open Safari. Continue with email instead.")
      }
      NSWorkspace.shared.open([url], withApplicationAt: safari, configuration: NSWorkspace.OpenConfiguration()) { _, error in
        guard error != nil else { return }
        Task { @MainActor in flow.fail("Couldn't open Safari. Continue with email instead.") }
      }
    }, returned: {
      // Safari is in front and the rest happens here. `NSApp.activate()` is refused from behind (`requestActivation`).
      AppActivation.activate(ignoringOtherApps: true)
    }, completion: { [weak self] result in
      self?.appleInSafari = nil
      self?.isWaitingForSafari = false
      self?.isWorking = false
      completion(result)
    })
  }

  func google(config: DewBackendConfig, over window: NSWindow?) async throws -> GoogleSignIn.Grant {
    guard !isWorking else { throw DewAPIError.invalidInput("A sign-in is already in progress.") }
    isWorking = true
    let session = GoogleSignInSession(config: config)
    googleSession = session
    defer { googleSession = nil; isWorking = false }
    return try await session.start(over: window)
  }

  func cancel() {
    appleWindow?.cancel()
    appleInSafari?.cancel()
    googleSession?.cancel()
  }
}
