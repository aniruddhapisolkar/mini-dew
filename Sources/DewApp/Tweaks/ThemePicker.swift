import AppKit
import CoreImage
import DewCore

/// The theme picker over the window (the window's bottom-left corner, 14 pt in): the picker
/// (`ThemePickerContent`) on the panels' glass (`PanelGlass`, r22, clipped to it) with the floating glass panel's
/// shadow, so the window around it is the live preview. A click elsewhere in the window or Esc puts it away (Esc goes
/// to a modal up over it instead, ⌘K's Lazy Search); the theme is saved as it changes (`AppState.customTheme`). A
/// window shorter than the picker scales it down from its bottom-left corner so its top stays in the window.
///
/// Shown while `app.showsThemePicker` and the window isn't the sign-in or setup card (RootView's condition); the host
/// keeps it over the shell, under the modals, sized to the window. It comes and goes scaling from 0.94 with a fade,
/// from the padded panel's corner (the window's bottom left), on fastSnap (taking over whatever the change ran under,
/// unless it disabled animations). Hidden, it takes no clicks and no keys.
@MainActor
final class ThemePickerPanel: NSView {
  /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only brings
  /// the window forward); a background test run's posted press is no such click (`ActivatingPress`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
  private let app: AppState
  /// Built lazily on the first showing so launch pays neither the picker's HSLuv canvas/controls nor its glass and
  /// observations while the picker is closed.
  @MainActor
  private final class Content {
    let stage = Flipped()
    let cardShadow = CardShadow(style: .glassPanel)
    let panel = Flipped()
    let glass: PanelGlass
    let picker: ThemePickerContent
    let incognito = ThemePickerIncognitoMessage()

    init(app: AppState, showsIncognito: Bool) {
      glass = PanelGlass(app: app)
      picker = ThemePickerContent(app: app, scoped: true)
      picker.sizeChanged = { [weak picker] in picker?.superview?.superview?.superview?.needsLayout = true }
      stage.wantsLayer = true
      stage.addSubview(cardShadow)
      panel.wantsLayer = true
      panel.layer?.cornerRadius = ThemePickerPanel.cornerRadius
      panel.layer?.cornerCurve = .continuous
      panel.layer?.masksToBounds = true
      glass.cornerRadius = ThemePickerPanel.cornerRadius
      glass.rimInset = 0
      panel.addSubview(glass)
      panel.addSubview(picker)
      panel.addSubview(incognito)
      picker.isHidden = showsIncognito
      incognito.isHidden = !showsIncognito
      stage.addSubview(panel)
    }
  }
  private var content: Content?
  private var showsIncognito = false
  /// The padded panel's layout frame (its E2E frame `themePicker`, outside the scale).
  private let e2eFrame = Probe()
  private var shown = false
  /// Hidden by the shell (e.g. while the sign-in or setup card is up).
  var suppressed = false {
    didSet {
      if suppressed != oldValue {
        isHidden = suppressed || (!shown && content?.stage.superview == nil)
      }
    }
  }
  private var fades = FadeTickets()
  private var monitor: Any?
  private var observation: StateObservation?

  static let cornerRadius: CGFloat = 22
  /// From the window's bottom-left corner.
  static let inset: CGFloat = 14

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    showsIncognito = app.showsIncognito
    addSubview(e2eFrame)
    ViewAnchors.tag(e2eFrame, "themePicker")
    setAccessibilityElement(false)
    shown = Self.wanted(app)
    isHidden = !shown
    e2eFrame.isHidden = !shown
    if shown {
      let c = ensureContent()
      c.stage.alphaValue = 1
      c.stage.isHidden = false
      addSubview(c.stage, positioned: .below, relativeTo: e2eFrame)
      installMonitor()
    }
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = Self.wanted(self.app)
      _ = self.app.showsIncognito
      _ = self.app.currentWorkspace?.id
    }, changed: { [weak self] motion in
      guard let self else { return }
      // A workspace's picker edits that workspace only: another one current puts it away (a drag's waiting step still
      // lands on its own workspace, `Shown.target`).
      if self.shown, let target = self.app.themePickerWorkspaceID, self.app.currentWorkspace?.id != target {
        withAppAnimation(.fastSnap) { self.app.showsThemePicker = false }
        return
      }
      if self.showsIncognito != self.app.showsIncognito {
        self.showsIncognito = self.app.showsIncognito
        if let c = self.content {
          c.picker.isHidden = self.showsIncognito
          c.incognito.isHidden = !self.showsIncognito
          self.needsLayout = true
        }
      }
      let flags = self.observation?.flags ?? []
      self.update(motion: flags.contains(.disablesAnimations) ? motion : AnimationPolicy.app(.fastSnap))
    })
  }

  private func ensureContent() -> Content {
    if let content { return content }
    let made = Content(app: app, showsIncognito: showsIncognito)
    content = made
    return made
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }

  final class Probe: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  /// RootView's `!app.showsWelcomeCard && app.showsThemePicker`.
  private static func wanted(_ app: AppState) -> Bool { !app.showsWelcomeCard && app.showsThemePicker }

  override func removeFromSuperview() {
    observation?.cancel()
    removeMonitor()
    super.removeFromSuperview()
  }

  /// Shown: the panel takes its clicks, and a click anywhere else puts it away. Hidden (or fading out): nothing.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard shown, !isHidden else { return nil }
    return super.hitTest(point) ?? self
  }

  // Pointer action: none — a click beside the picker closes it
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a click beside the picker closes it
  override func mouseUp(with event: NSEvent) {
    guard shown else { return }
    close()
  }

  private func close() {
    withAppAnimation(.fastSnap) { app.showsThemePicker = false }
  }

  // MARK: Showing

  private func update(motion: Animation?) {
    let wanted = Self.wanted(app)
    guard wanted != shown else { return }
    shown = wanted
    e2eFrame.isHidden = !wanted
    let c: Content
    if wanted {
      isHidden = suppressed
      c = ensureContent()
      _ = fades.take(c.stage)
      if c.stage.superview == nil { addSubview(c.stage, positioned: .below, relativeTo: e2eFrame) }
      needsLayout = true
      layoutSubtreeIfNeeded()
      c.stage.isHidden = false
      c.picker.reset()
      installMonitor()
    } else {
      removeMonitor()
      guard let existing = content else {
        isHidden = true
        return
      }
      c = existing
      // Put away mid-drag: its waiting step is saved.
      c.picker.endDrag()
      // Out of sight once faded (its tooltips and tracking areas go with it), unless it was asked again since.
      let ticket = fades.take(c.stage)
      DispatchQueue.main.asyncAfter(deadline: .now() + (motion?.duration ?? 0)) { [weak self] in
        guard let self, !self.shown, let c = self.content, self.fades.isCurrent(ticket, for: c.stage) else { return }
        c.stage.isHidden = true
        c.stage.removeFromSuperview()
        self.isHidden = true
      }
    }
    layoutSubtreeIfNeeded()
    // `.scale(scale: 0.94, anchor: .bottomLeading).combined(with: .opacity)`, about the window's bottom left.
    guard let layer = c.stage.layer else { return }
    let small = Self.scale(0.94, about: CGPoint(x: 0, y: bounds.height), layer: layer)
    if wanted {
      layer.opacity = 0
      layer.transform = small
      LayerMotion.set(layer, "opacity", to: 1, animation: motion)
      LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: CATransform3DIdentity), animation: motion)
    } else {
      LayerMotion.set(layer, "opacity", to: 0, animation: motion)
      LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: small), animation: motion)
    }
  }

  /// Esc while it's in the window (a local key monitor: the picker takes no keyboard focus, so the page keeps its own);
  /// a modal up over it gets the Esc instead.
  private func installMonitor() {
    removeMonitor()
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      nonisolated(unsafe) let e = event
      let handled = MainActor.assumeIsolated { () -> Bool in
        guard let self, self.shown, e.keyCode == 53, e.window === self.window, !self.app.isAnyModalShowing else { return false }
        self.close()
        return true
      }
      return handled ? nil : event
    }
  }

  private func removeMonitor() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
  }

  // MARK: Layout

  override func layout() {
    super.layout()
    guard let c = content else { return }
    c.stage.frame = bounds
    // Not shown: nothing of the picker is laid out (it was 14.6 ms of the window's first layout, the launch lines);
    // showing it lays it out first.
    guard shown || !c.stage.isHidden else { return }
    c.cardShadow.frame = bounds
    let size = showsIncognito ? CGSize(width: ThemePickerContent.width, height: c.incognito.height) : c.picker.size
    // Windows go down to 400 pt, shorter than the picker: scaled down to fit, so its top stays in the window.
    let fitScale = min(1, max(0, (bounds.height - 2 * Self.inset) / size.height))
    let scaled = CGRect(x: Self.inset, y: bounds.height - Self.inset - size.height * fitScale,
                        width: size.width * fitScale, height: size.height * fitScale)
    c.panel.frame = scaled
    c.panel.bounds = CGRect(origin: .zero, size: size)
    c.glass.frame = c.panel.bounds
    c.picker.frame = CGRect(origin: .zero, size: c.picker.size)
    c.incognito.frame = c.panel.bounds
    e2eFrame.frame = CGRect(x: 0, y: bounds.height - size.height - 2 * Self.inset, width: size.width + 2 * Self.inset,
                            height: size.height + 2 * Self.inset)
    c.cardShadow.isHidden = false
    // In the window's corner: its shadow fades out within the inset on the left and below, where the window ends, round
    // the window's corner (`panelShadowRoom`).
    c.cardShadow.show([CardShadow.Card(rect: scaled, cornerRadius: Self.cornerRadius, coverRadius: Self.cornerRadius)],
                      fade: ShadowFade(leading: Self.inset, bottom: Self.inset, cornerRadius: app.layout.windowCornerRadius),
                      animation: nil)
  }

  /// SwiftUI's `.scale(scale:anchor:)` as a layer transform: `s` about `point` in the layer's own coordinates.
  static func scale(_ s: CGFloat, about point: CGPoint, layer: CALayer) -> CATransform3D {
    let dx = point.x - layer.bounds.width * layer.anchorPoint.x
    let dy = point.y - layer.bounds.height * layer.anchorPoint.y
    var t = CATransform3DMakeTranslation(dx, dy, 0)
    t = CATransform3DScale(t, s, s, 1)
    return CATransform3DTranslate(t, -dx, -dy, 0)
  }
}

