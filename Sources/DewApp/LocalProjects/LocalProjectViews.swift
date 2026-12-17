import AppKit
import DewCore

// The title pill's project button and its card (LocalProjects/LocalProjectViews.swift's `LocalProjectChip` and
// `LocalProjectCard`, in AppKit). The button: a mark and the project's state, never its
// name (`LocalProjectButton`), 22 pt tall in a 30 pt slot, 7 pt corners, the primary at 5 % (8 % hovered, the accent at
// 14 % while its card shows), the icon's ink (the accent at 90 % hovered or open), pressed in to 0.96. Its card: a
// `DewPopover` 360 pt wide, 14 pt in.

/// The project button (`LocalProjectChip`).
@MainActor
final class LocalProjectChip: NSView {
  /// Enabled to an assistive app (`NSView`'s own answer reads as dimmed); it's never disabled.
  override func isAccessibilityEnabled() -> Bool { true }
  private let app: AppState
  let side: Bool
  var tab: BrowserTab? { didSet { if tab !== oldValue { closeCard() } } }
  var ink: ToolbarInk? { didSet { if ink != oldValue { needsLayout = true } } }
  var accent: NSColor = .accentMain { didSet { if accent != oldValue { needsLayout = true } } }
  /// What it shows, as the pill last read it.
  var label: LocalProjectChipLabel? { didSet { if label != oldValue { applyLabel() } } }
  /// A watched page's errors: a red "2 errors" after the label.
  var errors = 0 { didSet { if errors != oldValue { applyErrors() } } }

  private let plate = CALayer()
  private let mark = NSImageView()
  private let words = Label(labelWithString: "")
  private let dot = CALayer()
  /// A server Dew runs for it: green while it runs, red once it ended with an error, before the mark.
  private let serverDot = ChipServerDot()
  private let badge = ErrorsBadge()
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?
  /// macOS's prompt for a guarded folder closed the card: it opens again once the folder's been read (or refused).
  private var reopenObservation: StateObservation?
  private var popover: DewPopover?
  private var card: LocalProjectCard?
  private weak var cardAnchor: NSView?

  init(app: AppState, side: Bool) {
    self.app = app
    self.side = side
    super.init(frame: .zero)
    wantsLayer = true
    plate.cornerRadius = LocalProjectButtonMetrics.cornerRadius
    plate.cornerCurve = .continuous
    plate.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(plate)
    mark.imageScaling = .scaleNone
    words.font = LocalProjectButtonMetrics.font
    words.lineBreakMode = .byTruncatingMiddle
    words.maximumNumberOfLines = 1
    addSubview(mark)
    addSubview(words)
    // The button's name is the label: its glyph and words aren't elements of their own.
    mark.setAccessibilityElement(false)
    words.setAccessibilityElement(false)
    dot.cornerRadius = 3
    dot.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(dot)
    serverDot.isHidden = true
    addSubview(serverDot)
    badge.isHidden = true
    addSubview(badge)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityIdentifier("topbar.localProject")
    ViewAnchors.tag(self, side ? "topbar.side.localProject" : "topbar.localProject")
    Pointer.button(self)
    addGestureRecognizer(TitlebarClickClaim(target: nil, action: nil))
    tip = ToolTip(on: self, app: app) { [weak self] in self?.label.map { [DewToolTip($0.help)] } ?? [] }
    reopenObservation = StateObservation(value: { [weak app] in app?.localProjects.reopenCard }, changed: { [weak self] _ in
      self?.reopenIfAsked()
    })
  }

