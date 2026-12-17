import AppKit
import DewCore

// Dev servers Dew runs (LocalProjects/DevServerViews.swift, in AppKit): Start's agreement, the card's controls, and the
// log drawer over the bottom of the page.

/// The card's and the agreement's buttons (`DevServerButton`): `StandardButtonStyle`, the accent (85 % hovered) with white
/// words when prominent, else the primary at 6 % (11 % hovered); 7 pt corners, 12.5 pt medium, 10 pt across, 6 pt down.
@MainActor
final class DevServerButton: StandardButton {
  private let words = Label(labelWithString: "")
  private let prominent: Bool
  private let app: AppState

  init(app: AppState, title: String, id: String, prominent: Bool = false, action: @escaping () -> Void) {
    self.app = app
    self.prominent = prominent
    super.init(frame: .zero)
    radius = 7
    words.stringValue = title
    DewType.track(words, 12.5, weight: .medium)
    words.lineBreakMode = .byTruncatingTail
    content.addSubview(words)
    self.action = action
    setAccessibilityLabel(title)
    setAccessibilityIdentifier(id)
    ViewAnchors.tag(self, id)
    applyColors()
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func applyColors() {
    let accent = app.palette.accent
    color = prominent ? accent : NSColor.labelColor.opacity(0.06)
    hoveredColor = prominent ? accent.withAlphaComponent(0.85) : NSColor.labelColor.opacity(0.11)
    words.textColor = prominent ? .white : .labelColor
  }

  override var fittingSize: NSSize {
    let text = words.intrinsicContentSize
    return NSSize(width: ceil(text.width) - 2 * TitlePill.textInset + 20, height: ceil(text.height) + 12)
  }

  override func layout() {
    super.layout()
    content.frame = bounds
    let text = words.intrinsicContentSize
    words.frame = CGRect(x: 10 - TitlePill.textInset, y: (bounds.height - ceil(text.height)) / 2,
                         width: max(0, bounds.width - 20 + 2 * TitlePill.textInset), height: ceil(text.height))
  }
}

/// A rounded panel, the primary at 4 %, 9 pt corners, 10 pt in (`DevServerAgreement`'s and `DevServerControls`'
/// background), laid out top-down.
@MainActor
class DevServerPanel: NSView {
  let app: AppState
  /// The panel's height at its width, from its last layout.
  private(set) var height: CGFloat = 0
  private var placed: [(NSView, CGFloat)] = []

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 9
    layer?.cornerCurve = .continuous
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }

  /// `view` under the last one, `gap` above it.
  func stack(_ view: NSView, gap: CGFloat = 8) {
    addSubview(view)
    placed.append((view, gap))
  }

  /// Lays the stack out at `width` and returns its height.
  @discardableResult
  func fit(width: CGFloat) -> CGFloat {
    var y: CGFloat = 10
    let inner = width - 20
    for (index, (view, gap)) in placed.enumerated() {
      if index > 0 { y += gap }
      let h: CGFloat
      if let label = view as? NSTextField {
        h = ceil(label.sizeThatFits(NSSize(width: inner, height: .greatestFiniteMagnitude)).height)
      } else if let block = view as? CodeBlock {
        h = block.height(width: inner)
      } else {
        h = view.fittingSize.height
      }
      view.frame = CGRect(x: 10, y: y, width: inner, height: h)
      y += h
    }
    height = y + 10
    frame.size = CGSize(width: width, height: height)
    return height
  }

  override func layout() {
    super.layout()
    layer?.backgroundColor = NSColor.labelColor.opacity(0.04).cgColor(in: effectiveAppearance)
  }

  func words(_ string: String, size: CGFloat = 12, weight: NSFont.Weight = .regular, color: NSColor = .secondaryLabelColor) -> WrapLabel {
    let label = WrapLabel(wrappingLabelWithString: string)
    DewType.track(label, size, weight: weight)
    label.textColor = color
    return label
  }
}

