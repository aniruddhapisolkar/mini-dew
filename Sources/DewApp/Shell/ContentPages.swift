import AppKit
import DewCore

/// The native error page: the 50 pt bold emoji in a 55 pt frame, 25 pt above the 28 pt bold title, 10 pt above the
/// secondary title-3 light text (at most 600 wide), the one button 25 + 10 pt under it; on the palette's background
/// below the band; it springs in from 1 % and fades in (`.spring()`) when it appears.
///
/// With no internet (−106; not over a Peek or pop-up: `RaccoonGame.offered`) the card offers the
/// game, Catch the Raccoon, as Chrome's offline page offers its dino: the game's raccoon (`RaccoonCardView`) in the
/// emoji's place, 3 pt a game pixel, and, with room for it (`RaccoonGame.fits`, 240×200 pt), the main button "Catch the
/// Raccoon! ↩" (`RaccoonPlayButton`, filled: the side's accent in a side page) in Try Again's place: the page loads
/// again by itself once the Mac is back online (`ErrorAutoRetry`), and ⌘R still tries at once. The button, a click on
/// the raccoon or Return (while the card's page has the keyboard) opens the game on its own page in Main. Below 240×200
/// the raccoon alone is the way in, still, with no button. A page the card doesn't retry by itself (a sent form:
/// `RaccoonGame.replacesTryAgain`) keeps Try Again and its text, the game's button quiet under it and no Return.
/// A small card offering it (under 420 pt high or 360 pt wide) is compact: the raccoon 2 pt a game pixel (the emoji
/// 30 pt in 34 over a Peek's or pop-up's warning), 10 pt above the 18 pt title, 4 pt above the callout text (at most 3
/// lines), the buttons 10 pt under it and 6 pt apart (10 apart, 10 + 25 pt under the text, otherwise).
///
/// A WebKit page that failed to load (`WebKitRouting.offersChromium`, read with the tab's engine first so the card
/// follows a switch) adds "Open in Chromium" under them (quiet: cancel on the frame's background), and the card's
/// right-click menu has the same item: the page's own menu can't open over the card. The buttons are one set, every one
/// as wide as the widest, each title centered in it.
///
/// A certificate error is the warning (Chrome's committed interstitials): Go back (Edit Link with nowhere to go) and,
/// under it, a quiet "Continue anyway" (`ErrorPageContent.proceed`, cancel on the frame's background) that lets the
/// host's certificate through on the next load (`TabRuntime.continuePastCertificate`); on a host that only allows
/// secure connections (HSTS, `certificateErrorHasNoWayPast`) it has Go back only and the line saying why. Its buttons
/// follow the page's history (`canGoBack` is read again when it changes: Chromium says it after the error).
///
/// Over a Peek's or pop-up's page (`popup`) it acts on that page: Go back goes back in it or, with nowhere to go,
/// closes it (`TabRuntime.leaveCertificateWarning`), so it always says Go back; the card offers neither the game nor
/// Chromium there.
///
/// A refused page served from this Mac names the project that last served it, with Open in the person's terminal and
/// Copy its command, and loads by itself the moment its port answers (a connect each second while the card shows, half
/// an hour at most, through the error card's own retries). With "Show the project behind local pages" off, the usual
/// card and no port check.
@MainActor
final class ErrorPage: NSView {
  private let app: AppState
  let tab: BrowserTab
  let error: LoadError
  /// The Peek or pop-up whose warning it is, over that page; nil for the page's own card.
  private let popup: (any BrowserHandle)?
  private let seed = UInt64.random(in: .min ... .max)
  private let column = SettingsPage.Flipped()  // top-down, as the layout below places it
  private let emoji = Label(labelWithString: "")
  private let title = WrapLabel(wrappingLabelWithString: "")
  private let text = WrapLabel(wrappingLabelWithString: "")
  private var button: ContentNavigationButton
  /// A certificate warning's quiet "Continue anyway" (`ErrorPageContent.proceed`), while the content has one.
  private var proceed: ContentNavigationButton?
  /// What the content depends on that can change while the card is up: whether the page has history to go back to.
  private var historyObservation: StateObservation?
  /// "Catch the Raccoon! ↩", the main button while the card has room for the game's (`offersGame`).
  private var play: ContentNavigationButton?
  /// The game's raccoon in the emoji's place, while the card offers the game at any size (`offersRaccoon`).
  private var raccoon: RaccoonCardView?
  /// Return plays while the card offers the game and its page has the keyboard (`returnPlays`).
  private var keyMonitor: Any?
  /// "Open in Chromium", while the card offers it (`offersChromium`).
  private var chromium: ContentNavigationButton?
  /// `WebKitRouting.offersChromium`, read in its observation: `layout()` reads only this.
  private var offersChromium = false
  private var chromiumObservation: StateObservation?
  /// The card's area under the band (`content.errorPage`), for E2E.
  private let cardArea = ErrorPageArea()
  private var content: ErrorPageContent?
  /// A local page's refused load (`ErrorPageView.localAddress`), with the project remembered for it.
  private let localAddress: LocalAddress?
  private let local: LocalProjectCopy.Refused?
  /// Copy "<command>", under Open in Terminal.
  private var copyCommand: ContentNavigationButton?
  /// The port's watch while the card shows.
  private var portWatch: Task<Void, Never>?
  /// What the local card offers: Open in Terminal, Start (its plan), or the server Dew started for it.
  private enum LocalMode: Equatable {
    case terminal
    case start(DevServerPlan)
    case server(UUID, DevServers.Phase)
  }
  private var localMode: LocalMode = .terminal
  private var localObservation: StateObservation?
  /// Start, its agreement under it while it asks, and Dew's server's state with Show log or Start again.
  private var startButton: ContentNavigationButton?
  private var agreement: DevServerAgreement?
  private var asking = false
  private var serverStatus: Label?
  private var serverAction: ContentNavigationButton?
  /// The palette's background, read in its observation: `layout()` reads only this.
  private var background: NSColor
  private var observation: StateObservation?
  var topInset: CGFloat = 0 { didSet { if topInset != oldValue { needsLayout = true } } }