  /// When `app.localProjects.reopenCard` asks: this page's card opens again unless it's open.
  private func reopenIfAsked() {
    guard let request = app.localProjects.reopenCard, let tab, app.localProjects.reopens(request, for: tab), window != nil else { return }
    app.localProjects.tookReopen()
    if !cardShown { toggleCard() }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  /// A button, not the title bar under it (`TopBarButton`'s): a press opens the card, it doesn't move the window.
  override var mouseDownCanMoveWindow: Bool { false }
  /// The whole button takes the press: its mark and words (which would move the window from the title bar) don't. Fading
  /// out of its row (folded into the "…"), it takes none.
  override func hitTest(_ point: NSPoint) -> NSView? { fade.leaving || super.hitTest(point) == nil ? nil : self }
  override func isAccessibilityElement() -> Bool { super.isAccessibilityElement() && !fade.leaving }

  /// In and out of its pill's row on `.transition(.opacity)`, under the row's curve.
  private let fade = OpacityTransition()
  /// Shown, or on its way in (not gone, not fading out).
  var isShown: Bool { fade.isShown(self) }

  /// Shown or hidden under `animation` (at once without one). Going, its card closes.
  func show(_ on: Bool, animation: Animation?) {
    if !on, isShown { closeCard() }
    fade.show(self, on, animation: animation)
  }
  /// A click while Dew's window isn't key (Dew behind another app) opens the card too.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// Its card is up: from the click that opens it until its close begins (a click flips it at once), so a click while
  /// it fades out opens it again rather than closing a card that's already going.
  private var cardShown: Bool { card != nil }

  private func applyErrors() {
    badge.isHidden = errors == 0
    badge.text = LocalProjectButtonMetrics.errorsText(errors)
    applyAccessibility()
    needsLayout = true
  }

  private func applyAccessibility() {
    setAccessibilityLabel(label.map { LocalProjectButtonMetrics.accessibility($0, errors: errors) })
  }

  private func applyLabel() {
    words.stringValue = label?.text ?? ""
    words.isHidden = label?.text == nil
    applyAccessibility()
    if label == nil { closeCard() }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    // Its card points at all of it as it grows or shrinks (a count appearing), following its button: a click anywhere
    // on it is the button's, which closes the card.
    if let popover, popover.isShown, cardAnchor === self, popover.positioningRect != bounds { popover.positioningRect = bounds }
    guard let label else { return }
    let appearance = effectiveAppearance
    let open = cardShown
    // Unified top bar plate: 28 pt tall, continuous r6, transparent at rest with neutral hover/press/open fills.
    let badgeWidth = LocalProjectButtonMetrics.badgeWidth(errors)
    let plateFrame = CGRect(x: 0, y: (bounds.height - LocalProjectButtonMetrics.height) / 2,
                            width: bounds.width, height: LocalProjectButtonMetrics.height)
    let fillOpacity: Double = pressed ? (ink?.pressPlateOpacity ?? 0.14)
      : open ? (ink?.openPlateOpacity ?? 0.10)
      : hovering ? (ink?.hoverPlateOpacity ?? 0.08) : 0
    plate.frame = plateFrame
    plate.cornerRadius = LocalProjectButtonMetrics.cornerRadius
    plate.backgroundColor = NSColor.labelColor.opacity(fillOpacity).cgColor(in: appearance)
    // Neutral icon ink at rest and hover; accent only while the project card is open.
    let inkColor: NSColor = open ? Ink.accent(accent, on: ink, appearance: appearance)
      : (ink?.strong == true ? NSColor.labelColor : .secondaryLabelColor)
    let config = NSImage.SymbolConfiguration(pointSize: LocalProjectButtonMetrics.markSize(label.mark), weight: .regular)
    // (`label.mark` is the button's mark; `label.server`'s dot is drawn by `serverDot`.)
    mark.image = NSImage(systemSymbolName: label.mark.rawValue, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    mark.contentTintColor = inkColor
    let iconOnly = label.text == nil && label.server == nil && !label.dot && errors == 0
    if iconOnly {
      serverDot.isHidden = true
      dot.isHidden = true
      mark.frame = plateFrame
    } else {
      var x = plateFrame.minX + LocalProjectButtonMetrics.horizontalPadding
      serverDot.isHidden = label.server == nil
      if let server = label.server {
        serverDot.mark = server
        serverDot.frame = CGRect(x: x, y: plateFrame.midY - 3, width: 6, height: 6)
        x += LocalProjectButtonMetrics.dotRoom
      }
      mark.frame = CGRect(x: x, y: plateFrame.minY, width: LocalProjectButtonMetrics.markRoom, height: plateFrame.height)
      x += LocalProjectButtonMetrics.markRoom
      if label.text != nil {
        x += LocalProjectButtonMetrics.spacing
        words.textColor = inkColor
        let room = plateFrame.maxX - LocalProjectButtonMetrics.horizontalPadding - (label.dot ? LocalProjectButtonMetrics.dotRoom : 0) - badgeWidth - x
        let size = words.intrinsicContentSize
        words.frame = CGRect(x: x - TitlePill.textInset, y: plateFrame.midY - ceil(size.height) / 2,
                             width: max(0, min(room, ceil(size.width))) + 2 * TitlePill.textInset, height: ceil(size.height))
        x += min(room, ceil(size.width) - 2 * TitlePill.textInset)
      }
      dot.isHidden = !label.dot
      if label.dot {
        dot.frame = CGRect(x: x + LocalProjectButtonMetrics.spacing, y: plateFrame.midY - 3, width: 6, height: 6)
        dot.backgroundColor = accent.cgColor(in: appearance)
        x += LocalProjectButtonMetrics.dotRoom
      }
      if errors > 0 {
        badge.frame = CGRect(x: x + LocalProjectButtonMetrics.spacing, y: plateFrame.midY - 8, width: badgeWidth - LocalProjectButtonMetrics.spacing, height: 16)
      }
    }
    // Pressed in to 0.97 about its middle, matching unified top bar plates.
    let k: CGFloat = pressed ? 0.97 : 1
    let c = CGPoint(x: bounds.midX, y: bounds.midY)
    layer?.sublayerTransform = CATransform3DConcat(CATransform3DConcat(CATransform3DMakeTranslation(-c.x, -c.y, 0), CATransform3DMakeScale(k, k, 1)),
                                                   CATransform3DMakeTranslation(c.x, c.y, 0))
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    pressed = false
    needsLayout = true
    if bounds.contains(convert(event.locationInWindow, from: nil)) { toggleCard() }
  }

  override func accessibilityPerformPress() -> Bool {
    toggleCard()
    return true
  }
  /// The title pill's context menu, offered to VoiceOver as Show Menu.
  override func accessibilityPerformShowMenu() -> Bool { TitlePill.showMenu(from: self) }
  override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
    selector == #selector(accessibilityPerformShowMenu) ? TitlePill.pill(of: self) != nil : super.isAccessibilitySelectorAllowed(selector)
  }

  /// A click: the card opens under the button (and looks again), or closes.
  /// Its card from `anchor`: itself, or the "…" it folded into (`ProjectFold.folded`).
  func toggleCard(from anchor: NSView? = nil) {
    if cardShown { closeCard(); return }
    guard let tab, let (address, _) = app.localProjects.state(for: tab.url) else { return }
    let card = LocalProjectCard(app: app, tab: tab, address: address) { [weak self] in self?.closeCard() }
    self.card = card
    let anchor = anchor ?? self
    cardAnchor = anchor
    let popover = card.present(from: anchor) { [weak self, weak card] in
      // An earlier card's close doesn't take the one open now.
      guard let self, self.card === card else { return }
      self.card = nil
      self.needsLayout = true
    }
    self.popover = popover
    app.localProjects.cardOpened(for: tab.url, tab: tab.id)
    needsLayout = true
  }

  func closeCard() {
    popover?.close()
    popover = nil
    card = nil
    needsLayout = true
  }
}

/// A watched page's errors on the button: white 11 pt semibold on red at 85 %, a capsule 16 pt tall, 5 pt across
/// (`topbar.localProject.errors`).
@MainActor
final class ErrorsBadge: NSView {
  private let words = Label(labelWithString: "")
  var text = "" { didSet { words.stringValue = text; needsLayout = true } }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    words.font = LocalProjectButtonMetrics.badgeFont
    words.textColor = .white
    words.alignment = .center
    addSubview(words)
    setAccessibilityIdentifier("topbar.localProject.errors")
    ViewAnchors.tag(self, "topbar.localProject.errors")
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    layer?.cornerRadius = bounds.height / 2
    layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.85).cgColor(in: effectiveAppearance)
    let size = words.intrinsicContentSize
    words.frame = CGRect(x: 0, y: (bounds.height - ceil(size.height)) / 2, width: bounds.width, height: ceil(size.height))
  }
}

/// The server dot before the chip's mark (`LocalProjectChip`'s `Circle`), its own view for its E2E frame
/// (`topbar.localProject.running` / `.failed`).
@MainActor
final class ChipServerDot: NSView {
  var mark: LocalProjectChipLabel.ServerMark = .running {
    didSet {
      guard mark != oldValue || !tagged else { return }
      tagged = true
      let id = mark == .running ? "topbar.localProject.running" : "topbar.localProject.failed"
      ViewAnchors.untag(self)
      ViewAnchors.tag(self, id)
      setAccessibilityIdentifier(id)
      needsLayout = true
    }
  }
  private var tagged = false
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.cornerRadius = 3
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    layer?.backgroundColor = (mark == .running ? NSColor.systemGreen : NSColor.systemRed).cgColor(in: effectiveAppearance)
  }
}

/// The project's card (`LocalProjectCard`): where it's served from, the folder in the person's editor, Finder or
/// terminal, its other local pages, its repository and site, the command that starts it, and Open on your phone; while
/// it isn't running, the project remembered for the address; for a page Dew can't place, why.
@MainActor
final class LocalProjectCard: NSView, NSPopoverDelegate {
  private let app: AppState
  private let tab: BrowserTab
  private let address: LocalAddress
  /// The address it opened for.
  private let openedURL: URL?
  private let close: () -> Void
  private var observation: StateObservation?
  private weak var popover: DewPopover?
  private var onClose: (() -> Void)?
  private var showsQR = false

  static let width: CGFloat = 360
  static let inset: CGFloat = 14
  private static let qrID = NSUserInterfaceItemIdentifier("localProject.qr")