/// Buttons side by side, 6 pt apart.
@MainActor
final class ButtonsRow: NSView {
  init(_ buttons: [NSView]) {
    super.init(frame: .zero)
    buttons.forEach { addSubview($0) }
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }
  override var fittingSize: NSSize {
    let sizes = subviews.map(\.fittingSize)
    return NSSize(width: sizes.reduce(0) { $0 + ceil($1.width) } + CGFloat(max(0, sizes.count - 1)) * 6, height: sizes.map { ceil($0.height) }.max() ?? 0)
  }
  override func layout() {
    super.layout()
    var x: CGFloat = 0
    for view in subviews {
      let size = view.fittingSize
      view.frame = CGRect(x: x, y: 0, width: ceil(size.width), height: ceil(size.height))
      x += ceil(size.width) + 6
    }
  }
}

/// A command shown in full (`code`): 12 pt monospaced, selectable, at most 6 lines, the primary at 6 %, 6 pt corners,
/// 8 pt across and 5 pt down.
@MainActor
final class CodeBlock: NSView {
  private let label = WrapLabel(wrappingLabelWithString: "")
  /// Long code scrolls (`DevServerLook.codeScrolls`), never cut: it's what the person agrees to run.
  private let scrolls: Bool
  private let scroll = NSScrollView()
  private let document = FlippedView()
  init(_ text: String, id: String? = nil) {
    scrolls = DevServerLook.codeScrolls(text)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 6
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true
    label.stringValue = text
    DewType.track(label, 12, design: .monospaced)
    label.textColor = .labelColor
    label.isSelectable = true
    document.addSubview(label)
    scroll.documentView = document
    scroll.drawsBackground = false
    scroll.contentView.drawsBackground = false
    scroll.hasVerticalScroller = scrolls
    scroll.autohidesScrollers = false
    addSubview(scroll)
    if let id {
      setAccessibilityElement(true)
      setAccessibilityLabel(text)
      setAccessibilityIdentifier(id)
      ViewAnchors.tag(self, id)
    }
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }
  /// All of its words at `width` (they wrap inside 8 pt each side, 5 pt above and below).
  private func wordsHeight(width: CGFloat) -> CGFloat {
    ceil(label.sizeThatFits(NSSize(width: max(0, width - 16), height: .greatestFiniteMagnitude)).height) + 10
  }
  /// Its height at `width`: all of it, or the scrolling block's.
  func height(width: CGFloat) -> CGFloat { scrolls ? DevServerLook.codeScrollHeight : wordsHeight(width: width) }
  override func layout() {
    super.layout()
    layer?.backgroundColor = NSColor.labelColor.opacity(0.06).cgColor(in: effectiveAppearance)
    scroll.frame = bounds
    let h = wordsHeight(width: bounds.width)
    document.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(h, bounds.height))
    label.frame = CGRect(x: 8, y: 5, width: max(0, bounds.width - 16), height: max(0, h - 10))
  }
}

