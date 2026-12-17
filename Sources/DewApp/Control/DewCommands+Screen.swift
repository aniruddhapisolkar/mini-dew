import AppKit
import ImageIO
import DewCore
import QuartzCore

/// Screenshots and Dew's own UI for `dew`: what an agent needs to see the app as the user would, and to use what isn't
/// a page (the command bar, Settings, the sidebar).
extension DewCommands {
  // MARK: Screenshots

  func screenshot(_ args: DewArguments) async throws -> Output {
    let output = try screenshotURL(args)
    var image: CGImage
    var what: String
    var scale = 1.0
    if args.has("page") || args[option: "tab"] != nil {
      if args.has("cursor"), args.has("full") { throw Failure("--cursor draws on what's in view, not with --full", code: 2) }
      let summary = try tab(args[option: "tab"], popups: true)
      // An error card's picture is the card's (`pageImage`): nothing of the site's to ask for.
      if errorCard(on: summary) == nil { try await requireAgentAccess(to: summary) }
      image = try await pageImage(summary, full: args.has("full"))
      what = "page \(Self.shortID(summary.id))"
      // The agent's pointer and what agents point out are Dew's, over the page: only on request.
      if args.has("cursor") {
        let marked = await drawAgentMarks(on: summary, image)
        image = marked.image
        let drew = marked.drew
        what += drew.isEmpty ? " (no agent has pointed on it)" : " with " + drew.joined(separator: " and ")
      }
    } else {
      if args.has("cursor") { throw Failure("--cursor goes with --page or --tab: a window's screenshot leaves the agent's pointer out", code: 2) }
      let window = try screenshotWindow(args)
      try refuseOverPersonsReading(window)
      // A window showing a private page or workspace: no picture of it (`refusePrivateWindow`).
      if let state = windowState(of: window) { try refusePrivateWindow(state) }
      try refuseManagerQuestionShown()
      // The extension popup drawn in it that was asked about (nil: none): the picture holds no other.
      var popup: String??
      if let state = windowState(of: window) {
        popup = .some(try await requireAgentAccess(toPagesIn: state))
      } else if isAsking {
        throw Failure("Dew can't tell which pages that window shows, so it didn't take its picture")
      }
      // Without the agent marker (the page, not the glow and label of this very command).
      let asked = popup
      image = try await presence.withMarkersHidden { try await windowImage(window, popup: asked) }
      scale = window.backingScaleFactor
      what = "window"
    }
    try write(image, to: output)
    what += " \(image.width)×\(image.height)"
    return Output(output.path, data: ["path": output.path, "width": image.width, "height": image.height, "what": what, "scale": scale])
  }

  /// What of the person's reading a window shows that no screenshot carries, whoever asks: the command bar's rows of what
  /// Hindsight kept (History's "In page text", "From pages you read"), History (⌘Y) itself, Settings › AI, where Hindsight
  /// lists the sites it skips, and a passage of a page the person read quoted open under a Dew Agent answer ("From what
  /// you read"). nil: none.
  static func personsReading(in state: AppState) -> String? {
    if showsAISettings(state) { return OutsideAgentAccess.switchesPlace }
    if showsRecoveryCode(state) { return "the recovery code page" }
    if AppExtras.commandLine?.quotesReading(in: state) == true {
      return "the Dew Agent panel with a passage of a page the person read quoted open under an answer (From what you read)"
    }
    guard let model = state.commandSystem?.currentLazySearchModel else { return nil }
    if case .history = model.filter { return "History (⌘Y)" }
    if model.flatOptions.contains(where: \.fromHindsight) { return "what Hindsight kept of pages the person read, in the command bar" }
    return nil
  }

  /// The window shows Settings › AI, or a sheet over it (Agent access, Connected agents), which stays drawn under it; in
  /// a build without AI, the tab that hosts them and Hindsight's group (Advanced: `OutsideAgentAccess.showsSwitches`).
  static func showsAISettings(_ state: AppState) -> Bool {
    guard let modals = state.commandSystem?.env.modals, case .accountPreferences(let category)? = modals.modal,
          let shown = modals.shownPreferencesCategory ?? category else { return false }
    return OutsideAgentAccess.showsSwitches(PreferencesModalView.sheetHost(shown) ?? shown)
  }

  /// The window shows the recovery code page (`dew://recovery-code`): no screenshot of it, and no field's value in `dew ui
  /// state`.
  static func showsRecoveryCode(_ state: AppState) -> Bool { state.windowVisibleTabs.contains(where: \.isRecoveryCodePage) }

  /// No window picture while it shows the person's reading (`personsReading`), whoever asks. Synchronous: called
  /// before the capture and again right after the picture is taken, in the same main-actor turn as it (the redraw and
  /// other awaits come before), so what opened meanwhile drops the picture.
  func refuseOverPersonsReading(_ window: NSWindow) throws {
    guard let state = windowState(of: window) else { return }
    // The recovery code is a credential: no picture of its window, whoever asks.
    if Self.showsRecoveryCode(state) {
      throw Failure("the window shows the recovery code page, a credential: no screenshot of it is taken. Try again once it's closed")
    }
    if Self.fromAgent, !Self.isDewAgentCall, state.windowVisibleTabs.contains(where: { OutsideAgentAccess.isExtensionsPage($0.url) }) {
      throw Failure("the window shows extension management: " + OutsideAgentAccess.extensionsPagesRefusal)
    }
    guard let shown = Self.personsReading(in: state) else { return }
    throw Failure("""
      the window shows \(shown), which is the person's reading: no screenshot is taken over it. Take the page alone \
      (--page), or try again once it's closed
      """)
  }

  /// Lets `window` draw what its views show now and hands it to the window server: a pass of the run loop (pending view
  /// updates and Core Animation's commit), drawing what's left, then a frame for the window server to composite.
  /// Twice, for an update the first pass set off.
  static func drawNow(_ window: NSWindow) async {
    for _ in 0..<2 {
      try? await Task.sleep(nanoseconds: 8_000_000)
      window.displayIfNeeded()
      CATransaction.flush()
      try? await Task.sleep(nanoseconds: 17_000_000)
    }
  }

