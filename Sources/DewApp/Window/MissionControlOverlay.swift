import AppKit
import DewCore

/// What a window's Mission Control overlay shows (nil from `MissionControlOverlays.info`: none on that window).
struct MissionControlOverlayInfo {
  let palette: Palette
  /// The window's workspace (a mini-window: its page's), for the second line.
  let workspace: Workspace?
  /// Turns the light blur over the window's content on or off. It's drawn in the window's own root
  /// (`MissionControlBlurLayer`): a blur on the frame view, where the card is, sees nothing under it.
  var setBlur: (Bool) -> Void = { _ in }
}

/// Dew's windows say "Dew is here" in Mission Control when "Group windows by application" is off, so they're easy to
/// find among other apps' thumbnails. Thumbnails are the windows' live content, so the overlay is drawn in each window,
/// on top of everything in it, from Mission Control opening until it closes. Only with its switch on in Settings
/// (`Preferences.missionControlOverlay`, off by default): off, nothing is checked.
///
/// How it knows (no API tells an app that Mission Control is open):
/// - SkyLight's window-server notification 1508 (private, looked up at run time) comes when Mission Control opens and when
///   it closes, and on app switches, full screen and the like. It costs nothing in between: no timer runs while idle.
/// - On each one, and again shortly after (`MissionControlOverlayMachine.confirmDelays`), the window list (public, no
///   permission needed) says whether Mission Control's windows are on screen (`MissionControlDetector`).
/// - While it's shown, the list is read 15 times a second: Dew's windows growing back to their frames mean it's closing,
///   so the overlay fades as the zoom back starts. A click that makes a Dew window key, sleep or the screen locking hide
///   it too.
/// - Without the SkyLight symbol (a later macOS), it never shows.
@MainActor
final class MissionControlOverlays {
  static let shared = MissionControlOverlays()

  /// SkyLight's notification type for a change in the system's window overview (probed 2026-11-17 on 15.7.7, 26.6.2 and
  /// 27.2.1; the other types from 0 to 2000 either don't come for Mission Control or only on 27).
  static let skyLightNotification: UInt32 = 1508
  /// Dev and test launches: the overlay shows on every window, Mission Control or not (screenshots, E2E).
  static let forcedKey = "MissionControlOverlayForced"

  /// What a window's overlay shows; nil: no overlay on it (not a browser window or mini-window, the sign-in card). Set by
  /// `AppDelegate` for the open account data.
  var info: ((NSWindow) -> MissionControlOverlayInfo?)?
  /// The switch in Settings (`Preferences.missionControlOverlay`, the open account data's): off, Mission Control is
  /// never checked and nothing shows. Set by `AppDelegate`; nil reads off. Forcing (dev and test) shows it either way.
  var isOn: (() -> Bool)?
  private var switchedOn: Bool { isOn?() ?? false }
  /// SkyLight's notification is registered.
  private(set) var isAvailable = false
  /// Shown on every window whatever Mission Control does (dev and test only).
  var forced = false {
    didSet { if forced != oldValue { forced ? show() : hide() } }
  }
  /// Window-list checks so far (E2E).
  private(set) var checkCount = 0
  /// E2E: what happened, with times, while `recordsEvents` is on (off otherwise: nothing is kept).
  var recordsEvents = false { didSet { events.removeAll() } }
  private(set) var events: [String] = []
  private func note(_ event: @autoclosure () -> String) {
    guard recordsEvents else { return }
    events.append(String(format: "%.3f ", CACurrentMediaTime()) + event())
    if events.count > 400 { events.removeFirst(events.count - 400) }
  }

  private var started = false
  private var machine = MissionControlOverlayMachine()
  private var overlays: [ObjectIdentifier: MissionControlOverlayView] = [:]
  private var pendingChecks: [DispatchWorkItem] = []
  private var openTimer: Timer?
  private var lastSizes: [Int: CGSize] = [:]
  private var lastSizesAt: CFTimeInterval = 0
  private var observers: [(NotificationCenter, NSObjectProtocol)] = []

  var isShown: Bool { !overlays.isEmpty }

  /// The overlay on `window`, if it shows one (E2E).
  func overlay(on window: NSWindow) -> MissionControlOverlayView? { overlays[ObjectIdentifier(window)] }