/// "Dew will run `npm run dev`, which runs `vite --host`, in ~/code/storefront" (`DevServerAgreement`), before a Start of
/// something not agreed to yet: its hooks and the project's run settings too, and what served the page last when that
/// was something else.
@MainActor
final class DevServerAgreement: DevServerPanel {
  init(app: AppState, plan: DevServerPlan, keeps: Bool, run: @escaping () -> Void, cancel: @escaping () -> Void) {
    super.init(app: app)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("devServer.agreement")
    ViewAnchors.tag(self, "devServer.agreement")
    if let last = plan.lastServedBy {
      let warning = words("⚠︎ This page was last served by \(last).", weight: .medium, color: .systemOrange)
      warning.setAccessibilityIdentifier("devServer.agreement.lastServedBy")
      ViewAnchors.tag(warning, "devServer.agreement.lastServedBy")
      stack(warning)
    }
    stack(words("Dew will run"))
    stack(CodeBlock(plan.command, id: "devServer.agreement.command"))
    if !plan.script.isEmpty, plan.script != plan.command {
      stack(words("which runs"))
      stack(CodeBlock(plan.script, id: "devServer.agreement.script"))
    }
    for hook in plan.hooks {
      stack(words(hook.hasPrefix("pre") ? "first:" : "then:"))
      stack(CodeBlock(hook, id: "devServer.agreement.hook"))
    }
    if !plan.settings.isEmpty {
      stack(words("with the project's settings:"))
      stack(CodeBlock(plan.settings.joined(separator: "\n"), id: "devServer.agreement.settings"))
    }
    stack(words("in \(ProjectReader.shortPath(plan.folder)). This runs the project's own code. "
                + (keeps ? "It keeps running when Dew quits." : "It stops when Dew quits.")))
    stack(ButtonsRow([DevServerButton(app: app, title: "Run", id: "devServer.agreement.run", prominent: true, action: run),
                          DevServerButton(app: app, title: "Cancel", id: "devServer.agreement.cancel", action: cancel)]))
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}

/// The card's row for a server Dew runs (`DevServerControls`): its state, its command, and Show log, Restart and Stop (or
/// Start again once it ended).
@MainActor
final class DevServerControls: DevServerPanel {
  init(app: AppState, run: DevServers.Run, tab: BrowserTab, starting: Bool, close: @escaping () -> Void) {
    super.init(app: app)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("devServer.controls")
    let status = StatusLine(phase: run.phase, words: DevServerLook.status(run, starting: starting), command: run.command)
    stack(status)
    let servers = app.localProjects.servers
    var buttons: [NSView] = [DevServerButton(app: app, title: "Show log", id: "devServer.showLog") {
      servers.drawers.insert(tab.id)
      close()
    }]
    let folder = run.folder
    if run.isRunning {
      let restart = DevServerButton(app: app, title: "Restart", id: "devServer.restart") { app.localProjects.restart(folder, toasts: app.toasts) }
      let stop = DevServerButton(app: app, title: "Stop", id: "devServer.stop") { Task { await servers.stop(folder) } }
      if run.phase == .stopping {
        for button in [restart, stop] { button.isEnabled = false; button.alphaValue = 0.5 }
      }
      buttons += [restart, stop]
    } else {
      buttons.append(DevServerButton(app: app, title: "Start again", id: "devServer.startAgain", prominent: true) {
        app.localProjects.restart(folder, toasts: app.toasts)
      })
    }
    stack(ButtonsRow(buttons))
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}

/// A server's dot (7 pt), its state (12 pt medium) and its command (11.5 pt monospaced, secondary, cut in the middle).
@MainActor
final class StatusLine: NSView {
  private let dot = CALayer()
  private let phase: DevServers.Phase
  private let state = Label(labelWithString: "")
  private let command = Label(labelWithString: "")
  init(phase: DevServers.Phase, words: String, command text: String, size: CGFloat = 12, commandColor: NSColor = .secondaryLabelColor) {
    self.phase = phase
    super.init(frame: .zero)
    wantsLayer = true
    dot.cornerRadius = 3.5
    layer?.addSublayer(dot)
    state.stringValue = words
    DewType.track(state, size, weight: .medium)
    state.setAccessibilityIdentifier("devServer.status")
    command.stringValue = text
    DewType.track(command, 11.5, design: .monospaced)
    command.textColor = commandColor
    command.lineBreakMode = .byTruncatingMiddle
    addSubview(state)
    addSubview(command)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { NSSize(width: 300, height: 18) }
  override func layout() {
    super.layout()
    dot.backgroundColor = DevServerLook.color(phase).cgColor(in: effectiveAppearance)
    dot.frame = CGRect(x: 0, y: (bounds.height - 7) / 2, width: 7, height: 7)
    let s = state.intrinsicContentSize
    state.frame = CGRect(x: 14 - TitlePill.textInset, y: (bounds.height - ceil(s.height)) / 2, width: ceil(s.width), height: ceil(s.height))
    let x = state.frame.maxX + 7 - TitlePill.textInset
    let c = command.intrinsicContentSize
    command.frame = CGRect(x: x - TitlePill.textInset, y: (bounds.height - ceil(c.height)) / 2,
                           width: max(0, bounds.width - x + TitlePill.textInset), height: ceil(c.height))
  }
}

// MARK: - The log drawer

/// The log drawer's place over a page card (PaneContent's `.overlay(alignment: .bottom)`): sized to the card, it follows
/// the card's page and shows the drawer of the server Dew runs for that page's project while the page's drawer is open.
/// Only the drawer takes the pointer.
@MainActor
final class DevServerDrawerLayer: NSView {
  private let app: AppState
  private(set) weak var tab: BrowserTab?
  private var observation: StateObservation?
  private var drawer: DevServerDrawer?

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    isHidden = true
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let drawer, !isHidden else { return nil }
    return drawer.frame.contains(convert(point, from: superview)) ? super.hitTest(point) : nil
  }