  /// `popup`: the warning of that Peek's or pop-up's page (`tab` is the page it's over). It shows at once there,
  /// without the spring in: over a Peek its spring was seen to stop at its first frames.
  init(app: AppState, tab: BrowserTab, error: LoadError, popup: (any BrowserHandle)? = nil) {
    self.app = app
    self.tab = tab
    self.error = error
    self.popup = popup
    let url = error.failedURL ?? tab.url
    localAddress = popup == nil && error.code == ErrorPageContent.NetError.connectionRefused && app.localProjects.isOn
      ? LocalAddress(url) : nil
    local = localAddress.map { LocalProjectCopy.refused($0, remembered: app.localProjects.remembered(for: url)) }
    content = local.map { Self.content($0) } ?? Self.content(app: app, tab: tab, error: error, popup: popup, seed: seed)
    // The project's folder in the person's terminal (with its command to paste there), in place of the card's action.
    let terminal = local?.folder == nil ? nil
      : ProjectApps.preferred(ProjectApps.terminals, key: ProjectApps.terminalKey, defaults: app.services.machineDefaults)?.name ?? "Terminal"
    button = ContentNavigationButton(app: app, title: terminal.map { "Open in \($0)" } ?? content?.action.rawValue ?? "",
                                         style: Self.mainStyle(tab: tab, popup: popup))
    background = app.palette.background
    super.init(frame: .zero)
    wantsLayer = true
    // The raccoon runs in from the card's left edge: nothing shows past the card.
    clipsToBounds = true
    observation = StateObservation(value: { [weak app] in app?.palette.background }, changed: { [weak self] _ in
      guard let self else { return }
      self.background = self.app.palette.background
      // The quiet buttons are on the frame's background (`.cancelOn(palette.background)`).
      if !self.gameIsMain { self.play?.style = .cancelOn(self.background) }
      self.proceed?.style = .cancelOn(self.background)
      self.copyCommand?.style = .cancelOn(self.background)
      self.chromium?.style = .cancelOn(self.background)
      self.needsLayout = true
    })
    offersChromium = popup == nil && Self.chromiumOffered(app: app, tab: tab)
    chromiumObservation = StateObservation(value: { [weak app, weak tab] () -> Bool in
      guard let app, let tab else { return false }
      return ErrorPage.chromiumOffered(app: app, tab: tab)
    }, changed: { [weak self] _ in
      guard let self else { return }
      self.offersChromium = self.popup == nil && Self.chromiumOffered(app: self.app, tab: self.tab)
      self.needsLayout = true
    })
    column.wantsLayer = true
    addSubview(column)
    // Their fonts are set in `layout` (compact or not), at the Text size then; a change lays it out again.
    emoji.font = NSFont.systemFont(ofSize: DewType.icon(50), weight: .bold)  // text-size: the emoji is the page's icon
    emoji.alignment = .center
    title.font = DewType.font(28, weight: .bold)
    title.alignment = .center
    text.font = DewType.font(15, weight: .light)
    text.alignment = .center
    DewType.observe(self) { [weak self] in self?.needsLayout = true }
    for view in [emoji, title, text, button] as [NSView] { column.addSubview(view) }
    if local != nil {
      localMode = readLocalMode()
      localObservation = StateObservation(value: { [weak self] in self?.readLocalMode() }, changed: { [weak self] _ in
        guard let self else { return }
        let mode = self.readLocalMode()
        guard mode != self.localMode else { return }
        if case .start = mode {} else { self.asking = false }
        self.localMode = mode
        self.applyLocalMode()
      })
    }
    defer { if local != nil { applyLocalMode() } }
    wireButton()
    if let command = local?.command, local?.folder != nil {
      let copy = ContentNavigationButton(app: app, title: "Copy “\(command)”", style: .cancelOn(background))
      copy.action = { [weak self] in self?.copy(command) }
      copy.setAccessibilityIdentifier("content.errorPage.copyCommand")
      ViewAnchors.tag(copy, "content.errorPage.copyCommand")
      column.addSubview(copy)
      copyCommand = copy
    }
    showProceed()
    if popup == nil {
      historyObservation = StateObservation(value: { [weak app, weak tab] () -> Bool in
        guard let app, let tab else { return false }
        return app.runtime.canGoBack(tab)
      }, changed: { [weak self] _ in self?.contentChanged() })
    }
    setAccessibilityIdentifier("content.errorPage")
    if popup == nil { ViewAnchors.tag(self, "content.errorPage.\(tab.id.uuidString)") }
    addSubview(cardArea, positioned: .below, relativeTo: column)
    ViewAnchors.tag(cardArea, "content.errorPage")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// `content.errorPage` is set on a container that isn't an element: each element in it carries the id
  /// (`AccessibilityFixes.identified`).
  override func accessibilityChildren() -> [Any]? {
    AccessibilityFixes.identified(accessibilityIdentifier(), super.accessibilityChildren() ?? [])
  }

  override var isFlipped: Bool { true }

  private var appeared = false

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      portWatch?.cancel()
      portWatch = nil
    } else if portWatch == nil, localAddress != nil {
      watchPort()
    }
    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    keyMonitor = nil
    if window != nil, popup == nil {
      keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self, self.returnPlays(event) else { return event }
        self.app.playCatchTheRaccoon(offeredBy: self.tab)
        return nil
      }
    }
    guard window != nil, !appeared else { return }
    appeared = true
    guard popup == nil else { return }
    layoutSubtreeIfNeeded()
    guard let layer = column.layer, let motion = AnimationPolicy.app(.spring) else { return }
    // Scaled about its middle from 1 %, faded in.
    let mid = CGPoint(x: column.bounds.midX, y: column.bounds.midY)
    let small = CATransform3DConcat(CATransform3DConcat(CATransform3DMakeTranslation(-mid.x, -mid.y, 0), CATransform3DMakeScale(0.01, 0.01, 1)),
                                    CATransform3DMakeTranslation(mid.x, mid.y, 0))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.transform = small
    layer.opacity = 0
    CATransaction.commit()
    LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: CATransform3DIdentity), animation: motion)
    LayerMotion.set(layer, "opacity", to: 1, animation: motion)
  }

  static let openInChromium = "Open in Chromium"

  /// What the card says (over a Peek or pop-up, the certificate warning).
  private static func content(app: AppState, tab: BrowserTab, error: LoadError, popup: (any BrowserHandle)?,
                              seed: UInt64) -> ErrorPageContent? {
    if let popup {
      return ErrorPageContent.make(code: error.code, url: error.failedURL, canGoBack: true, seed: seed,
                                   noWayPast: app.runtime.certificateErrorHasNoWayPast(popup, url: error.failedURL),
                                   clock: ServerClock.shared.skew())
    }
    let url = error.failedURL ?? tab.url
    return ErrorPageContent.make(code: error.code, url: url, canGoBack: app.runtime.canGoBack(tab), seed: seed,
                                 noWayPast: app.runtime.certificateErrorHasNoWayPast(tab, url: url),
                                 clock: ServerClock.shared.skew(), reloadsByItself: RaccoonGame.replacesTryAgain(error))
  }

  /// A refused local page's card: the project it names.
  private static func content(_ local: LocalProjectCopy.Refused) -> ErrorPageContent {
    ErrorPageContent(icon: "💤", title: local.title, text: local.text, action: .reload)
  }

  /// The side view's accent for its page's card; a Peek's or pop-up's warning keeps the main one.
  private static func mainStyle(tab: BrowserTab, popup: (any BrowserHandle)?) -> ContentNavigationButton.Style {
    popup == nil && tab.displayInSideView ? .mainAlt : .main
  }

  /// The page's history changed under the card (Go back or Edit Link): its content again, and its buttons with it.
  private func contentChanged() {
    let next = local.map { Self.content($0) } ?? Self.content(app: app, tab: tab, error: error, popup: popup, seed: seed)
    guard next != content else { return }
    let mainChanged = next?.action != content?.action
    content = next
    if mainChanged {
      button.removeFromSuperview()
      button = ContentNavigationButton(app: app, title: content?.action.rawValue ?? "", style: Self.mainStyle(tab: tab, popup: popup))
      column.addSubview(button)
      wireButton()
    }
    showProceed()
    needsLayout = true
  }

  private func wireButton() {
    if let folder = local?.folder {
      button.action = { [weak self] in self?.openTerminal(folder) }
      button.setAccessibilityIdentifier("content.errorPage.openTerminal")
      ViewAnchors.tag(button, "content.errorPage.openTerminal")
      return
    }
    let action = content?.action
    button.action = { [weak self] in if let action { self?.perform(action) } }
    ViewAnchors.tag(button, "content.errorPage.action")
  }

  /// Dew's server for the project (the refused page says it's coming up, or it ended), else Start with its plan, else
  /// the terminal.
  private func readLocalMode() -> LocalMode {
    let url = error.failedURL ?? tab.url
    if let run = app.localProjects.serverRun(for: url) { return .server(run.id, run.phase) }
    if let plan = app.localProjects.startPlan(for: url) { return .start(plan) }
    return .terminal
  }

  /// The local card's buttons for its mode, made again when it changes (`ErrorPageView`'s branches).
  private func applyLocalMode() {
    startButton?.removeFromSuperview(); startButton = nil
    agreement?.removeFromSuperview(); agreement = nil
    serverStatus?.removeFromSuperview(); serverStatus = nil
    serverAction?.removeFromSuperview(); serverAction = nil
    let url = error.failedURL ?? tab.url
    switch localMode {
    case .terminal:
      break
    case .start(let plan):
      let start = ContentNavigationButton(app: app, title: "Start", style: tab.displayInSideView ? .mainAlt : .main)
      start.action = { [weak self] in self?.start(plan) }
      start.setAccessibilityIdentifier("content.errorPage.start")
      ViewAnchors.tag(start, "content.errorPage.start")
      column.addSubview(start)
      startButton = start
      if asking {
        let made = DevServerAgreement(app: app, plan: plan, keeps: app.localProjects.servers.keepsOnQuit,
                                          run: { [weak self] in self?.run(plan) }, cancel: { [weak self] in
          self?.changeAsking(false)
        })
        column.addSubview(made)
        agreement = made
      }
    case .server:
      guard let run = app.localProjects.serverRun(for: url) else { break }
      let status = Label(labelWithString: DevServerLook.status(run, starting: true))
      DewType.track(status, 12)
      status.textColor = .secondaryLabelColor
      status.alignment = .center
      status.setAccessibilityIdentifier("content.errorPage.serverStatus")
      column.addSubview(status)
      serverStatus = status
      let action = ContentNavigationButton(app: app, title: run.isRunning ? "Show log" : "Start again", style: tab.displayInSideView ? .mainAlt : .main)
      let folder = run.folder
      let running = run.isRunning
      action.action = { [weak self] in
        guard let self else { return }
        if running { self.app.localProjects.servers.drawers.insert(self.tab.id) } else { self.app.localProjects.restart(folder, toasts: self.app.toasts) }
      }
      action.setAccessibilityIdentifier("content.errorPage.serverAction")
      ViewAnchors.tag(action, "content.errorPage.serverAction")
      column.addSubview(action)
      serverAction = action
    }
    needsLayout = true
  }

  /// Start (`DevServerStartButton`): runs at once what the person agreed to before, else shows what runs and asks.
  private func start(_ plan: DevServerPlan) {
    if app.localProjects.servers.memory.hasAgreed(plan.agreement, in: plan.folder.path) {
      run(plan)
    } else {
      changeAsking(true)
    }
  }

  /// Start's agreement shown or put away: the set widens or narrows and moves on a 0.2 s ease-out, and the agreement
  /// fades in or out.
  private func changeAsking(_ value: Bool) {
    let motion = AnimationPolicy.app(.easeOut(duration: 0.2))
    let kept: [NSView] = ([column, copyCommand] as [NSView?]).compactMap { $0 }
    let before = kept.map(\.frame)
    let startBefore = startButton?.frame
    let leaving = value ? nil : agreement
    if leaving != nil { agreement = nil }
    asking = value
    applyLocalMode()
    layoutSubtreeIfNeeded()
    if let leaving { LayerMotion.fadeOut(leaving, animation: motion) }
    guard motion != nil else { return }
    func glide(_ view: NSView, from old: CGRect) {
      let new = view.frame
      guard new != old else { return }
      view.wantsLayer = true
      view.frame = old
      LayerMotion.set(view, frame: new, animation: motion)
    }
    for (view, old) in zip(kept, before) { glide(view, from: old) }
    // Start is made again for the mode (`applyLocalMode`): the new one comes from where the old one was.
    if let start = startButton, let startBefore { glide(start, from: startBefore) }
    if value, let agreement { LayerMotion.fadeIn(agreement, animation: motion) }
  }

  private func run(_ plan: DevServerPlan) {
    asking = false
    app.localProjects.start(plan, from: tab, toasts: app.toasts)
    applyLocalMode()
  }

  /// The local page's server isn't running: its project button says so (`LocalProjects.refused`), and the page's retry
  /// goes the moment its port answers (a connect to the loopback port each second, half an hour at most), through the
  /// error card's own retries (`ErrorAutoRetry.retryNow`), as when the connection comes back.
  private func watchPort() {
    guard let address = localAddress else { return }
    let url = error.failedURL ?? tab.url
    app.localProjects.refused(url)
    guard address.isLoopback || address.host.hasSuffix(".localhost") else { return }
    let port = address.port
    portWatch = Task { [weak self] in
      for _ in 0..<1800 {
        try? await Task.sleep(for: .seconds(1))
        guard let self, !Task.isCancelled else { return }
        self.app.localProjects.portChecks += 1
        let up = await Task.detached(priority: .utility) { PortProbe.isListening(port: port) }.value
        if Task.isCancelled { return }
        guard up else { continue }
        // A page the retries don't follow (none started yet): its own reload, once.
        if !self.app.runtime.errorRetry.tracks(self.tab.id) { self.app.runtime.reload(self.tab); return }
        self.app.runtime.errorRetry.retryNow(self.tab.id)
      }
    }
  }

  private func openTerminal(_ folder: URL) {
    let defaults = app.services.machineDefaults
    guard let terminal = ProjectApps.preferred(ProjectApps.terminals, key: ProjectApps.terminalKey, defaults: defaults) else { return }
    ProjectApps.open(folder, with: terminal, key: ProjectApps.terminalKey, defaults: defaults)
  }

  private func copy(_ command: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(command, forType: .string)
    app.toasts.post(Toast(title: "Copied command", text: command, icon: "doc.on.doc", iconColorRole: .accent))
  }

  /// A certificate warning's quiet "Continue anyway" under the main button while the content has one.
  private func showProceed() {
    if let action = content?.proceed {
      guard proceed == nil else { return }
      let view = ContentNavigationButton(app: app, title: action.rawValue, style: .cancelOn(background))
      view.action = { [weak self] in self?.perform(action) }
      view.setAccessibilityIdentifier("content.errorPage.proceed")
      ViewAnchors.tag(view, "content.errorPage.proceed")
      column.addSubview(view)
      proceed = view
    } else if let view = proceed {
      view.removeFromSuperview()
      proceed = nil
    }
  }

  /// A WebKit page's card offers Chromium (`WebKitRouting.offersChromium`). The tab's engine is read first, so the card
  /// follows a switch.
  private static func chromiumOffered(app: AppState, tab: BrowserTab) -> Bool {
    tab.liveState.pageEngine == .webkit && app.runtime.webKitRouting.offersChromium(onErrorOf: tab)
  }

  /// As the page menu's "Open in Chromium": saved for the site, and the failed address loads in Chromium.
  private func openInChromium() { app.runtime.webKitRouting.open(tab, in: .chromium) }

  /// Right-click the card (the area under the band, its text and buttons too): Open in Chromium while it's offered.
  // Pointer action: error-card-right-click
  override func menu(for event: NSEvent) -> NSMenu? {
    guard offersChromium, cardArea.frame.contains(convert(event.locationInWindow, from: nil)) else { return nil }
    return Menus.menu([.button(Self.openInChromium) { [weak self] in self?.openInChromium() }])
  }

  private func perform(_ action: ErrorPageContent.Action) {
    if let popup {
      // A Peek's or pop-up's warning: on that page.
      if action == .continueAnyway { app.runtime.continuePastCertificate(popup, url: error.failedURL) } else { app.runtime.leaveCertificateWarning(popup) }
      return
    }
    switch action {
    // Try Again loads the address that failed, not the page left under the card.
    case .reload: app.runtime.tryAgain(tab)
    case .continueAnyway: app.runtime.continuePastCertificate(tab, url: error.failedURL ?? tab.url)
    case .editURL: app.openCommandBar?(CommandBarRequest(mode: .editURL(tabID: tab.id)))
    case .goBack, .backToSafety: app.runtime.goBack(tab)
    }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    layer?.backgroundColor = background.cgColor(in: appearance)
    // The card is the area under the band: its size decides the game's offer.
    let card = CGRect(x: 0, y: topInset, width: bounds.width, height: max(0, bounds.height - topInset))
    cardArea.frame = card
    let gameHere = offersRaccoon
    let offersGame = gameHere && RaccoonGame.fits(card.size)
    // A Peek's or pop-up's warning is always compact.
    let compact = popup != nil || gameHere && (card.height < 420 || card.width < 360)
    showPlay(offersGame)
    showRaccoon(gameHere && RaccoonCardView.available)
    showChromium(offersChromium)
    guard let content else { column.isHidden = true; return }
    column.isHidden = false
    emoji.isHidden = raccoon != nil
    raccoon?.pixel = compact ? 2 : 3
    // It moves only on a card with room for the game's button; smaller, it sits (and still plays when clicked).
    raccoon?.moves = offersGame
    // VoiceOver: the button, when there is one, is the way in; the raccoon only below the game's size.
    raccoon?.speaks = play == nil
    emoji.stringValue = content.icon
    title.stringValue = content.title
    text.stringValue = content.text
    title.textColor = .labelColor
    text.textColor = .secondaryLabelColor
    let emojiFont = NSFont.systemFont(ofSize: DewType.icon(compact ? 30 : 50), weight: .bold)  // text-size: the page's icon
    if emoji.font != emojiFont { emoji.font = emojiFont }
    let titleFont = DewType.font(compact ? 18 : 28, weight: .bold)
    if title.font != titleFont { title.font = titleFont }
    let textFont = compact ? DewType.font(12)
      : DewType.font(15, weight: .light)
    if text.font != textFont { text.font = textFont }
    text.maximumNumberOfLines = compact ? 3 : 0
    text.cell?.truncatesLastVisibleLine = compact
    let iconBox: CGFloat = raccoon.map { $0.intrinsicContentSize.height } ?? (compact ? 34 : 55)
    let outer: CGFloat = compact ? 10 : 25, inner: CGFloat = compact ? 4 : 10
    let buttonsTop: CGFloat = compact ? 0 : 10, buttonGap: CGFloat = compact ? 6 : 10
    // The area under the band, 10 pt in; the column centered in it.
    let area = CGRect(x: 10, y: topInset + 10, width: max(0, bounds.width - 20), height: max(0, bounds.height - topInset - 20))
    let titleWidth = area.width
    let textWidth = min(600, area.width)
    let th = ceil(title.sizeThatFits(NSSize(width: titleWidth, height: .greatestFiniteMagnitude)).height)
    let xh = ceil(text.sizeThatFits(NSSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
    // The buttons in their order (one set: every button as wide as the widest); a local card's per its mode.
    var stack: [NSView]
    switch localMode {
    case .server where serverStatus != nil: stack = [serverStatus, serverAction].compactMap { $0 }
    case .start where startButton != nil: stack = [startButton, copyCommand, agreement].compactMap { $0 }
    // With the game offered for a page that comes back by itself, Catch the Raccoon (or, too small for it, the raccoon
    // alone) is the card's way: no Try Again.
    default: stack = gameHere && gameIsMain ? [] : [button, copyCommand, proceed].compactMap { $0 }
    }
    stack += [play, chromium].compactMap { $0 }
    for view in [button, copyCommand, proceed, startButton, agreement, serverStatus, serverAction].compactMap({ $0 }) as [NSView] {
      view.isHidden = !stack.contains(view)
    }
    let fitting = stack.filter { !($0 is DevServerAgreement) && !($0 is Label) }.map(\.fittingSize)
    // The agreement widens the set to 360 pt (`DevServerStartButton`'s `.frame(maxWidth: 360)`).
    let buttonWidth = max(fitting.map(\.width).max() ?? 0, agreement != nil ? min(360, area.width) : 0)
    agreement?.fit(width: buttonWidth)
    let heights = stack.map { view -> CGFloat in
      if let agreement = view as? DevServerAgreement { return agreement.height }
      if let label = view as? Label { return ceil(label.intrinsicContentSize.height) }
      return view.fittingSize.height
    }
    let buttons = heights.reduce(0, +) + CGFloat(max(0, stack.count - 1)) * buttonGap
    // No buttons (the raccoon alone, below the game's size): no room kept for them.
    let total = iconBox + outer + th + inner + xh + (stack.isEmpty ? 0 : outer + buttonsTop + buttons)
    column.frame = CGRect(x: area.minX, y: area.minY + max(0, (area.height - total) / 2), width: area.width, height: total)
    var y: CGFloat = 0
    let es = emoji.intrinsicContentSize
    emoji.frame = CGRect(x: (area.width - es.width) / 2, y: (iconBox - es.height) / 2, width: es.width, height: es.height)
    if let raccoon {
      let rs = raccoon.intrinsicContentSize
      raccoon.frame = CGRect(x: ((area.width - rs.width) / 2).rounded(), y: 0, width: rs.width, height: rs.height)
      // Its run starts just past the card's left edge.
      raccoon.runFrom = column.frame.minX + raccoon.frame.maxX
    }
    y += iconBox + outer
    title.frame = CGRect(x: 0, y: y, width: titleWidth, height: th)
    y += th + inner
    text.frame = CGRect(x: (area.width - textWidth) / 2, y: y, width: textWidth, height: xh)
    y += xh + outer + buttonsTop
    let buttonX = (area.width - buttonWidth) / 2
    for (view, height) in zip(stack, heights) {
      if view is Label {
        view.frame = CGRect(x: 0, y: y, width: area.width, height: height)
      } else {
        view.frame = CGRect(x: buttonX, y: y, width: buttonWidth, height: height)
      }
      y += height + buttonGap
    }
  }

  /// The card offers the game (`RaccoonGame.offered`): with no internet, the page's own card (not a Peek's or pop-up's),
  /// in Main, a side pane or a mini-window.
  private var offersRaccoon: Bool {
    popup == nil && RaccoonGame.offered(code: error.code)
  }

  /// The game is the card's way, in Try Again's place (`RaccoonGame.replacesTryAgain`): its button filled with ↩, and
  /// Return plays. Otherwise (a sent form) Try Again stays the main button and the game's is quiet.
  private var gameIsMain: Bool { offersRaccoon && RaccoonGame.replacesTryAgain(error) }

  /// "Catch the Raccoon! ↩", the card's main button while it has room for the game's (Dew's offline game): made, or
  /// taken away, as the card's size says.
  private func showPlay(_ shown: Bool) {
    if shown, play == nil {
      let view = gameIsMain
        ? RaccoonPlayButton.make(app: app, style: Self.mainStyle(tab: tab, popup: popup), keys: ["return"], offeredBy: tab)
        : RaccoonPlayButton.make(app: app, style: .cancelOn(background), offeredBy: tab)
      column.addSubview(view)
      play = view
    } else if !shown, let view = play {
      view.removeFromSuperview()
      play = nil
    }
  }

  /// The game's raccoon in the emoji's place while the card offers the game: made, or taken away.
  private func showRaccoon(_ shown: Bool) {
    if shown, raccoon == nil {
      let view = RaccoonCardView(app: app)
      view.action = { [weak app, weak tab] in app?.playCatchTheRaccoon(offeredBy: tab) }
      column.addSubview(view)
      raccoon = view
    } else if !shown, let view = raccoon {
      view.removeFromSuperview()
      raccoon = nil
    }
  }

  /// Return (or the keypad's Enter), no modifier keys, plays while the game is the card's way (`gameIsMain`) and its page has the
  /// keyboard: the card on screen in its window; no field has the keyboard (the find bar's, a page's rename); no page
  /// card, modal or command bar is up; in split view, its pane is the focused one (`PageCards.takesKeys`).
  private func returnPlays(_ event: NSEvent) -> Bool {
    guard let window, event.window === window, gameIsMain, raccoon != nil || play != nil, !isHiddenOrHasHiddenAncestor,
          event.keyCode == 36 || event.keyCode == 76, !event.isARepeat,
          event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
    guard PageCards.takesKeys(app, tabID: tab.id, inBrowserWindow: window is MainWindow, keysBlocked: false),
          !PageCards.hasCard(tab.id), !(window is MainWindow) || app.focusedTab?.id == tab.id else { return false }
    // The page has the keyboard: the window itself (the card's page has no engine view to hold it), or a view in the
    // page's own place that isn't a field.
    guard let responder = window.firstResponder, responder !== window else { return true }
    guard let view = responder as? NSView, !(view is NSText), !(view is NSTextField), let place = superview else { return false }
    return view.isDescendant(of: place)
  }

  /// "Open in Chromium" under the card's buttons while it's offered: made, or taken away, as `offersChromium` says.
  private func showChromium(_ shown: Bool) {
    if shown, chromium == nil {
      let view = ContentNavigationButton(app: app, title: Self.openInChromium, style: .cancelOn(background))
      view.action = { [weak self] in self?.openInChromium() }
      view.setAccessibilityIdentifier("content.errorPage.openInChromium")
      ViewAnchors.tag(view, "content.errorPage.openInChromium")
      column.addSubview(view)
      chromium = view
    } else if !shown, let view = chromium {
      view.removeFromSuperview()
      chromium = nil
    }
  }
}

/// A Peek's or pop-up's certificate warning over its page (ShellChrome.swift's `PopupCertificateWarningView` over
/// `PeekBrowserView` / `PopupBrowserView`, in AppKit): a `ErrorPage` for that page while
/// `TabRuntime.popupCertificateWarning(for:)` has an error, made and taken away as that changes (never in a layout pass),
/// right above the page (under a Peek's find bar), where its host places the page.
@MainActor
final class PopupCertificateWarningHost {
  private let app: AppState
  private let handle: any BrowserHandle
  private weak var host: NSView?
  private weak var page: NSView?
  private var view: ErrorPage?
  private var observation: StateObservation?
  private var frame = CGRect.zero
  private var cornerRadius: CGFloat = 0

  init(app: AppState, handle: any BrowserHandle, host: NSView, page: NSView) {
    self.app = app
    self.handle = handle
    self.host = host
    self.page = page
    observation = StateObservation(value: { [weak app] in app?.runtime.popupCertificateWarning(for: handle)?.error },
                                  changed: { [weak self] _ in self?.update() })
    update()
  }

  private func update() {
    let error = app.runtime.popupCertificateWarning(for: handle)?.error
    guard error != view?.error else { return }
    view?.removeFromSuperview()
    view = nil
    guard let error, let host, let page, let tab = app.runtime.popupSource(of: handle) else { return }
    let card = ErrorPage(app: app, tab: tab, error: error, popup: handle)
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    view = card
    place(frame, cornerRadius: cornerRadius)  // its size before it's shown, so it's laid out at that size
    host.addSubview(card, positioned: .above, relativeTo: page)
  }

  /// Where the host puts the page, in the host's coordinates.
  func place(_ frame: CGRect, cornerRadius: CGFloat) {
    self.frame = frame
    self.cornerRadius = cornerRadius
    view?.frame = frame
    view?.layer?.cornerRadius = cornerRadius
  }
}

/// The error card's area under the band: only a place for E2E (`content.errorPage`).
@MainActor
final class ErrorPageArea: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }
}