  func start(devOrTest: Bool) {
    guard !started else { return }
    started = true
    isAvailable = Self.registerSkyLight()
    if !isAvailable { NSLog("MissionControlOverlays: SkyLight's notification is unavailable; no Mission Control overlay") }
    let nc = NotificationCenter.default
    let ws = NSWorkspace.shared.notificationCenter
    /// `body` gets the notification's window, if its object is one.
    func on(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping @MainActor @Sendable (NSWindow?) -> Void) {
      let token = center.addObserver(forName: name, object: nil, queue: .main) { note in
        let window = note.object as? NSWindow
        MainActor.assumeIsolated { body(window) }
      }
      observers.append((center, token))
    }
    // A click on one of Dew's thumbnails ends Mission Control and makes that window key.
    on(nc, NSWindow.didBecomeKeyNotification) { [weak self] window in
      guard let self else { return }
      if self.forced { self.show(); return }   // forced: windows that came up since get it too
      guard let window, self.overlays[ObjectIdentifier(window)] != nil else { return }
      self.note("a window with the overlay became key")
      self.apply(self.machine.ended(at: CACurrentMediaTime()))
    }
    // Forced: windows that come on screen since get it too.
    on(nc, NSWindow.didChangeOcclusionStateNotification) { [weak self] _ in if self?.forced == true { self?.show() } }
    on(nc, NSWindow.willCloseNotification) { [weak self] window in
      guard let window else { return }
      self?.removeOverlay(from: window, animated: false)
    }
    for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
      on(ws, name) { [weak self] _ in
        guard let self, !self.forced else { return }
        self.note("\(name.rawValue)")
        self.apply(self.machine.reset())
      }
    }
    if devOrTest, UserDefaults.standard.bool(forKey: Self.forcedKey) { forced = true }
  }

  /// What it sees now, for a failing test's log: the window list's Dock and WindowManager windows, its reading, Dew's
  /// windows that qualify.
  func diagnostics() -> String {
    let list = (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? [])
      .compactMap(WindowServerWindow.init(info:))
    let screens = MissionControlDetector.screenFrames(NSScreen.screens.map(\.frame))
    let system = list.filter { $0.owner == "Dock" || $0.owner == "WindowManager" }
      .map { "\($0.owner) L\($0.layer) \(Int($0.bounds.minX)),\(Int($0.bounds.minY)) \(Int($0.bounds.width))x\(Int($0.bounds.height))" }
    return "available=\(isAvailable) on=\(switchedOn) checks=\(checkCount) grouping=\(MissionControlGrouping.read()) shown=\(machine.isShown) "
      + "closing=\(machine.isClosing) state=\(MissionControlDetector.state(of: list, screens: screens)) screens=\(screens) "
      + "eligible=\(eligibleWindows(onActiveSpace: true).count)/\(eligibleWindows(onActiveSpace: false).count) system=\(system)"
  }

  // MARK: Detection

  /// The window server changed something: check now and a little after. Switched off, nothing to check (unless an
  /// overlay is still up from before it was turned off, which the check takes down).
  fileprivate func windowServerChanged() {
    guard !forced, switchedOn || machine.wantsOpenChecks else { return }
    note("window server changed")
    pendingChecks.forEach { $0.cancel() }
    pendingChecks = MissionControlOverlayMachine.confirmDelays.map { delay in
      let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.check() } }
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
      return item
    }
  }

  private func check() {
    guard !forced else { return }
    let windows = switchedOn ? eligibleWindows(onActiveSpace: true) : []
    guard !windows.isEmpty else {
      note(switchedOn ? "check: no windows" : "check: switched off")
      apply(machine.reset())
      updateOpenChecks()
      return
    }
    let grouping = MissionControlGrouping.read()
    // Grouping on and nothing showing: nothing to do, not even the window list.
    if grouping, !machine.wantsOpenChecks { return }
    checkCount += 1
    let list = (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? [])
      .compactMap(WindowServerWindow.init(info:))
    let state = MissionControlDetector.state(of: list, screens: MissionControlDetector.screenFrames(NSScreen.screens.map(\.frame)))
    var sizes: [Int: CGSize] = [:]
    var growing = false
    for window in windows {
      guard let entry = list.first(where: { $0.number == window.windowNumber }) else { continue }
      sizes[window.windowNumber] = entry.bounds.size
      if MissionControlCloseDetector.isGrowing(previous: lastSizes[window.windowNumber], current: entry.bounds.size) { growing = true }
    }
    let now = CACurrentMediaTime()
    let settled = MissionControlCloseDetector.isSettled(previous: lastSizes, current: sizes, interval: now - lastSizesAt)
    lastSizes = sizes
    lastSizesAt = now
    note("check \(state) grouping=\(grouping) growing=\(growing) settled=\(settled) shown=\(machine.isShown) closing=\(machine.isClosing) sizes=\(sizes.values.map { "\(Int($0.width))x\(Int($0.height))" })")
    if growing, machine.isShown { apply(machine.ended(at: now)) }
    apply(machine.observed(state, groupingOn: grouping, at: now, settled: settled))
    updateOpenChecks()
  }

  /// The switch in Settings flipped (`AppState.preferenceDidChange`). Off: an overlay up goes, and the checks stop.
  func settingChanged() {
    guard !forced, !switchedOn else { return }
    note("switched off")
    pendingChecks.forEach { $0.cancel() }
    pendingChecks = []
    apply(machine.reset())
    updateOpenChecks()
  }

  private func updateOpenChecks() {
    if machine.wantsOpenChecks {
      guard openTimer == nil else { return }
      let timer = Timer(timeInterval: MissionControlOverlayMachine.openCheckInterval, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.check() }
      }
      RunLoop.main.add(timer, forMode: .common)
      openTimer = timer
    } else {
      openTimer?.invalidate()
      openTimer = nil
      lastSizes = [:]
    }
  }

  private func apply(_ change: MissionControlOverlayMachine.Change) {
    if change != .none { note("\(change)") }
    switch change {
    case .show: show()
    case .hide: hide()
    case .none: break
    }
  }

  /// Browser windows and mini-windows Mission Control shows: visible, not minimized, not full screen (a full-screen window
  /// is a Space of its own, in the Spaces bar), on the current Spaces (forced: any Space, for background test runs).
  private func eligibleWindows(onActiveSpace: Bool) -> [NSWindow] {
    NSApp.windows.filter { window in
      (window is MainWindow || window is MiniWindow) && window.isVisible && !window.isMiniaturized
        && !window.styleMask.contains(.fullScreen) && (!onActiveSpace || window.isOnActiveSpace) && info?(window) != nil
    }
  }

  // MARK: Showing

  private func show() {
    let windows = eligibleWindows(onActiveSpace: !forced)
    for window in windows {
      // On the window's frame view, over the content view.
      guard let info = info?(window), let contentView = window.contentView, let frameView = contentView.superview else { continue }
      let lines = MissionControlOverlayLines.lines(windowCount: windows.count, workspaceTitle: info.workspace?.displayTitle)
      if let existing = overlays[ObjectIdentifier(window)] {
        existing.update(info: info, lines: lines)
        existing.fadeIn()
        continue
      }
      let view = MissionControlOverlayView(info: info, lines: lines, cornerRadius: WindowCorners.radius(of: window))
      view.frame = contentView.frame
      view.autoresizingMask = [.width, .height]
      frameView.addSubview(view, positioned: .above, relativeTo: nil)
      overlays[ObjectIdentifier(window)] = view
      view.fadeIn()
    }
  }

  private func hide() {
    for view in overlays.values { view.fadeOutAndRemove(animated: true) }
    overlays.removeAll()
  }

  private func removeOverlay(from window: NSWindow, animated: Bool) {
    guard let view = overlays.removeValue(forKey: ObjectIdentifier(window)) else { return }
    view.fadeOutAndRemove(animated: animated)
  }

  // MARK: SkyLight

  private typealias NotifyProc = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
  private typealias RegisterNotifyProc = @convention(c) (NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32

  private static func registerSkyLight() -> Bool {
    guard let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
          let symbol = dlsym(sky, "SLSRegisterNotifyProc") else { return false }
    let register = unsafeBitCast(symbol, to: RegisterNotifyProc.self)
    let proc: NotifyProc = { _, _, _, _ in
      DispatchQueue.main.async { MainActor.assumeIsolated { MissionControlOverlays.shared.windowServerChanged() } }
    }
    return register(proc, skyLightNotification, nil) == 0
  }
}