/// The picker in an incognito workspace (ThemePickerPanel's `IncognitoThemeMessage`): the incognito mark (22 pt,
/// secondary) over why the theme can't change there and where it can (13 pt, centered, a paragraph each), 10 pt apart,
/// 22 pt in at the sides and 20 above and below, the picker's width.
@MainActor
final class ThemePickerIncognitoMessage: NSView {
  private let mark = StillLayer()
  private let text = WrapLabel(wrappingLabelWithString: ThemePickerView.incognitoMessageParts.joined(separator: "\n\n"))

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(mark)
    text.isSelectable = false
    DewType.track(text, 13)
    text.alignment = .center
    addSubview(text)
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel(ThemePickerView.incognitoMessageParts.joined(separator: " "))
    setAccessibilityIdentifier("themePicker.incognito")
    ViewAnchors.tag(self, "themePicker.incognito")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var textHeight: CGFloat {
    ceil(text.sizeThatFits(NSSize(width: ThemePickerContent.width - 44 + 4, height: .greatestFiniteMagnitude)).height)
  }

  var height: CGFloat { 20 + 22 + 10 + textHeight + 20 }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    if let image = WorkspaceOverviewSheet.dewSymbol(.incognito, height: 22, color: .secondaryLabelColor, appearance: appearance,
                                                   scale: window?.backingScaleFactor ?? 2) {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      mark.contents = image.image
      mark.contentsScale = window?.backingScaleFactor ?? 2
      mark.frame = Pixel.origin(CGRect(x: (bounds.width - image.size.width) / 2, y: 20, width: image.size.width, height: image.size.height),
                                scale: window?.backingScaleFactor ?? 2)
      CATransaction.commit()
    }
    text.textColor = .labelColor
    text.frame = CGRect(x: 22 - 2, y: 20 + 22 + 10, width: bounds.width - 44 + 4, height: textHeight)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }
}

/// The picker (DewCore/UI/Theme/ThemePickerView.swift's `ThemePickerView`, in AppKit; on Magic's HSLuv rails,
/// `CustomTheme`): 300 pt wide, 14 pt in at the sides and 12 above and below, 12 pt between its rows: ◐ ☀️ 🌙; the canvas
/// of color dots to drag (the big one is the main color and the accent; − and + take dots away and add them, up to
/// three for a gradient); a row of presets; the intensity wave and the grain knob, 14 pt apart, 62 pt tall. Everything
/// applies as it moves (`app.customTheme`); the window around it is the preview.
///
/// For one workspace's own colors (`AppState.themePickerWorkspaceID`), the workspace's header (`WorkspaceHeader`: its
/// icon and name, reset arrow) takes ◐ ☀️ 🌙's row, as a workspace keeps the app's light or dark (`WorkspaceTheme`),
/// and it saves to that workspace (`AppState.setWorkspaceTheme`). On Personal a row
/// above picks which it edits (`ScopeSwitch`: "All workspaces", the default, or that workspace), 40 pt more.
@MainActor
final class ThemePickerContent: NSView {
  private let app: AppState
  private let appearanceSwitch: AppearanceSwitch
  private let header: WorkspaceHeader
  private let scope: ScopeSwitch
  /// Told when `size` changed (the scope row came or went): the panel lays it out again.
  var sizeChanged: (() -> Void)?
  /// The window's picker, which may edit a workspace (the scope row); setup's always edits the app's.
  private let scoped: Bool
  /// The scope row shows (`ScopeSwitch`), as the last refresh found.
  private var showsScope = false
  private let canvas: Canvas
  private let presets: Presets
  private let wave: IntensityWave
  private let knob: GrainKnob
  private var observation: StateObservation?
  /// The theme as the picker last read it (or last set it): its parts read this through `theme()`, so their layout reads
  /// no `@Observable` preferences.
  private let shown: Shown

  /// What the picker shows (`theme`: a drag's newest step, else the saved theme) and how it saves (`step`, `endDrag`,
  /// `change`). A drag (a dot, the wave, the dial) saves the theme about once a display frame, its last value as soon
  /// as it lets go (`FrameWriteCoalescer`): each save rebuilds the whole palette and the window, and a trackpad sends
  /// more moves than the screen shows. The picker itself follows every move.
  /// `DEW_THEME_WRITE_EVERY_EVENT=1` saves on every move again, as before.
  @MainActor
  final class Shown {
    var theme: CustomTheme
    /// The workspace whose own colors it saves (`AppState.themePickerWorkspaceID`, taken at each showing); nil: the
    /// app's. A step waiting for its frame keeps the one it was made for: put away or switched mid-drag, the last step
    /// still lands there, never on the next workspace.
    var target: UUID?
    private weak var app: AppState?
    let writes = FrameWriteCoalescer<CustomTheme>()

    init(_ theme: CustomTheme, app: AppState) {
      self.theme = theme
      self.app = app
    }

    private func save(_ value: CustomTheme, to target: UUID?) {
      guard let app else { return }
      if let target {
        app.setWorkspaceTheme(value, for: target)
      } else {
        app.customTheme = value
      }
    }

    /// A drag's step: shown at once, saved now or at the next frame (the newest step wins).
    func step(_ next: CustomTheme) {
      theme = next
      let target = self.target
      guard !ThemePickerContent.writeEveryEvent else {
        save(next, to: target)
        return
      }
      writes.submit(next) { [weak self] value in self?.save(value, to: target) }
    }

    /// The drag let go (or the picker was put away mid-drag): its last step is saved now.
    func endDrag() { writes.flush() }

    /// A one-off change (a click, a preset, + or −, the appearance): saved now, over any step still waiting.
    func change(_ next: CustomTheme) {
      theme = next
      writes.cancel()
      save(next, to: target)
    }

    /// "Use app theme": a step still waiting is dropped (saved after, it would put the colors back), and the workspace
    /// goes back on the app's theme.
    func useAppTheme() {
      writes.cancel()
      guard let target else { return }
      app?.setWorkspaceTheme(nil, for: target)
    }
  }

  /// Start with the workspace's colors, falling back to Personal until it has its own.
  private static func saved(_ app: AppState, for target: UUID?) -> CustomTheme {
    guard let id = target else { return app.preferences.customTheme }
    return app.library.workspace(withID: id)?.theme ?? WorkspaceTheme.seed(from: app.preferences.customTheme)
  }

  static let writeEveryEvent = ProcessInfo.processInfo.environment["DEW_THEME_WRITE_EVERY_EVENT"] == "1"

  static let width: CGFloat = 300
  static let canvasSize = CGSize(width: 272, height: 272)
  /// 12 + 28 (◐ ☀️ 🌙) + 12 + 272 (canvas) + 12 + 30 (presets) + 12 + 62 (wave and knob) + 12.
  static let size = CGSize(width: width, height: 12 + 28 + 12 + 272 + 12 + 30 + 12 + GrainKnob.size + 12)
  /// Its size now: `size`, 40 pt more with the scope row.
  var size: CGSize {
    CGSize(width: Self.width, height: Self.size.height + (showsScope ? 28 + 12 : 0))
  }

