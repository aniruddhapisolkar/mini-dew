import AppKit
import DewCore
import Observation

/// A site's suggestion as a one-time quiet toast, then only in its site menu: the first
/// time one is ready for the site of the page in front, at a calm
/// moment. That is: the page has loaded and stayed in front for `calm` seconds in the key window (one toast, from the
/// window the person is using), nothing was pressed, scrolled or clicked meanwhile, nothing is open over the window (a
/// modal, a popover or a menu, the find bar, the person's own Send to Agent picker), no agent is at work, and not on an
/// incognito page.
/// Its action takes it, "Not now" drops it, its ✕ only hides it (it stays in the site menu). Still one a day.
@MainActor
final class SiteSuggestionToaster {
  private weak var app: AppState?
  private var monitor: Any?
  private var lastKey = Date.distantPast
  private var pending: Task<Void, Never>?
  /// How long the page stays in front, loaded, with no key pressed, before the toast.
  static let calm: TimeInterval = 3
  /// Its toasts' ids start with this (Tips stay quiet while one is up: `HintSystem.busyNow`).
  static let toastIDPrefix = "suggestion."

  init(app: AppState) {
    self.app = app
    // Pointer action: none — notes the person is busy, so the toast waits for a calm moment
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
      self?.lastKey = Date()
      return event
    }
    follow()
  }

  func stop() {
    pending?.cancel()
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
  }

  /// Watches the page in front and its load: each change waits for a calm moment.
  private func follow() {
    withObservationTracking {
      _ = app?.focusedTab?.id
      _ = app?.focusedTab?.liveState.hasCompletedLoad
      _ = app?.focusedTab?.liveState.documentGeneration
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.monitor != nil else { return }
        if self.app?.focusedTab?.liveState.hasCompletedLoad == true {
          schedule()
        } else {
          pending?.cancel()
          pending = nil
        }
        follow()
      }
    }
  }

  /// Checks again after a calm moment (also asked for by the E2E, for a page already in front).
  func schedule() {
    pending?.cancel()
    let tabID = app?.focusedTab?.id
    pending = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(Self.calm))
      guard !Task.isCancelled, let self else { return }
      offer(on: tabID)
    }
  }

  /// Something open over the window: a modal, a popover, a menu being tracked, the find bar, or the person's own Send to
  /// Agent picker (`AppExtras.appChat`'s `isPicking`).
  static func somethingOpen(over window: NSWindow, app: AppState, tab: BrowserTab) -> Bool {
    if app.commandSystem?.env.modals.modal != nil || tab.liveState.isFinding || AppExtras.appChat?.isPicking(in: app) == true { return true }
    if RunLoop.current.currentMode == .eventTracking { return true }
    return NSApp.windows.contains { other in other !== window && other.isVisible && other.className.contains("Popover") }
  }

  private func offer(on tabID: UUID?) {
    guard let app, let window = app.window, window.isKeyWindow, let tab = app.focusedTab, tab.id == tabID,
          case .loaded = tab.liveState.loadState, NSApp.isActive, Date().timeIntervalSince(lastKey) >= Self.calm,
          !Self.somethingOpen(over: window, app: app, tab: tab),
          tab.workspace?.isPrivate != true, app.privateProfile(of: tab) == nil, let host = tab.url?.host() else {
      return
    }
    // Not over the tour or a tip (one teaching surface at a time): it comes at a later calm moment on this site.
    guard app.hints?.isTeaching != true else { return }
    guard let suggestions = app.services.suggestions, let s = suggestions.toast(for: SiteMatching.site(of: host)) else { return }
    suggestions.toasted(s)
    app.hints?.otherTeachingShown()
    let id = Self.toastIDPrefix + s.id
    // Sticky until answered, with ✕ to hide it without dropping it.
    app.toasts.post(Toast(id: id, title: s.title, text: s.detail ?? "", icon: s.icon, sticky: true, showsDismissButton: true,
                          action: Toast.Action(title: s.actionTitle, plain: true) { [weak suggestions] in suggestions?.take(s) },
                          secondaryAction: Toast.Action(title: "Not now", plain: true) { [weak app, weak suggestions] in
                            suggestions?.dismiss(s)
                            app?.toasts.dismiss(id: id)
                          }))
  }
}
