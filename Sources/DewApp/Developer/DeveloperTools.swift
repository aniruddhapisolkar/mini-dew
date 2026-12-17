import AppKit
import DewCore

/// Developer mode's tools in the running app (`DeveloperMode`): its switch starts and stops them
/// (`Preferences.developerMode`), and the Developer menu and command-bar section run them on the page in front
/// (`AppState.performDeveloperAction`). Its windows are AppKit's own (`DeveloperWindow`).
///
/// Being on costs nothing until a tool is used: nothing listens, records or watches. Each tool reads what it shows when
/// it's used: the extension report when its window opens (`DeveloperExtensionReport`), the page report when it's copied
/// (`DeveloperFingerprint`, `DeveloperConsole`). Only a page run without Dew is followed, and only while one is
/// (`DeveloperNoDewNotice`). Nothing of a private page is read. Speed (`DeveloperSpeed`) is
/// applied only while not Normal (`speedsChanged`).
@MainActor
final class DeveloperTools {
  private unowned let services: AppServices
  private(set) var isOn = false
  /// Slow motion's pages (`DeveloperSlowMotion`) and windows (`DeveloperWindowClock`).
  let slowMotion = DeveloperSlowMotion()
  private let clock = DeveloperWindowClock()
  /// Each window's notice that a page it shows runs without Dew (`DeveloperNoDewNotice`), made when a page is run
  /// without Dew and gone when none is.
  private var notices: [DeveloperNoDewNotice] = []
  /// The open tool windows, by kind and page (E2E reads them).
  private(set) var windows: [String: DeveloperWindow] = [:]

  init(services: AppServices) {
    self.services = services
  }

  /// The switch, as it reads now (a flip, or the account gaining or losing it).
  func settingChanged() {
    let on = services.preferences.developerMode
    guard on != isOn else { return }
    isOn = on
    // Off: its Speed reads Normal (`Preferences.developerMode` stored Normal) and are undone.
    speedsChanged()
    if !on {
      endNotices()
      for window in windows.values { window.close() }
      windows.removeAll()
      // Pages left without Dew get their scripts back.
      for id in services.runtime.tabIDsWithBrowsers {
        // Also one whose "on" press is still under way: this press comes after it and wins.
        if let handle = services.runtime.browser(forTabID: id), handle.runsWithoutDewPressed { handle.setRunsWithoutDew(false) }
      }
    }
  }

  /// Launch: the switch as stored (on, the tools start).
  func start() {
    if services.preferences.developerMode { settingChanged() }
  }

  func stop() {
    slowMotion.setRate(1)
    clock.setRate(1, windows: [])
    services.runtime.onBrowserAttached = nil
    endNotices()
    for window in windows.values { window.close() }
    windows.removeAll()
  }

  // MARK: Speeds

  /// Speed as the preferences read now (Normal while developer mode is off): Dew's moves, or the whole clock. Normal sets,
  /// watches and opens nothing; a speed is applied to what there is and, for the whole clock, to the windows and pages
  /// that come while it's set.
  func speedsChanged() {
    DeveloperSpeed.applyMotionFactors(services.preferences)
    let rate = services.preferences.developerClockRate
    guard rate != slowMotion.rate || rate != clock.rate else { return }
    clock.setRate(rate, windows: slowableWindows())
    slowMotion.setRate(rate)
    if rate == 1 {
      services.runtime.onBrowserAttached = nil
    } else {
      for id in services.runtime.tabIDsWithBrowsers {
        if let handle = services.runtime.browser(forTabID: id) { slowMotion.slow(handle) }
      }
      services.runtime.onBrowserAttached = { [weak self] _, handle in self?.slowMotion.slow(handle) }
    }
  }

  /// A window's intro ended: Slow motion, if set, reaches it too (`DeveloperWindowClock` left it alone meanwhile).
  func windowsChanged() {
    guard clock.rate != 1 else { return }
    clock.setRate(clock.rate, windows: slowableWindows())
  }

  /// Every Dew window but one showing the first-launch intro (design rule P4: it keeps its clock).
  private func slowableWindows() -> [NSWindow] {
    let intro = Set(services.windows.open.filter { $0.signInIntro != nil }.compactMap { $0.window.map(ObjectIdentifier.init) })
    return NSApp.windows.filter { !intro.contains(ObjectIdentifier($0)) }
  }

  // MARK: Actions