extension AppServices {
  /// `MissionControlOverlays.info`: a browser window's (not on the sign-in card) or a mini-window's.
  func missionControlOverlayInfo(for window: NSWindow) -> MissionControlOverlayInfo? {
    if window is MainWindow {
      guard let app = windows.open.first(where: { $0.window === window }), windows.controller(of: app)?.showsSignInCard != true else { return nil }
      return MissionControlOverlayInfo(palette: app.palette, workspace: app.currentWorkspace,
                                       setBlur: { [weak app] on in app?.missionControlBlur = on })
    }
    if window is MiniWindow, let controller = miniWindows.controller(for: window) {
      return MissionControlOverlayInfo(palette: controller.app.palette, workspace: controller.tab?.workspace,
                                       setBlur: { [weak controller] on in controller?.state.missionControlBlur = on })
    }
    return nil
  }
}

/// The overlay over a window's content while Mission Control shows (the shared `MissionControlOverlays` puts it on the
/// window's frame view, over the content view). Never hit by the pointer, never first responder, so the window's focus
/// and pages stay as they are (nothing is resized or reloaded under it).
///
/// What it draws: a faint wash of the window's frame color over the whole window, and in the middle a see-through card
/// in that color with Dew's icon (the one picked for the Dock), "Dew is here", and with more than one Dew window
/// shown, the window's workspace (its icon and title); sized for a thumbnail (`MissionControlOverlayMetrics`), in the
/// window's light or dark.
@MainActor
final class MissionControlOverlayView: NSView {
  private var info: MissionControlOverlayInfo
  private var fadingOut = false
  /// The window's blur goes on and off with this view (`MissionControlOverlayInfo.setBlur`).
  private let setBlur: (Bool) -> Void
  /// What it says now (E2E).
  private(set) var lines = MissionControlOverlayLines(workspaceTitle: nil)
  /// The lines drawn cut short with "…" ("title", "workspace"), by AppKit's own test: a cell whose text doesn't fit its
  /// frame has an expansion frame (E2E).
  var cutLines: [String] {
    layoutSubtreeIfNeeded()
    return [("title", title), ("workspace", workspaceTitle)].compactMap { name, label in
      guard !label.isHidden, let cell = label.cell else { return nil }
      return cell.expansionFrame(withFrame: label.bounds, in: label).isEmpty ? nil : name
    }
  }