  func screenshotURL(_ args: DewArguments) throws -> URL {
    if let given = args[option: "output"] ?? args.positionals.first { return path(given) }
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withTime])
      .replacingOccurrences(of: ":", with: "")
    return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dew/screenshot-\(stamp)-\(Int.random(in: 100...999)).png")
  }

  func screenshotWindow(_ args: DewArguments) throws -> NSWindow {
    let app = try app
    var target = app.activeApp
    if let n = args[option: "window"] {
      let open = app.allWindows
      guard let index = Int(n), index >= 1, index <= open.count else { throw Failure("no window \(n) (dew windows lists them)") }
      target = open[index - 1]
    }
    guard let window = delegate?.services?.windows.controller(of: target)?.window else { throw Failure("that window isn't open") }
    return window
  }

  func write(_ image: CGImage, to url: URL) throws {
    // Only a picture (or an empty file) is replaced: `dew screenshot ~/.zshrc` mustn't wipe the file.
    if let handle = try? FileHandle(forReadingFrom: url) {
      let start = try? handle.read(upToCount: 8)
      try? handle.close()
      if let start, !start.isEmpty, start != Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { throw Failure("\(url.path) is already there and isn't a PNG: give another file") }
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let data = WindowServerCapture.pngData(image) else { throw Failure("couldn't encode the image") }
    do { try data.write(to: url, options: .atomic) } catch { throw Failure("couldn't write \(url.path): \(error.localizedDescription)") }
  }

  /// One page, as Chromium draws it (`Page.captureScreenshot`); `full`: the whole document, not just what's in view.
  func pageImage(_ summary: TabSummary, full: Bool) async throws -> CGImage {
    // Showing Dew's error card or a certificate warning: a picture of it, at the page's size, never what's under it
    // (another site's page on WebKit, Chromium's own error page).
    if let warning = errorCard(on: summary) {
      if warning.leaving { throw Failure(warning.refusal) }
      let app = try app
      let view = try? app.runtime.browser(for: browserTab(summary))?.view
      let size = view.map(\.bounds.size).flatMap { $0.width >= 100 && $0.height >= 100 ? $0 : nil } ?? CGSize(width: 1280, height: 800)
      let appearance = view?.window?.effectiveAppearance ?? NSApp.effectiveAppearance
      let side = (try? browserTab(summary))?.displayInSideView == true
      guard let image = errorCardReadout(warning, on: summary).picture(size: size, appearance: appearance,
                                                                                colors: Self.warningColors(app.palette, side: side)) else {
        throw Failure("couldn't draw the page's \(warning.isCertificate ? "certificate warning" : "error card")")
      }
      return image
    }
    // Frozen by its alert, it answers nothing. (A window screenshot, which shows the alert, goes on without this picture.)
    if let question = pageDialog(of: summary) { throw Failure("the page is waiting on its dialog, so it can't draw: \(question) (dew dialog accept or dismiss answers it)") }
    let browser = try await browser(summary)
    var params: [String: any Sendable] = ["format": "png", "fromSurface": true]
    if full, let metrics = try? await browser.devToolsMethod("Page.getLayoutMetrics", params: [:]),
       let json = try? JSONSerialization.jsonObject(with: Data(metrics.utf8)) as? [String: Any],
       let size = (json["cssContentSize"] ?? json["contentSize"]) as? [String: Any],
       let width = size["width"] as? Double, let height = size["height"] as? Double {
      params["captureBeyondViewport"] = true
      params["clip"] = ["x": 0, "y": 0, "width": width, "height": min(height, 16_000), "scale": 1] as [String: any Sendable]
    }
    // A page behind another has no window, and Chromium 156 draws it for the capture all the same (154 gave no frame);
    // waking is for a page in a window that's hidden.
    if browser.view.window != nil {
      guard try await withTimeout(seconds: 6, { [self] in try await wake(summary, browser); return "" }) != nil else {
        throw Failure("the page isn't answering (a script still running?), so it can't draw")
      }
    }
    let result = try await withTimeout(seconds: 6) { [self] in
      // The page still the one allowed, right before the capture (the waits above can be long).
      try refuseMovedPage(browser)
      return try await browser.devToolsMethod("Page.captureScreenshot", params: params)
    }
    // A capture is what the page drew meanwhile, not one document's: one that moved during it is dropped.
    try refuseMovedPage(browser)
    guard let result, let json = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any],
          let base64 = json["data"] as? String, let data = Data(base64Encoded: base64),
          let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else {
      throw Failure("the page didn't draw a frame: \(try showingAdvice(summary))")
    }
    return image
  }

  /// `body`'s result, or nil after `seconds` (a hidden page never answers a screenshot).
  func withTimeout(seconds: Double, _ body: @escaping @MainActor () async throws -> String) async throws -> String? {
    let race = Race<String?>()
    return try await withCheckedThrowingContinuation { continuation in
      race.continuation = continuation
      Task { @MainActor in
        do { race.finish(.success(try await body())) } catch { race.finish(.failure(error)) }
      }
      Task { @MainActor in
        try? await Task.sleep(for: .seconds(seconds))
        race.finish(.success(nil))
      }
    }
  }

  @MainActor final class Race<Value> {
    var continuation: CheckedContinuation<Value, any Error>?
    func finish(_ result: Result<Value, any Error>) {
      // Only ever on the main actor, where the caller is too.
      nonisolated(unsafe) let result = result
      continuation?.resume(with: result)
      continuation = nil
    }
  }

  /// The window as it looks: the window server's picture of it, which needs no Screen Recording permission for our own
  /// windows and has the pages in it, with whatever is open over them. Where a page's area comes back blank (Chromium's
  /// GPU process hadn't given the window server a frame: a window that just opened, or a setup where it never does),
  /// the page's own picture goes there instead (`Page.captureScreenshot`).
  /// `popup`: the extension popup drawn in the window its question was about (`requireAgentAccess(toPagesIn:)`; nil
  /// none, not given: not checked).
  func windowImage(_ window: NSWindow, popup: String?? = nil) async throws -> CGImage {
    // Dew's agents pages and panel are the person's: a placeholder where they are (`HiddenFromAgents`), wherever they
    // were as the capture began or are as it ends (the window may change while the pages draw).
    let before = HiddenFromAgents.frames(in: window)
    let image = try await pagesWindowImage(window, popup: popup)
    return HiddenFromAgents.blanking(image, in: window, also: before)
  }

  /// A password manager's question card names it to the person: no window picture while one may be on screen (open, or
  /// sliding out, `questionCardCloses`). Checked as a window's capture begins and again in the same turn as the picture,
  /// which is dropped then (a page's own picture holds no card of Dew's).
  func refuseManagerQuestionShown() throws {
    guard delegate?.agentPermissions?.showsManagerQuestion(lingering: Self.questionCardCloses) == true else { return }
    throw Failure("Dew is asking the person a question its window shows: take the window's picture after they answer it "
                  + "(a page's own picture, --page, goes now)", code: Self.unansweredCode)
  }

  #if DEBUG || DEW_E2E
  /// Run right before a window's capture, for tests that open something in that moment.
  @MainActor static var e2eBeforeWindowCapture: (@MainActor () async -> Void)?
  #endif

  private func pagesWindowImage(_ window: NSWindow, popup asked: String??) async throws -> CGImage {
    // That window's own pages (`--window N` needn't be the one in front).
    let app = try windowState(of: window) ?? app
    // The window draws what it shows now before its picture is taken: after a stall of the main thread the window server
    // may still have a frame from before it (a passage folded, a panel closed), longer than `personsReading`'s holds.
    await Self.drawNow(window)
    #if DEBUG || DEW_E2E
    if let hook = Self.e2eBeforeWindowCapture { await hook() }
    #endif
    // Its pages still the ones allowed (`refuseMovedPage`), before and, in the same turn, after the picture.
    try refuseMovedPages(in: window)
    guard let chrome = WindowServerCapture.windowImage(window) else {
      throw Failure("couldn't capture the window (it may be minimized or on a display that's asleep)")
    }
    // Again, in the same main-actor turn as the picture: the bar or Settings may have opened while this waited (an
    // agent-access card, the markers going), and the picture is dropped then; so is one of a page that moved to another
    // extension's own page meanwhile.
    try refuseOverPersonsReading(window)
    try refuseMovedPages(in: window)
    try refuseManagerQuestionShown()
    // An extension popup that opened in the window since its question (an agent's click on a toolbar icon, the person's
    // own): not in this picture.
    if let asked, let state = windowState(of: window), let now = extensionPopupSite(in: state), now != asked {
      throw Failure("an extension's popup opened in the window as its picture was taken, so it wasn't taken: try again")
    }
    let scale = CGFloat(chrome.width) / max(window.frame.width, 1)
    var pages: [(CGImage, CGRect)] = []
    for tab in app.windowVisibleTabs {
      guard let browser = app.runtime.browser(for: tab), browser.view.window === window, !browser.view.isHiddenOrHasHiddenAncestor,
            browser.view.bounds.width > 1, let summary = app.tab(tab.id) else { continue }
      // Window coordinates (bottom-left) → image pixels (top-left).
      let inWindow = browser.view.convert(browser.view.bounds, to: nil)
      let rect = CGRect(x: inWindow.minX * scale, y: (window.frame.height - inWindow.maxY) * scale,
                        width: inWindow.width * scale, height: inWindow.height * scale)
      guard Self.distinctColors(chrome, in: rect) <= 2, let image = try? await pageImage(summary, full: false),
            Self.distinctColors(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height)) > 2 else { continue }
      pages.append((image, rect))
    }
    guard !pages.isEmpty else { return chrome }
    let width = chrome.width, height = chrome.height
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return chrome }
    let flip = { (r: CGRect) in CGRect(x: r.minX, y: CGFloat(height) - r.maxY, width: r.width, height: r.height) }
    let full = CGRect(x: 0, y: 0, width: width, height: height)
    // A see-through hole: the page goes under the window's picture, so what's over it stays on top; an opaque blank, on top.
    let holes = pages.allSatisfy { page in Self.isSeeThrough(chrome, at: CGPoint(x: page.1.midX, y: page.1.midY)) }
    if holes {
      for (image, rect) in pages { context.draw(image, in: flip(rect)) }
      context.draw(chrome, in: full)
    } else {
      context.draw(chrome, in: full)
      for (image, rect) in pages { context.draw(image, in: flip(rect)) }
    }
    return context.makeImage() ?? chrome
  }

  static func isSeeThrough(_ image: CGImage, at point: CGPoint) -> Bool {
    guard let pixel = WindowServerCapture.pixel(image, atTopLeftPoint: point, scale: 1) else { return false }
    return pixel.a < 16
  }

  /// How many different colors (roughly) a 9×9 grid over `rect` (image pixels, top-left) finds: 1 or 2 is a blank area.
  static func distinctColors(_ image: CGImage, in rect: CGRect) -> Int {
    let inset = rect.insetBy(dx: rect.width * 0.05, dy: rect.height * 0.05)
    var colors = Set<Int>()
    for i in 0..<9 {
      for j in 0..<9 {
        let point = CGPoint(x: inset.minX + inset.width * CGFloat(i) / 8, y: inset.minY + inset.height * CGFloat(j) / 8)
        guard let p = WindowServerCapture.pixel(image, atTopLeftPoint: point, scale: 1) else { continue }
        colors.insert((p.r / 16) << 16 | (p.g / 16) << 8 | (p.b / 16) << 4 | (p.a / 64))
      }
    }
    return colors.count
  }

  // MARK: The app's own UI

  func ui(_ args: DewArguments) async throws -> Output {
    let verb = args.positionals.first?.lowercased()
    let rest = args.rest(from: 1)
    // Reading what's open drives nothing, so it goes on while an agent question is open. Scrolling presses nothing.
    if verb != nil, verb != "state" { try requireNoAgentQuestion() }
    if verb != nil, verb != "state", verb != "scroll" { try requireNoPermissionQuestion() }
    if ["click", "press", "pick", "type", "key"].contains(verb ?? "") {
      try requireNoSettingsInput()
      try requireNoPause()
      try requireNoSetupPreview()
      try requireNoKeyRequest()
    }
    switch verb {
    case nil, "state": return try uiState()
    case "click", "press":
      guard let target = rest else { throw Failure("usage: dew ui click <x,y>", code: 2) }
      return try await uiClick(target)
    case "pick":
      guard args.positionals.count >= 3, let item = args.rest(from: 2) else {
        throw Failure("usage: dew ui pick <x,y> <title> (as dew ui click listed it; a submenu's: \"Color > Blue\")", code: 2)
      }
      return try await uiPick(args.positionals[1], item)
    case "scroll":
      guard let amount = rest.flatMap(DewArguments.number) else { throw Failure("usage: dew ui scroll <dy> [--at x,y] (points; negative is up)", code: 2) }
      return try await uiScroll(amount, at: args[option: "at"])
    case "type":
      guard let text = rest else { throw Failure("usage: dew ui type <text>", code: 2) }
      return try await uiType(text)
    case "key":
      guard let text = rest else { throw Failure("usage: dew ui key <keys>", code: 2) }
      return try await uiKey(text)
    default:
      throw Failure("usage: dew \(Self.uiUsage)", code: 2)
    }
  }

  /// Let agents control Dew and Full access are switched in Dew alone (`OutsideAgentAccess.neverFromDew`): while Settings ›
  /// AI shows in any window, Dew's own UI takes no clicks, typing or keys from dew, whoever runs it. While any of Settings
  /// shows, none from an agent (`fromAgent`): its settings change through `dew settings set` under Full
  /// access. Checked again right before each input goes.
  func requireNoSettingsInput() throws {
    let windows = (try? app)?.allWindows ?? []
    if windows.contains(where: Self.showsAISettings) {
      throw Failure("\(OutsideAgentAccess.switchesPlace) is open, where Let agents control Dew and Full access are switched: "
                    + "dew's clicks, typing and keys don't reach it, whoever runs dew. dew settings set changes the rest of it")
    }
    if Self.fromAgent, !Self.isDewAgentCall,
       windows.contains(where: { $0.windowVisibleTabs.contains { OutsideAgentAccess.isExtensionsPage($0.url) } }) {
      throw Failure(OutsideAgentAccess.extensionsPagesRefusal)
    }
    if Self.fromAgent, windows.contains(where: Self.showsSettings) {
      throw Failure("Settings is open: an agent's clicks, typing and keys don't reach it. dew settings set changes a setting "
                    + "(with Full access on in \(OutsideAgentAccess.fullAccessPlace)); otherwise ask the person")
    }
  }

  /// The window shows Settings, any of its tabs.
  static func showsSettings(_ state: AppState) -> Bool {
    if case .accountPreferences? = state.commandSystem?.env.modals.modal { return true }
    return false
  }

  /// While the person has a page, an agent can't press Dew's controls: Resume agent would hand the page to itself. Checked
  /// again right before the input goes (asking for a site's access can wait a while).
  func requireNoPause() throws {
    guard !presence.pauses.isEmpty else { return }
    throw Failure("the person is using a page an agent was acting on, so Dew's own UI takes no clicks, typing or keys from dew "
                  + "until they hand it back. Page commands wait for it", code: AgentExit.asking)
  }

  /// Set Up with Dew's preview is the person's (Apply, Edit in chat, ⌘↩): while it's up in any window, Dew's own UI takes no
  /// clicks, typing or keys from dew, as `dew dialog` refuses it.
  func requireNoSetupPreview() throws {
    let open = (try? app)?.allWindows ?? []
    if open.contains(where: { if case .setupPreview = $0.cards.windowTop { return true } else { return false } }) {
      throw setupPreviewIsOpen()
    }
  }

  /// Another device asking for the account's key is the person's to answer (Show numbers, Allow): while its card shows,
  /// Dew's own UI takes no clicks, typing or keys from dew, and `dew press` is refused too.
  /// Checked again right before the input goes. Clicks through macOS itself (computer use, accessibility) can't be told
  /// apart from the person's.
  func requireNoKeyRequest() throws {
    // Only while the card asks something of the person: Show numbers, Checking…, the digits ("… is showing the numbers" and "Too many
    // requests" need nothing, and a request can be kept up for its 15 minutes). Not once the person closed it (nothing
    // on screen asks then; its answers stay the person's alone, and ✕ answered nothing): `keyRequestShown` skips
    // closed requests.
    guard let request = (try? app)?.keyRequestShown else { return }
    switch request.stage {
    case .asking, .checking, .digits: break
    case .elsewhere, .tooMany: return
    }
    throw Failure("another device is asking to sync the person's encrypted data, and only the person answers it: Dew's own UI "
                  + "takes no clicks, typing or keys from dew while that card shows", code: AgentExit.asking)
  }

  /// `uiPoint`'s checks of the window again (at `point`, or the keyboard's for nil), after something waited on the person
  /// (an extension's frame that asked): another question, a card or the person's page may have come up meanwhile.
  func uiRecheck(at point: NSPoint?, _ verb: String, in window: NSWindow) throws {
    if let point { try requireNotHidden(at: point, verb, in: window) }
    try requireNoSettingsInput()
    try requireNoAgentQuestion()
    try requireNoPermissionQuestion(in: window)
    try requireNoNeedsYouCard(at: point, in: window)
    try requireNoPause()
    try requireNoKeyRequest()
  }

  nonisolated static let uiUsage = "ui [state | click <x,y> | pick <x,y> <item> | scroll <dy> [--at x,y] | type <text> | key <keys>]"

  /// A `dew ui` point (window points from the top-left) in `window`'s own coordinates, its pointer moved there and the
  /// checks made again right before the input: a question may have come up meanwhile (one while this one asked, a page's
  /// permission question while the pointer moved).
  func uiPoint(_ target: String, _ verb: String, in window: NSWindow) async throws -> (NSPoint, x: Double, y: Double) {
    guard case .point(let x, let y) = DewArguments.coordinates(target) else {
      throw Failure("usage: dew ui \(verb) <x,y> (window points from the top-left)", code: 2)
    }
    guard x >= 0, y >= 0, x <= window.frame.width, y <= window.frame.height else {
      throw Failure("\(Int(x)),\(Int(y)) is outside the window (\(Int(window.frame.width))×\(Int(window.frame.height)))")
    }
    let point = NSPoint(x: x, y: window.frame.height - y)
    try requireNotHidden(at: point, verb, in: window)
    try await requireAgentAccess(at: point, in: window)
    try await requireAgentAccessForCommandBarScript()
    await WindowInput.move(to: point, in: window, via: .send)
    // With Dew in the background the sidebar's hover follows this point, not the person's pointer in their app.
    AgentHoverPointer.moved(to: point, in: window)
    try requireNoSettingsInput()
    try requireNoAgentQuestion()
    try requireNoPermissionQuestion(in: window)
    try requireNoNeedsYouCard(at: point, in: window)
    try requireNoPause()
    try requireNoKeyRequest()
    return (point, x, y)
  }

  /// Clicks the window at a point in window points from its top-left corner: a screenshot's pixels divided by the
  /// display's scale (`dew ui` gives it). Clicks reach the window with Dew in the background, but not ones that open a
  /// menu (`DewBackgroundMenus`): that menu's items come back instead, for `dew ui pick`, or it's refused when they
  /// can't be read.
  func uiClick(_ target: String) async throws -> Output {
    let window = try screenshotWindow(DewArguments())
    let (point, x, y) = try await uiPoint(target, "click", in: window)
    if try await requireAgentAccessToCertificateWarnings(in: window) {
      // Continue anyway is on the warning: an agent's click waits for Full access, as `dew dialog accept` does.
      try refuseHeld(.certificateWarning)
      // The person may just have answered Dew's question in this window: its card goes first, or it takes the click.
      await WindowInput.settle(Self.questionCardCloses)
    }
    try requireNoPause()
    let inBackground = !NSApp.isActive
    if inBackground {
      // After the move: a sidebar row's … shows only while the row is hovered.
      await WindowInput.settle(Self.hoverSettle)
      if DewBackgroundMenus.opensMenu(at: point, in: window) {
        guard let items = DewBackgroundMenus.items(at: point, in: window) else { throw Self.menuRefusal(closed: false) }
        let at = "\(Int(x)),\(Int(y))"
        return Output("didn't open the menu at \(at): with Dew in the background it would take the person's keyboard. "
                      + "dew ui pick \(at) \"<title>\" picks one of its items without opening it (a submenu's: \"Color > Blue\"):\n"
                      + DewMenuEntry.text(items),
                      data: ["x": x, "y": y, "clicked": false, "menu": "listed", "items": items.map(\.json)])
      }
    }
    // A text field of Dew's own, with Dew in the background: focused, not clicked. AppKit brings an app to the front
    // for a mouse-down on a field in its inactive window (the person's keyboard went to Dew, dogfood 2026-11-06);
    // `dew ui type` types into the window's focused field, key or not.
    if inBackground, let field = Self.textInput(at: point, in: window) {
      guard window.makeFirstResponder(field) else { throw Failure("the field at \(Int(x)),\(Int(y)) doesn't take typing") }
      if let editor = window.firstResponder as? NSTextView {
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
      }
      return Output("clicked the field at \(Int(x)),\(Int(y)): dew ui type types into it", data: ["x": x, "y": y, "field": true])
    }
    let overPage = inBackground && isOverPage(point, in: window)
    // Over a page: never into an extension's frame there (a password manager's menu, `ExtensionFrames`), nor into an
    // extension's own page it went to while that was checked (held to its site as the check began).
    // Held to its site as the check began (besides the site its question recorded; where Dew doesn't ask, nothing is
    // recorded, and this alone holds it).
    var under: (browser: any BrowserHandle, site: String?)?
    if let (browser, inPage) = try pagePoint(point, in: window) {
      under = (browser, AgentSite.site(of: browser.addresses.url ?? browser.state.url))
      // An extension's frame there may ask the person: the window's checks again after, as before any input, and the
      // same page still under the point, at the same place in it (they may have switched pages, or zoomed, meanwhile).
      if try await refuseExtensionFrame(atX: inPage.x, y: inPage.y, in: browser) {
        try uiRecheck(at: point, "click", in: window)
        guard let (now, at) = try pagePoint(point, in: window), now === browser, abs(at.x - inPage.x) < 1, abs(at.y - inPage.y) < 1 else {
          throw Failure("Nothing was clicked: the page under that point changed while Dew asked the person. Look again (dew ui state, "
                        + "dew screenshot), then retry.")
        }
      }
    }
    let checked = under
    let closed = try await BackgroundMenuGuard.shared.watching {
      // Right before the click, with no await between: the page under it still the one checked.
      if let under = checked { try refuseMovedPage(under.browser, from: under.site) }
      guard let down = WindowInput.mouseEvent(.leftMouseDown, at: point, in: window),
            let up = WindowInput.mouseEvent(.leftMouseUp, at: point, in: window, pressure: 0) else { return }
      // The mouse-up waits in the queue before the mouse-down is sent: a control that follows the mouse inside its
      // mouseDown (a text field's selection, a slider) reads it there. Sent after, it never came while that loop
      // waited for it: `dew ui click` on a field hung Dew and every command after it (dogfood, 2026-11-06).
      // Posted as Dew's own: handled later, outside `isSending`, it isn't the person's release (`BackgroundMenuGuard`).
      WindowInput.asDew { WindowInput.dispatch(up, via: .post) }
      WindowInput.dispatch(down, via: .send)
      await WindowInput.settle(0.06)
      // A page's `<select>` list comes after the engine's round trip: waited for as page input does.
      if overPage { try? await Task.sleep(for: Self.nativeListWatchAfter) }
    }
    if closed > 0 { throw Self.menuRefusal(closed: true) }
    return Output("clicked the window at \(Int(x)),\(Int(y))", data: ["x": x, "y": y])
  }

  /// The text field or editable text at a window point (its view, or the field it edits), for a click that focuses it.
  static func textInput(at point: NSPoint, in window: NSWindow) -> NSView? {
    var view = window.contentView?.superview?.hitTest(point)
    while let v = view {
      if let field = v as? NSTextField { return field.isEnabled && (field.isEditable || field.isSelectable) ? field : nil }
      if let text = v as? NSTextView, text.isEditable {
        // The field editor of a field being edited: the field.
        return text.isFieldEditor ? (text.delegate as? NSTextField) ?? text : text
      }
      view = v.superview
    }
    return nil
  }

  /// Picks an item from the menu a click at a point would open (`DewBackgroundMenus.items`), without opening it: what
  /// choosing it in the open menu does. Dew in front or not.
  func uiPick(_ target: String, _ query: String) async throws -> Output {
    let window = try screenshotWindow(DewArguments())
    let (point, x, y) = try await uiPoint(target, "pick", in: window)
    // A sidebar row's … shows only while the row is hovered.
    await WindowInput.settle(Self.hoverSettle)
    let at = "\(Int(x)),\(Int(y))"
    guard let items = DewBackgroundMenus.items(at: point, in: window) else {
      if DewBackgroundMenus.opensMenu(at: point, in: window) {
        throw Failure("Dew can't read the items of the menu at \(at), so it can't pick from it: run what it leads to with dew run or dew press "
                      + "(dew commands lists them), or ask the person in your chat", code: DewBackgroundMenus.exitCode, data: ["menu": "not listed"])
      }
      throw Failure("nothing at \(at) opens a menu (dew ui click clicks it)")
    }
    let entry: DewMenuEntry, name: String
    switch DewMenuEntry.find(query, in: items) {
    case .none(let suggestions):
      let hint = suggestions.isEmpty ? "" : " Did you mean \(suggestions.map { "\"\($0)\"" }.joined(separator: " or "))?"
      throw Failure("the menu at \(at) has no item titled \"\(query)\" (titles are matched whole).\(hint) Its items:\n\(DewMenuEntry.text(items))",
                    data: ["items": items.map(\.json), "suggestions": suggestions])
    case .ambiguous(let candidates):
      throw Failure("the menu at \(at) has more than one \"\(query)\": pick one with its id and title, \(candidates.map { "\"\($0)\"" }.joined(separator: " or "))",
                    data: ["items": items.map(\.json)])
    case .needsTitle(let example):
      throw Failure("pick by title, or an id with its title (\"\(example)\"): an id alone could name another item once the menu changes",
                    code: 2, data: ["items": items.map(\.json)])
    case .changed(let expected, let now):
      throw Failure("the menu at \(at) changed since it was listed: that place is \"\(now)\" now, not \"\(expected)\", so nothing was picked. Its items:\n"
                    + DewMenuEntry.text(items), data: ["items": items.map(\.json)])
    case .found(let found, let path):
      entry = found
      name = path.joined(separator: " › ")
    }
    if let submenu = entry.submenu {
      throw Failure("\(name) opens a submenu: pick one of its items\n\(DewMenuEntry.text(submenu))", data: ["items": submenu.map(\.json)])
    }
    guard entry.enabled else { throw Failure("\(name) is disabled in that menu, so it wasn't picked") }
    // The item's own action could show another menu: closed with Dew in the background.
    let closed = try await BackgroundMenuGuard.shared.watching {
      entry.pick()
      await WindowInput.settle(0.06)
    }
    if closed > 0 { throw Self.menuRefusal(closed: true) }
    return Output("picked \(name)", data: ["x": x, "y": y, "picked": name, "id": entry.id])
  }

  /// Scrolls what's under a window point (window points from the top-left; the window's middle by default), as
  /// `dew scroll` does a page: positive is down.
  func uiScroll(_ dy: Double, at target: String?) async throws -> Output {
    let window = try screenshotWindow(DewArguments())
    var point = NSPoint(x: window.frame.width / 2, y: window.frame.height / 2)
    if let target {
      guard case .point(let x, let y) = DewArguments.coordinates(target) else { throw Failure("--at needs x,y (window points from the top-left)", code: 2) }
      point = NSPoint(x: x, y: window.frame.height - y)
    }
    try requireNotHidden(at: point, "scroll", in: window)
    try await requireAgentAccess(at: point, in: window)
    // On a page the person has: when it's the agent's again.
    let waited = try await waitForPerson(at: point, in: window)
    // The person may have taken that page to another site meanwhile.
    if waited != nil { try await requireAgentAccess(at: point, in: window) }
    try requireNoAgentQuestion()
    // Not over a card at the top right, nor while one of its controls has the keyboard: a scroll there could move its
    // answers under the person, as a click or a key there is refused.
    try requireNoNeedsYouCard(at: point, in: window)
    // Posted through the queue: not the person's scroll if it lands on a page an agent is acting on.
    WindowInput.asDew { WindowInput.scroll(dy: -dy, at: point, in: window) }
    try? await Task.sleep(for: .milliseconds(150))
    return Self.noting(waited: waited, Output("scrolled the window by \(Int(dy)) at \(Int(point.x)),\(Int(window.frame.height - point.y))",
                                              data: ["dy": dy]))
  }

  func uiType(_ text: String) async throws -> Output {
    let window = try screenshotWindow(DewArguments())
    try requireKeysNotInHidden(window, "type")
    try await requireAgentAccessForKeys(in: window)
    try requireNoAgentQuestion()
    try requireNoPermissionQuestion(in: window)
    try requireNoNeedsYouCard(at: nil, in: window)
    try requireNoPause()
    try requireNoKeyRequest()
    guard let field = window.firstResponder as? NSTextView else {
      throw Failure("nothing in Dew's own UI is taking typing (dew ui click a field first; dew type types into pages)")
    }
    // Settings › AI may have opened while this waited (an access question to the person).
    try requireNoSettingsInput()
    field.insertText(text, replacementRange: field.selectedRange())
    return Output("typed \(text.count) characters", data: ["typed": text.count])
  }

  func uiKey(_ text: String) async throws -> Output {
    let window = try screenshotWindow(DewArguments())
    try requireKeysNotInHidden(window, "press keys")
    try await requireAgentAccessForKeys(in: window)
    try requireNoAgentQuestion()
    try requireNoPermissionQuestion(in: window)
    try requireNoNeedsYouCard(at: nil, in: window)
    try requireNoPause()
    try requireNoKeyRequest()
    let combos = text.split(separator: " ").map(String.init)
    let shortcuts = combos.compactMap(DewKeys.parse)
    guard shortcuts.count == combos.count, !shortcuts.isEmpty else { throw Failure("\"\(text)\" isn't a key combination", code: 2) }
    if let refusal = OutsideAgentAccess.uiKeysRefusal(shortcuts, outsideAgent: Self.fromAgent && !Self.isDewAgentCall) { throw Failure(refusal) }
    // A field's command could show a menu: closed with Dew in the background. (Other keys reach no view then.)
    let closed = try await BackgroundMenuGuard.shared.watching { try await uiKeys(shortcuts, in: window) }
    if closed > 0 { throw Self.menuRefusal(closed: true) }
    let names = shortcuts.map(\.dewDescription)
    return Output("pressed \(names.joined(separator: " ")) in Dew", data: ["keys": names])
  }

  /// `dew ui` input at a point over one of Dew's agents pages (`HiddenFromAgents`) is refused.
  func requireNotHidden(at point: NSPoint, _ verb: String, in window: NSWindow) throws {
    guard HiddenFromAgents.covers(point, in: window) else { return }
    throw Failure(HiddenFromAgents.refusal("dew ui can't \(verb) there"), code: HiddenFromAgents.code)
  }

  /// `dew ui type` / `key` while a field (or anything) in one of Dew's agents pages has the keyboard. With `key` (each
  /// key of a `dew ui key` run, checked as it comes: an earlier Tab can move the focus), also a key that moves or acts
  /// on Dew's own controls (Tab, Space, Return, Esc, the arrows) while they have the keyboard and the window shows a
  /// hidden area: with keyboard navigation those reach the Agents panel's cards, Stop, Start and its menus.
  func requireKeysNotInHidden(_ window: NSWindow, _ verb: String, key: Shortcut? = nil) throws {
    if let responder = window.firstResponder as? NSView, HiddenFromAgents.covers(responder) {
      throw Failure(HiddenFromAgents.refusal("dew ui can't \(verb) there: the keyboard is in that page"), code: HiddenFromAgents.code)
    }
    guard let key, Self.controlKeys.contains(key.key),
          isOnDewControls(window.firstResponder, in: window), !HiddenFromAgents.frames(in: window).isEmpty else { return }
    throw Failure(HiddenFromAgents.refusal("dew ui can't press \(key.dewDescription) now: Dew's own controls have the keyboard, and it could reach the Agents panel"),
                  code: HiddenFromAgents.code)
  }

  /// Keys that move between or act on Dew's own controls (with any modifiers: ⌃Tab moves focus too).
  static let controlKeys: Set<ShortcutKey> = [.tab, .space, .return, .escape, .upArrow, .downArrow, .leftArrow, .rightArrow]

  /// Whether the keyboard is on Dew's own controls: not in a text field and not in a page.
  func isOnDewControls(_ responder: NSResponder?, in window: NSWindow) -> Bool {
    guard let responder else { return true }
    guard let view = responder as? NSView else { return true }
    if view is NSTextView || view is NSTextField { return false }
    guard let app = try? app else { return true }
    return !app.windowVisibleTabs.contains { tab in
      guard let page = app.runtime.browser(for: tab)?.view, page.window === window else { return false }
      return view === page || view.isDescendant(of: page)
    }
  }

  /// How long a hover takes to draw what it shows (a sidebar row's …), past `HoverIntentTiming.secondary`.
  static let hoverSettle: TimeInterval = HoverIntentTiming.secondary + 0.06

  /// Whether a window point is over one of its pages, where a click can open the page's own list menu.
  /// A page the window shows (or one of Dew's mini-windows), or a Peek or pop-up over one, has a certificate warning,
  /// whose Continue anyway lets the site's certificate through. Any click in the window could be that one, and it acts for
  /// the failing site as `dew dialog accept` on the warning does, so the person's grant for each such site is
  /// asked first (`requireAgentAccess(toSite:)`). Not by where the click lands: the card replaces the page's view.
  /// True when the window shows such a card (and the person was asked, or had already answered).
  @discardableResult
  func requireAgentAccessToCertificateWarnings(in window: NSWindow) async throws -> Bool {
    guard let app = try? app else { return false }
    let shown = app.allWindows.first { delegate?.services?.windows.controller(of: $0)?.window === window } ?? app.activeApp
    var sites: [String] = []
    for tab in shown.windowVisibleTabs + shown.effects.miniWindowTabs {
      // The page's own warning, and a Peek's or pop-up's over it.
      var failed = app.runtime.popupCertificateWarnings(over: tab).map { $0.error.failedURL }
      if let error = tab.liveState.loadState.error, ErrorPageContent.NetError.certErrors.contains(error.code) {
        failed.append(error.failedURL ?? tab.url)
      }
      for url in failed {
        guard let site = AgentSite.site(of: url), !sites.contains(site) else { continue }
        sites.append(site)
      }
    }
    for site in sites { try await requireAgentAccess(toSite: site) }
    return !sites.isEmpty
  }

  /// How long Dew's question card takes to go once answered (its closing animation), before a click can reach what's under
  /// it.
  static let questionCardCloses = 0.5

  /// The page holding `view` (one of the window's pages, or a sign-in pop-up over them, where managers fill too): nil
  /// for Dew's own UI; a page view Dew can't name is refused, as `requireAgentAccess(toPageHolding:)` refuses it.
  func page(holding view: NSView, in window: NSWindow) throws -> (any BrowserHandle)? {
    guard Self.isPageView(view) else { return nil }
    if let state = windowState(of: window) {
      for id in [state.primaryTabID, state.secondaryTabID].compactMap({ $0 }) {
        guard let summary = state.tab(id), let tab = try? browserTab(summary), let browser = state.runtime.browser(for: tab) else { continue }
        if view === browser.view || view.isDescendant(of: browser.view) { return browser }
      }
      if let popup = state.popupModalBrowser(containing: view) { return popup }
    }
    throw Failure("that's a page Dew can't name, so dew can't click or type in it")
  }

  /// The page under a window point (window points, AppKit's), and the point in it as the page's viewport CSS pixels.
  func pagePoint(_ point: NSPoint, in window: NSWindow) throws -> (any BrowserHandle, CGPoint)? {
    guard let hit = window.contentView?.superview?.hitTest(point), let browser = try page(holding: hit, in: window) else { return nil }
    let view = browser.view
    let local = view.convert(point, from: nil)
    let zoom = pow(1.2, browser.state.zoomLevel)
    let y = view.isFlipped ? local.y : view.bounds.height - local.y
    return (browser, CGPoint(x: local.x / zoom, y: y / zoom))
  }

  /// The page whose view has the window's keyboard, if one has (a pop-up's too).
  func pageWithKeyboard(in window: NSWindow) throws -> (any BrowserHandle)? {
    guard let responder = window.firstResponder as? NSView else { return nil }
    return try page(holding: responder, in: window)
  }

  func isOverPage(_ point: NSPoint, in window: NSWindow) -> Bool {
    guard let app = try? app else { return false }
    return app.windowVisibleTabs.contains { tab in
      guard let view = app.runtime.browser(for: tab)?.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
      return view.convert(view.bounds, to: nil).contains(point)
    }
  }

  static func menuRefusal(closed: Bool) -> Failure {
    Failure(DewBackgroundMenus.refusal(closed: closed), code: DewBackgroundMenus.exitCode, data: ["menu": closed ? "closed" : "not clicked"])
  }

  private func uiKeys(_ shortcuts: [Shortcut], in window: NSWindow) async throws {
    for (index, shortcut) in shortcuts.enumerated() {
      // Each key on what has the keyboard now: an earlier key may have moved it (a card takes the focus a moment later).
      if index > 0 {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(50))
      }
      try requireKeysNotInHidden(window, "press keys", key: shortcut)
      // Each key: an earlier one may have opened Settings › AI (its search, then Return, jumps there).
      try requireNoSettingsInput()
      // A page with the keyboard: never into an extension's frame there (Escape goes, to close it). One that asked the
      // person: the window's checks again, and the keyboard still that page's.
      if shortcut.key != .escape || !shortcut.modifiers.isEmpty, let page = try pageWithKeyboard(in: window),
         try await refuseExtensionFocus(in: page) {
        try requireKeysNotInHidden(window, "press keys", key: shortcut)
        try uiRecheck(at: nil, "press keys", in: window)
        guard try pageWithKeyboard(in: window) === page else { throw Self.closedWhileAsked }
      }
      // A corner card may have taken the keyboard since the last key (a Tab onto its button, a click that came up under
      // it): each key is checked, not only the first.
      if index > 0 { try requireNoNeedsYouCard(at: nil, in: window) }
      // What Return opens is the bar's text now: earlier keys of this run may have made it a script.
      if shortcut.key == .return {
        // Earlier keys' effects come a beat after them: settled while still the agent's, before the access question
        // may wait for the person (`AgentInput.outside`).
        if index > 0, isAsking { await WindowInput.settle(0.05) }
        try await requireAgentAccessForCommandBarScript()
        try requireNoAgentQuestion()
        try requireNoPermissionQuestion(in: window)
        try requireNoPause()
      }
      // A field's own keys (Return, Esc, arrows, Tab) as the field's commands: they work with Dew in the background,
      // where key events only reach the key window.
      if shortcut.modifiers.isEmpty, let field = window.firstResponder as? NSTextView, let command = Self.textCommands[shortcut.key] {
        // No key event goes through the window: a card's fields get their Tab links here (`linkLayerFields`).
        if shortcut.key == .tab {
          if let main = window as? MainWindow {
            main.linkLayerFields(around: field)
          } else if let owner = field.delegate as? NSView, let cards = PageCardsLayerView.containing(owner) {
            MainWindow.linkFields(in: cards)   // a page's card in a mini-window or full screen
          }
        }
        field.doCommand(by: command)
        try? await Task.sleep(for: .milliseconds(30))
        continue
      }
      guard let key = Self.inputKey(shortcut.key) else { throw Failure("can't press \(shortcut.dewDescription) in the app") }
      var flags: NSEvent.ModifierFlags = []
      if shortcut.modifiers.contains(.command) { flags.insert(.command) }
      if shortcut.modifiers.contains(.shift) { flags.insert(.shift) }
      if shortcut.modifiers.contains(.option) { flags.insert(.option) }
      if shortcut.modifiers.contains(.control) { flags.insert(.control) }
      if NSApp.keyWindow === window {
        await WindowInput.press(key, modifiers: flags, in: window, via: .send)
      } else {
        // Not the key window: straight to the window (the app's key monitors don't see it; dew press runs Dew's shortcuts).
        for type in [NSEvent.EventType.keyDown, .keyUp] {
          if let event = WindowInput.keyEvent(type, key: key, modifiers: flags, in: window) {
            WindowInput.noteSentByAgent(event)
            window.sendEvent(event)
          }
        }
        try? await Task.sleep(for: .milliseconds(30))
      }
    }
  }

  static let textCommands: [ShortcutKey: Selector] = [
    .return: #selector(NSResponder.insertNewline(_:)), .escape: #selector(NSResponder.cancelOperation(_:)),
    .tab: #selector(NSResponder.insertTab(_:)), .upArrow: #selector(NSResponder.moveUp(_:)), .downArrow: #selector(NSResponder.moveDown(_:)),
    .leftArrow: #selector(NSResponder.moveLeft(_:)), .rightArrow: #selector(NSResponder.moveRight(_:)),
    .delete: #selector(NSResponder.deleteBackward(_:)), .deleteForward: #selector(NSResponder.deleteForward(_:)),
  ]

  static func inputKey(_ key: ShortcutKey) -> WindowInput.Key? {
    switch key {
    case .return: return .returnKey
    case .tab: return .tab
    case .space: return .space
    case .delete: return .delete
    case .deleteForward: return .forwardDelete
    case .escape: return .escape
    case .upArrow: return .upArrow
    case .downArrow: return .downArrow
    case .leftArrow: return .leftArrow
    case .rightArrow: return .rightArrow
    case .home: return .home
    case .end: return .end
    case .pageUp: return .pageUp
    case .pageDown: return .pageDown
    default: return WindowInput.Key.character(key.character)
    }
  }

  /// The agent's pointer and what agents point out, drawn on a page's picture (`dew screenshot --cursor`).
  func drawAgentMarks(on summary: TabSummary, _ image: CGImage) async -> (image: CGImage, drew: [String]) {
    var image = image
    var drew: [String] = []
    if let cursor = presence.pointed[summary.id],
       let drawn = AgentCursorDrawing.draw(cursor, color: cursor.color?.color ?? .controlAccentColor, on: image) {
      image = drawn
      drew.append("the agent's pointer")
    }
    if let app = delegate?.appState, let view = (try? await browser(summary))?.view,
       let drawn = AgentPointDrawing.draw(summary.id, viewSize: view.bounds.size, palette: app.palette,
                                          scheme: view.effectiveAppearance.isDark ? .dark : .light, on: image) {
      image = drawn
      drew.append("what's pointed out")
    }
    return (image, drew)
  }
}
