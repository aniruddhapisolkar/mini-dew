import AppKit
import DewCore
import QuartzCore

// The Sync step: its column on the left (what syncs and its switch), two Macs syncing on the right.

// MARK: - The column

/// Every Mac, in sync: the Sync switch (auto-sync's Workspaces & Pages, applied when the person leaves the step:
/// `OnboardingSystem.applySyncChoice`), then "What syncs" 20 pt under it as the AI step's 44 pt rows 8 apart
/// (`SetupAIGroupRow`), with no line under them. The rows dim to 45 % while the switch is off, as the
/// AI step's do.
@MainActor
final class SyncColumn: SetupPageColumn {
  /// What live sync carries, in a line each.
  static let synced: [(symbol: String, title: String, detail: String)] = [
    ("rectangle.stack", "Workspaces & pages", "Your folders and pages, as you left them"),
    ("clock.arrow.circlepath", "History", "Find what you saw on any Mac"),
    ("slider.horizontal.3", "Settings & shortcuts", "Your look, search and keys"),
  ]

  private let toggle: SetupSettingRow
  private let rows = SetupBox()
  private var shownOn: Bool?

  init(app: AppState, system: OnboardingSystem) {
    toggle = SetupSettingRow(id: "setup.sync.toggle", title: "Sync", state: SyncColumn.toggleState(system)) { [weak system] in
      guard let system else { return }
      system.setSync(!system.syncOn)
    }
    let primary = SetupPrimaryButton(title: "Continue") { [weak system] in
      guard let system else { return }
      Task { await system.model.next() }
    }
    super.init(app: app, system: system, title: "Every Mac, in sync", subtitle: "", primary: primary, secondary: .later(system))
    let groupRows = SyncColumn.synced.map { SetupAIGroupRow(symbol: $0.symbol, title: $0.title, detail: $0.detail) }
    for row in groupRows { rows.addSubview(row) }
    let label = SetupSectionLabel("What syncs")
    // Deliberately no line under the rows explaining how sync works.
    let toggle = self.toggle, rows = self.rows
    let stack = SetupStack(parts: [toggle, label, rows]) { width in
      var out: [(NSView, CGRect)] = [(toggle, CGRect(x: 0, y: 0, width: width, height: SetupMetrics.settingRowHeight))]
      var y: CGFloat = SetupMetrics.settingRowHeight + 20
      let lh = label.height(width: width)
      out.append((label, CGRect(x: 0, y: y, width: width, height: lh)))
      y += lh
      for (k, row) in groupRows.enumerated() { row.frame = CGRect(x: 0, y: CGFloat(k) * (SetupMetrics.groupRowHeight + 8), width: SetupMetrics.columnWidth, height: SetupMetrics.groupRowHeight) }
      let gh = CGFloat(groupRows.count) * SetupMetrics.groupRowHeight + CGFloat(max(0, groupRows.count - 1)) * 8
      out.append((rows, CGRect(x: 0, y: y, width: width, height: gh)))
      return (out, y + gh)
    }
    setContent(stack, animation: nil)
    start()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private static func toggleState(_ system: OnboardingSystem) -> SetupSettingRow.State {
    let on = system.syncOn
    return .init(detail: "", toggle: on, symbol: on ? "arrow.triangle.2.circlepath" : "pause.circle",
                 symbolColor: on ? .accentMain : .secondaryLabelColor)
  }

  override func readState() {
    super.readState()
    _ = system.syncOn
  }

  override func refresh(animation: Animation?) {
    super.refresh(animation: animation)
    toggle.update(Self.toggleState(system), animation: animation)
    let on = system.syncOn
    guard on != shownOn, let layer = rows.layer else { return }
    // As the AI step's groups: at once the first time, then ease-in-out 0.2 s at the app's length.
    let animated = shownOn != nil
    shownOn = on
    LayerMotion.set(layer, "opacity", to: on ? 1 : 0.45, animation: animated ? Motion.scaled(.easeInOut(duration: 0.2)) : nil, gated: false)
  }
}

// MARK: - The wait for the key

/// The short setup on a Mac whose account syncs encrypted, before another Mac lets it in (`OnboardingPage.joinSync`): what
/// to do on the other Mac, then the digits both show once it answers (its place while it hasn't), the two Macs syncing
/// on the right. It moves on by itself once the key comes (`OnboardingModel.keyWaitEnded`). Its main action waits
/// (Waiting for your other Mac, at 55 %) or asks again; Skip for now turns sync off on this Mac and goes on
/// (`OnboardingSystem.skipKeyWait`). A line under the box, "Lost your other Mac? Use recovery code", puts the code's field
/// in the digits' place (the recovery code page's words and checks), its main action Use code; the line then reads
/// "Have your other Mac? Use it instead", which goes back to the digits. While the field shows, the window is kept out of other apps' screen captures, as on the page.
@MainActor
final class SyncJoinColumn: SetupPageColumn, NSTextFieldDelegate {
  static let title = "Sync this Mac"
  static let skip = "Skip for now"
  /// The line under the box: its plain words, then the link's.
  static let lostMac = "Lost your other Mac?"
  static let useCode = "Use recovery code"
  static let haveMac = "Have your other Mac?"
  static let useMac = "Use it instead"