  private struct Shown: Equatable {
    var runID: UUID?
    var phase: DevServers.Phase?
    var starting = false
  }

  /// Follows `tab`'s drawer (`DevServerDrawerOverlay`): shown while it's open and Dew runs its project's server.
  func follow(_ tab: BrowserTab?) {
    self.tab = tab
    observation?.cancel()
    observation = StateObservation(value: { [weak self] in self?.read() }, changed: { [weak self] animation in self?.apply(animation) })
    apply(nil)
  }

  private func read() -> Shown {
    guard let tab, tab.liveState.miniWindowID == nil, app.localProjects.servers.drawers.contains(tab.id),
          let run = app.localProjects.serverRun(for: tab.url) else { return Shown() }
    var starting = tab.liveState.loadError != nil
    if case .notRunning? = app.localProjects.state(for: tab.url)?.state { starting = true }
    return Shown(runID: run.id, phase: run.phase, starting: starting)
  }

  /// `animation`: the change's own curve, already at the app's length (design rule M1: the factor applies once).
  private func apply(_ animation: Animation?) {
    let shown = read()
    guard let tab, shown.runID != nil, let run = app.localProjects.serverRun(for: tab.url) else {
      if let drawer {
        // Out on `.move(edge: .bottom).combined(with: .opacity)`.
        self.drawer = nil
        let motion = AnimationPolicy.app.enabled ? animation ?? AnimationPolicy.app(.fastSnap) : nil
        LayerMotion.set(drawer, frame: drawer.frame.offsetBy(dx: 0, dy: drawer.frame.height), animation: motion)
        if let layer = drawer.layer { LayerMotion.set(layer, "opacity", to: 0, animation: motion) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { drawer.removeFromSuperview() }
      }
      isHidden = drawer == nil
      return
    }
    isHidden = false
    if let drawer, drawer.runID == run.id {
      drawer.update(run: run, starting: shown.starting)
      return
    }
    drawer?.removeFromSuperview()
    let made = DevServerDrawer(app: app, tab: tab, run: run, starting: shown.starting)
    addSubview(made)
    drawer = made
    let target = drawerFrame()
    LayerMotion.set(made, frame: target.offsetBy(dx: 0, dy: target.height), animation: nil)
    made.layer?.opacity = 0
    let motion = AnimationPolicy.app.enabled ? animation ?? AnimationPolicy.app(.fastSnap) : nil
    LayerMotion.set(made, frame: target, animation: motion)
    if let layer = made.layer { LayerMotion.set(layer, "opacity", to: 1, animation: motion) }
  }

  private func drawerFrame() -> CGRect {
    CGRect(x: 10, y: bounds.height - DevServerLook.height, width: max(0, bounds.width - 20), height: DevServerLook.height)
  }

  override func layout() {
    super.layout()
    if let drawer { drawer.frame = drawerFrame() }
  }
}

/// The log drawer (`DevServerLogDrawer`): 260 pt over the bottom of the page, dark whatever the theme, its top corners
/// 10 pt, a shadow upward; a 34 pt header (the state's dot, the project's name, its state, the command, then Copy log,
/// Restart and Stop or Start again, and close, which leaves the server running) over the output: 11.5 pt monospaced,
/// its colors kept, file:line references linked into the editor, kept at its end while it's scrolled there.
@MainActor
final class DevServerDrawer: NSView {
  private let app: AppState
  private let tab: BrowserTab
  let runID: UUID
  private var run: DevServers.Run
  private let dot = CALayer()
  private let name = Label(labelWithString: "")
  private let state = Label(labelWithString: "")
  private let command = Label(labelWithString: "")
  private var icons: [DrawerIcon] = []
  /// What `icons` were made for: Restart and Stop while it runs, Start again once it doesn't.
  private var iconsRunning: Bool?
  private let divider = CALayer()
  private var lines: DevServerLines!