  /// The scope row shows: the app is on Personal (where "All workspaces" is the default colors) and the window's
  /// workspace can have colors of its own.
  private static func showsScope(_ app: AppState) -> Bool {
    app.preferences.colorScheme == .custom && app.currentWorkspace.map(WorkspaceTheme.allows) == true
  }

  init(app: AppState, scoped: Bool = false) {
    self.app = app
    self.scoped = scoped
    let shown = Shown(app.preferences.customTheme, app: app)
    self.shown = shown
    let theme: () -> CustomTheme = { shown.theme }
    // Taken at once (a part that sets and reads again in one event sees its own change), then as the app has it: a
    // drag's steps about once a frame (`step`), the rest at once (`change`).
    let step: (CustomTheme) -> Void = { shown.step($0) }
    let change: (CustomTheme) -> Void = { shown.change($0) }
    let ended: () -> Void = { shown.endDrag() }
    appearanceSwitch = AppearanceSwitch(app: app, theme: theme, set: change)
    header = WorkspaceHeader(app: app, useAppTheme: { [weak app] in
      shown.useAppTheme()
      withAppAnimation(.fastSnap) { app?.showsThemePicker = false }
    })
    scope = ScopeSwitch(all: { [weak app] in
      // The default's colors: the app picker (already on Personal), the same panel.
      guard let app, app.themePickerWorkspaceID != nil else { return }
      app.showThemePicker()
    }, workspace: { [weak app] in
      guard let app, app.themePickerWorkspaceID == nil, let id = app.currentWorkspace?.id else { return }
      app.showWorkspaceThemePicker(id)
    })
    canvas = Canvas(app: app, theme: theme, set: step, change: change, ended: ended)
    presets = Presets(app: app, theme: theme, set: change)
    wave = IntensityWave(app: app, theme: theme, set: step, ended: ended)
    knob = GrainKnob(app: app, theme: theme, set: step, ended: ended)
    super.init(frame: .zero)
    wantsLayer = true
    canvas.presetPage = { [weak self] page in self?.presets.page = page }
    for view in [scope, appearanceSwitch, header, canvas, presets, wave, knob] as [NSView] { addSubview(view) }
    // `.accessibilityElement(children: .contain)`.
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("themePicker")
    observation = StateObservation(value: { [weak app] in app.map { Target($0, scoped: scoped) } ?? Target() }, changed: { [weak self] _ in
      guard let self else { return }
      // Another target while it shows (Edit workspace theme over the app's picker): a fresh picker for it.
      if self.scoped, self.app.themePickerWorkspaceID != self.shown.target {
        self.reset()
        return
      }
      // A drag's step still waiting for its frame is what it shows.
      if !self.shown.writes.isWaiting { self.shown.theme = Self.saved(self.app, for: self.shown.target) }
      self.refresh()
    })
    reset()
  }

  /// What the picker follows: its target, the theme the app has for it, and the workspace's name and icon.
  private struct Target: Equatable {
    var id: UUID?
    var theme = CustomTheme.default
    var title: String?
    var icon: WorkspaceIcon?
    var hasOwn = false
    var scope = false
    var current: String?

    init() {}