  /// The words under the title: that the data is encrypted, then the page's line (where to look on the other Mac, then
  /// what to check there).
  static func line(_ ask: LiveKeyRequests.Ask) -> String {
    switch ask {
    case .none, .waiting(nil): return "Your synced data is encrypted. \(KeyAskText.pageLine(ask))"
    default: return KeyAskText.pageLine(ask)
    }
  }

  private let box = SetupSelectableCard(selected: false, cornerRadius: 12)
  private let digits = SetupText.line(KeyAskText.noDigits, size: 20, weight: .medium, design: .monospaced, color: .secondaryLabelColor)
  private let field = NSTextField()
  private let failure = SetupText.wrapping("", size: 12.5, color: .alert)
  private let codeLead = SetupText.line(SyncJoinColumn.lostMac, size: 13, color: .secondaryLabelColor)
  private let codeWords = SetupText.line(SyncJoinColumn.useCode, size: 13, weight: .semibold, color: SetupColors.accent)
  private let codeLink: SetupHostButton
  private let macLead = SetupText.line(SyncJoinColumn.haveMac, size: 13, color: .secondaryLabelColor)
  private let macWords = SetupText.line(SyncJoinColumn.useMac, size: 13, weight: .semibold, color: SetupColors.accent)
  private let macLink: SetupHostButton
  private var shownCode: Bool?