  func perform(_ action: DeveloperAction, in app: AppState) {
    guard isOn else { return }
    let tab = app.activeTabID.flatMap { app.findTab($0) }
    let handle = tab.flatMap { services.runtime.browser(for: $0) }
    switch action {
    case .runWithoutDew:
      guard let handle, handle.pageEngine == .chromium else { return }
      let on = !handle.state.runsWithoutDew
      handle.setRunsWithoutDew(on)
      // Every window watches for it (the page could show in another), until no page runs without Dew.
      if on { for window in services.windows.open { notice(for: window) } }
    case .extensions:
      let pages = { [weak self] () -> [DeveloperExtensionReport.Page] in
        guard let self else { return [] }
        return self.services.runtime.tabIDsWithBrowsers.compactMap { id in
          guard let tab = app.findTab(id) ?? self.services.library.tab(withID: id),
                let handle = self.services.runtime.browser(forTabID: id) else { return nil }
          return DeveloperExtensionReport.Page(tabID: handle.id.rawValue > 0 ? handle.id.rawValue : nil, host: tab.url?.host() ?? "",
                                               isPrivate: self.services.runtime.isPrivate(tab))
        }
      }
      let extensions = services.engine.extensions
      show(kind: "extensions", tabID: nil) {
        DeveloperWindow.extensions(load: { () async -> DeveloperExtensionReport.Report? in
          guard let json = try? await extensions.evaluateInManagementPage(DeveloperExtensionReport.reportScript) else { return nil }
          return DeveloperExtensionReport.parse(json)
        }, pages: pages, openDevTools: { e in
          Task { @MainActor in _ = try? await extensions.evaluateInManagementPage(DeveloperExtensionReport.openDevToolsScript(e)) }
        })
      }
    case .copyPageReport:
      Task { @MainActor [weak self] in
        guard let self else { return }
        let text = await self.pageReport(tab: tab, handle: handle)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        app.toasts.post(Toast(id: "developer.pageReport", title: "Page report copied",
                              text: "What the page sees, its console errors and the extensions. Addresses cut to the host, no cookies.",
                              icon: "doc.on.clipboard", iconColorRole: .success))
      }
    case .replayIntro:
      IntroReplayWindow.start(from: app)
    }
  }

  /// One window per kind and page: asked again, it comes to the front with what's new.
  private func show(kind: String, tabID: UUID?, make: () -> DeveloperWindow) {
    let key = kind + (tabID.map { ".\($0.uuidString)" } ?? "")
    if let window = windows[key], window.isVisible {
      window.reload()
      window.bringForward()
      return
    }
    let window = make()
    window.onClose = { [weak self] in self?.windows[key] = nil }
    windows[key] = window
    window.bringForward()
  }

  static func site(of tab: BrowserTab) -> String { tab.url?.host() ?? "this page" }

  /// What the page sees of the engine, as the bundle's lines (`DeveloperFingerprint.summary`); nil for a WebKit page.
  private func pageSees(_ handle: any BrowserHandle, isPrivate: Bool) async -> [String]? {
    guard handle.pageEngine == .chromium else { return nil }
    // Developer mode's own read: let through on a page without Dew, which refuses the app's other script calls.
    let raw: String?
    do {
      raw = try await DeveloperMode.$bypassesNoDewGate.withValue(true) { try await handle.evaluateJavaScript(DeveloperFingerprint.script) }
    } catch {
      raw = "{\"error\": \(Self.jsonString(String(describing: error)))}"
    }
    // The native passkey gate (patch 0049) is process-wide inside Blink: on in a page without Dew too.
    return DeveloperFingerprint.summary(fromProbe: raw, engine: services.engine.versionDescription,
                                        nativePasskeyGate: services.engine.nativePasskeyGateActive, isPrivate: isPrivate)
  }

  private func pageReport(tab: BrowserTab?, handle: (any BrowserHandle)?) async -> String {
    let info = Bundle.main.infoDictionary ?? [:]
    let app = "Dew \(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
      + " \(Bundle.main.bundleIdentifier ?? "")\(DeveloperMode.isDevBuild ? ", dev build" : "")"
    let os = ProcessInfo.processInfo.operatingSystemVersionString
    let report: DeveloperExtensionReport.Report? = await {
      guard let json = try? await services.engine.extensions.evaluateInManagementPage(DeveloperExtensionReport.reportScript) else { return nil }
      return DeveloperExtensionReport.parse(json)
    }()
    let extensions = report?.extensions ?? services.engine.extensions.installed.map {
      DeveloperExtensionReport.Extension(id: $0.id, name: $0.name, version: $0.version, state: $0.isEnabled ? "ENABLED" : "DISABLED",
                                         location: "", worker: nil, hasWorker: false, problems: [], hasAllHosts: false,
                                         hosts: [], incognito: false, errorCollection: false)
    }
    // A private page: its console isn't read, nor its site or its replaced functions named.
    let isPrivate = tab.map { services.runtime.isPrivate($0) } ?? false
    var sees: [String]?
    if let handle { sees = await pageSees(handle, isPrivate: isPrivate) }
    // The console as the page's renderer kept it, read now (`DeveloperConsole`): nothing was recorded before.
    var console: [DeveloperConsole.Message]? = []
    if !isPrivate, let handle, handle.pageEngine == .chromium { console = await DeveloperConsole.read(handle) }
    return DeveloperPageReport.text(.init(
      app: app, engine: services.engine.versionDescription, macOS: os, site: isPrivate ? nil : tab?.url?.host(), isPrivate: isPrivate,
      pageEngine: handle.map { $0.pageEngine == .chromium ? "Chromium" : "WebKit" } ?? "no page",
      runsWithoutDew: handle?.state.runsWithoutDew ?? false, pageSees: sees, console: console, extensions: extensions))
  }