    @MainActor init(_ app: AppState, scoped: Bool) {
      id = scoped ? app.themePickerWorkspaceID : nil
      theme = ThemePickerContent.saved(app, for: id)
      guard scoped else { return }
      scope = ThemePickerContent.showsScope(app)
      current = app.currentWorkspace?.displayTitle
      if let id, let ws = app.library.workspace(withID: id) {
        title = ws.displayTitle
        icon = ws.workspaceIcon
        hasOwn = ws.theme != nil
      }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func removeFromSuperview() {
    // Put away mid-drag: a step still waiting is saved, not lost with the picker.
    endDrag()
    observation?.cancel()
    super.removeFromSuperview()
  }

  /// The picker is put away (`ThemePickerPanel`): a drag's step still waiting is saved now.
  func endDrag() {
    // AppKit can keep delivering the original press after Esc or a switch of scope.
    for group in [appearanceSwitch, canvas, presets] as [NSView] {
      for case let button as PickerButton in group.subviews { button.pressed = false }
    }
    canvas.endDrag()
    wave.endDrag()
    knob.endDrag()
    shown.endDrag()
  }

  /// A fresh picker, as at each showing: its target, the preset page the theme is on, nothing dragged.
  func reset() {
    endDrag()
    shown.target = scoped ? app.themePickerWorkspaceID : nil
    shown.theme = Self.saved(app, for: shown.target)
    presets.page = CustomTheme.presetPage(for: shown.theme)
    refresh()
  }

  private func refresh() {
    let dark = ColorMath.isDark(effectiveAppearance)
    let theme = shown.theme
    // The main dot's accent, or the ink when it's near gray.
    let ink = theme.accent(dark: dark).map { NSColor.theme(dark ? $0 : Palette.readableOnLight($0)) } ?? NSColor.labelColor.opacity(0.75)
    wave.accent = ink
    knob.accent = ink
    let workspace = shown.target.flatMap { app.library.workspace(withID: $0) }
    appearanceSwitch.isHidden = workspace != nil
    header.isHidden = workspace == nil
    let scoped = self.scoped && Self.showsScope(app)
    scope.isHidden = !scoped
    scope.show(workspace: app.currentWorkspace?.displayTitle ?? "", editsWorkspace: workspace != nil)
    // With the scope row naming it, the header says what it shows instead of naming it again.
    header.show(workspace, named: !scoped)
    for view in [scope, appearanceSwitch, header, canvas, presets, wave, knob] as [NSView] { view.needsLayout = true }
    if scoped != showsScope {
      showsScope = scoped
      needsLayout = true
      sizeChanged?()
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refresh()
  }

  /// A click on the picker's own ground does nothing (it isn't "outside": the panel isn't put away).
  // Pointer action: none — the picker takes its clicks
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — the picker takes its clicks
  override func mouseUp(with event: NSEvent) {}

  override func layout() {
    super.layout()
    let inner = Self.width - 28
    var y: CGFloat = 12
    if showsScope {
      scope.frame = CGRect(x: 14, y: y, width: inner, height: 28)
      y += 28 + 12
    }
    let switchWidth = AppearanceSwitch.width
    appearanceSwitch.frame = CGRect(x: (Self.width - switchWidth) / 2, y: y, width: switchWidth, height: 28)
    header.frame = CGRect(x: 14, y: y, width: inner, height: 28)
    y += 28 + 12
    canvas.frame = CGRect(x: 14, y: y, width: Self.canvasSize.width, height: Self.canvasSize.height)
    y += Self.canvasSize.height + 12
    presets.frame = CGRect(x: 14, y: y, width: Self.canvasSize.width, height: 30)
    y += 30 + 12
    let waveWidth = inner - 14 - GrainKnob.size
    wave.frame = CGRect(x: 14, y: y, width: waveWidth, height: GrainKnob.size)
    knob.frame = CGRect(x: 14 + waveWidth + 14, y: y, width: GrainKnob.size, height: GrainKnob.size)
  }

  static func haptic() {
    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
  }

  // MARK: - The workspace's header

  /// The leading arrow restores the app theme. Keep the workspace centered as the arrow appears on the first edit.
  final class WorkspaceHeader: NSView {
    private let iconLayer = StillLayer()
    private let title = Label(labelWithString: "")
    private let reset = TabActionIconButton(symbol: "arrow.uturn.backward")
    private var resetTip: ToolTip?
    private var icon: WorkspaceIcon?
    private var drawn: (key: String, drawn: WorkspaceIconImage.Drawn)?

    init(app: AppState, useAppTheme: @escaping () -> Void) {
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(iconLayer)
      DewType.track(title, 13, weight: .medium)
      title.lineBreakMode = .byTruncatingTail
      title.textColor = .labelColor
      addSubview(title)
      reset.action = useAppTheme
      reset.setAccessibilityLabel("Reset to app theme")
      resetTip = ToolTip(on: reset, app: app) { [weak app] in [DewToolTip("Reset to \(app?.preferences.colorScheme.title ?? "app theme")")] }
      reset.setAccessibilityIdentifier("themePicker.useAppTheme")
      ViewAnchors.tag(reset, "themePicker.useAppTheme")
      addSubview(reset)
      setAccessibilityElement(false)
      ViewAnchors.tag(self, "themePicker.workspace")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The workspace it's for (nil in the app's picker, where it's hidden); `named`: it names it (no scope row above).
    @MainActor func show(_ workspace: Workspace?, named: Bool) {
      icon = named ? workspace?.workspaceIcon : nil
      title.stringValue = named ? workspace?.displayTitle ?? ""
        : workspace?.theme == nil ? "Same as All workspaces" : "Its own colors"
      title.textColor = named ? .labelColor : .secondaryLabelColor
      reset.isHidden = workspace?.theme == nil
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let size = reset.fittingSize
      reset.frame = CGRect(x: 0, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
      let ts = title.intrinsicContentSize
      let iconWidth: CGFloat = icon == nil ? 0 : 18 + 8
      let width = min(ts.width, max(0, bounds.width - 2 * (size.width + 8) - iconWidth))
      var x = ((bounds.width - width - iconWidth) / 2).rounded()
      // No icon (the scope row names it): the last one drawn mustn't show under the words.
      iconLayer.isHidden = icon == nil
      if let icon {
        let key = "\(icon)|\(appearance.name.rawValue)|\(scale)"
        if drawn?.key != key, let image = WorkspaceIconImage.draw(icon, loaded: WorkspaceIconImage.loadedImage(icon), color: nil, fontSize: 15,
                                                                   weight: .regular, box: 18, imageCornerRadius: 4, maxGlyphWidth: 18,
                                                                   appearance: appearance, scale: scale) {
          drawn = (key, image)
          image.apply(to: iconLayer)
        }
        if let image = drawn?.drawn { iconLayer.frame = image.frame.offsetBy(dx: x, dy: (bounds.height - 18) / 2) }
        x += 18 + 8
      }
      title.frame = CGRect(x: x, y: (bounds.height - ts.height) / 2, width: width, height: ts.height)
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      drawn = nil
      needsLayout = true
    }
  }

  // MARK: - The scope row

  /// "All workspaces" and the window's workspace by name, each a text button half the row wide (13 pt medium), the one
  /// edited on AppearanceSwitch's soft chip (primary at 10 %, r8) in primary at 90 %, the other at 55 %.
  final class ScopeSwitch: NSView {
    private let allButton = StandardButton()
    private let workspaceButton = StandardButton()
    private let allLabel = Label(labelWithString: "All workspaces")
    private let workspaceLabel = Label(labelWithString: "")
    private var editsWorkspace = false

    init(all: @escaping () -> Void, workspace: @escaping () -> Void) {
      super.init(frame: .zero)
      wantsLayer = true
      for (button, label, id) in [(allButton, allLabel, "all"), (workspaceButton, workspaceLabel, "workspace")] {
        DewType.track(label, 13, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.alignment = .center
        button.content.addSubview(label)
        button.radius = 8
        button.hoveredColor = NSColor.labelColor.opacity(0.06)
        button.setAccessibilityRole(.button)
        button.setAccessibilityIdentifier("themePicker.scope.\(id)")
        ViewAnchors.tag(button, "themePicker.scope.\(id)")
        addSubview(button)
      }
      allButton.action = all
      workspaceButton.action = workspace
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(workspace title: String, editsWorkspace: Bool) {
      workspaceLabel.stringValue = title
      self.editsWorkspace = editsWorkspace
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let half = (bounds.width - 6) / 2
      allButton.frame = CGRect(x: 0, y: 0, width: half, height: bounds.height)
      workspaceButton.frame = CGRect(x: half + 6, y: 0, width: half, height: bounds.height)
      for (button, label, on) in [(allButton, allLabel, !editsWorkspace), (workspaceButton, workspaceLabel, editsWorkspace)] {
        button.color = on ? NSColor.labelColor.opacity(0.1) : .clear
        label.textColor = NSColor.labelColor.opacity(on ? 0.9 : 0.55)
        let ls = label.intrinsicContentSize
        label.frame = CGRect(x: 6, y: (bounds.height - ls.height) / 2, width: button.bounds.width - 12, height: ls.height)
        button.setAccessibilityLabel(label.stringValue)
        button.setAccessibilityValue(on ? "selected" : nil)
      }
    }
  }

  // MARK: - ◐ ☀️ 🌙

  /// ◐ Auto, ☀️ Light, 🌙 Dark (`AppearanceSwitch`), three icon buttons 6 pt apart: 15 pt medium in an 18 pt box, primary at
  /// 90 % (45 % when not picked), in 36 × 28; the picked one on a soft chip (primary at 10 %, r8). Auto is macOS's
  /// half-filled circle, not sparkles: in Dew sparkles mean AI.
  final class AppearanceSwitch: NSView {
    private let theme: () -> CustomTheme
    private let set: (CustomTheme) -> Void
    private var buttons: [IconButton] = []
    private var tips: [ToolTip] = []

    static let width: CGFloat = 3 * 36 + 2 * 6

    init(app: AppState, theme: @escaping () -> CustomTheme, set: @escaping (CustomTheme) -> Void) {
      self.theme = theme
      self.set = set
      super.init(frame: .zero)
      wantsLayer = true
      for option in CustomTheme.Appearance.allCases {
        let button = IconButton(symbol: Self.symbol(option), pointSize: 15, weight: .medium)
        button.chipRadius = 8
        button.action = { [weak self] in
          guard let self else { return }
          var next = self.theme()
          next.appearance = option
          self.set(next)
        }
        button.setAccessibilityLabel(option.title)
        button.setAccessibilityIdentifier("themePicker.appearance.\(option.rawValue)")
        ViewAnchors.tag(button, "themePicker.appearance.\(option.rawValue)")
        tips.append(ToolTip(on: button, app: app) { [DewToolTip(option.title)] })
        addSubview(button)
        buttons.append(button)
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    static func symbol(_ appearance: CustomTheme.Appearance) -> String {
      switch appearance {
      case .auto: return "circle.lefthalf.filled"
      case .light: return "sun.max"
      case .dark: return "moon.stars"
      }
    }

    override func layout() {
      super.layout()
      let current = theme().appearance
      for (k, option) in CustomTheme.Appearance.allCases.enumerated() {
        let button = buttons[k]
        let on = current == option
        button.frame = CGRect(x: CGFloat(k) * (36 + 6), y: 0, width: 36, height: 28)
        button.color = NSColor.labelColor.opacity(on ? 0.9 : 0.45)
        button.chip = on ? NSColor.labelColor.opacity(0.1) : nil
        button.setAccessibilitySelected(on)
        button.needsLayout = true
      }
    }
  }

  // MARK: - The canvas

  /// The canvas (272 × 272, r16, clipped): primary at 6 % (4 % light), a fine mesh of specks (1.2 pt, primary at 6
  /// % / 8 %, every 7 pt) and on every second node inside the color disc a bigger speck (2.6 pt) tinted by the color
  /// it would pick there; the dots on it, the main one on top; − and + on its bottom edge. A press or drag on the
  /// canvas moves the main dot there; on a dot (6 pt round it counts) it moves that dot, which grows 12 % while dragged
  /// on a 0.25 s spring (damping 0.7). That spring isn't the app's: it runs with Dew's animations off too, and moves
  /// the dot's size and its color, never where it is.
  final class Canvas: NSView {
    /// As the panel: a drag starts here in a window that's key, or in a background test run's (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    private let app: AppState
    private let theme: () -> CustomTheme
    private let set: (CustomTheme) -> Void
    /// A one-off change (− and +): saved at once (`set` is a drag's step, about once a frame).
    private let change: (CustomTheme) -> Void
    /// The drag let go: its last step saved now.
    private let ended: () -> Void
    /// The preset row's page to show (+ shows the gradients; − back to one color, the single colors).
    var presetPage: ((Int) -> Void)?
    private let ground = StillLayer()
    private let specks = StillLayer()
    /// The dots' own view, under − and + (the dots' layers in it, the main one on top).
    private let dotsView = ThemePickerPanel.Probe()
    private var dots: [CALayer] = []
    private var dotProbes: [ThemePickerPanel.Probe] = []
    private let remove = IconButton(symbol: "minus", pointSize: 13, weight: .semibold)
    private let add = IconButton(symbol: "plus", pointSize: 13, weight: .semibold)
    private var tips: [ToolTip] = []
    private var dragging: Int?
    private var specksKey: (dark: Bool, scale: CGFloat)?

    init(app: AppState, theme: @escaping () -> CustomTheme, set: @escaping (CustomTheme) -> Void,
         change: @escaping (CustomTheme) -> Void, ended: @escaping () -> Void) {
      self.app = app
      self.theme = theme
      self.set = set
      self.change = change
      self.ended = ended
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 16
      layer?.cornerCurve = .continuous
      layer?.masksToBounds = true
      ground.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
      specks.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(ground)
      layer?.addSublayer(specks)
      dotsView.wantsLayer = true
      addSubview(dotsView)
      remove.action = { [weak self] in
        guard let self else { return }
        var next = self.theme()
        guard next.dots.count > 1 else { return }
        next.dots.removeLast()
        self.change(next)
        if !next.isGradient { self.presetPage?(0) }
      }
      add.action = { [weak self] in
        guard let self else { return }
        var next = self.theme()
        guard next.dots.count < CustomTheme.maxDots else { return }
        next.dots.append(next.nextDot())
        self.change(next)
        self.presetPage?(1)
      }
      for (button, id, tip) in [(remove, "themePicker.remove", "Remove a color"), (add, "themePicker.add", "Add a color")] {
        button.setAccessibilityLabel(tip)
        button.setAccessibilityIdentifier(id)
        ViewAnchors.tag(button, id)
        tips.append(ToolTip(on: button, app: app) { [DewToolTip(tip)] })
        addSubview(button)
      }
      setAccessibilityElement(true)
      setAccessibilityRole(.group)
      setAccessibilityIdentifier("themePicker.canvas")
      ViewAnchors.tag(self, "themePicker.canvas")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func endDrag() {
      guard dragging != nil else { return }
      dragging = nil
      needsLayout = true
    }

    private var dark: Bool { ColorMath.isDark(effectiveAppearance) }

    /// How far the canvas draws its specks and dots above its frame: the − and + row is a 272 pt frame with 6 pt
    /// padding under it, 278 pt, centered in the 272 pt canvas (measured in the snapshot pairs: the dots 3 pt higher
    /// than their place, − and + 3 pt off the bottom edge, the fill whole).
    static let lift: CGFloat = 3

    /// A dot's center as drawn (`CustomTheme.point`, lifted).
    private func drawnCenter(_ dot: CustomTheme.Dot) -> CGPoint {
      let p = CustomTheme.point(of: dot, in: ThemePickerContent.canvasSize)
      return CGPoint(x: p.x, y: p.y - Self.lift)
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let size = ThemePickerContent.canvasSize
      Shapes.fill(ground, CGRect(origin: .zero, size: size), radius: 16)
      ground.backgroundColor = NSColor.labelColor.opacity(dark ? 0.06 : 0.04).cgColor(in: appearance)
      specks.frame = CGRect(origin: CGPoint(x: 0, y: -Self.lift), size: size)
      if specksKey.map({ $0.dark != dark || $0.scale != scale }) ?? true {
        specksKey = (dark, scale)
        specks.contents = Self.specksImage(dark: dark, appearance: appearance, scale: scale)
        specks.contentsScale = scale
      }
      dotsView.frame = bounds
      layoutDots(animation: nil)
      // − and +, 26 pt apart, 6 pt off the bottom of the lifted 278 pt stack: 3 pt off the canvas's edge.
      let theme = self.theme()
      let rowWidth: CGFloat = 28 * 2 + 26
      let x = (size.width - rowWidth) / 2, y = size.height + Self.lift - 6 - 24
      remove.frame = CGRect(x: x, y: y, width: 28, height: 24)
      add.frame = CGRect(x: x + 28 + 26, y: y, width: 28, height: 24)
      remove.isEnabled = theme.dots.count > 1
      add.isEnabled = theme.dots.count < CustomTheme.maxDots
      remove.color = NSColor.labelColor.opacity(remove.isEnabled ? 0.8 : 0.3)
      add.color = NSColor.labelColor.opacity(add.isEnabled ? 0.8 : 0.3)
      remove.needsLayout = true
      add.needsLayout = true
    }

    /// The dots: the main one 33 pt (a 3.5 pt white ring), the others 20 (3 pt); each 12 % bigger dragged, with a black
    /// 22 % shadow (r4, 1.5 down); the main one on top.
    private func layoutDots(animation: Animation?) {
      let theme = self.theme()
      let appearance = effectiveAppearance
      while dots.count < theme.dots.count {
        let dot = StillLayer()
        dot.cornerCurve = .circular
        dot.borderColor = NSColor.white.cgColor
        dot.shadowColor = NSColor.black.cgColor
        dot.shadowOpacity = 0.22
        dot.shadowRadius = 4
        dot.shadowOffset = Shadow.offset(down: 1.5, for: dot)
        dot.actions = ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull(), "cornerRadius": NSNull(), "borderWidth": NSNull()]
        // `ForEach(…reversed())`: each later dot under the ones before, the main dot on top.
        dotsView.layer?.insertSublayer(dot, at: 0)
        dots.append(dot)
        let probe = ThemePickerPanel.Probe()
        addSubview(probe, positioned: .below, relativeTo: remove)
        dotProbes.append(probe)
      }
      while dots.count > theme.dots.count {
        dots.removeLast().removeFromSuperlayer()
        dotProbes.removeLast().removeFromSuperview()
      }
      for (index, dotTheme) in theme.dots.enumerated() {
        let dot = dots[index]
        let diameter: CGFloat = (index == 0 ? 33 : 20) * (dragging == index ? 1.12 : 1)
        let center = drawnCenter(dotTheme)
        // The spring is the dot's whose `dragging == index` just changed; the others' changes are at once.
        let motion = springing.contains(index) ? animation : nil
        dot.position = center
        // The size and corner on the spring, added on top of one running (an unchanged value leaves it running); not the
        // position (`.position` is outside the modifier).
        LayerMotion.set(dot, "bounds.size.width", to: diameter, animation: motion, gated: false)
        LayerMotion.set(dot, "bounds.size.height", to: diameter, animation: motion, gated: false)
        LayerMotion.set(dot, "cornerRadius", to: diameter / 2, animation: motion, gated: false)
        dot.borderWidth = index == 0 ? 3.5 : 3
        // The color too (the fill is inside the modifier): from where it shows; a later change with no spring is at once.
        LayerMotion.replace(dot, "backgroundColor", to: NSColor.theme(CustomTheme.swatch(dotTheme)).cgColor(in: appearance),
                                animation: motion, gated: false)
        let probe = dotProbes[index]
        probe.frame = CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter)
        probe.setAccessibilityElement(true)
        probe.setAccessibilityRole(.image)
        probe.setAccessibilityLabel(index == 0 ? "Main color" : "Color \(index + 1)")
        probe.setAccessibilityIdentifier("themePicker.dot.\(index)")
      }
    }

    /// The dots whose `dragging == index` changes in this layout (the spring's value).
    private var springing: Set<Int> = []

    /// Which dot a press at `point` takes: the topmost whose circle, 6 pt bigger, holds it; else none (the canvas: the
    /// main dot moves there).
    private func dot(at point: CGPoint) -> Int? {
      let theme = self.theme()
      for index in theme.dots.indices {
        let center = drawnCenter(theme.dots[index])
        let radius: CGFloat = (index == 0 ? 33 : 20) * (dragging == index ? 1.12 : 1) / 2 + 6
        if hypot(point.x - center.x, point.y - center.y) <= radius { return index }
      }
      return nil
    }

    private var grabbed = 0
    /// Where the gesture reads the pointer: a press on the canvas in the canvas's own (lifted) space, so the main dot
    /// lands under the pointer; a dot's drag in the frame's space, so the dot rides 3 pt above it.
    private var grabbedLift: CGFloat = 0

    // Pointer action: theme-drag
    override func mouseDown(with event: NSEvent) {
      let point = convert(event.locationInWindow, from: nil)
      if let index = dot(at: point) {
        grabbed = index
        grabbedLift = 0
      } else {
        grabbed = 0
        grabbedLift = Self.lift
      }
      move(grabbed, to: CGPoint(x: point.x, y: point.y + grabbedLift))
    }

    // Pointer action: theme-drag
    override func mouseDragged(with event: NSEvent) {
      guard dragging != nil else { return }
      let point = convert(event.locationInWindow, from: nil)
      move(grabbed, to: CGPoint(x: point.x, y: point.y + grabbedLift))
    }

    /// The dot's spring, `spring(response: 0.25, dampingFraction: 0.7)` at the app's length (`Motion.scaled`), raw: not
    /// gated by "Enable animations".
    private static var dotSpring: Animation { Motion.scaled(.spring(response: 0.25, dampingFraction: 0.7)) }

    // Pointer action: theme-drag
    override func mouseUp(with event: NSEvent) {
      ended()
      guard let was = dragging else { return }
      dragging = nil
      springing = [was]
      layoutDots(animation: Self.dotSpring)
      springing = []
    }

    private func move(_ index: Int, to location: CGPoint) {
      var next = theme()
      guard next.dots.indices.contains(index) else { return }
      let was = dragging
      let grows = dragging != index
      if grows { dragging = index }
      next.dots[index] = CustomTheme.dot(at: location, in: ThemePickerContent.canvasSize)
      set(next)
      // The size and color spring (`.animation(…, value: dragging == index)`); where it is follows the pointer at once.
      if grows { springing = Set([index] + (was.map { [$0] } ?? [])) }
      layoutDots(animation: grows ? Self.dotSpring : nil)
      springing = []
    }

    /// The specks, drawn once per appearance and scale (they don't depend on the theme).
    static func specksImage(dark: Bool, appearance: NSAppearance, scale: CGFloat) -> CGImage? {
      let size = ThemePickerContent.canvasSize
      return Raster.draw(size: size, scale: scale, appearance: appearance) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // y down, as the canvas.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        let step: CGFloat = 7
        let radius = CustomTheme.pickerRadius(in: size)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let ink = NSColor.labelColor.opacity(dark ? 0.06 : 0.08).cgColor(in: appearance)
        var row = 0
        var y = step / 2 + 1
        while y < size.height {
          var column = 0
          var x = step / 2 + 1
          while x < size.width {
            let point = CGPoint(x: x, y: y)
            let distance = hypot(point.x - center.x, point.y - center.y)
            // The tint fades out over 14 pt past the disc; the disc's specks fade only over its outer 8 % and stay at
            // least 55 % inside it; none on the band behind − and +.
            let edgeFade = max(0, min(1, (radius * 1.02 - distance) / (radius * 0.1)))
            let tint = y > size.height - 30 ? 0 : distance <= radius ? max(0.55, edgeFade) : edgeFade
            if tint > 0, row % 2 == 0, column % 2 == 0 {
              let dot = CustomTheme.dot(at: point, in: size)
              let rgba = CustomTheme.swatch(dot)
              // The neon corner (magenta, lime) a little quieter, as the accents are.
              let quiet = 1 - 0.3 * ThemePickerContent.neonRisk(hue: dot.hue)
              context.setFillColor(NSColor.theme(rgba).opacity((dark ? 0.6 : 0.75) * tint * quiet).cgColor(in: appearance))
              context.fillEllipse(in: CGRect(x: x - 1.3, y: y - 1.3, width: 2.6, height: 2.6))
            } else {
              context.setFillColor(ink)
              context.fillEllipse(in: CGRect(x: x - 0.6, y: y - 0.6, width: 1.2, height: 1.2))
            }
            x += step
            column += 1
          }
          y += step
          row += 1
        }
      }
    }
  }

  // MARK: - Presets

  /// The presets (`presets`): ‹ and › (12 pt semibold, primary at 50 %, 25 % at the ends, 20 × 30) round a page of
  /// swatches 3 pt apart, 272 × 30. A swatch: a 22 pt disc of its colors (a gradient preset's diagonally), a 0.5 pt black
  /// 8 % edge, 4 pt round it a 1.5 pt ring (primary at 70 %) when it's the theme's.
  final class Presets: NSView {
    private let app: AppState
    private let theme: () -> CustomTheme
    private let set: (CustomTheme) -> Void
    var page = 0 { didSet { if page != oldValue { rebuild() } } }
    private let back = IconButton(symbol: "chevron.left", pointSize: 12, weight: .semibold)
    private let next = IconButton(symbol: "chevron.right", pointSize: 12, weight: .semibold)
    private var swatches: [PresetSwatch] = []

    init(app: AppState, theme: @escaping () -> CustomTheme, set: @escaping (CustomTheme) -> Void) {
      self.app = app
      self.theme = theme
      self.set = set
      super.init(frame: .zero)
      wantsLayer = true
      back.action = { [weak self] in if let self, self.page > 0 { self.page -= 1 } }
      next.action = { [weak self] in if let self, self.page < CustomTheme.presetPages.count - 1 { self.page += 1 } }
      for (button, id) in [(back, "themePicker.presets.back"), (next, "themePicker.presets.next")] {
        button.setAccessibilityIdentifier(id)
        ViewAnchors.tag(button, id)
        addSubview(button)
      }
      rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func rebuild() {
      swatches.forEach { $0.removeFromSuperview() }
      let pages = CustomTheme.presetPages
      let page = min(max(0, self.page), pages.count - 1)
      swatches = pages[page].map { preset in
        let swatch = PresetSwatch(app: app, preset: preset)
        swatch.action = { [weak self] in
          guard let self else { return }
          self.set(self.theme().taking(preset))
          ThemePickerContent.haptic()
        }
        addSubview(swatch)
        return swatch
      }
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let pages = CustomTheme.presetPages
      back.frame = CGRect(x: 0, y: 0, width: 20, height: 30)
      next.frame = CGRect(x: bounds.width - 20, y: 0, width: 20, height: 30)
      back.isEnabled = page > 0
      next.isEnabled = page < pages.count - 1
      back.color = NSColor.labelColor.opacity(back.isEnabled ? 0.5 : 0.25)
      next.color = NSColor.labelColor.opacity(next.isEnabled ? 0.5 : 0.25)
      back.needsLayout = true
      next.needsLayout = true
      // The swatches centered between the arrows.
      let room = bounds.width - 40
      let rowWidth = CGFloat(swatches.count) * 30 + CGFloat(max(0, swatches.count - 1)) * 3
      var x = 20 + (room - rowWidth) / 2
      let theme = self.theme()
      for swatch in swatches {
        swatch.frame = CGRect(x: x, y: 0, width: 30, height: 30)
        swatch.selected = theme.uses(swatch.preset)
        x += 30 + 3
      }
    }
  }

  /// A release belongs to the showing that took the press. Esc and a scope change cancel it, even during the fade.
  class PickerButton: NSView {
    var action: (() -> Void)?
    var pressed = false
    var isEnabled = true { didSet { if isEnabled != oldValue { Pointer.refresh(self) } } }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) { pressed = isEnabled }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      defer { pressed = false }
      guard pressed, isEnabled, superview != nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      action?()
    }
  }

  final class PresetSwatch: PickerButton {
    let preset: CustomTheme.Preset
    var selected = false { didSet { if selected != oldValue { needsLayout = true } } }
    private let disc = StillGradientLayer()
    private let edge = StillShapeLayer()
    private let ring = StillShapeLayer()
    private var tip: ToolTip?

    init(app: AppState, preset: CustomTheme.Preset) {
      self.preset = preset
      super.init(frame: .zero)
      wantsLayer = true
      disc.startPoint = CGPoint(x: 0, y: 0)
      disc.endPoint = CGPoint(x: 1, y: 1)
      disc.masksToBounds = true
      disc.cornerCurve = .circular
      for l in [disc, edge, ring] as [CALayer] {
        l.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull(), "colors": NSNull(), "strokeColor": NSNull(),
                     "cornerRadius": NSNull()]
        layer?.addSublayer(l)
      }
      edge.fillColor = nil
      edge.lineWidth = 0.5
      ring.fillColor = nil
      ring.lineWidth = 1.5
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel(preset.name)
      setAccessibilityIdentifier("themePicker.preset.\(preset.name)")
      ViewAnchors.tag(self, "themePicker.preset.\(preset.name)")
      tip = ToolTip(on: self, app: app) { [DewToolTip(preset.name)] }
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let colors = preset.theme.dots.map { NSColor.theme(CustomTheme.swatch($0)).cgColor(in: appearance) }
      disc.colors = colors.count > 1 ? colors : colors + colors
      let discRect = CGRect(x: 4, y: 4, width: 22, height: 22)
      disc.frame = discRect
      disc.cornerRadius = 11
      edge.frame = bounds
      // `strokeBorder`: inside the disc.
      edge.path = CGPath(ellipseIn: discRect.insetBy(dx: 0.25, dy: 0.25), transform: nil)
      edge.strokeColor = NSColor.black.withAlphaComponent(0.08).cgColor
      ring.frame = bounds
      ring.path = CGPath(ellipseIn: bounds.insetBy(dx: 0.75, dy: 0.75), transform: nil)
      ring.strokeColor = NSColor.labelColor.opacity(selected ? 0.7 : 0).cgColor(in: appearance)
      setAccessibilitySelected(selected)
    }

    /// `contentShape(Circle())`.
    override func hitTest(_ point: NSPoint) -> NSView? {
      guard let superview else { return nil }
      let local = convert(point, from: superview)
      return hypot(local.x - bounds.midX, local.y - bounds.midY) <= bounds.width / 2 ? self : nil
    }
  }

  // MARK: - Intensity

  /// Intensity (`IntensityWave`): one continuous line across the track (a capsule at primary 6 %, 28 pt tall) that is flat
  /// at 0 and becomes a wave as the intensity goes up, the whole line at once (five humps across, 10 pt at full, 12 pt in
  /// from the ends; 4 pt, round caps and joins): primary at 30 %, and left of the white pill (18 × 34, a black 25 % shadow
  /// r3 1 down; 9 pt in at the ends) in the accent at 95 %. Dragging sets it, with a tick at each tenth.
  final class IntensityWave: NSView {
    /// As the panel: a drag starts here in a window that's key, or in a background test run's (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    private let theme: () -> CustomTheme
    private let set: (CustomTheme) -> Void
    /// The drag let go: its last step saved now (`set` is a drag's step, about once a frame).
    private let ended: () -> Void
    var accent: NSColor = .labelColor
    private let track = StillShapeLayer()
    private let line = StillShapeLayer()
    private let lit = StillShapeLayer()
    private let litMask = StillLayer()
    private let pill = StillLayer()
    private var lastTick = -1
    private var pressing = false
    func endDrag() { pressing = false }
    private var tip: ToolTip?

    static let fullAmplitude: CGFloat = 10
    static let humps: CGFloat = 5
    static let lineInset: CGFloat = 12
    static let inset: CGFloat = 9

    init(app: AppState, theme: @escaping () -> CustomTheme, set: @escaping (CustomTheme) -> Void, ended: @escaping () -> Void) {
      self.theme = theme
      self.set = set
      self.ended = ended
      super.init(frame: .zero)
      wantsLayer = true
      for l in [track, line, lit, litMask, pill] {
        l.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(),
                     "backgroundColor": NSNull(), "cornerRadius": NSNull()]
      }
      layer?.addSublayer(track)
      for shape in [line, lit] {
        shape.fillColor = nil
        shape.lineWidth = 4
        shape.lineCap = .round
        shape.lineJoin = .round
        layer?.addSublayer(shape)
      }
      litMask.backgroundColor = NSColor.black.cgColor
      lit.mask = litMask
      pill.backgroundColor = NSColor.white.cgColor
      pill.cornerCurve = .circular
      pill.shadowColor = NSColor.black.cgColor
      pill.shadowOpacity = 0.25
      pill.shadowRadius = 3
      layer?.addSublayer(pill)
      pill.shadowOffset = Shadow.offset(down: 1, for: pill)
      setAccessibilityElement(true)
      setAccessibilityRole(.slider)
      setAccessibilityLabel("Intensity")
      setAccessibilityIdentifier("themePicker.intensity")
      ViewAnchors.tag(self, "themePicker.intensity")
      tip = ToolTip(on: self, app: app) { [DewToolTip("Intensity")] }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var value: Double { theme().intensity }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let width = bounds.width, mid = bounds.height / 2
      let x = Self.inset + CGFloat(value) * (width - 2 * Self.inset)
      track.frame = bounds
      track.path = CGPath(roundedRect: CGRect(x: 0, y: mid - 14, width: width, height: 28), cornerWidth: 14, cornerHeight: 14, transform: nil)
      track.fillColor = NSColor.labelColor.opacity(0.06).cgColor(in: appearance)
      let path = wave(trackWidth: width, mid: mid)
      line.frame = bounds
      line.path = path
      line.strokeColor = NSColor.labelColor.opacity(0.3).cgColor(in: appearance)
      lit.frame = bounds
      lit.path = path
      lit.strokeColor = accent.opacity(0.95).cgColor(in: appearance)
      litMask.frame = CGRect(x: 0, y: 0, width: x, height: bounds.height)
      pill.bounds = CGRect(x: 0, y: 0, width: 18, height: 34)
      pill.cornerRadius = 9
      pill.position = CGPoint(x: x, y: mid)
      setAccessibilityValue("\(Int((value * 100).rounded())) %")
    }

    /// The line end to end: its humps stay put (a fixed wavelength over the track) and all grow with the intensity.
    private func wave(trackWidth: CGFloat, mid: CGFloat) -> CGPath {
      let path = CGMutablePath()
      let left = Self.lineInset, right = trackWidth - Self.lineInset
      guard right > left else { return path }
      let wavelength = (right - left) / Self.humps
      let amplitude = Self.fullAmplitude * CGFloat(value)
      var x = left
      path.move(to: CGPoint(x: x, y: mid))
      while x < right {
        x = min(right, x + 1)
        path.addLine(to: CGPoint(x: x, y: mid - amplitude * sin(2 * .pi * (x - left) / wavelength)))
      }
      return path
    }

    private func drag(_ event: NSEvent) {
      let location = convert(event.locationInWindow, from: nil)
      let new = Double((location.x - Self.inset) / max(1, bounds.width - 2 * Self.inset))
      var next = theme()
      next.intensity = min(1, max(0, new))
      set(next)
      let tick = Int(next.intensity * 10)
      if tick != lastTick {
        lastTick = tick
        ThemePickerContent.haptic()
      }
      needsLayout = true
    }

    // Pointer action: theme-drag
    override func mouseDown(with event: NSEvent) { pressing = true; drag(event) }
    // Pointer action: theme-drag
    override func mouseDragged(with event: NSEvent) { if pressing { drag(event) } }
    // Pointer action: theme-drag
    override func mouseUp(with event: NSEvent) { endDrag(); ended() }

    private func adjust(_ by: Double) -> Bool {
      var next = theme()
      next.intensity = min(1, max(0, next.intensity + by))
      set(next)
      needsLayout = true
      return true
    }

    override func accessibilityPerformIncrement() -> Bool { adjust(0.1) }
    override func accessibilityPerformDecrement() -> Bool { adjust(-0.1) }
  }

  // MARK: - Grain

  /// Grain (`GrainKnob`): a dial (36 pt: primary at 8 %, the grain at 20 % + 40 % of the value, a faint inner shadow, a
  /// 0.5 pt primary 12 % edge; a white 5 × 12 pointer with a black 25 % edge and a black 15 % shadow, 9 pt up its face,
  /// turned to the stop) in a ring of 11 specks 25 pt out (4 pt, the current one 6; lit in the accent up to the stop,
  /// else primary at 25 %), from −135° to 135° with the gap at the bottom; 62 pt. It turns like a real dial: dragging
  /// round it moves it by how far you turn, it clicks from stop to stop, and it stops dead at 0 and at 10 instead of
  /// jumping across the gap.
  final class GrainKnob: NSView {
    /// As the panel: a drag starts here in a window that's key, or in a background test run's (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    private let theme: () -> CustomTheme
    private let set: (CustomTheme) -> Void
    /// The drag let go: its last step saved now (`set` is a drag's step, about once a frame).
    private let ended: () -> Void
    var accent: NSColor = .labelColor
    private var specks: [CALayer] = []
    private let face = ThemePickerPanel.Flipped()
    private let faceFill = StillLayer()
    private let grain = StillLayer()
    private let innerShadow = StillShapeLayer()
    private let edge = StillShapeLayer()
    private let pointer = StillLayer()
    private let pointerEdge = StillShapeLayer()
    /// Where the dial is while it turns, between stops (0…1); nil when it isn't dragged.
    private var turn: Double?
    /// The pointer's angle at the drag's previous point, in degrees clockwise from the top.
    private var lastAngle: Double?
    private var tip: ToolTip?

    static let stops = 10
    static let size: CGFloat = 62
    static let ringRadius: CGFloat = 25

    init(app: AppState, theme: @escaping () -> CustomTheme, set: @escaping (CustomTheme) -> Void, ended: @escaping () -> Void) {
      self.theme = theme
      self.set = set
      self.ended = ended
      super.init(frame: .zero)
      wantsLayer = true
      for _ in 0...Self.stops {
        let speck = StillLayer()
        speck.cornerCurve = .circular
        speck.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "cornerRadius": NSNull()]
        layer?.addSublayer(speck)
        specks.append(speck)
      }
      face.wantsLayer = true
      face.layerUsesCoreImageFilters = true
      face.layer?.cornerCurve = .circular
      face.layer?.masksToBounds = true
      addSubview(face)
      for l in [faceFill, grain, innerShadow, edge, pointer, pointerEdge] as [CALayer] {
        l.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "opacity": NSNull(), "transform": NSNull(),
                     "path": NSNull(), "strokeColor": NSNull(), "contents": NSNull(), "cornerRadius": NSNull()]
      }
      face.layer?.addSublayer(faceFill)
      grain.contents = ThemeGrain.tile
      grain.contentsScale = 2
      grain.contentsGravity = .topLeft
      grain.masksToBounds = true
      face.layer?.addSublayer(grain)
      innerShadow.fillColor = nil
      innerShadow.lineWidth = 2
      innerShadow.strokeColor = NSColor.black.withAlphaComponent(0.1).cgColor
      if let blur = CIFilter(name: "CIGaussianBlur") {
        blur.setValue(1, forKey: kCIInputRadiusKey)
        innerShadow.filters = [blur]
      }
      face.layer?.addSublayer(innerShadow)
      edge.fillColor = nil
      edge.lineWidth = 0.5
      face.layer?.addSublayer(edge)
      // The pointer is on the face, not clipped by it.
      pointer.backgroundColor = NSColor.white.cgColor
      pointer.cornerCurve = .circular
      pointer.shadowColor = NSColor.black.cgColor
      pointer.shadowOpacity = 0.15
      pointer.shadowRadius = 1
      pointerEdge.fillColor = nil
      pointerEdge.lineWidth = 1
      pointerEdge.strokeColor = NSColor.black.withAlphaComponent(0.25).cgColor
      pointer.addSublayer(pointerEdge)
      layer?.addSublayer(pointer)
      pointer.shadowOffset = Shadow.offset(down: 0.5, for: pointer)
      setAccessibilityElement(true)
      setAccessibilityRole(.slider)
      setAccessibilityLabel("Grain")
      setAccessibilityIdentifier("themePicker.grain")
      ViewAnchors.tag(self, "themePicker.grain")
      tip = ToolTip(on: self, app: app, text: { "Grain" })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var value: Double { theme().grain }
    /// The stop the value sits on (a value saved between stops shows on the nearest).
    private var stop: Int { Int((value * Double(Self.stops)).rounded()) }

    /// Radians clockwise from the top for a dial value 0…1 (−135° … 135°, the gap at the bottom).
    static func angle(for value: Double) -> Double { (value * 270 - 135) * .pi / 180 }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let c = CGPoint(x: Self.size / 2, y: Self.size / 2)
      let stop = self.stop
      for (step, speck) in specks.enumerated() {
        let angle = Self.angle(for: Double(step) / Double(Self.stops))
        let lit = step > 0 && step <= stop
        let d: CGFloat = lit && step == stop ? 6 : 4
        speck.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        speck.cornerRadius = d / 2
        speck.position = CGPoint(x: c.x + CGFloat(sin(angle)) * Self.ringRadius, y: c.y - CGFloat(cos(angle)) * Self.ringRadius)
        speck.backgroundColor = (lit ? accent : NSColor.labelColor.opacity(0.25)).cgColor(in: appearance)
      }
      // The face.
      let faceRect = CGRect(x: c.x - 18, y: c.y - 18, width: 36, height: 36)
      face.frame = faceRect
      face.layer?.cornerRadius = 18
      let local = CGRect(x: 0, y: 0, width: 36, height: 36)
      faceFill.frame = local
      faceFill.cornerRadius = 18
      faceFill.backgroundColor = NSColor.labelColor.opacity(0.08).cgColor(in: appearance)
      grain.frame = local
      grain.opacity = Float(0.2 + 0.4 * value)
      // `Circle().stroke(black 10 %, lineWidth: 2).blur(radius: 1).offset(y: 0.5)`, clipped by the face.
      innerShadow.frame = local.offsetBy(dx: 0, dy: 0.5)
      innerShadow.path = CGPath(ellipseIn: local, transform: nil)
      edge.frame = local
      edge.path = CGPath(ellipseIn: local.insetBy(dx: 0.25, dy: 0.25), transform: nil)
      edge.strokeColor = NSColor.labelColor.opacity(0.12).cgColor(in: appearance)
      // The pointer: 9 pt up from the face's middle, turned about it.
      let angle = CGFloat(Self.angle(for: Double(stop) / Double(Self.stops)))
      pointer.bounds = CGRect(x: 0, y: 0, width: 5, height: 12)
      pointer.cornerRadius = 2.5
      pointer.position = c
      pointerEdge.frame = pointer.bounds
      pointerEdge.path = CGPath(roundedRect: pointer.bounds.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 2, cornerHeight: 2, transform: nil)
      // Rotated about the face's center (the layer's position), after its 9 pt offset up.
      var t = CATransform3DMakeRotation(angle, 0, 0, 1)
      t = CATransform3DTranslate(t, 0, -9, 0)
      pointer.transform = t
      setAccessibilityValue("\(stop) of \(Self.stops)")
    }

    /// `contentShape(Circle())`.
    override func hitTest(_ point: NSPoint) -> NSView? {
      guard let superview else { return nil }
      let local = convert(point, from: superview)
      return hypot(local.x - Self.size / 2, local.y - Self.size / 2) <= Self.size / 2 ? self : nil
    }

    private func drag(_ event: NSEvent) {
      let location = convert(event.locationInWindow, from: nil)
      let dx = Double(location.x - Self.size / 2), dy = Double(location.y - Self.size / 2)
      // Near the center the angle swings wildly: ignore those points, and pick up again from the next one outside.
      guard dx * dx + dy * dy > 36 else { lastAngle = nil; return }
      let angle = atan2(dx, -dy) * 180 / .pi
      defer { lastAngle = angle }
      let start = turn ?? value
      guard let last = lastAngle else { turn = start; return }
      // How far it turned since the last point, the short way round: crossing the gap at the bottom is a small turn,
      // never a jump from 10 to 0. The dial stops at both ends; turning back moves it again at once.
      var delta = angle - last
      if delta > 180 { delta -= 360 } else if delta < -180 { delta += 360 }
      let position = min(1, max(0, start + delta / 270))
      turn = position
      let snapped = (position * Double(Self.stops)).rounded() / Double(Self.stops)
      if snapped != value {
        var next = theme()
        next.grain = snapped
        set(next)
        ThemePickerContent.haptic()
        needsLayout = true
      }
    }

    // Pointer action: theme-drag
    override func mouseDown(with event: NSEvent) { turn = value; drag(event) }
    // Pointer action: theme-drag
    override func mouseDragged(with event: NSEvent) { if turn != nil { drag(event) } }
    // Pointer action: theme-drag
    override func mouseUp(with event: NSEvent) { endDrag(); ended() }

    func endDrag() {
      turn = nil
      lastAngle = nil
    }

    private func step(_ by: Int) -> Bool {
      let next = min(Self.stops, max(0, stop + by))
      var theme = self.theme()
      theme.grain = Double(next) / Double(Self.stops)
      set(theme)
      needsLayout = true
      return true
    }

    override func accessibilityPerformIncrement() -> Bool { step(1) }
    override func accessibilityPerformDecrement() -> Bool { step(-1) }
  }

  // MARK: - Buttons

  /// A plain icon button of the picker (`.buttonStyle(.plain)` round an `Image(systemName:)` at a size and weight, in its
  /// frame): the symbol centered in the color the caller gives (which shows whether it's enabled), on an optional chip;
  /// acts on a click released inside it, not while disabled.
  final class IconButton: PickerButton {
    var color: NSColor = .labelColor
    var chip: NSColor?
    var chipRadius: CGFloat = 0
    private let symbol: String
    private let pointSize: CGFloat
    private let weight: NSFont.Weight
    private let glyph = StillLayer()
    private let chipLayer = StillLayer()

    init(symbol: String, pointSize: CGFloat, weight: NSFont.Weight) {
      self.symbol = symbol
      self.pointSize = pointSize
      self.weight = weight
      super.init(frame: .zero)
      wantsLayer = true
      chipLayer.cornerCurve = .continuous
      for l in [chipLayer, glyph] {
        l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "cornerRadius": NSNull()]
        layer?.addSublayer(l)
      }
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      Pointer.button(self) { [weak self] in self?.isEnabled ?? false }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      chipLayer.frame = bounds
      chipLayer.cornerRadius = chipRadius
      chipLayer.backgroundColor = (chip ?? .clear).cgColor(in: appearance)
      guard let image = SymbolImages.image(symbol, pointSize: pointSize, weight: weight, color: color, appearance: appearance,
                                          scale: window?.backingScaleFactor ?? 2) else { return }
      image.apply(to: glyph)
      glyph.bounds = CGRect(origin: .zero, size: image.size)
      glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
      setAccessibilityEnabled(isEnabled)
    }
  }

  // MARK: - Helpers

  /// `CustomTheme.neonRisk` (internal to DewCore, the same maths): 0…1, how neon a hue gets at full HSLuv saturation
  /// (greens round 130°; violet to magenta, all of 285°…335°).
  static func neonRisk(hue: Double) -> Double {
    let magenta = min(1, max(0, 1 - (abs(CustomTheme.hueDistance(hue, 310)) - 25) / 20))
    return min(1, max(bump(hue, center: 130, width: 45), magenta))
  }

  /// `CustomTheme.bump`: 1 at `center`, falling to 0 `width` degrees away round the hue circle.
  static func bump(_ hue: Double, center: Double, width: Double) -> Double {
    let h = hue.truncatingRemainder(dividingBy: 360)
    var d = abs((h < 0 ? h + 360 : h) - center)
    if d > 180 { d = 360 - d }
    return max(0, 1 - d / width)
  }
}