  init(app: AppState, system: OnboardingSystem) {
    let primary = SetupPrimaryButton(title: KeyAskText.waitingStatus, disabled: true, id: "setup.joinSync.primary") {}
    let skip = SetupSecondaryButton(title: Self.skip, id: "setup.joinSync.skip") { [weak system] in system?.skipKeyWait() }
    codeLink = Self.link(codeWords, id: "setup.joinSync.useCode", label: Self.useCode) { [weak system] in system?.joinUsesCode = true }
    macLink = Self.link(macWords, id: "setup.joinSync.useMac", label: "Use your other Mac") { [weak system] in system?.joinUsesCode = false }
    super.init(app: app, system: system, title: Self.title, subtitle: "", primary: primary, secondary: skip)
    digits.alignment = .center
    field.placeholderString = RecoveryCodePageModel.entryPlaceholder
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    DewType.track(field, 15, design: .monospaced)
    field.delegate = self
    box.addSubview(digits)
    box.addSubview(field)
    ViewAnchors.tag(box, "setup.joinSync.box")
    ViewAnchors.tag(failure, "setup.joinSync.codeError")
    let box = self.box, digits = self.digits, field = self.field, failure = self.failure
    let lines = [(codeLead, codeWords, codeLink), (macLead, macWords, macLink)]
    let stack = SetupStack(parts: [box, failure, codeLead, codeLink, macLead, macLink]) { width in
      let h = DewType.height(56)
      let size = SetupText.size(digits)
      SetupText.place(digits, x: 0, y: (h - size.height) / 2, width: width)
      let fieldH = ceil(field.intrinsicContentSize.height)
      field.frame = CGRect(x: 14, y: (h - fieldH) / 2, width: width - 28, height: fieldH)
      var out: [(NSView, CGRect)] = [(box, CGRect(x: 0, y: 0, width: width, height: h))]
      var total = h
      if !failure.isHidden {
        let fh = SetupText.height(failure, width: width)
        out.append((failure, CGRect(x: -2, y: h + 10, width: width + 4, height: fh)))
        total += 10 + fh
      }
      // The line, 12 under: its plain words, then the link's a space after them.
      for (lead, words, link) in lines where !link.isHidden {
        let ls = SetupText.size(lead), ws = SetupText.size(words)
        out.append((lead, CGRect(x: -2, y: total + 12, width: ls.width + 4, height: ls.height)))
        out.append((link, CGRect(x: ls.width + 4 - 2, y: total + 12, width: ws.width + 4, height: ws.height)))
        total += 12 + ls.height
      }
      return (out, total)
    }
    setContent(stack, animation: nil)
    start()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private var ask: LiveKeyRequests.Ask { app.liveSync?.keyRequests.ask ?? .none }

  override func readState() {
    super.readState()
    _ = ask
    _ = system.joinUsesCode
    if let code = system.joinCode {
      _ = code.entry
      _ = code.entryError
      _ = code.using
    }
  }

  override func refresh(animation: Animation?) {
    super.refresh(animation: animation)
    let usesCode = system.joinUsesCode
    codeLink.isHidden = usesCode
    codeLead.isHidden = usesCode
    macLink.isHidden = !usesCode
    macLead.isHidden = !usesCode
    if usesCode, let code = system.joinCode {
      titleView.update(title: Self.title, subtitle: RecoveryCodePageModel.entryLine)
      digits.isHidden = true
      field.isHidden = false
      box.isHidden = false
      if field.stringValue != code.entry { field.stringValue = code.entry }
      failure.stringValue = code.entryError ?? ""
      failure.isHidden = code.entryError == nil
      primary.update(title: RecoveryCodePageModel.useCode, progress: nil, action: { [weak self] in self?.use() }, animation: animation)
      primary.disabled = !code.canUse
    } else {
      showDigits(animation: animation)
    }
    content.needsLayout = true
    needsLayout = true
    if shownCode != usesCode {
      let first = shownCode == nil
      shownCode = usesCode
      setSharing(hidden: usesCode && !AppDelegate.isAutomatedRun)
      if usesCode, !first { window?.makeFirstResponder(field) }
    }
  }

  private func showDigits(animation: Animation?) {
    let ask = self.ask
    titleView.update(title: Self.title, subtitle: Self.line(ask))
    // The digits once a Mac answered, their place while it waits (or before it asked); none after.
    var shown: String?
    var waiting = false
    if case .waiting(let d) = ask { shown = d.map(SyncJoin.display); waiting = true }
    field.isHidden = true
    failure.isHidden = true
    digits.isHidden = false
    box.isHidden = !(waiting || ask == .none)
    digits.stringValue = shown ?? KeyAskText.noDigits
    digits.textColor = shown == nil ? .secondaryLabelColor : .labelColor
    digits.setAccessibilityLabel(shown.map { "Numbers: \($0)" } ?? "No numbers yet")
    let asks = KeyAskText.canAskAgain(ask)
    primary.update(title: asks || ask == .limited ? KeyAskText.askTitle(ask) : KeyAskText.waitingStatus, progress: nil,
                   action: { [weak app] in app?.askAgainForKey() }, animation: animation)
    primary.disabled = !asks
  }

  private func use() {
    guard let code = system.joinCode, code.canUse else { return }
    Task { await code.use() }
  }

  /// The line's link: its words in the accent, dimmed while pressed (the quiet press), one press per click.
  private static func link(_ words: NSTextField, id: String, label: String, action: @escaping () -> Void) -> SetupHostButton {
    // Design exception C2, K1 (X21): a link in the accent inside the line's words, not a quiet button; no setup step
    // had one.
    let button = SetupHostButton(press: .quiet, child: words, action: action)
    button.guardsRepeatClick = true
    button.setAccessibilityLabel(label)
    ViewAnchors.tag(button, id)
    return button
  }

  // MARK: The code's field

  func controlTextDidChange(_ note: Notification) {
    system.joinCode?.entry = field.stringValue
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
    use()
    return true
  }

  private var previousSharing: NSWindow.SharingType?
  private weak var sharingWindow: NSWindow?

  private func setSharing(hidden: Bool) {
    if hidden, let window {
      if previousSharing == nil {
        previousSharing = window.sharingType
        sharingWindow = window
      }
      window.sharingType = .none
    } else if let previous = previousSharing {
      sharingWindow?.sharingType = previous
      previousSharing = nil
      sharingWindow = nil
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil, system.joinUsesCode { setSharing(hidden: !AppDelegate.isAutomatedRun) }
  }

  override func removeFromSuperview() {
    setSharing(hidden: false)
    super.removeFromSuperview()
  }
}

// MARK: - The picture

/// The same pixel-art sky, window proportions and glass frame hold both kinds of transfer.
@MainActor
class SetupSkyPicture: NSView {
  let holder = SetupDecor()
  private let shadowView = CardShadow(style: .glassPanel)
  private let glass: PanelGlass
  /// The clouds, clipped to the frame's corners, drawn as the new page draws its picture (aspect fill, no smoothing).
  private let sky = SetupDecor()
  private let skyPicture = StillLayer()

  init(app: AppState) {
    glass = PanelGlass(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(holder)
    holder.addSubview(shadowView)
    glass.fillColor = .staticBackground
    holder.addSubview(glass)
    holder.addSubview(sky)
    sky.wantsLayer = true
    sky.layer?.masksToBounds = true
    sky.layer?.cornerCurve = .continuous
    skyPicture.contentsGravity = .resize
    skyPicture.magnificationFilter = .nearest
    skyPicture.minificationFilter = .nearest
    sky.layer?.addSublayer(skyPicture)
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func accessibilityChildren() -> [Any]? { [] }

  override func layout() {
    super.layout()
    let size = SetupPreviewSpec.windowSize
    let scale = max(0.0001, min(bounds.width / size.width, bounds.height / size.height))
    let w = size.width * scale, h = size.height * scale
    holder.frame = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    let local = holder.bounds
    let radius = 16 * scale
    shadowView.frame = local
    shadowView.show([CardShadow.Card(rect: local, cornerRadius: radius, coverRadius: radius)], animation: nil)
    glass.frame = local
    glass.cornerRadius = radius
    let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let art = NewPageBackdrop.lavenderSky.look(dark: dark).picture
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    sky.frame = local
    sky.layer?.cornerRadius = radius
    skyPicture.contents = art?.image
    if let art {
      // Its edges on the screen's pixels, as the new page places it (`NewPage.filledFrame`).
      skyPicture.frame = NewPage.filledFrame(width: art.image.width, height: art.image.height, in: local,
                                             scale: window?.backingScaleFactor ?? 2)
    }
    CATransaction.commit()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }
}

/// Two Macs syncing, on the right of the Sync step: the app picture's glass frame (`SetupAppPreview`'s: the window's
/// size scaled to fit, 16 × scale corners, the floating panel's shadow) filled with the clouds picture (Lavender to sky's
/// dithered art, light or dark with the window: sync goes through the cloud), with this Mac and another side by side, and two
/// lanes of dots between them, the top one going right, the bottom one left. While sync is on, each lane's dots light up
/// in turn in the accent (a 1.6 s loop); off, they stop and go gray and quiet. Loops pause with Reduce Motion or
/// animations off (design rule M7): the dots stay lit. Hidden from VoiceOver and from clicks.
@MainActor
final class SetupSyncPicture: SetupSkyPicture {
  static let dotsPerLane = 7
  /// The loop's period, and the share of it a dot stays lit.
  static let period: CFTimeInterval = 1.6

  private(set) var on: Bool
  /// The laptops' screens, solid in the window's own color so the clouds don't show through them: under the glyphs,
  /// filling the hole each one draws around.
  private let screensView = SetupDecor()
  private let screens = [SetupLayers.quiet(CALayer()), SetupLayers.quiet(CALayer())]
  private let left = SetupSymbol("laptopcomputer", pointSize: 80, weight: .light, color: .secondaryLabelColor)
  private let right = SetupSymbol("laptopcomputer", pointSize: 80, weight: .light, color: .secondaryLabelColor)
  private let leftLabel = SetupText.line("This Mac", size: 12.5, weight: .medium, color: .labelColor)
  private let rightLabel = SetupText.line("Your other Macs", size: 12.5, weight: .medium, color: .labelColor)
  /// Both lanes, faded as one when sync turns off: a view of their own over the glass (a layer added straight to the
  /// holder's went under its subviews' layers, behind the glass).
  private let lanesView = SetupDecor()
  private var lanes: CALayer { lanesView.layer! }
  private var dots: [(layer: CALayer, lane: Int, index: Int)] = []

  init(app: AppState, on: Bool) {
    self.on = on
    super.init(app: app)
    holder.addSubview(screensView)
    for screen in screens {
      screen.cornerCurve = .continuous
      screen.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
      screensView.layer?.addSublayer(screen)
    }
    for view in [left, right] as [NSView] { holder.addSubview(view) }
    holder.addSubview(leftLabel)
    holder.addSubview(rightLabel)
    holder.addSubview(lanesView)
    for lane in 0..<2 {
      for index in 0..<Self.dotsPerLane {
        let dot = SetupLayers.quiet(CALayer())
        lanes.addSublayer(dot)
        dots.append((dot, lane, index))
      }
    }
    lanes.opacity = on ? 1 : 0.5
    for layer in macLayers { layer.opacity = on ? 1 : Self.offMacs }
    // Reduce Motion turned on or off while it shows: the loop stops or starts (as the setup spinner, `PreviewOverlays`).
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged),
                                                      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }

  /// On the next turn of the run loop: `Motion.reduceMotion`'s cache follows the same notice, maybe after this one.
  @objc private func displayOptionsChanged() { DispatchQueue.main.async { [weak self] in self?.updateLoop() } }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The Macs and their names, quieter while sync is off.
  private static let offMacs: Float = 0.6
  private var macLayers: [CALayer] { [screensView, left, right, leftLabel, rightLabel].compactMap { ($0 as NSView).layer } }

  /// The loop plays: on, in a window, with animations allowed and Reduce Motion off.
  private var loops: Bool {
    on && window != nil && Motion.animationsAllowed && !Motion.reduceMotion && AnimationPolicy.app.enabled
  }

  /// The switch changed: the lanes fade (ease-in-out 0.2 s at the app's length), the loop starts or stops.
  func setOn(_ value: Bool, animated: Bool) {
    guard value != on else { return }
    on = value
    let motion = animated ? Motion.scaled(.easeInOut(duration: 0.2)) : nil
    LayerMotion.set(lanes, "opacity", to: value ? 1 : 0.5, animation: motion, gated: false)
    for layer in macLayers { LayerMotion.set(layer, "opacity", to: value ? 1 : CGFloat(Self.offMacs), animation: motion, gated: false) }
    colorDots()
    updateLoop()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    updateLoop()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    colorDots()
  }

  override func layout() {
    super.layout()
    let local = holder.bounds
    let scale = local.width / SetupPreviewSpec.windowSize.width
    // The Macs at 23 % and 77 % across, a little above the middle, their names 10 pt under them: each
    // 120 pt in the window's points, scaled with it.
    let point = (120 * scale).rounded()
    for symbol in [left, right] where symbol.pointSize != point { symbol.pointSize = point }
    let laptop = left.intrinsicContentSize
    let midY = local.height * 0.46
    for (view, x) in [(left, local.width * 0.23), (right, local.width * 0.77)] {
      view.frame = CGRect(x: x - laptop.width / 2, y: midY - laptop.height / 2, width: laptop.width, height: laptop.height)
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    screensView.frame = local
    var screenColor = NSColor.staticBackground.cgColor
    effectiveAppearance.performAsCurrentDrawingAppearance { screenColor = NSColor.staticBackground.cgColor }
    for (screen, view) in zip(screens, [left, right]) {
      view.layoutSubtreeIfNeeded()
      guard let hole = view.hole() else { screen.isHidden = true; continue }
      // One pixel under the glyph's softened edge all round, so no cloud shows in a seam.
      let px = 1 / (window?.backingScaleFactor ?? 2)
      screen.isHidden = false
      screen.frame = hole.rect.offsetBy(dx: view.frame.minX, dy: view.frame.minY).insetBy(dx: -px, dy: -px)
      screen.cornerRadius = hole.corner * 2
      screen.backgroundColor = screenColor
    }
    CATransaction.commit()
    for (label, view) in [(leftLabel, left), (rightLabel, right)] {
      let s = SetupText.size(label)
      SetupText.place(label, x: view.frame.midX - s.width / 2, y: view.frame.maxY + 10, width: s.width)
    }

    // The lanes between the screens: from 14 pt past one laptop's edge to 14 pt before the other's, level with the
    // screens' middle, 20 pt apart.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    lanesView.frame = local
    let start = left.frame.maxX + 14, end = right.frame.minX - 14
    let screenMid = left.frame.minY + laptop.height * 0.4
    let d: CGFloat = 9
    let step = Self.dotsPerLane > 1 ? (end - start - d) / CGFloat(Self.dotsPerLane - 1) : 0
    for (dot, lane, index) in dots {
      let y = screenMid + (lane == 0 ? -10 : 10) - d / 2
      dot.frame = CGRect(x: start + CGFloat(index) * step, y: y, width: d, height: d)
      dot.cornerRadius = d / 2
    }
    CATransaction.commit()
    colorDots()
  }

  private func colorDots() {
    var color: CGColor = SetupColors.accent.cgColor
    if !on { effectiveAppearance.performAsCurrentDrawingAppearance { color = NSColor.tertiaryLabelColor.cgColor } }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for dot in dots { dot.layer.backgroundColor = color }
    CATransaction.commit()
  }

  /// Each dot dim (22 %) and lit (100 %) in turn: a dot's light rises and falls over 30 % of the loop, the next dot on its
  /// lane 8 % of the loop later, the top lane from the left, the bottom one from the right.
  private func updateLoop() {
    for dot in dots { dot.layer.removeAnimation(forKey: "dew.sync") }
    guard loops else {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      for dot in dots { dot.layer.opacity = 1 }
      CATransaction.commit()
      return
    }
    let now = CACurrentMediaTime()
    for (layer, lane, index) in dots {
      layer.opacity = 0.22
      let order = lane == 0 ? index : Self.dotsPerLane - 1 - index
      let pulse = CAKeyframeAnimation(keyPath: "opacity")
      pulse.values = [0.22, 1, 0.22, 0.22]
      pulse.keyTimes = [0, 0.15, 0.3, 1]
      // motion: a loop keeps its designed period (design rule M1).
      pulse.duration = Self.period
      pulse.repeatCount = .infinity
      // motion: the loop's phase, in parts of its designed period.
      pulse.beginTime = layer.convertTime(now, from: nil) - Self.period + Double(order) * Self.period * 0.08
      pulse.isRemovedOnCompletion = false
      layer.add(pulse, forKey: "dew.sync")
    }
  }
}