  init(app: AppState, tab: BrowserTab, address: LocalAddress, close: @escaping () -> Void) {
    self.app = app
    self.tab = tab
    self.address = address
    openedURL = tab.url
    self.close = close
    super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: 60))
    setAccessibilityIdentifier("localProject.card")
    observation = StateObservation(value: { [weak self] in self?.read() }, changed: { [weak self] _ in self?.rebuild() })
    rebuild()
    // A Text size change: the card made again at the new size (its parts are placed as they're made).
    DewType.observe(self) { [weak self] in self?.rebuild() }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// What it's built from (read under its observation).
  private struct Read: Equatable {
    /// The tab's address: another one closes the card.
    var url: URL?
    var state: LocalProjectState?
    var others: [LocalProjects.OtherPage]
    /// What Start runs while it isn't running, and the server Dew runs for it.
    var plan: DevServerPlan?
    var runID: UUID?
    var phase: DevServers.Phase?
    /// macOS is likely asking about its guarded folder (`LocalProjects.askingShown`): the card says so.
    var asking = false
    /// The project's errors watch and this page's errors, as their rows show them: a repeat's count and time update
    /// its row in place (`PageErrorRow`), so a page throwing in a loop doesn't rebuild the card.
    var watched = false
    var errors: [LocalPageError] = []
  }

  private func read() -> Read {
    let state = app.localProjects.state(for: tab.url)?.state
    var others: [LocalProjects.OtherPage] = []
    if case .found(let found)? = state { others = app.localProjects.otherPages[found.project.folder.path] ?? [] }
    let run = app.localProjects.servers.run(for: state)
    var asking = false
    var watched = false
    if case .found(let found)? = state {
      asking = app.localProjects.askingShown.contains(found.project.folder.path)
      watched = app.localProjects.errors.list.watches(found.project.folder)
    }
    return Read(url: tab.url, state: state, others: others, plan: app.localProjects.startPlan(for: tab.url), runID: run?.id,
                phase: run?.phase, asking: asking, watched: watched,
                errors: (app.localProjects.errors.errors[tab.id] ?? []).map(Self.asShown))
  }

  /// An error as its row is built from: repeated or not, not how often or when last.
  private static func asShown(_ error: LocalPageError) -> LocalPageError {
    var shown = error
    shown.repeats = min(shown.repeats, 2)
    shown.time = .distantPast
    return shown
  }

  /// Start's agreement shows (the first Start of something not agreed to).
  private var asking = false
  /// The page's errors' list, when it shows (kept scrolled across rebuilds).
  private weak var errorsScroll: NSScrollView?

  func present(from anchor: NSView, closed: @escaping () -> Void) -> DewPopover {
    // On the frame's frost (`DewPopoverFallbackFill`): the card has no fill of its own.
    let controller = DewPopoverFallbackFill.controller(self, app: app)
    let popover = DewPopover()
    popover.behavior = staysWhileDewIsBehind ? .semitransient : .transient
    popover.contentViewController = controller
    popover.delegate = self
    self.popover = popover
    onClose = closed
    let dark = app.palette.resolvedColorScheme == .dark
    popover.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    appearance = popover.appearance
    popover.contentSize = frame.size
    popover.show(relativeTo: anchor.bounds, of: anchor, side: .bottom)
    return popover
  }

  /// Closing (its fade has begun): the button's card is gone from here.
  nonisolated func popoverWillClose(_ notification: Notification) {
    MainActor.assumeIsolated {
      onClose?()
      onClose = nil
    }
  }

  nonisolated func popoverDidClose(_ notification: Notification) {
    MainActor.assumeIsolated {
      onClose?()
      onClose = nil
    }
  }

  // MARK: Building

  private var y: CGFloat = 0
  /// Whether the last build showed the QR and Start's agreement (read at the top of `rebuild()`): one that appears now
  /// fades in; one already there stays as it was.
  private var hadQR = false
  private var hadAgreement = false

  private func rebuild() {
    // The tab went to another address: the card goes, rather than showing the new page's state under the old one.
    if tab.url != openedURL {
      close()
      return
    }
    // A new error or Clear rebuilds it: the list stays where it was scrolled.
    let errorsOffset = errorsScroll?.contentView.bounds.origin
    errorsScroll = nil
    hadQR = subviews.contains { $0.identifier == Self.qrID }
    hadAgreement = subviews.contains { $0 is DevServerAgreement }
    subviews.forEach { $0.removeFromSuperview() }
    y = Self.inset
    let read = read()
    // A guarded folder not read yet: opening the card reads it and macOS asks; the card stays beside its prompt
    // (`staysWhileDewIsBehind`), and goes back to closing with Dew once it's read or refused.
    let behavior: NSPopover.Behavior = staysWhileDewIsBehind ? .semitransient : .transient
    if let popover, popover.behavior != behavior { popover.behavior = behavior }
    switch read.state {
    case .found(let found)?: foundBody(found, others: read.others)
    case .cantTell(let reason)?: cantTellBody(reason)
    case .notRunning(let remembered)?: notRunningBody(remembered)
    case .nothing?: notRunningBody(nil)
    case .looking?, nil:
      let label = text("Looking…", size: 13, color: .secondaryLabelColor)
      place(label, top: 6)
    }
    y += Self.inset
    frame.size = CGSize(width: Self.width, height: ceil(y))
    popover?.contentSize = frame.size
    // Tagged after the clear above, which takes its E2E probe (a subview) with the old rows.
    ViewAnchors.tag(self, "localProject.card")
    if let errorsOffset, let scroll = errorsScroll {
      scroll.contentView.scroll(to: errorsOffset)
      scroll.reflectScrolledClipView(scroll.contentView)
    }
  }

  private var contentWidth: CGFloat { Self.width - 2 * Self.inset }

  private var staysWhileDewIsBehind: Bool {
    if case .found(let found)? = app.localProjects.state(for: tab.url)?.state { return found.guardedPlace != nil }
    return false
  }

  private func place(_ view: NSView, top: CGFloat, x: CGFloat = LocalProjectCard.inset, width: CGFloat? = nil) {
    y += top
    let w = width ?? contentWidth
    let h: CGFloat
    if let label = view as? NSTextField {
      h = ceil(label.sizeThatFits(NSSize(width: w, height: .greatestFiniteMagnitude)).height)
    } else if let row = view as? WatchErrorsRow {
      h = row.height(width: w)
    } else {
      h = view.fittingSize.height
    }
    view.frame = CGRect(x: x, y: y, width: w, height: h)
    addSubview(view)
    y += h
  }

  private func text(_ string: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor,
                    lines: Int = 0, mono: Bool = false) -> WrapLabel {
    let label = WrapLabel(wrappingLabelWithString: string)
    label.font = mono ? DewType.font(size, weight: weight, design: .monospaced) : DewType.font(size, weight: weight)
    label.textColor = color
    label.maximumNumberOfLines = lines
    if lines > 0 { label.cell?.truncatesLastVisibleLine = true }
    return label
  }

  /// The glyph and a title, the card's header.
  private func header(_ title: String, size: CGFloat, weight: NSFont.Weight, lines: Int, trailing: NSView? = nil) {
    let row = FlippedView()
    let glyph = ProjectGlyph(size: 18)
    glyph.frame = CGRect(x: 0, y: 0, width: 18, height: 18)
    row.addSubview(glyph)
    let words = text(title, size: size, weight: weight, lines: lines)
    let trailingWidth = trailing.map { min(contentWidth / 2, ceil($0.fittingSize.width)) } ?? 0
    let wordsWidth = min(ceil(words.intrinsicContentSize.width) + 2, contentWidth - 26 - (trailing == nil ? 0 : trailingWidth + 8))
    let wordsHeight = ceil(words.sizeThatFits(NSSize(width: wordsWidth, height: .greatestFiniteMagnitude)).height)
    let height = max(18, wordsHeight)
    glyph.frame.origin.y = (min(height, 22) - 18) / 2
    words.frame = CGRect(x: 26, y: (height - wordsHeight) / 2, width: wordsWidth, height: wordsHeight)
    row.addSubview(words)
    if let trailing {
      let size = trailing.fittingSize
      trailing.frame = CGRect(x: 26 + wordsWidth + 8, y: (height - size.height) / 2, width: trailingWidth, height: size.height)
      row.addSubview(trailing)
    }
    row.frame = CGRect(x: Self.inset, y: y, width: contentWidth, height: height)
    addSubview(row)
    y += height
  }

  private func buttons(_ items: [NSView], top: CGFloat) {
    let row = FlippedView()
    var x: CGFloat = 0
    var height: CGFloat = 0
    for item in items {
      let size = item.fittingSize
      item.frame = CGRect(x: x, y: 0, width: ceil(size.width), height: ceil(size.height))
      row.addSubview(item)
      x += ceil(size.width) + 6
      height = max(height, ceil(size.height))
    }
    y += top
    row.frame = CGRect(x: Self.inset, y: y, width: contentWidth, height: height)
    addSubview(row)
    y += height
  }

  private func section(_ title: String) {
    let label = text(title, size: 11, weight: .semibold, color: .tertiaryLabelColor)
    place(label, top: 12)
    y += 2
  }

  private func divider(top: CGFloat) {
    let line = Hairline()
    y += top
    line.frame = CGRect(x: Self.inset, y: y, width: contentWidth, height: 1)
    addSubview(line)
    y += 1
  }

  // MARK: Found

  private func foundBody(_ found: LocalProjectFound, others: [LocalProjects.OtherPage]) {
    let project = found.project
    var branchChip: NSView?
    if let branch = project.branch {
      let chip = BranchChip(text: found.changed.map { $0 > 0 ? "\(branch) · \($0) changed" : branch } ?? branch)
      chip.setAccessibilityIdentifier("localProject.branch")
      branchChip = chip
    }
    header(project.name, size: 15, weight: .semibold, lines: 1, trailing: branchChip)
    let served = WrapLabel(wrappingLabelWithString: "")
    let words = NSMutableAttributedString(string: "Served by ", attributes: [.font: DewType.font(12), .foregroundColor: NSColor.secondaryLabelColor])
    words.append(NSAttributedString(string: found.tool, attributes: [.font: DewType.font(12, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor]))
    words.append(NSAttributedString(string: " from ", attributes: [.font: DewType.font(12), .foregroundColor: NSColor.secondaryLabelColor]))
    words.append(NSAttributedString(string: project.shortPath, attributes: [.font: DewType.font(11.5, design: .monospaced),
                                                                          .foregroundColor: NSColor.secondaryLabelColor]))
    served.attributedStringValue = words
    served.maximumNumberOfLines = 2
    served.cell?.truncatesLastVisibleLine = true
    served.setAccessibilityIdentifier("localProject.servedBy")
    place(served, top: 6)
    if found.manual {
      let linked = text("Linked by you", size: 11.5, color: .secondaryLabelColor)
      let unlink = CardLinkButton(title: "Unlink") { [weak self] in
        guard let self else { return }
        self.app.localProjects.unlink(self.tab.url)
      }
      buttons([linked, unlink], top: 3)
    }
    if let place = found.guardedPlace, app.localProjects.askingShown.contains(project.folder.path) {
      // Opening the card reads the folder, and it's taking a moment: macOS's prompt for it is up now.
      let asking = text("macOS is asking before Dew reads \(place).", size: 12, color: .secondaryLabelColor)
      asking.setAccessibilityIdentifier("localProject.asking")
      self.place(asking, top: 10)
    } else if let place = found.refusedPlace {
      let refused = text("macOS didn't let Dew read \(place). To allow it: System Settings › Privacy & Security › Files and Folders.",
                         size: 12, color: .secondaryLabelColor)
      refused.setAccessibilityIdentifier("localProject.refused")
      self.place(refused, top: 10)
      buttons([ProjectCardButton(title: "Open Privacy Settings", id: "localProject.privacySettings") {
        if let url = LocalProjectCardContent.filesAndFoldersSettings { NSWorkspace.shared.open(url) }
      }], top: 6)
    }
    actions(project.folder)
    if let run = app.localProjects.servers.run(for: project.folder) {
      let controls = DevServerControls(app: app, run: run, tab: tab, starting: false, close: close)
      y += 10
      controls.fit(width: contentWidth)
      controls.frame.origin = CGPoint(x: Self.inset, y: y)
      addSubview(controls)
      y += controls.height
    }
    if found.guardedPlace == nil { errorsSection(project) }
    if !others.isEmpty {
      section("Pages from this project")
      for page in others {
        let row = ProjectCardRow(title: page.label, detail: page.tool, glyph: ProjectGlyph(size: 16)) { [weak self] in self?.open(page.url) }
        row.setAccessibilityIdentifier("localProject.page.\(page.label)")
        place(row, top: 0)
      }
    }
    let links = LocalProjectCardContent.links(project)
    if !links.isEmpty {
      section("Links")
      for link in links {
        let icon = NSImageView(image: NSImage(systemSymbolName: link.icon, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .labelColor
        place(ProjectCardRow(title: link.title, detail: link.detail, glyph: icon) { [weak self] in self?.open(link.url) }, top: 0)
      }
    }
    if let command = found.command {
      divider(top: 12)
      let row = FlippedView()
      let lead = text("Starts with", size: 12, color: .secondaryLabelColor, lines: 1)
      let words = text(command, size: 11.5, color: .labelColor, lines: 1, mono: true)
      words.lineBreakMode = .byTruncatingMiddle
      words.isSelectable = true
      words.setAccessibilityIdentifier("localProject.command")
      let copy = CardIconButton(symbol: "doc.on.doc", label: "Copy command") { [weak self] in self?.copy(command) }
      let leadWidth = ceil(lead.intrinsicContentSize.width)
      lead.frame = CGRect(x: 0, y: 0, width: leadWidth, height: 18)
      copy.frame = CGRect(x: contentWidth - 20, y: -1, width: 20, height: 20)
      words.frame = CGRect(x: leadWidth + 8, y: 1, width: max(0, contentWidth - leadWidth - 8 - 24), height: 16)
      for view in [lead, words, copy] as [NSView] { row.addSubview(view) }
      row.frame = CGRect(x: Self.inset, y: y + 10, width: contentWidth, height: 18)
      addSubview(row)
      y += 28
    }
    if found.allInterfaces, let ip = ProjectApps.networkAddress() {
      let phoneURL = LocalProjectCardContent.phoneURL(tab.url, host: ip)
      divider(top: 10)
      let icon = NSImageView(image: NSImage(systemSymbolName: "qrcode", accessibilityDescription: nil) ?? NSImage())
      icon.contentTintColor = .labelColor
      let row = ProjectCardRow(title: "Open on your phone", detail: "\(ip):\(address.port)", glyph: icon, mono: true) { [weak self] in
        guard let self else { return }
        // The QR fades in on a 0.2 s ease-out (below).
        withAppAnimation(.easeOut(duration: 0.2)) {
          self.showsQR.toggle()
          self.rebuild()
        }
      }
      row.setAccessibilityIdentifier("localProject.phone")
      ViewAnchors.tag(row, "localProject.phone")
      place(row, top: 10)
      if showsQR, let image = ProjectApps.qrCode(phoneURL, size: 140) {
        let qr = NSImageView(image: image)
        qr.imageScaling = .scaleAxesIndependently
        y += 8
        qr.frame = CGRect(x: (Self.width - 140) / 2, y: y, width: 140, height: 140)
        ViewAnchors.tag(qr, "localProject.qr")
        addSubview(qr)
        // Its insertion (`.opacity`) when the toggle shows it; a rebuild with it already shown keeps it there.
        qr.identifier = Self.qrID
        if !hadQR { LayerMotion.fadeIn(qr, animation: AnimationTransaction.current) }
        y += 140
      }
    }
  }

  private var defaults: UserDefaults { app.services.machineDefaults }

  /// Open in the editor (the others in a menu), Finder, the terminal.
  private func actions(_ folder: URL) {
    let editors = ProjectApps.editors
    let terminals = ProjectApps.terminals
    var items: [NSView] = []
    if let editor = ProjectApps.preferred(editors, key: ProjectApps.editorKey, defaults: defaults) {
      items.append(ProjectCardButton(title: "Open in \(editor.name)", id: "localProject.openEditor", icon: editor.url) { [weak self] in
        guard let self else { return }
        ProjectApps.open(folder, with: editor, key: ProjectApps.editorKey, defaults: self.defaults)
        self.close()
      })
      if editors.count > 1 {
        items.append(CardMenuButton(label: "Open in another editor", items: editors.map { other in
          .button(other.name) { [weak self] in
            guard let self else { return }
            ProjectApps.open(folder, with: other, key: ProjectApps.editorKey, defaults: self.defaults)
            self.close()
          }
        }))
      }
    }
    items.append(ProjectCardButton(title: "Finder", id: "localProject.finder") { [weak self] in
      NSWorkspace.shared.activateFileViewerSelecting([folder])
      self?.close()
    })
    if let terminal = ProjectApps.preferred(terminals, key: ProjectApps.terminalKey, defaults: defaults) {
      items.append(ProjectCardButton(title: terminal.name, id: "localProject.terminal") { [weak self] in
        guard let self else { return }
        ProjectApps.open(folder, with: terminal, key: ProjectApps.terminalKey, defaults: self.defaults)
        self.close()
      })
    }
    buttons(items, top: 12)
  }

  // MARK: Not running

  /// Nothing listens: the project Dew remembers for the address (its folder in the terminal, its command), or just that.
  private func notRunningBody(_ remembered: RememberedProject?) {
    let words = LocalProjectCopy.refused(address, remembered: remembered)
    header(words.title, size: 14, weight: .semibold, lines: 2)
    let body = text(words.text, size: 12, color: .secondaryLabelColor)
    body.setAccessibilityIdentifier("localProject.notRunning")
    place(body, top: 6)
    if let run = app.localProjects.servers.run(for: remembered?.folderURL) {
      // Dew started it and it isn't listening yet, or it ended.
      let controls = DevServerControls(app: app, run: run, tab: tab, starting: true, close: close)
      y += 12
      controls.fit(width: contentWidth)
      controls.frame.origin = CGPoint(x: Self.inset, y: y)
      addSubview(controls)
      y += controls.height
      return
    }
    if let plan = app.localProjects.startPlan(for: tab.url) {
      // Its own script, in its folder (never the remembered command): Start in place of Open in Terminal.
      var items: [NSView] = [ProjectCardButton(title: "Start", id: "localProject.notRunning.start") { [weak self] in self?.start(plan) }]
      if let command = words.command {
        items.append(ProjectCardButton(title: "Copy command", id: "localProject.notRunning.copy") { [weak self] in self?.copy(command) })
      }
      buttons(items, top: 12)
      if asking {
        let agreement = DevServerAgreement(app: app, plan: plan, keeps: app.localProjects.servers.keepsOnQuit,
                                               run: { [weak self] in self?.run(plan) }, cancel: { [weak self] in
          self?.asking = false
          self?.rebuild()
        })
        y += 8
        agreement.fit(width: contentWidth)
        agreement.frame.origin = CGPoint(x: Self.inset, y: y)
        addSubview(agreement)
        // `DevServerStartButton`'s `.transition(.opacity)` when Start asks; a rebuild while it shows keeps it there.
        if !hadAgreement { LayerMotion.fadeIn(agreement, animation: AnimationTransaction.current) }
        y += agreement.height
      }
      return
    }
    guard let folder = words.folder else { return }
    var items: [NSView] = []
    if let terminal = ProjectApps.preferred(ProjectApps.terminals, key: ProjectApps.terminalKey, defaults: defaults) {
      items.append(ProjectCardButton(title: "Open in \(terminal.name)", id: "localProject.notRunning.terminal") { [weak self] in
        guard let self else { return }
        ProjectApps.open(folder, with: terminal, key: ProjectApps.terminalKey, defaults: self.defaults)
        self.close()
      })
    }
    if let command = words.command {
      items.append(ProjectCardButton(title: "Copy command", id: "localProject.notRunning.copy") { [weak self] in self?.copy(command) })
    }
    buttons(items, top: 12)
  }

  /// Start: runs at once what the person agreed to before, else shows what runs and asks (`DevServerStartButton`).
  private func start(_ plan: DevServerPlan) {
    if app.localProjects.servers.memory.hasAgreed(plan.agreement, in: plan.folder.path) {
      run(plan)
    } else {
      // Start and its agreement change on a 0.2 s ease-out.
      withAppAnimation(.easeOut(duration: 0.2)) {
        asking = true
        rebuild()
      }
    }
  }

  private func run(_ plan: DevServerPlan) {
    asking = false
    app.localProjects.start(plan, from: tab, toasts: app.toasts)
    rebuild()
  }

  // MARK: Errors

  /// "Watch for errors" (off until the person turns it on), then the page's errors, newest first
  /// (`LocalPageErrorsSection`).
  private func errorsSection(_ project: LocalProject) {
    let watched = app.localProjects.errors.list.watches(project.folder)
    let toggle = WatchErrorsRow(on: watched) { [weak self] on in self?.app.localProjects.watchErrors(project.folder, on) }
    place(toggle, top: 12)
    guard watched else { return }
    let errors = app.localProjects.errors.errors[tab.id] ?? []
    if errors.isEmpty {
      let none = text("No errors on this page since it loaded.", size: 11.5, color: .secondaryLabelColor)
      none.setAccessibilityIdentifier("localProject.errors.none")
      ViewAnchors.tag(none, "localProject.errors.none")
      place(none, top: 6)
      return
    }
    let head = FlippedView()
    let count = text(LocalProjectButtonMetrics.errorsText(errors.count), size: 11, weight: .semibold, color: .tertiaryLabelColor, lines: 1)
    let clear = CardLinkButton(title: "Clear") { [weak self] in
      guard let self else { return }
      self.app.localProjects.errors.clear(self.tab)
    }
    clear.setAccessibilityIdentifier("localProject.errors.clear")
    ViewAnchors.tag(clear, "localProject.errors.clear")
    let cs = clear.fittingSize
    count.frame = CGRect(x: 0, y: 0, width: contentWidth / 2, height: 16)
    clear.frame = CGRect(x: contentWidth - ceil(cs.width), y: 0, width: ceil(cs.width), height: 16)
    head.addSubview(count)
    head.addSubview(clear)
    head.frame = CGRect(x: Self.inset, y: y + 10, width: contentWidth, height: 16)
    addSubview(head)
    y += 26
    // Newest first; past three rows, a list 220 pt at most that scrolls.
    let list = FlippedView()
    var listY: CGFloat = 0
    for (index, error) in errors.reversed().enumerated() {
      if index > 0 { listY += 6 }
      let row = PageErrorRow(app: app, error: error, tab: tab, project: project, width: contentWidth, close: close)
      row.frame.origin = CGPoint(x: 0, y: listY)
      list.addSubview(row)
      listY += row.frame.height
    }
    list.frame = CGRect(x: 0, y: 0, width: contentWidth, height: listY)
    let shown = errors.count < 3 ? listY : min(220, listY)
    let scroller = NSScrollView(frame: CGRect(x: Self.inset, y: y + 6, width: contentWidth, height: shown))
    errorsScroll = scroller
    scroller.documentView = list
    scroller.drawsBackground = false
    scroller.hasVerticalScroller = listY > shown
    scroller.autohidesScrollers = true
    addSubview(scroller)
    y += 6 + shown
  }

  // MARK: Can't tell

  private func cantTellBody(_ reason: CantTell) {
    let words = LocalProjectCopy.cantTell(reason, address: address)
    header(words.title, size: 14, weight: .semibold, lines: 2)
    place(text(words.text, size: 12, color: .secondaryLabelColor), top: 6)
    if reason == .airPlay {
      buttons([ProjectCardButton(title: "Open AirDrop & Handoff Settings", id: "localProject.airPlaySettings") { [weak self] in
        if let url = LocalProjectCardContent.airPlaySettings { NSWorkspace.shared.open(url) }
        self?.close()
      }], top: 12)
    } else {
      buttons([ProjectCardButton(title: "Choose Folder", id: "localProject.chooseFolder") { [weak self] in self?.chooseFolder() }], top: 12)
    }
  }

  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Link"
    panel.message = "Choose the project folder that serves \(address.label)"
    close()
    guard panel.runModal() == .OK, let folder = panel.url else { return }
    app.localProjects.link(tab.url, to: folder)
  }

  // MARK: Pieces

  private func open(_ url: URL) {
    close()
    app.createTab(url: url, options: TabOpenOptions(parentID: tab.id))
  }

  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    app.toasts.post(Toast(title: "Copied command", text: text, icon: "doc.on.doc", iconColorRole: .accent))
  }
}