  init(app: AppState, tab: BrowserTab, run: DevServers.Run, starting: Bool) {
    self.app = app
    self.tab = tab
    self.run = run
    runID = run.id
    super.init(frame: .zero)
    wantsLayer = true
    appearance = NSAppearance(named: .darkAqua)
    layer?.backgroundColor = DevServerLook.ground.cgColor
    layer?.cornerRadius = 10
    layer?.cornerCurve = .continuous
    layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
    layer?.masksToBounds = false
    layer?.shadowColor = NSColor.black.cgColor
    layer?.shadowOpacity = 0.25
    layer?.shadowRadius = 12
    layer?.shadowOffset = CGSize(width: 0, height: 2)
    dot.cornerRadius = 3.5
    layer?.addSublayer(dot)
    DewType.track(name, 12, weight: .semibold)
    name.textColor = .labelColor
    DewType.track(state, 11.5)
    state.textColor = .secondaryLabelColor
    state.setAccessibilityIdentifier("devServer.drawer.status")
    DewType.track(command, 11.5, design: .monospaced)
    command.textColor = .tertiaryLabelColor
    command.lineBreakMode = .byTruncatingMiddle
    for view in [name, state, command] { addSubview(view) }
    divider.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
    layer?.addSublayer(divider)
    let defaults = app.services.machineDefaults
    lines = DevServerLines(output: run.output, folder: run.folder, root: run.root) { url in
      guard let target = EditorLink.fromDrawerURL(url) else { return }
      ProjectApps.open(target.file, line: target.line, column: target.column, defaults: defaults)
    }
    addSubview(lines)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("devServer.drawer")
    ViewAnchors.tag(self, "devServer.drawer")
    update(run: run, starting: starting)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }

  /// The run's state changed: the header again (its dot, words and buttons).
  func update(run: DevServers.Run, starting: Bool) {
    self.run = run
    name.stringValue = run.name
    state.stringValue = DevServerLook.status(run, starting: starting)
    command.stringValue = run.command
    // Its buttons change only with running or not: made again only then, so a press isn't on a button that went
    // (a new output line or phase would replace it between the press and the release).
    needsLayout = true
    guard iconsRunning != run.isRunning else { return }
    iconsRunning = run.isRunning
    icons.forEach { $0.removeFromSuperview() }
    let servers = app.localProjects.servers
    let folder = run.folder
    let tabID = tab.id
    let app = self.app
    var made: [DrawerIcon] = [DrawerIcon(app: app, symbol: "doc.on.doc", label: "Copy log", id: "devServer.drawer.copy") { [weak self] in
      guard let self else { return }
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(self.run.output.log.plainText, forType: .string)
      app.toasts.post(Toast(title: "Copied the log", icon: "doc.on.doc", iconColorRole: .accent))
    }]
    if run.isRunning {
      made.append(DrawerIcon(app: app, symbol: "arrow.clockwise", label: "Restart", id: "devServer.drawer.restart") { app.localProjects.restart(folder, toasts: app.toasts) })
      made.append(DrawerIcon(app: app, symbol: "stop.fill", label: "Stop", id: "devServer.drawer.stop") { Task { await servers.stop(folder) } })
    } else {
      made.append(DrawerIcon(app: app, symbol: "play.fill", label: "Start again", id: "devServer.drawer.startAgain") { app.localProjects.restart(folder, toasts: app.toasts) })
    }
    let running = run.isRunning
    made.append(DrawerIcon(app: app, symbol: "xmark", label: running ? "Hide log" : "Close", id: "devServer.drawer.close") {
      servers.drawers.remove(tabID)
      if !running { Task { await servers.stop(folder) } }
    })
    icons = made
    icons.forEach { addSubview($0) }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    dot.backgroundColor = DevServerLook.color(run.phase).cgColor
    dot.frame = CGRect(x: 12, y: (34 - 7) / 2, width: 7, height: 7)
    var x: CGFloat = 12 + 7 + 8
    for label in [name, state] {
      let size = label.intrinsicContentSize
      label.frame = CGRect(x: x - TitlePill.textInset, y: (34 - ceil(size.height)) / 2, width: ceil(size.width), height: ceil(size.height))
      x = label.frame.maxX - TitlePill.textInset + 8
    }
    var right = bounds.width - 12
    for icon in icons.reversed() {
      right -= 24
      icon.frame = CGRect(x: right, y: (34 - 22) / 2, width: 24, height: 22)
    }
    let c = command.intrinsicContentSize
    command.frame = CGRect(x: x - TitlePill.textInset, y: (34 - ceil(c.height)) / 2,
                           width: max(0, right - 8 - x + 2 * TitlePill.textInset), height: ceil(c.height))
    divider.frame = CGRect(x: 0, y: 34, width: bounds.width, height: 1)
    lines.frame = CGRect(x: 0, y: 35, width: bounds.width, height: max(0, bounds.height - 35))
    layer?.shadowPath = CGPath(rect: bounds, transform: nil)
  }
}

/// One of the drawer's header buttons (`DrawerIcon`): a 11 pt semibold symbol in white at 80 %, 24×22 pt, white at 10 %
/// while hovered, 6 pt corners; its tooltip.
@MainActor
final class DrawerIcon: StandardButton {
  private var tip: ToolTip?
  init(app: AppState, symbol: String, label: String, id: String, action: @escaping () -> Void) {
    super.init(frame: .zero)
    color = .clear
    hoveredColor = NSColor.white.withAlphaComponent(0.1)
    radius = 6
    let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
    let image = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage())
    image.contentTintColor = NSColor(white: 0.8, alpha: 1)
    image.frame = CGRect(x: 0, y: 0, width: 24, height: 22)
    content.addSubview(image)
    self.action = action
    setAccessibilityLabel(label)
    setAccessibilityIdentifier(id)
    ViewAnchors.tag(self, id)
    tip = ToolTip(on: self, app: app) { [DewToolTip(label)] }
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override func layout() { super.layout(); content.frame = bounds }
  /// The whole icon takes the press (not its symbol), and a click while the window isn't key (Dew behind another app)
  /// works too.
  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The drawer's output (`DrawerLines`): its lines in 11.5 pt monospaced, 1 pt apart, 12 pt in and 8 pt above and below,
/// each wrapping and selectable on its own with its file:line references linked into the editor; kept at its end while
/// it's scrolled there. Rows are made only as they scroll into view, so a chatty server's tens of thousands of lines
/// cost only what's on screen: a line's height is one line's unless it's too long for the width, and new output is
/// taken once per run-loop turn (lines off the top removed, new ones inserted, an unfinished one again).
@MainActor
final class DevServerLines: NSView, NSTableViewDataSource, NSTableViewDelegate {
  private let output: DevServerOutput
  private let folder: URL
  private let root: URL?
  private let openLink: (URL) -> Void
  private let scroll = NSScrollView()
  private let table = NSTableView()
  private let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("line"))
  private var observation: StateObservation?
  private var refreshQueued = false
  /// The lines shown, by number: `first` + row (`DevServerLog.dropped` + index).
  private var first = 0
  private var lines: [String] = []
  /// Heights of lines too long for one line, by number, at `measuredWidth`.
  private var tall: [Int: CGFloat] = [:]
  private var measuredWidth: CGFloat = 0