  /// What `layout` draws, read outside it: the palette's colors and scheme, the workspace's icon.
  private struct Look: Equatable {
    var background: NSColor
    var dark: Bool
    var icon: WorkspaceIcon?
    /// Dew's own workspaces' tile glyph, drawn in the icon's place (`SpecialWorkspaceGlyph`).
    var glyph: SpecialWorkspaceGlyph?
    var loaded: NSImage?
  }
  private var look: Look
  private var observation: StateObservation?

  private let wash = CALayer()
  private let cardShadow = CAShapeLayer()
  private let card = CALayer()
  private let cardEdge = CAShapeLayer()
  private let appIcon = CALayer()
  private let title = Label(labelWithString: MissionControlOverlayLines.title)
  private let workspaceIcon = CALayer()
  private let workspaceTitle = Label(labelWithString: "")
  /// The Dock icon as last drawn, by its side in pixels.
  private var appIconDrawn: (pixels: Int, image: CGImage)?

  init(info: MissionControlOverlayInfo, lines: MissionControlOverlayLines, cornerRadius: CGFloat) {
    self.info = info
    self.lines = lines
    setBlur = info.setBlur
    look = Self.look(info)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = cornerRadius
    layer?.cornerCurve = WindowCorners.layerCurve
    layer?.masksToBounds = true
    // `alphaValue = 0` until `fadeIn` (the layer's opacity, faded in Core Animation).
    layer?.opacity = 0
    for l in [wash, cardShadow, card, cardEdge, appIcon, workspaceIcon] as [CALayer] {
      l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull(), "shadowPath": NSNull(),
                   "fillColor": NSNull(), "strokeColor": NSNull(), "backgroundColor": NSNull(), "hidden": NSNull()]
      layer?.addSublayer(l)
    }
    // The wash and the card under the labels' layers.
    for l in [wash, cardShadow, card, cardEdge] as [CALayer] { l.zPosition = -1 }
    cardShadow.fillColor = nil
    cardShadow.shadowColor = NSColor.black.cgColor
    cardShadow.shadowOpacity = 0.2
    cardEdge.fillColor = nil
    cardEdge.lineWidth = 1
    appIcon.contentsGravity = .resizeAspect
    appIcon.minificationFilter = .trilinear   // `.interpolation(.high)`
    for text in [title, workspaceTitle] {
      text.lineBreakMode = .byTruncatingTail
      text.maximumNumberOfLines = 1
      text.cell?.usesSingleLineMode = true
      text.setAccessibilityElement(false)
      addSubview(text)
    }
    // Left-aligned, like the workspace line: `layout` centers the title's frame on the card itself. A centered cell lays
    // its text out 2 pt further in on each side than a left-aligned one (macOS 26 and 27), so in a frame of the text's
    // width + 4 it drew "Dew is he…".
    setAccessibilityElement(false)
    setAccessibilityHidden(true)
    observe()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func update(info: MissionControlOverlayInfo, lines: MissionControlOverlayLines) {
    self.info = info
    self.lines = lines
    observe()
    needsLayout = true
  }