/// The project mark (`ProjectGlyph`): `</>` in white, bold at half the tile, on a dark tile with quarter-size corners.
@MainActor
final class ProjectGlyph: NSView {
  private let size: CGFloat
  init(size: CGFloat) {
    self.size = size
    super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
    wantsLayer = true
    layer?.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor
    layer?.cornerRadius = size * 0.25
    layer?.cornerCurve = .continuous
    let mark = NSImageView()
    let config = NSImage.SymbolConfiguration(pointSize: size * 0.5, weight: .bold)
    mark.image = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: nil)?.withSymbolConfiguration(config)
    mark.contentTintColor = .white
    mark.frame = bounds
    mark.autoresizingMask = [.width, .height]
    addSubview(mark)
    setAccessibilityElement(false)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var intrinsicContentSize: NSSize { NSSize(width: size, height: size) }
  override var fittingSize: NSSize { NSSize(width: size, height: size) }
}

/// The card's buttons (`ProjectCardButton`: `StandardButtonStyle`, the primary at 6 %, 11 % hovered, 7 pt corners,
/// 12.5 pt medium, 10 pt across and 6 pt down), an app's icon before the words when it has one.
@MainActor
final class ProjectCardButton: StandardButton {
  private let words = Label(labelWithString: "")
  private var icon: NSImageView?

