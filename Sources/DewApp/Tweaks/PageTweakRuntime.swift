import AppKit
import DewCore
import Observation

/// Page tweaks in pages. Each page gets its own plan (`PageTweakPlan.plan(_:host:…)`): the
/// active page tweaks of its site and workspace, and none for a private page. The plan goes through Dew's fixed script
/// (`PageTweakScript`) in Dew's own isolated world for tweaks: registered for the page's next documents, and sent to the
/// one it shows whenever it changes (a switch turned off puts the page back at once). After a page loads, what each tweak
/// found is read back (`noteFound`): one that keeps finding nothing "stopped working" (`BrowserLibrary.tweakTrouble`,
/// said in the site menu). A page whose renderer crashes soon after its tweaks ran, or again after a reload with them,
/// pauses those tweaks on this Mac, and says so.
@MainActor
final class PageTweakRuntime {
  /// The isolated world tweaks run in: their own, apart from `dew`'s, so neither can disturb the other's state.
  static let world = "dew-tweaks"
  /// How long after a page loads its tweaks are checked: what a page adds as it settles counts.
  var checkDelay: Duration = .seconds(4)
  /// A crash this soon after a page's tweaks were sent to it may be theirs.
  var crashWindow: TimeInterval = 30

  private weak var services: AppServices?
  private var library: BrowserLibrary? { services?.library }
  private var runtime: TabRuntime? { services?.runtime }
  /// What each page was sent last (its plan as JSON), when it was, and the tweaks it had.
  private var applied: [UUID: (plan: String, at: Date, tweaks: Set<UUID>)] = [:]
  /// Each page's script for its next documents (`Page.addScriptToEvaluateOnNewDocument`, in the tweaks' world): the plan
  /// it carries and its DevTools identifier. Registered one at a time per page (`registering`).
  private var registered: [UUID: (plan: String, identifier: String)] = [:]
  private var registering: [UUID: Task<Void, Never>] = [:]
  /// Pages that crashed once with tweaks in them (not soon enough after to be sure), and when: a second crash with them
  /// within `secondCrashWindow` pauses them; two hours apart are two unrelated crashes.
  private var crashedOnce: [UUID: Date] = [:]
  var secondCrashWindow: TimeInterval = 10 * 60
  /// Whether the tweaks still find what they act on (`PageTweakHealth`).
  private var health = PageTweakHealth()
  private var installed = false

  init(services: AppServices) {
    self.services = services
  }

  /// Hooks into page loads (chained with the hooks already set), follows the tweaks, and says so when Dew opened with
  /// ⌥ held.
  func install() {
    guard !installed, let runtime else { return }
    installed = true
    let started = runtime.onDocumentLoadStarted, loaded = runtime.onDocumentLoaded, gone = runtime.onBrowserGone
    let crashed = runtime.onTabCrashed
    runtime.onDocumentLoadStarted = { [weak self] id, url in
      started?(id, url)
      self?.documentStarted(id)
    }
    runtime.onDocumentLoaded = { [weak self] id in
      loaded?(id)
      self?.documentLoaded(id)
    }
    runtime.onBrowserGone = { [weak self] id in
      gone?(id)
      self?.applied[id] = nil
      self?.registered[id] = nil
      self?.registering.removeValue(forKey: id)?.cancel()
    }
    runtime.onTabCrashed = { [weak self] id, url, reason in
      crashed?(id, url, reason)
      self?.tabCrashed(id, url: url, reason: reason)
    }
    follow()
    // Installed after the launch's first frame (`LaunchAfterShow`): a page that started or finished loading before then
    // missed the hooks, so each page with a browser gets its plan now (nothing for a page with no tweaks for its site).
    updateAll()
    if library?.tweaksHeldThisLaunch == true, library?.tweaks.isEmpty == false { showHeldToast() }
  }

  // MARK: Plans

  /// A page by its id: a workspace's (a link's mini-window page's too: it lives in its workspace), a favorite, or one with
  /// no workspace while it has a browser (a popup adopted before it's placed).
  private func page(_ id: UUID) -> BrowserTab? { runtime?.anyTab(withID: id) }