  /// The palette and the workspace's icon followed while it shows (the window's light and dark change under it).
  private func observe() {
    look = Self.look(info)
    applyAppearance()
    observation = StateObservation(value: { [weak self] in self.map { Self.look($0.info) } }, changed: { [weak self] _ in
      guard let self else { return }
      self.look = Self.look(self.info)
      self.applyAppearance()
      self.needsLayout = true
    })
  }

  private static func look(_ info: MissionControlOverlayInfo) -> Look {
    let icon = info.workspace?.workspaceIcon
    return Look(background: info.palette.background, dark: info.palette.resolvedColorScheme == .dark, icon: icon,
                glyph: info.workspace.flatMap { SpecialWorkspaceGlyph.glyph(for: $0) }, loaded: icon.flatMap(WorkspaceIconImage.loadedImage))
  }

  /// `.environment(\.colorScheme, info.palette.resolvedColorScheme)`.
  private func applyAppearance() {
    let named: NSAppearance.Name = look.dark ? .darkAqua : .aqua
    if appearance?.name != named { appearance = NSAppearance(named: named) }
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override var acceptsFirstResponder: Bool { false }

  // MARK: Layout

  override func layout() {
    super.layout()
    let look = self.look
    let appearance = NSAppearance(named: look.dark ? .darkAqua : .aqua) ?? effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let m = MissionControlOverlayMetrics(windowSize: bounds.size)
    let primary = NSColor.labelColor
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    wash.frame = bounds
    wash.backgroundColor = look.background.withAlphaComponent(MissionControlOverlayMetrics.washOpacity).cgColor(in: appearance)

    // The column: the icon, the title, the workspace (if any), `spacing` apart, centered.
    let maxText = max(0, bounds.width - 2 * m.spacing - 2 * m.cardPaddingH)
    let titleText = MissionControlOverlayLines.title
    let titleFont = Self.fitted(titleText, size: m.titleSize, weight: .semibold, width: maxText)
    let titleSize = Self.measure(titleText, font: titleFont)
    let titleWidth = min(maxText, titleSize.width)
    // text-size: sized from the window itself (its Mission Control thumbnail shrinks it), as artwork
    let titleHeight = Self.lineHeight(NSFont.systemFont(ofSize: m.titleSize, weight: .semibold))
    var row: (text: String, iconSide: CGFloat, gap: CGFloat, textWidth: CGFloat, height: CGFloat, font: NSFont)?
    if let text = lines.workspaceTitle, info.workspace != nil {
      // text-size: sized from the window itself (its Mission Control thumbnail shrinks it), as artwork
      let font = NSFont.systemFont(ofSize: m.workspaceSize, weight: .medium)
      let gap = m.workspaceSize * 0.3
      let textWidth = min(max(0, maxText - m.workspaceSize - gap), Self.measure(text, font: font).width)
      row = (text, m.workspaceSize, gap, textWidth, max(m.workspaceSize, Self.lineHeight(font)), font)
    }
    let rowWidth = row.map { $0.iconSide + $0.gap + $0.textWidth } ?? 0
    let columnWidth = max(m.iconSide, titleWidth, rowWidth)
    let columnHeight = m.iconSide + m.spacing + titleHeight + (row.map { m.spacing + $0.height } ?? 0)
    let cardSize = CGSize(width: columnWidth + 2 * m.cardPaddingH, height: columnHeight + 2 * m.cardPaddingV)
    let cardFrame = CGRect(x: ((bounds.width - cardSize.width) / 2).rounded(), y: ((bounds.height - cardSize.height) / 2).rounded(),
                           width: cardSize.width, height: cardSize.height)

    // The card: the frame color at 72 %, a primary 10 % line inside its edge, a soft shadow.
    let shape = Shapes.continuous(cardFrame, radius: m.cardRadius)
    cardShadow.frame = bounds
    cardShadow.shadowPath = shape
    cardShadow.shadowRadius = m.iconSide * 0.12
    cardShadow.shadowOffset = Shadow.offset(down: m.iconSide * 0.03, for: cardShadow)
    // Its fill: the layer's own background in Core Animation's continuous corner (Shapes.fill).
    Shapes.fill(card, cardFrame, radius: m.cardRadius)
    card.backgroundColor = look.background.withAlphaComponent(MissionControlOverlayMetrics.cardOpacity).cgColor(in: appearance)
    cardEdge.frame = bounds
    cardEdge.path = Shapes.continuous(cardFrame.insetBy(dx: 0.5, dy: 0.5), radius: max(0, m.cardRadius - 0.5))
    cardEdge.strokeColor = primary.withAlphaComponent(0.1).cgColor(in: appearance)

    var y = cardFrame.minY + m.cardPaddingV
    let midX = cardFrame.midX
    appIcon.frame = CGRect(x: midX - m.iconSide / 2, y: y, width: m.iconSide, height: m.iconSide)
    let pixels = Int((m.iconSide * scale).rounded())
    if appIconDrawn?.pixels != pixels {
      var rect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
      if let image = NSApp.applicationIconImage?.cgImage(forProposedRect: &rect, context: nil, hints: [.interpolation: NSImageInterpolation.high.rawValue]) {
        appIconDrawn = (pixels, image)
      }
    }
    appIcon.contents = appIconDrawn?.image
    y += m.iconSide + m.spacing

    title.font = titleFont
    title.textColor = primary
    let titleFrameHeight = ceil(Self.lineHeight(titleFont))
    // A label's text sits 2 pt in from its frame on each side.
    title.frame = CGRect(x: (midX - titleWidth / 2).rounded() - 2, y: (y + (titleHeight - titleFrameHeight) / 2).rounded(),
                         width: ceil(titleWidth) + 4, height: titleFrameHeight)
    y += titleHeight

    workspaceIcon.isHidden = row == nil
    workspaceTitle.isHidden = row == nil
    workspaceTitle.stringValue = row?.text ?? ""
    if let row, let icon = look.icon {
      y += m.spacing
      let x = (midX - rowWidth / 2).rounded()
      let ink = primary.withAlphaComponent(0.8)
      let box = CGRect(x: x, y: y + (row.height - row.iconSide) / 2, width: row.iconSide, height: row.iconSide)
      if let drawn = WorkspaceIconImage.draw(icon, glyph: look.glyph, loaded: look.loaded, color: ink, fontSize: m.workspaceSize * 0.85, weight: .regular,
                                            box: row.iconSide, imageCornerRadius: m.workspaceSize * 0.2, maxGlyphWidth: nil,
                                            appearance: appearance, scale: scale) {
        drawn.apply(to: workspaceIcon)
        workspaceIcon.contentsScale = scale
        workspaceIcon.frame = drawn.frame.offsetBy(dx: box.minX, dy: box.minY)
      } else {
        workspaceIcon.contents = nil
      }
      workspaceTitle.font = row.font
      workspaceTitle.textColor = ink
      let textHeight = ceil(Self.lineHeight(row.font))
      workspaceTitle.frame = CGRect(x: box.maxX + row.gap - 2, y: (y + (row.height - textHeight) / 2).rounded(), width: ceil(row.textWidth) + 4,
                                    height: textHeight)
    }
  }

  /// A text line's height: ascender, descender and leading.
  private static func lineHeight(_ font: NSFont) -> CGFloat { font.ascender - font.descender + font.leading }

  private static func measure(_ text: String, font: NSFont) -> CGSize {
    let s = (text as NSString).size(withAttributes: [.font: font])
    return CGSize(width: ceil(s.width), height: ceil(s.height))
  }

  /// `.lineLimit(1).minimumScaleFactor(0.5)`: the font shrunk to fit `width`, to half its size at most.
  private static func fitted(_ text: String, size: CGFloat, weight: NSFont.Weight, width: CGFloat) -> NSFont {
    // text-size: sized from the window itself (its Mission Control thumbnail shrinks it), as artwork
    let font = NSFont.systemFont(ofSize: size, weight: weight)
    let natural = measure(text, font: font).width
    guard natural > width, natural > 0 else { return font }
    // text-size: sized from the window itself (its Mission Control thumbnail shrinks it), as artwork
    return NSFont.systemFont(ofSize: max(size * 0.5, (size * width / natural).rounded(.down)), weight: weight)
  }

  // MARK: Fading

  private static var animates: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

  func fadeIn() {
    fadingOut = false
    setBlur(true)
    fade(to: 1, duration: Motion.duration(0.15))  // at the app's length
  }

  func fadeOutAndRemove(animated: Bool) {
    fadingOut = true
    setBlur(false)
    guard animated, Self.animates else { removeFromSuperview(); return }
    fade(to: 0, duration: Motion.duration(0.12))
    DispatchQueue.main.asyncAfter(deadline: .now() + Motion.duration(0.12)) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.fadingOut else { return }
        self.removeFromSuperview()
      }
    }
  }

  /// The layer's opacity on NSAnimationContext's default curve.
  private func fade(to value: Float, duration: CFTimeInterval) {
    guard let layer else { return }
    let from = (layer.animation(forKey: "fade") != nil ? layer.presentation()?.opacity : nil) ?? layer.opacity
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.opacity = value
    if Self.animates, from != value {
      let animation = CABasicAnimation(keyPath: "opacity")
      animation.fromValue = from
      animation.toValue = value
      animation.duration = duration  // motion: the callers pass Motion.duration
      animation.timingFunction = CAMediaTimingFunction(name: .default)
      layer.add(animation, forKey: "fade")
    } else {
      layer.removeAnimation(forKey: "fade")
    }
    CATransaction.commit()
  }
}