  init(title: String, id: String, icon: URL? = nil, action: @escaping () -> Void) {
    super.init(frame: .zero)
    color = NSColor.labelColor.opacity(0.06)
    hoveredColor = NSColor.labelColor.opacity(0.11)
    radius = 7
    words.stringValue = title
    DewType.track(words, 12.5, weight: .medium)
    words.lineBreakMode = .byTruncatingTail
    content.addSubview(words)
    if let icon {
      let view = NSImageView(image: NSWorkspace.shared.icon(forFile: icon.path))
      view.imageScaling = .scaleProportionallyUpOrDown
      content.addSubview(view)
      self.icon = view
    }
    self.action = action
    setAccessibilityLabel(title)
    setAccessibilityIdentifier(id)
    ViewAnchors.tag(self, id)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var fittingSize: NSSize {
    let text = words.intrinsicContentSize
    let iconWidth: CGFloat = icon == nil ? 0 : 15 + 5
    return NSSize(width: ceil(text.width) - 2 * TitlePill.textInset + iconWidth + 20, height: max(15, ceil(text.height)) + 12)
  }

  override func layout() {
    super.layout()
    content.frame = bounds
    let text = words.intrinsicContentSize
    var x: CGFloat = 10
    if let icon {
      icon.frame = CGRect(x: x, y: (bounds.height - 15) / 2, width: 15, height: 15)
      x += 20
    }
    words.frame = CGRect(x: x - TitlePill.textInset, y: (bounds.height - ceil(text.height)) / 2,
                         width: max(0, bounds.width - x - 10 + 2 * TitlePill.textInset), height: ceil(text.height))
  }
}

/// A row of the card's lists (`ProjectCardRow`): a glyph, the title (12.5 pt), the detail on the right (11.5 pt,
/// secondary), 28 pt tall, the primary at 6 % while hovered, 7 pt corners; the pointing hand.
@MainActor
final class ProjectCardRow: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let action: () -> Void
  private let glyph: NSView
  private let titleLabel = Label(labelWithString: "")
  private let detailLabel = Label(labelWithString: "")
  private var hovering = false
  private var tracking: NSTrackingArea?