/// A new page (or an empty workspace) in incognito (Content/NewPage/NewPageBackgroundView.swift's `IncognitoNewPageView`,
/// in AppKit): the incognito ink, as glass filled like the incognito frame; the hat and glasses at 194 pt,
/// the text color at 7 %, 24 pt above the middle; one line, 12.5 pt in the muted color, centered at most 380 wide with
/// 3 pt between lines, 70 pt off the bottom; below the band.
///
/// On a New Page it has the New Page's own search (`NewPageSearchHost`, as `NewPage.showSearch`), on the ink with no
/// picture: no blur in its cards and no typing frost. The hat then sits centered between the search's field card and the
/// line, and fades out while something is typed (where an ordinary New Page's picture frosts).
@MainActor
final class IncognitoNewPage: NSView {
  private let fill = GlassFillView()
  private let glass = GlassView()
  private let hat = StillLayer()
  private let line = WrapLabel(wrappingLabelWithString: "")
  /// Makes its line again at the Text size now.
  private var rewords: () -> Void = {}
  var topInset: CGFloat = 0 { didSet { if topInset != oldValue { searchHost?.topInset = topInset; needsLayout = true } } }
  private let app: AppState
  /// The New Page's own search, over the ink and the hat, under the band (`topInset`).
  private(set) var searchHost: NewPageSearchHost?
  /// Its search has something typed: the hat is fading or faded out.
  private(set) var typingOn = false
  /// The hat's opacity as drawn (E2E).
  var e2eHatOpacity: Float { hat.presentation()?.opacity ?? hat.opacity }

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    fill.wantsLayer = true
    glass.overDesktop = true   // the page card's glass shows the desktop (IncognitoNewPageView)
    glass.contentView = fill
    addSubview(glass)
    hat.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    // Over the glass's view: a raw sublayer of this view's layer would sit under its subviews' layers,
    // and the glass hid the hat.
    hat.zPosition = 1
    layer?.addSublayer(hat)
    let words = { [weak self] in
      let style = NSMutableParagraphStyle()
      style.alignment = .center
      style.lineSpacing = 3
      self?.line.attributedStringValue = NSAttributedString(string: "Nothing here is saved. Websites and your network can still see what you visit.",
                                                            attributes: [.font: DewType.font(12.5), .foregroundColor: InkGlass.mutedText,
                                                                         .paragraphStyle: style])
      self?.needsLayout = true
    }
    words()
    // A Text size change: the line made again at the new size.
    rewords = words
    DewType.observe(self) { [weak self] in self?.rewords() }
    addSubview(line)
    setAccessibilityIdentifier("content.incognitoNewPage")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// `content.incognitoNewPage` is set on a container that isn't an element: each element in it carries the id
  /// (`AccessibilityFixes.identified`), except its search's, which keep their own (`newPageSearch…`, `lazySearch…`, as
  /// on an ordinary New Page).
  override func accessibilityChildren() -> [Any]? {
    let children = AccessibilityFixes.unignored(super.accessibilityChildren() ?? [])
    guard let host = searchHost else { return AccessibilityFixes.identified(accessibilityIdentifier(), children) }
    let search = children.filter { AccessibilityFixes.isIn($0, host) }
    let own = children.filter { !AccessibilityFixes.isIn($0, host) }
    return AccessibilityFixes.identified(accessibilityIdentifier(), own) + search
  }

