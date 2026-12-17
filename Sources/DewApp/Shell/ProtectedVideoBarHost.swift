import AppKit
import DewCore

/// WebKit routing's bar (`ProtectedVideoBarOverlay`, without a view): while its page shows here, the page's
/// `ProtectedVideoBar` is Dew's glass toast, as a slow page's is. "This video can't play in Dew" with Open in Safari,
/// Open in <another browser that plays protected video> (when one is installed: `WebKitRouting.otherBrowser()`), and
/// Try in WebKit or Load in Chromium as the funnel offers, on a row of its own (the toast's `moreActions`). Each bar
/// its own toast; its buttons act only while that bar is up. The pane and the mini-window make one per page shown and
/// `end()` it when the page stops showing there: its toast goes with it.
@MainActor
final class ProtectedVideoBarHost {
  private let app: AppState
  let tab: BrowserTab
  private var postedSerial: Int?
  private var observation: StateObservation?

  /// Each bar its own toast: a click on an older bar's toast never reaches a newer bar's actions.
  static func toastID(_ tab: UUID, serial: Int) -> String { "protectedVideo.\(tab.uuidString).\(serial)" }
  private var postedID: String? { postedSerial.map { Self.toastID(tab.id, serial: $0) } }

  // The bar's words, read by the E2E as `ProtectedVideoBarOverlay`'s statics.
  static let title = "This video can't play in Dew"
  static let text = "Its protection doesn't work here. Open it in another browser."
  static let stalledTitle = "This video isn't playing"
  static func stalledText(_ offer: ProtectedVideoFunnel.BarOffer) -> String {
    let other = offer.tryChromium ? "Load it in Chromium, or open" : offer.tryWebKit ? "Try it in WebKit, or open" : "Open"
    return "Its license hasn't come. \(other) it in another browser."
  }
  static let routingOffTitle = "This page is still in WebKit"
  static let routingOffText = "Loading it in Chromium would lose what you typed or sent here."

  init(app: AppState, tab: BrowserTab) {
    self.app = app
    self.tab = tab
    // `.onChange(of: protectedVideoBar, initial: true)`.
    observation = StateObservation(value: { [weak tab] in tab?.liveState.protectedVideoBar }, changed: { [weak self] _ in
      guard let self else { return }
      self.sync(self.tab.liveState.protectedVideoBar)
    })
    // Its first look on the next turn: the pane makes it in its layout pass, where no toast is posted.
    RunLoop.main.perform { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.observation != nil else { return }
        self.sync(self.tab.liveState.protectedVideoBar)
      }
    }
  }

  /// The page no longer shows here: its toast goes.
  func end() {
    observation?.cancel()
    observation = nil
    if let postedID { app.toasts.dismiss(id: postedID) }
    postedSerial = nil
  }

  private func sync(_ bar: ProtectedVideoBar?) {
    guard let bar else {
      if let postedID { app.toasts.dismiss(id: postedID); postedSerial = nil }
      return
    }
    guard postedSerial != bar.serial else { return }
    let routing = app.runtime.webKitRouting
    let tab = self.tab, serial = bar.serial
    // Only while this bar is up: a later document's (or none) makes its buttons do nothing.
    func act(_ run: @escaping @MainActor @Sendable () -> Void) -> @MainActor @Sendable () -> Void {
      { if tab.liveState.protectedVideoBar?.serial == serial { run() } }
    }
    let title: String, text: String
    switch bar.reason {
    case .failed: (title, text) = (Self.title, Self.text)
    case .stalled: (title, text) = (Self.stalledTitle, Self.stalledText(bar.offer))
    case .routingOff: (title, text) = (Self.routingOffTitle, Self.routingOffText)
    }
    var toast = Toast(id: Self.toastID(tab.id, serial: serial), title: title, text: text, icon: "play.slash", iconColorRole: .failure, sticky: true,
                      showsDismissButton: true,
                      action: Toast.Action(title: "Open in Safari", perform: act { _ = routing.openOutside(tab, bundleID: WebKitRouting.safariBundleID) }),
                      secondaryAction: bar.otherBrowser.map { other in
                        Toast.Action(title: "Open in \(other.name)", plain: true, perform: act { _ = routing.openOutside(tab, bundleID: other.bundleID) })
                      })
    if bar.offer.tryWebKit { toast.moreActions.append(Toast.Action(title: "Try in WebKit", plain: true, perform: act { routing.tryIn(tab, .webkit) })) }
    if bar.offer.tryChromium {
      toast.moreActions.append(Toast.Action(title: "Load in Chromium", plain: true, perform: act { routing.tryIn(tab, .chromium) }))
    }
    if let postedID { app.toasts.dismiss(id: postedID) }
    app.toasts.post(toast)
    postedSerial = bar.serial
  }
}