  init(title: String, detail: String, glyph: NSView, mono: Bool = false, action: @escaping () -> Void) {
    self.action = action
    self.glyph = glyph
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 7
    layer?.cornerCurve = .continuous
    titleLabel.stringValue = title
    DewType.track(titleLabel, 12.5)
    titleLabel.lineBreakMode = .byTruncatingMiddle
    detailLabel.stringValue = detail
    detailLabel.font = mono ? DewType.font(11.5, design: .monospaced) : DewType.font(11.5)
    detailLabel.textColor = .secondaryLabelColor
    for view in [glyph, titleLabel, detailLabel] { addSubview(view) }
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(title)
    Pointer.button(self)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { NSSize(width: 0, height: 28) }

  override func layout() {
    super.layout()
    layer?.backgroundColor = NSColor.labelColor.opacity(hovering ? 0.06 : 0).cgColor(in: effectiveAppearance)
    glyph.frame = CGRect(x: 6, y: (bounds.height - 16) / 2, width: 16, height: 16)
    let detail = detailLabel.intrinsicContentSize
    let detailWidth = min(ceil(detail.width), bounds.width / 2)
    detailLabel.frame = CGRect(x: bounds.width - 6 - detailWidth, y: (bounds.height - ceil(detail.height)) / 2, width: detailWidth, height: ceil(detail.height))
    let title = titleLabel.intrinsicContentSize
    titleLabel.frame = CGRect(x: 6 + 16 + 9 - TitlePill.textInset, y: (bounds.height - ceil(title.height)) / 2,
                              width: max(0, detailLabel.frame.minX - 6 - 31), height: ceil(title.height))
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }
  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
  }
  override func accessibilityPerformPress() -> Bool { action(); return true }
}