  static var font: NSFont { DewType.font(11.5, design: .monospaced) }
  /// A line's height: the font's ascent, descent and leading, rounded up.
  private static var lineHeight: CGFloat { ceil(font.ascender - font.descender + font.leading) }
  private static var charWidth: CGFloat { ("M" as NSString).size(withAttributes: [.font: font]).width }
  private static let inset = NSSize(width: 12, height: 8)
  private static let cellID = NSUserInterfaceItemIdentifier("devServer.line")

  init(output: DevServerOutput, folder: URL, root: URL?, openLink: @escaping (URL) -> Void) {
    self.output = output
    self.folder = folder
    self.root = root
    self.openLink = openLink
    super.init(frame: .zero)
    column.resizingMask = .autoresizingMask
    table.addTableColumn(column)
    table.headerView = nil
    table.style = .plain
    table.backgroundColor = .clear
    table.intercellSpacing = NSSize(width: 0, height: 1)
    table.selectionHighlightStyle = .none
    table.allowsEmptySelection = true
    table.focusRingType = .none
    table.rowSizeStyle = .custom
    table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
    table.dataSource = self
    table.delegate = self
    table.setAccessibilityIdentifier("devServer.drawer.lines")
    scroll.documentView = table
    scroll.drawsBackground = false
    scroll.contentView.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsets(top: Self.inset.height, left: 0, bottom: Self.inset.height, right: 0)
    addSubview(scroll)
    observation = StateObservation(value: { output.log }, changed: { [weak self] _ in self?.queueRefresh() })
    refresh()
    // A Text size change: every line drawn and measured again at the new size.
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      self.tall = [:]
      self.measuredWidth = 0
      self.table.reloadData()
      self.needsLayout = true
    }
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let wasAtEnd = isAtEnd()
    scroll.frame = bounds
    column.width = scroll.contentSize.width
    // Measured again once a resize ends, not at each of its steps.
    if !inLiveResize { remeasure() }
    anchorToBottom()
    if wasAtEnd { scrollToEnd() }
  }

  private var textWidth: CGFloat { max(1, scroll.contentSize.width - 2 * Self.inset.width) }

  override func viewDidEndLiveResize() {
    super.viewDidEndLiveResize()
    needsLayout = true
  }

  /// The width lines are measured at: none until it has one (a line is one line high till then), then the long lines
  /// only, those that wrap at the old width or the new one.
  private func remeasure() {
    let width = scroll.contentSize.width > 2 * Self.inset.width ? textWidth : 0
    guard width != measuredWidth else { return }
    let narrowest = measuredWidth == 0 ? width : min(width, measuredWidth)
    measuredWidth = width
    tall = [:]
    guard width > 0 else { return }
    let long = IndexSet(lines.indices.filter { CGFloat(Self.columns(lines[$0])) * Self.charWidth > narrowest })
    if !long.isEmpty { table.noteHeightOfRows(withIndexesChanged: long) }
  }

  /// A line's width in columns, at least what's drawn: a tab counts 8, anything past ASCII 2 (CJK and emoji are two
  /// columns wide in a monospaced font), its color codes too.
  private static func columns(_ line: String) -> Int {
    var count = 0
    for scalar in line.unicodeScalars { count += scalar.value == 9 ? 8 : scalar.value < 0x80 ? 1 : 2 }
    return count
  }

  /// Output comes in bursts: taken once the turn's done.
  private func queueRefresh() {
    guard !refreshQueued else { return }
    refreshQueued = true
    DispatchQueue.main.async { [weak self] in self?.refresh() }
  }