/// The light blur over a window's content while Mission Control shows its overlay (`MissionControlBlurLayer`): Liquid
/// Glass at `MissionControlOverlayMetrics.blurStrength` over the pages, fading in and out over 0.15 s. Part of the
/// window's own views, so the thumbnail shows it. Takes no clicks. The glass is made as it comes on and goes once it has
/// faded out: nothing at rest.
@MainActor
final class MissionControlBlur: NSView {
  private let read: @MainActor () -> Bool
  /// Kept over its siblings each time it comes on (the mini-window's: over everything in it).
  private let staysOnTop: Bool
  private var glass: NSView?
  private var observation: StateObservation?
  private var on = false
  private var generation = 0

  init(staysOnTop: Bool = false, shown: @escaping @MainActor () -> Bool) {
    read = shown
    self.staysOnTop = staysOnTop
    super.init(frame: .zero)
    wantsLayer = true
    autoresizingMask = [.width, .height]
    setAccessibilityElement(false)
    observation = StateObservation(value: { [weak self] in self?.read() ?? false }, changed: { [weak self] _ in
      guard let self else { return }
      self.set(self.read(), animated: true)
    })
    set(read(), animated: false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    glass?.frame = bounds
  }

  private func set(_ shown: Bool, animated: Bool) {
    guard shown != on else { return }
    on = shown
    generation += 1
    let motion = animated ? AnimationPolicy.app(.easeInOut(duration: 0.15)) : nil
    if shown {
      if staysOnTop, let superview, superview.subviews.last !== self { superview.addSubview(self, positioned: .above, relativeTo: nil) }
      let view: NSView = glass ?? {
        let view = GlassView()
        view.wantsLayer = true
        view.layer?.opacity = 0
        addSubview(view)
        glass = view
        return view
      }()
      view.frame = bounds
      if let layer = view.layer {
        LayerMotion.set(layer, "opacity", to: MissionControlOverlayMetrics.blurStrength, animation: motion)
      }
    } else if let view = glass, let layer = view.layer {
      LayerMotion.set(layer, "opacity", to: 0, animation: motion)
      let generation = self.generation
      DispatchQueue.main.asyncAfter(deadline: .now() + (motion?.duration ?? 0)) { [weak self] in
        MainActor.assumeIsolated { self?.dropGlass(after: generation) }
      }
    }
  }

  /// The glass goes once it has faded out, unless it came on again since.
  private func dropGlass(after generation: Int) {
    guard self.generation == generation, !on else { return }
    glass?.removeFromSuperview()
    glass = nil
  }
}
