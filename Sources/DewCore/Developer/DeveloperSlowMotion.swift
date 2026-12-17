import Foundation

/// Developer mode's Slow motion on Chromium pages (`DeveloperSpeed`): their CSS and Web Animations play at `rate`
/// through the DevTools protocol's `Animation.setPlaybackRate`, on a session of the page's own
/// (`BrowserHandle.openDevToolsSession`), attached to its frames from other sites too (each its own target). The
/// Animation domain is on in it so the rate holds in the page's next documents. Only while a speed other than Normal is
/// set: at Normal every session sets the rate back to 1 and closes, and none is open. Script-driven animation
/// (`requestAnimationFrame`, timers) and video keep their own clock.
@MainActor
public final class DeveloperSlowMotion {
  private final class Page {
    weak var handle: (any BrowserHandle)?
    var session: (any PageDevToolsSession)?
    /// The session's own target and the frame targets it attached.
    var targets: [String] = []
    init(handle: any BrowserHandle) { self.handle = handle }
  }
  private var pages: [ObjectIdentifier: Page] = [:]
  private var nextID = 1
  private static let attached = Data("Target.attachedToTarget".utf8)
  /// The playback rate now: 1 at Normal.
  public private(set) var rate: Double = 1

  public init() {}

  /// Pages slowed now (tests).
  public var count: Int { pages.values.filter { $0.handle != nil }.count }

  /// A new rate for every page slowed and those to come (`slow(_:)`); 1 closes every session.
  public func setRate(_ rate: Double) {
    self.rate = rate
    if rate == 1 {
      for page in pages.values { close(page) }
      pages.removeAll()
      return
    }
    for page in pages.values { apply(page) }
  }

  /// Slows `handle`'s page at the current rate (once; a WebKit page has no session and isn't slowed).
  public func slow(_ handle: any BrowserHandle) {
    guard rate != 1, handle.pageEngine == .chromium else { return }
    for (key, page) in pages where page.handle == nil {
      page.session?.close()
      pages[key] = nil
    }
    let key = ObjectIdentifier(handle)
    guard pages[key] == nil else { return }
    let page = Page(handle: handle)
    pages[key] = page
    Task { @MainActor [weak self, weak handle, weak page] in
      guard let handle, let page else { return }
      let session = try? await DeveloperMode.$bypassesNoDewGate.withValue(true) {
        try await handle.openDevToolsSession(receive: { [weak self, weak page] data in
          guard let self, let page else { return }
          self.receive(data, for: page)
        })
      }
      guard let session else { return }
      // Back to Normal, or the page gone, while the session opened: it closes again.
      guard let self, self.rate != 1, self.pages[key] === page, page.handle != nil else { session.close(); return }
      page.session = session
      page.targets = [session.sessionID]
      self.apply(page)
      self.send(page, "Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true], to: session.sessionID)
    }
  }

  private func receive(_ data: Data, for page: Page) {
    // The Animation domain's own events (one per animation) aren't read.
    guard data.range(of: Self.attached) != nil, let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          message["method"] as? String == "Target.attachedToTarget", let params = message["params"] as? [String: Any],
          let child = params["sessionId"] as? String, ((params["targetInfo"] as? [String: Any])?["type"] as? String) == "iframe"
    else { return }
    // A frame from another site: slowed too, and its own frames from other sites.
    page.targets.append(child)
    send(page, "Animation.enable", [:], to: child)
    send(page, "Animation.setPlaybackRate", ["playbackRate": rate], to: child)
    send(page, "Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true], to: child)
  }

  private func apply(_ page: Page) {
    for target in page.targets {
      send(page, "Animation.enable", [:], to: target)
      send(page, "Animation.setPlaybackRate", ["playbackRate": rate], to: target)
    }
  }

  private func close(_ page: Page) {
    for target in page.targets {
      send(page, "Animation.setPlaybackRate", ["playbackRate": 1], to: target)
      send(page, "Animation.disable", [:], to: target)
    }
    page.session?.close()
    page.session = nil
  }

  private func send(_ page: Page, _ method: String, _ params: [String: Any], to sessionID: String) {
    guard let session = page.session else { return }
    nextID += 1
    guard let data = try? JSONSerialization.data(withJSONObject: ["id": nextID, "method": method, "params": params, "sessionId": sessionID])
    else { return }
    session.send(data)
  }
}