  private func refresh() {
    refreshQueued = false
    let log = output.log
    let newFirst = log.dropped
    let shown = log.shownLines
    let atEnd = isAtEnd()
    let oldEnd = first + lines.count
    if newFirst < first || newFirst > oldEnd || newFirst + shown.count < oldEnd {
      // Not a continuation of what's shown (the first time, or a log that started again): all of it.
      first = newFirst
      lines = shown
      tall = [:]
      table.reloadData()
    } else {
      let gone = newFirst - first
      var changed = IndexSet()
      table.beginUpdates()
      if gone > 0 {
        table.removeRows(at: IndexSet(0..<gone), withAnimation: [])
        lines.removeFirst(gone)
        for number in first..<newFirst { tall[number] = nil }
      }
      first = newFirst
      // The last line kept may have been unfinished and grown.
      if let last = lines.indices.last, lines[last] != shown[last] {
        lines[last] = shown[last]
        tall[first + last] = nil
        changed.insert(last)
      }
      let added = lines.count..<shown.count
      if !added.isEmpty {
        lines.append(contentsOf: shown[added])
        table.insertRows(at: IndexSet(added), withAnimation: [])
      }
      table.endUpdates()
      if !changed.isEmpty {
        table.noteHeightOfRows(withIndexesChanged: changed)
        table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
      }
    }
    anchorToBottom()
    if atEnd { scrollToEnd() }
  }

  /// Fewer lines than fill it: they sit at its bottom.
  private func anchorToBottom() {
    table.tile()
    let top = max(Self.inset.height, scroll.frame.height - rowsHeight - Self.inset.height)
    guard abs(scroll.contentInsets.top - top) > 0.5 else { return }
    scroll.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: Self.inset.height, right: 0)
  }

  /// The rows' own height: a table is never shorter than its clip view, so its frame can't say.
  private var rowsHeight: CGFloat { table.numberOfRows > 0 ? table.rect(ofRow: table.numberOfRows - 1).maxY : 0 }

  /// Scrolled to its end (or all of it shows): new lines keep it there.
  private func isAtEnd() -> Bool {
    let clip = scroll.contentView
    return clip.bounds.maxY >= rowsHeight + scroll.contentInsets.bottom - 4
  }

  private func scrollToEnd() {
    table.tile()
    let clip = scroll.contentView
    let y = max(-scroll.contentInsets.top, rowsHeight + scroll.contentInsets.bottom - clip.bounds.height)
    clip.scroll(to: NSPoint(x: 0, y: y))
    scroll.reflectScrolledClipView(clip)
  }

  private func attributed(_ row: Int) -> NSAttributedString {
    DevServerLook.attributed(lines[row], number: first + row, output: output, folder: folder, root: root, font: Self.font)
  }

  // MARK: The table

  func numberOfRows(in tableView: NSTableView) -> Int { lines.count }

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    guard lines.indices.contains(row), measuredWidth > 0 else { return Self.lineHeight }
    // Its raw text (color codes and all) fits on one line: so does what's drawn.
    if CGFloat(Self.columns(lines[row])) * Self.charWidth <= measuredWidth { return Self.lineHeight }
    let number = first + row
    if let height = tall[number] { return height }
    let size = attributed(row).boundingRect(with: NSSize(width: measuredWidth, height: .greatestFiniteMagnitude),
                                            options: [.usesLineFragmentOrigin, .usesFontLeading])
    let height = max(Self.lineHeight, ceil(size.height))
    tall[number] = height
    return height
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? DevServerLineCell ?? {
      let cell = DevServerLineCell(openLink: openLink)
      cell.identifier = Self.cellID
      return cell
    }()
    cell.show(attributed(row))
    return cell
  }

  func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
}

/// One line of the drawer's output (`LogLine`): the line's text, selectable, its links opening the editor.
@MainActor
final class DevServerLineCell: NSView {
  private let text: SelectableText

  init(openLink: @escaping (URL) -> Void) {
    text = SelectableText(NSAttributedString(), openLink: openLink)
    super.init(frame: .zero)
    // A link: the link color, underlined, under a pointing hand.
    text.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue,
                               .cursor: NSCursor.pointingHand]
    addSubview(text)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }

  func show(_ line: NSAttributedString) {
    text.textStorage?.setAttributedString(line)
    // A reused row doesn't keep the selection it had in another line.
    text.setSelectedRange(NSRange(location: 0, length: 0))
    needsLayout = true
  }

  override func layout() {
    super.layout()
    text.frame = CGRect(x: 12, y: 0, width: max(1, bounds.width - 24), height: bounds.height)
  }
}