  override var isFlipped: Bool { true }
  /// Only its search takes a click (anywhere on the page, as on an ordinary New Page: around the field it's a click out).
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let host = searchHost, let hit = super.hitTest(point), hit === host || hit.isDescendant(of: host) else { return nil }
    return hit
  }

  /// The New Page's own search for `tab` (nil: none), as `NewPage.showSearch`: no picture here, so the host's picture
  /// hooks stay unset (its cards take the plain tint); its typing frost fades the hat instead.
  func showSearch(for tab: BrowserTab?, inSide: Bool) {
    guard let tab else {
      guard let host = searchHost else { return }
      host.tearDown()
      host.removeFromSuperview()
      searchHost = nil
      setTyping(false, animation: nil)
      // The hat goes back to its place without a search.
      needsLayout = true
      return
    }
    let host = searchHost ?? {
      let host = NewPageSearchHost(app: app, inSide: inSide)
      host.topInset = topInset
      host.wantsLayer = true
      // Over the hat, whose raw layer is at 1.
      host.layer?.zPosition = 2
      host.typingFrost = { [weak self] on, animation in self?.setTyping(on, animation: animation) }
      addSubview(host)
      searchHost = host
      // The hat moves under the field (a view kept for an emptied workspace's pane gets a New Page).
      needsLayout = true
      return host
    }()
    host.frame = bounds
    host.show(tab: tab)
  }

  private func setTyping(_ on: Bool, animation: Animation?) {
    guard on != typingOn else { return }
    typingOn = on
    LayerMotion.set(hat, "opacity", to: on ? 0 : 1, animation: animation)
  }

  override func layout() {
    super.layout()
    let area = CGRect(x: 0, y: topInset, width: bounds.width, height: max(0, bounds.height - topInset))
    glass.frame = area
    searchHost?.frame = bounds
    // The opacity in the color, not on the view.
    fill.layer?.backgroundColor = InkGlass.newPage.cgColor.copy(alpha: InkGlass.newPage.cgColor.alpha * InkGlass.glassFillOpacity)
    fill.alphaValue = 1
    let scale = window?.backingScaleFactor ?? 2
    // The text sits in a frame 380 pt wide, centered in it at its own width: its longest line counted up to the next
    // whole point, on whole pixels; its lines are centered in that width. A wrapping label keeps
    // 4 pt either side of its words. Centered in 380 its words drew 0.54 px right.
    let width = min(380, area.width)
    let longest = line.attributedStringValue.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                          options: [.usesLineFragmentOrigin, .usesFontLeading]).width
    let textWidth = min(width, ceil(longest))
    // The field wraps a line that runs within ~0.2 pt of its room: a hair more then, so its lines break where they
    // were measured to.
    let room = textWidth - longest < 0.25 ? 0.5 : 0
    let h = ceil(line.sizeThatFits(NSSize(width: textWidth + 8 + room, height: .greatestFiniteMagnitude)).height)
    line.frame = CGRect(x: area.midX - width / 2 + (width - textWidth) / 2 - 4 - room / 2, y: area.maxY - 70 - h,
                        width: textWidth + 8 + room, height: h)
    // The hat at 194 pt: `SymbolImages`' bitmap at its own size (made once, not in every layout), centered on whole pixels.
    // With the New Page's own search, centered between the field's card (`NewPageSearchLook.Spec`, as the host lays it
    // at rest) and the line, so the field never meets it.
    if let drawn = SymbolImages.image(DewSymbol.incognito.rawValue, pointSize: 194, color: InkGlass.text.withAlphaComponent(0.07),
                                      appearance: effectiveAppearance, scale: scale) {
      drawn.apply(to: hat)
      var center = CGPoint(x: area.midX, y: area.midY - 24)
      if searchHost != nil {
        let spec = NewPageSearchLook.spec
        let fieldCardBottom = spec.fieldTop(in: area) + spec.fieldHeight + spec.fieldPad
        center.y = ((fieldCardBottom + line.frame.minY) / 2).rounded()
      }
      hat.frame = Pixel.centered(drawn.size, on: center, scale: scale)
    }
  }
}