  /// A page's plan now: its site's and workspace's active page tweaks, none on a private page.
  func plan(for id: UUID) -> (json: String, tweaks: Set<UUID>) {
    guard let library, let runtime, let tab = page(id) else { return ("[]", []) }
    // Dew Agent's rule too (`dewAgentIsOff`): an incognito page, and a favorite while an incognito workspace is in front.
    let isPrivate = runtime.dewAgentIsOff(on: tab) || tab.workspace?.isPrivate == true
    let plan = PageTweakPlan.plan(library.activeTweaks, host: SiteMatching.host(of: tab.url), workspaceID: tab.workspace?.id,
                                  isPrivate: isPrivate)
    return (PageTweakPlan.json(plan), Set(plan.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) }))
  }

  /// Watches what plans are made of (the tweaks, their switches, "Turn off all tweaks", the ⌥ start, pauses, and, while
  /// any page tweak runs, which workspace each page is in and which workspace is in front); a change sends each page its
  /// new plan where it differs.
  private func follow() {
    withObservationTracking {
      let active = library?.activeTweaks ?? []
      if active.contains(where: { $0.recipe.knownKind == .page }) {
        _ = library?.workspaces.map { $0.tabs.map(\.id) }
        _ = library?.currentWorkspace?.isPrivate
      }
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        updateAll()
        follow()
      }
    }
  }

  private func updateAll() {
    guard let runtime else { return }
    for id in runtime.tabIDsWithBrowsers { update(id) }
  }

  /// The page's current plan, registered for its next documents and sent to the one it shows, where it changed.
  private func update(_ id: UUID) {
    let current = plan(for: id)
    register(id, plan: current.json)
    if (applied[id]?.plan ?? "[]") != current.json { apply(to: id, current) }
  }

  /// The page's next documents start with `plan`; registered again when it changes, the old one taken out. Nothing is
  /// registered for a page with no tweaks for its site.
  private func register(_ id: UUID, plan: String) {
    guard registered[id]?.plan ?? "[]" != plan, runtime?.browser(forTabID: id) != nil else { return }
    let previous = registering[id]
    registering[id] = Task { @MainActor [weak self] in
      await previous?.value
      guard let self, !Task.isCancelled, (registered[id]?.plan ?? "[]") != plan, let browser = runtime?.browser(forTabID: id) else { return }
      if let old = registered[id]?.identifier {
        _ = try? await browser.devToolsMethod("Page.removeScriptToEvaluateOnNewDocument", params: ["identifier": old])
      }
      registered[id] = nil
      guard plan != "[]", let answer = try? await browser.devToolsMethod("Page.addScriptToEvaluateOnNewDocument", params: [
        "source": PageTweakScript.apply(plan), "worldName": Self.world,
      ]), let identifier = Self.object(answer)["identifier"] as? String else { return }
      registered[id] = (plan, identifier)
    }
  }

  private func apply(to id: UUID, _ plan: (json: String, tweaks: Set<UUID>)) {
    guard let browser = runtime?.browser(forTabID: id) else { return }
    applied[id] = plan.json == "[]" ? nil : (plan.json, Date(), plan.tweaks)
    let script = PageTweakScript.apply(plan.json)
    Task { @MainActor in _ = try? await Self.evaluate(browser, script) }
  }

  // MARK: Pages

  /// A document starts (before it commits): its page's plan, for the address it's going to, is registered for it and
  /// sent; a document of the same site already has it from the registration. A new page's first document gets it again
  /// once loaded (`documentLoaded`).
  private func documentStarted(_ id: UUID) {
    applied[id] = nil
    let current = plan(for: id)
    register(id, plan: current.json)
    if current.json != "[]" { apply(to: id, current) }
  }

  /// Sends the plan again once the page has loaded (its first document, a site it came to by a link), then reads back
  /// what each tweak found once the page has settled.
  private func documentLoaded(_ id: UUID) {
    let current = plan(for: id)
    if current.json != "[]" { apply(to: id, current) }
    guard applied[id] != nil, let tab = page(id) else { return }
    let generation = tab.liveState.documentGeneration
    Task { @MainActor [weak self] in
      guard let delay = self?.checkDelay else { return }
      try? await Task.sleep(for: delay)
      // The address as the report is read: a site that changes its route in place (an app's own navigation) has moved on
      // from the address it loaded, and what's found is the new route's.
      guard let self, tab.liveState.documentGeneration == generation, let browser = runtime?.browser(forTabID: id) else { return }
      let path = PageTweakHealth.path(tab.url)
      guard let found = try? await Self.evaluate(browser, PageTweakScript.report) as? [String: Any] else { return }
      noteFound(found, path: path)
    }
  }

  /// What the page's tweaks found on the page at `path` (`PageTweakHealth`).
  func noteFound(_ found: [String: Any], path: String) {
    guard let library else { return }
    var trouble = library.tweakTrouble
    health.note(found, path: path, trouble: &trouble)
    if trouble != library.tweakTrouble { library.tweakTrouble = trouble }
  }

  /// A page's renderer stopped. Only a crash counts (not one Dew or the Mac ended for memory, nor a failed launch), and
  /// only soon after its tweaks were sent to it, or a second time with them (after the crash's reload): then they're
  /// paused on this Mac, not turned off (another Mac's pages are fine), with a toast that takes the pause back.
  private func tabCrashed(_ id: UUID, url: URL?, reason: String) {
    guard let sent = applied.removeValue(forKey: id), !sent.tweaks.isEmpty, let library else { return }
    guard reason == "crashed" || reason == "abnormal" else { return }
    let soon = Date().timeIntervalSince(sent.at) < crashWindow
    let again = crashedOnce[id].map { Date().timeIntervalSince($0) < secondCrashWindow } ?? false
    guard soon || again else {
      crashedOnce[id] = Date()
      return
    }
    crashedOnce[id] = nil
    let tweaks = library.tweaks.filter { sent.tweaks.contains($0.id) }
    guard !tweaks.isEmpty else { return }
    for t in tweaks { library.tweaksPausedHere.insert(t.id) }
    let site = SiteMatching.host(of: url).map { SiteMatching.site(of: $0) } ?? tweaks[0].recipe.scope.site ?? "The page"
    let title = tweaks.count == 1 ? "Paused \(tweaks[0].recipe.name)" : "Paused \(tweaks.count) tweaks"
    let ids = tweaks.map(\.id)
    services?.windows.present(toast: ActionToast(title: title, subtitle: "\(site) crashed with \(tweaks.count == 1 ? "it" : "them") on, on this Mac",
                                                 icon: "wand.and.stars", sentiment: .negative, actionTitle: "Turn back on",
                                                 action: { [weak library] in for id in ids { library?.tweaksPausedHere.remove(id) } }))
  }

  /// "Tweaks are off for now", with Turn back on: at launch, when Dew opened with ⌥ held.
  func showHeldToast() {
    Task { @MainActor [weak self] in
      // Once a window is up to show it.
      try? await Task.sleep(for: .seconds(1))
      guard let self, let library, library.tweaksHeldThisLaunch else { return }
      services?.windows.present(toast: ActionToast(title: "Tweaks are off for now", subtitle: "You held ⌥ as Dew opened",
                                                   icon: "wand.and.stars", actionTitle: "Turn back on",
                                                   action: { [weak library] in library?.setAllTweaksOff(false) }))
    }
  }

  // MARK: Dew's world for tweaks

  static func object(_ json: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:] }

  /// Runs `script` in the tweaks' isolated world of the page's main frame; its result as JSON gives it.
  static func evaluate(_ browser: any BrowserHandle, _ script: String) async throws -> Any? {
    let tree = object(try await browser.devToolsMethod("Page.getFrameTree", params: [:]))
    guard let frame = ((tree["frameTree"] as? [String: Any])?["frame"] as? [String: Any])?["id"] as? String else { return nil }
    let isolated = object(try await browser.devToolsMethod("Page.createIsolatedWorld", params: ["frameId": frame, "worldName": Self.world]))
    guard let context = (isolated["executionContextId"] as? NSNumber)?.intValue else { return nil }
    let answer = object(try await browser.devToolsMethod("Runtime.evaluate", params: [
      "expression": script, "contextId": context, "returnByValue": true,
    ]))
    return (answer["result"] as? [String: Any])?["value"]
  }
}