  nonisolated static func jsonString(_ s: String) -> String {
    (try? JSONSerialization.data(withJSONObject: [s])).flatMap { String(data: $0, encoding: .utf8) }.map { String($0.dropFirst().dropLast()) } ?? "\"\""
  }

  // MARK: The notice

  /// The window's notice that the page it shows runs without Dew (one per window, made when a page is run without Dew).
  private func notice(for app: AppState) {
    notices.removeAll { $0.window == nil }
    if !notices.contains(where: { $0.window === app }) {
      notices.append(DeveloperNoDewNotice(app: app, noneLeft: { [weak self] in self?.endNoticesIfNoneRunsWithoutDew() }))
    }
  }

  /// A notice found nothing to show in its window: when no page anywhere runs without Dew (or is being turned so), every
  /// notice ends and nothing watches until the next press.
  private func endNoticesIfNoneRunsWithoutDew() {
    let any = services.runtime.tabIDsWithBrowsers.contains { services.runtime.browser(forTabID: $0)?.runsWithoutDewPressed == true }
    if !any { endNotices() }
  }

  private func endNotices() {
    for notice in notices { notice.end() }
    notices.removeAll()
  }
}

/// "Running <site> without Dew": a sticky toast in a window while a page it shows (its main page, else its Side Page)
/// runs without Dew's page scripts (`TabLiveState.runsWithoutDewSite`), with "Run with Dew" to run it with them again.
/// It goes when the page leaves the site, closes, or no longer shows; it's back when the page shows again. Watched by
/// Observation (no view), and shown through the window's toast stack. Made only while a page runs without Dew: showing
/// nothing, it asks (`noneLeft`) whether any page still does, and all notices end when none does.
@MainActor
final class DeveloperNoDewNotice {
  private weak var app: AppState?
  var window: AppState? { app }
  private var posted: (tab: UUID, site: String)?
  private var ended = false
  private let noneLeft: @MainActor () -> Void

  init(app: AppState, noneLeft: @escaping @MainActor () -> Void) {
    self.app = app
    self.noneLeft = noneLeft
    watch()
  }

  func end() {
    ended = true
    dismiss()
  }

  static func toastID(_ tab: UUID) -> String { "developer.noDew.\(tab.uuidString)" }
  static func title(site: String) -> String { "Running \(site) without Dew" }
  static let text = "None of Dew's page scripts run here until you leave the site or close the page. Dew's passkey gate in the engine stays on."

  private func watch() {
    guard !ended, let app, !app.isClosed else { return }
    let shown = withObservationTracking {
      () -> (BrowserTab, String)? in
      for tab in [app.mainPaneTab, app.displayedSecondaryTab].compactMap({ $0 }) {
        if let site = tab.liveState.runsWithoutDewSite { return (tab, site) }
      }
      return nil
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.watch() }
    }
    sync(shown)
  }

  private func sync(_ shown: (BrowserTab, String)?) {
    guard let app else { return }
    guard let (tab, site) = shown else {
      dismiss()
      // Its page left the site or closed, or shows elsewhere: maybe none runs without Dew any more. Later, so a press
      // that's still reloading its page counts (`runsWithoutDewPressed`) and the notice isn't ended mid-watch.
      Task { @MainActor [weak self] in self?.noneLeft() }
      return
    }
    if let posted, posted.tab == tab.id, posted.site == site { return }
    dismiss()
    let services = app.services
    let id = tab.id
    app.toasts.post(Toast(id: Self.toastID(id), title: Self.title(site: site.isEmpty ? "this page" : site), text: Self.text,
                          icon: "scope", iconColorRole: .accent, sticky: true, showsDismissButton: true,
                          action: Toast.Action(title: "Run with Dew", plain: true, perform: {
                            guard let tab = services.library.tab(withID: id) else { return }
                            services.runtime.browser(for: tab)?.setRunsWithoutDew(false)
                          })))
    posted = (id, site)
  }

  private func dismiss() {
    guard let posted else { return }
    app?.toasts.dismiss(id: Self.toastID(posted.tab))
    self.posted = nil
  }
}