/// The branch beside the card's title: a branch glyph and its name (11.5 pt, secondary), the primary at 6 %, 6 pt
/// corners, 7 pt across and 2 pt down.
@MainActor
final class BranchChip: NSView {
  private let glyph = NSImageView()
  private let words = Label(labelWithString: "")
  init(text: String) {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 6
    layer?.cornerCurve = .continuous
    let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
    glyph.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)?.withSymbolConfiguration(config)
    glyph.contentTintColor = .secondaryLabelColor
    words.stringValue = text
    DewType.track(words, 11.5)
    words.textColor = .secondaryLabelColor
    words.lineBreakMode = .byTruncatingTail
    addSubview(glyph)
    addSubview(words)
    setAccessibilityElement(true)
    setAccessibilityLabel(text)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }
  override var fittingSize: NSSize {
    let size = words.intrinsicContentSize
    return NSSize(width: 7 + 11 + 3 + ceil(size.width) - 2 * TitlePill.textInset + 7, height: ceil(size.height) + 4)
  }
  override func layout() {
    super.layout()
    layer?.backgroundColor = NSColor.labelColor.opacity(0.06).cgColor(in: effectiveAppearance)
    glyph.frame = CGRect(x: 7, y: (bounds.height - 11) / 2, width: 11, height: 11)
    let size = words.intrinsicContentSize
    words.frame = CGRect(x: 21 - TitlePill.textInset, y: (bounds.height - ceil(size.height)) / 2,
                         width: max(0, bounds.width - 21 - 7 + 2 * TitlePill.textInset), height: ceil(size.height))
  }
}

/// A link-styled button in the card ("Unlink").
@MainActor
final class CardLinkButton: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let words = Label(labelWithString: "")
  /// A `Label`'s symbol before the words (Copy for an agent's), and its name.
  private var icon: NSImageView?
  private let symbol: String?
  private let action: () -> Void
  /// Monospaced (a file and line).
  var mono = false { didSet { DewType.track(words, 11.5, design: mono ? .monospaced : .default) } }
  /// Cut at its head rather than its tail when it doesn't fit (a file's `:line:col` stays).
  var cutsHead = false { didSet { words.lineBreakMode = cutsHead ? .byTruncatingHead : .byTruncatingTail } }
  /// Its tooltip, kept while it shows.
  var tip: ToolTip?
  init(title: String, symbol: String? = nil, color: NSColor = .linkColor, action: @escaping () -> Void) {
    self.action = action
    self.symbol = symbol
    super.init(frame: .zero)
    words.stringValue = title
    DewType.track(words, 11.5)
    words.textColor = color
    addSubview(words)
    if let symbol {
      let image = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 11.5, weight: .regular)) ?? NSImage())
      image.contentTintColor = color
      addSubview(image)
      icon = image
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(title)
    Pointer.button(self)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  private static let iconRoom: CGFloat = 18
  override var fittingSize: NSSize {
    let size = words.intrinsicContentSize
    return NSSize(width: size.width + (icon == nil ? 0 : Self.iconRoom), height: size.height)
  }
  override func layout() {
    super.layout()
    let room = icon == nil ? 0 : Self.iconRoom
    words.frame = CGRect(x: room, y: 0, width: max(0, bounds.width - room), height: bounds.height)
    guard let icon else { return }
    let side: CGFloat = 15
    icon.frame = CGRect(x: 0, y: (bounds.height - side) / 2, width: side, height: side)
    // Its ink's middle on the middle of the words' capitals, half the cap height above their baseline (design rule S6),
    // where centering its box on the button put it more than a point low: the words draw at the top of their frame. The
    // box shrinks a taller picture to fit and centers it, so the ink's middle is found in the picture as it's shown.
    guard let symbol, let picture = icon.image, picture.size.height > 0, let font = words.font,
          let ink = SymbolImages.inkMiddle(symbol, pointSize: 11.5, inPictureOfHeight: picture.size.height,
                                           appearance: effectiveAppearance) else { return }
    let fit = min(1, side / max(1, picture.size.width), side / picture.size.height)
    let inkInBox = (side - picture.size.height * fit) / 2 + ink * fit
    let capitals = bounds.height - words.frame.maxY + words.firstBaselineOffsetFromTop - font.capHeight / 2  // from the top
    let top = Pixel.round(capitals - inkInBox, scale: window?.backingScaleFactor ?? 2)
    icon.frame = CGRect(x: 0, y: bounds.height - top - side, width: side, height: side)
  }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { action() } }
  override func accessibilityPerformPress() -> Bool { action(); return true }
}

/// An icon button in the card (Copy command): the secondary ink, pressed in.
@MainActor
final class CardIconButton: StandardButton {
  init(symbol: String, label: String, action: @escaping () -> Void) {
    super.init(frame: .zero)
    color = .clear
    hoveredColor = NSColor.labelColor.withAlphaComponent(0.06)
    radius = 5
    let image = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage())
    image.contentTintColor = .secondaryLabelColor
    image.frame = CGRect(x: 2, y: 2, width: 16, height: 16)
    content.addSubview(image)
    self.action = action
    setAccessibilityLabel(label)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override func layout() { super.layout(); content.frame = bounds }
}

/// The chevron that lists the other editors (`Menu` with `.borderlessButton`).
@MainActor
final class CardMenuButton: StandardButton {
  init(label: String, items: [DewMenuItem]) {
    super.init(frame: .zero)
    color = .clear
    hoveredColor = NSColor.labelColor.withAlphaComponent(0.06)
    radius = 5
    let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
    let image = NSImageView(image: NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage())
    image.contentTintColor = .secondaryLabelColor
    image.frame = CGRect(x: 4, y: 7, width: 12, height: 14)
    content.addSubview(image)
    setAccessibilityLabel(label)
    action = { [weak self] in
      guard let self else { return }
      Menus.menu(items).popUp(positioning: nil, at: NSPoint(x: 0, y: self.bounds.maxY + 2), in: self)
    }
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var fittingSize: NSSize { NSSize(width: 20, height: 28) }
  override func layout() { super.layout(); content.frame = bounds }
}

/// The card's divider: a 1 pt line in the separator color.
@MainActor
final class Hairline: NSView {
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    layer?.backgroundColor = NSColor.separatorColor.cgColor(in: effectiveAppearance)
  }
}


/// "Watch for errors" with its subtitle and a small switch at the row's end (`Toggle` with `.switch`;
/// `localProject.watchErrors`).
@MainActor
final class WatchErrorsRow: NSView {
  private let title = Label(labelWithString: "Watch for errors")
  private let subtitle = WrapLabel(wrappingLabelWithString: "Counts what this project's pages throw. Stays on this Mac.")
  private let toggle = NSSwitch()
  private let changed: (Bool) -> Void

  init(on: Bool, changed: @escaping (Bool) -> Void) {
    self.changed = changed
    super.init(frame: .zero)
    DewType.track(title, 12.5, weight: .medium)
    DewType.track(subtitle, 11)
    subtitle.textColor = .secondaryLabelColor
    toggle.controlSize = .small
    toggle.state = on ? .on : .off
    toggle.target = self
    toggle.action = #selector(flipped)
    toggle.setAccessibilityLabel("Watch for errors")
    for view in [title, subtitle, toggle] as [NSView] { addSubview(view) }
    setAccessibilityIdentifier("localProject.watchErrors")
    ViewAnchors.tag(self, "localProject.watchErrors")
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }
  /// Its title over its subtitle, which wraps beside the switch (two lines in the card).
  func height(width: CGFloat) -> CGFloat {
    let ts = toggle.fittingSize
    let textWidth = max(0, width - ts.width - 8)
    let sh = ceil(subtitle.sizeThatFits(NSSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
    return max(ts.height, 1 + ceil(title.intrinsicContentSize.height) + 1 + sh)
  }

  @objc private func flipped() { changed(toggle.state == .on) }

  override func layout() {
    super.layout()
    let ts = toggle.fittingSize
    toggle.frame = CGRect(x: bounds.width - ts.width, y: (bounds.height - ts.height) / 2, width: ts.width, height: ts.height)
    let textWidth = max(0, toggle.frame.minX - 8)
    let t = title.intrinsicContentSize
    title.frame = CGRect(x: -TitlePill.textInset, y: 1, width: textWidth, height: ceil(t.height))
    let sh = ceil(subtitle.sizeThatFits(NSSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
    subtitle.frame = CGRect(x: 0, y: title.frame.maxY + 1, width: textWidth, height: sh)
  }
}

/// One of the card's errors (`LocalPageErrorRow`): the red mark, the message (12 pt, 3 lines at most) and ×N for
/// repeats; under it where it is in the project (`src/App.tsx:42:7`, opening the editor at the line) or the served
/// script, and Copy for an agent; on red at 6 %, 8 pt corners, 8 pt in.
@MainActor
final class PageErrorRow: NSView {
  private var repeatsObservation: StateObservation?

  init(app: AppState, error: LocalPageError, tab: BrowserTab, project: LocalProject, width: CGFloat, close: @escaping () -> Void) {
    super.init(frame: CGRect(x: 0, y: 0, width: width, height: 0))
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.cornerCurve = .continuous
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("localProject.error")
    let inner = width - 16
    let mark = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.octagon.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 10.5, weight: .regular)) ?? NSImage())
    mark.contentTintColor = .systemRed
    let repeats = error.repeats > 1 ? Label(labelWithString: "×\(error.repeats)") : nil
    repeats?.font = DewType.font(10.5, weight: .semibold)
    repeats?.textColor = .secondaryLabelColor
    let message = WrapLabel(wrappingLabelWithString: error.message)
    DewType.track(message, 12)
    message.maximumNumberOfLines = 3
    message.cell?.truncatesLastVisibleLine = true
    message.isSelectable = true
    // Room for ×N up to three digits, so a growing count doesn't move the message.
    let repeatsWidth = repeats.map { label in
      ceil(("×999" as NSString).size(withAttributes: [.font: label.font as Any]).width) + 6
    } ?? 0
    let messageRoom = inner - 18 - repeatsWidth
    let fit = message.sizeThatFits(NSSize(width: messageRoom, height: .greatestFiniteMagnitude))
    let mh = ceil(fit.height)
    mark.frame = CGRect(x: 8, y: 8 + 2, width: 12, height: 12)
    // As wide as its words, ×N after them.
    message.frame = CGRect(x: 8 + 18, y: 8, width: min(messageRoom, ceil(fit.width)), height: mh)
    addSubview(mark)
    addSubview(message)
    if let repeats {
      repeats.frame = CGRect(x: message.frame.maxX + 6, y: 9, width: repeatsWidth - 6, height: 14)
      addSubview(repeats)
      // A repeat updates the count here, not the card.
      let id = error.id
      repeatsObservation = StateObservation(value: { [weak app] in
        app?.localProjects.errors.errors[tab.id]?.first { $0.id == id }?.repeats ?? 0
      }, changed: { [weak repeats, weak app] _ in
        guard let count = app?.localProjects.errors.errors[tab.id]?.first(where: { $0.id == id })?.repeats, count > 1 else { return }
        repeats?.stringValue = "×\(count)"
      })
    }
    var y = 8 + mh + 4
    let copy = CardLinkButton(title: "Copy for an agent", symbol: "doc.on.doc", color: .secondaryLabelColor) {
      // As it is now: its count may have grown since the row was made.
      let current = app.localProjects.errors.errors[tab.id]?.first { $0.id == error.id } ?? error
      let text = LocalPageErrors.handoff(current, page: tab.url, project: project)
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text, forType: .string)
      app.toasts.post(Toast(title: "Copied for an agent", text: "Paste it to your agent.",
                            icon: "doc.on.doc", iconColorRole: .accent))
    }
    copy.setAccessibilityIdentifier("localProject.error.copyForAgent")
    ViewAnchors.tag(copy, "localProject.error.copyForAgent")
    let cs = copy.fittingSize
    copy.frame = CGRect(x: width - 8 - ceil(cs.width), y: y, width: ceil(cs.width), height: 16)
    addSubview(copy)
    if let file = error.file {
      let place = LocalPageErrors.relative(file, to: project.root ?? project.folder) + (error.fileLine.map { ":\($0)" } ?? "")
        + (error.fileColumn.map { ":\($0)" } ?? "")
      let open = CardLinkButton(title: place) {
        ProjectApps.open(file, line: error.fileLine ?? 1, column: error.fileColumn, defaults: app.services.machineDefaults)
        close()
      }
      open.mono = true
      // Cut at its head, so the line and column stay, and its tooltip.
      open.cutsHead = true
      open.tip = ToolTip(on: open, app: app) { [DewToolTip("Open in your editor at this line")] }
      open.setAccessibilityIdentifier("localProject.error.open")
      open.frame = CGRect(x: 8, y: y, width: max(0, copy.frame.minX - 16), height: 16)
      addSubview(open)
    } else if let script = error.script {
      let served = Label(labelWithString: script.lastPathComponent + (error.line.map { ":\($0)" } ?? ""))
      DewType.track(served, 11.5, design: .monospaced)
      served.textColor = .secondaryLabelColor
      served.frame = CGRect(x: 8, y: y, width: max(0, copy.frame.minX - 16), height: 16)
      addSubview(served)
    }
    y += 16 + 8
    frame.size.height = y
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }
  override func layout() {
    super.layout()
    layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.06).cgColor(in: effectiveAppearance)
  }
}
