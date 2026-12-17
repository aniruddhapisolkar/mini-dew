import AppKit
import DewCore

/// Dew's tooltip on an AppKit control: when it shows and goes is `ToolTipState`'s (the shared center and timing); where
/// it goes is `DewToolTipLayout`'s; the bubble is drawn here: rows of an icon, a 13 pt title and key caps, 10 pt in, on
/// the frame's glass (the frame color at the glass fill) with the page rows' emboss, or on the solid frame color with
/// a 0.5 pt hairline; in a click-through child window above the control's, fading in over 0.12 s.
///
/// A cut-off text's reveal is `ToolTip.reveal(on:…)`.
///
/// One bubble at a time (`DewToolTipCenter.mayPresent`): when a second would show, the one whose control is exactly
/// under the pointer, uncovered, stays. Inside a sidebar list row, `rowHovered` keeps it to while the list's own hover
/// has the row. Its host hidden, it goes.
///
/// It shows and stays only while the pointer is on its control with nothing over it (`pointerFound`): no other window,
/// not the floating sidebar over a control marked `ToolTipUnderPanel` (the top bar and the page cards), not another
/// view over a list cell's control, the control not hidden. While its bubble is up it looks five times a second, so a
/// missed exit doesn't keep it beside a control the pointer has left.
///
/// Lanes: a control inside a row marked with `ToolTipLane.mark(_:)` (a page, folder or divider row, the workspace's
/// title, its actions line), or given its `lane` (the player card), keeps its bubble clear of that whole row (a page
/// row's lock tip goes past the row, not over its ✓), and always waits its full delay.
///
/// A one-text tooltip is also its control's VoiceOver help. Freed with its control gone, its wait ends and its bubble
/// goes (fading if its window is still up); a control taken out of its window loses its bubble at the pointer watch's
/// next look.
@MainActor
final class ToolTip: NSResponder {
  private weak var host: NSView?
  private let app: AppState?
  var rows: () -> [DewToolTip]
  var side: DewToolTipSide
  var kind: DewToolTipKind
  var layer: DewToolTipLayer
  /// The layer it shows on: a `.base` one whose control sits in a modal layer (the command modals', the shell's) is on
  /// `.modal`. Otherwise the shared `ToolTipGate` hides it as a window control covered by that modal (the favorite
  /// picker's, the import options', ...).
  private var shownLayer: DewToolTipLayer {
    guard layer == .base else { return layer }
    var view = host?.superview
    while let v = view {
      if v is ModalLayer || v is ShellModalLayer { return .modal }
      view = v.superview
    }
    return .base
  }
  var lines = 8
  /// Extra gate replacing the hover for showing (`showWhen`). Read under observation; setting it observes again with it.
  /// One that reads no observable state tells its changes with `showWhenChanged()`.
  var showWhen: (() -> Bool)? {
    didSet {
      lastShowWhen = showWhen?()
      observe()
    }
  }
  private var lastShowWhen: Bool?
  /// The hover as its owner keeps it, in place of the control's own (`externalHover`): non-nil, the tracking area's
  /// enters and exits are ignored and a change starts or ends the wait. Read under observation; setting it takes its
  /// value now as where it starts (no change for it) and observes again with it.
  var externalHover: (() -> Bool?)? {
    didSet {
      lastExternalHover = externalHover?()
      observe()
    }
  }
  private var lastExternalHover: Bool?
  /// `showOnAppear`: a control that comes into its window with `externalHover` already true starts its wait then
  /// (`appeared()`).
  var showOnAppear = false
  /// The view its control sits in whose whole frame the bubble keeps clear of (`dewToolTipLane`: the player card): the
  /// bubble goes past it, and its tooltip always waits (`DewToolTipSession.alwaysWaits`). Unset: the innermost row
  /// marked with `ToolTipLane.mark(_:)` that the control is in, if any.
  weak var lane: NSView?
  /// While the bubble is up: whether the pointer is still on the control (`watchPointer`). Read once more in `deinit`
  /// (nonisolated), which only stops it.
  nonisolated(unsafe) private var pointerWatch: Timer?
  /// What `deinit` (nonisolated) undoes when the control goes away: `endSession` stops the wait and leaves the shared
  /// center, and takes the tracking area off the control (it doesn't keep its owner); `takeDown`, set while the bubble
  /// is up, closes it, fading if its window is still up, else at once.
  nonisolated(unsafe) private var endSession: (@MainActor @Sendable () -> Void)?
  nonisolated(unsafe) private var takeDown: (@MainActor @Sendable () -> Void)?
  /// A one-text tooltip's text, which is also the control's VoiceOver help (`dewToolTip(_ text:)`'s `accessibilityHint`,
  /// what `.help` gave), and the help last written: a help the control's owner set by hand stays theirs.
  private var helpText: (() -> String)?
  private var writtenHelp: String?
  /// In a page, folder or divider row: whether the list's hover tracking has the row; nil: not in one. Read under
  /// observation, so the row's hover state is followed: setting it takes the row's state now as where it starts (no
  /// change for it) and observes again with it.
  var rowHovered: (() -> Bool?)? {
    didSet {
      lastRowHovered = .some(rowHovered?())
      observe()
    }
  }
  /// Hidden by what it's in (`dewToolTipsHidden`: a closed divider's name): no tooltip, and turning true takes one
  /// away until the pointer comes back. Read under observation; setting it observes again with it.
  var hiddenWhen: (() -> Bool)? {
    didSet {
      lastHiddenWhen = hiddenWhen?() ?? false
      observe()
    }
  }
  private var lastHiddenWhen = false
  /// The row's hover went while the control still had the pointer (`DewToolTipModifier.droppedByRow`).
  private var droppedByRow = false
  private var lastRowHovered: Bool??
  private var hiddenObservation: NSKeyValueObservation?
  private let state = ToolTipState()
  private var tracking: NSTrackingArea?
  private var observation: StateObservation?
  private var window: ToolTipWindow?
  private var shown: (rows: [DewToolTip], layout: DewToolTipLayout, dark: Bool)?
  private var parentObservers: [NSObjectProtocol] = []

  init(on host: NSView, app: AppState?, side: DewToolTipSide = .below, kind: DewToolTipKind = .hint, layer: DewToolTipLayer = .base,
       rows: @escaping () -> [DewToolTip]) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("toolTip.init", launchTally) }
    self.host = host
    self.app = app
    self.rows = rows
    self.side = side
    self.kind = kind
    self.layer = layer
    super.init()
    // Pointer action: none — shows a control's tooltip
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    host.addTrackingArea(area)
    tracking = area
    nonisolated(unsafe) let trackingArea = area
    endSession = { [weak host, state] in
      state.end()
      host?.removeTrackingArea(trackingArea)
    }
    state.leftPointer = { [weak self] moved in
      guard let self, var window = self.host?.window else { return false }
      while ObjectIdentifier(window) != moved, let parent = window.parent { window = parent }
      return ObjectIdentifier(window) == moved && !self.pointerIsOverHost
    }
    state.pointerIsOver = { [weak self] in self?.pointerIsOnHost ?? false }
    observe()
    // Hidden under a still pointer (the favorites' column no longer fits): no exit comes (`dewToolTipsHidden`). Only as it
    // becomes hidden (`onChange`): KVO tells every set, and a dismiss resets the shared timing.
    hiddenObservation = host.observe(\.isHidden, options: [.old, .new]) { [weak self] _, change in
      guard change.oldValue == false, change.newValue == true else { return }
      MainActor.assumeIsolated { self?.state.dismiss() }
    }
  }

  /// What it shows and when, followed: the hover's state, the row's hover, its gates and a one-text tooltip's text
  /// (its VoiceOver help) always; its rows and the frame's scheme only while the pointer is on it or its bubble is up
  /// (`isActive`). At rest they decide nothing: it can't show without the hover (`ready` needs it), and the bubble reads
  /// both as it shows. Read at rest, about 150 tooltips heard every page load, focus, title and palette write while a
  /// page ran. The hover arriving fires this, and the rows are read from then on.
  /// Compared as a whole: a write of the same value (a page re-measuring its colors or title while it runs) redoes
  /// nothing, so `update()` and the bubble's rebuild run only when one of them really changed.
  private func observe() {
    observation?.cancel()
    observation = StateObservation(value: { [weak self] in
      var r = Reads()
      guard let self else { return r }
      r.add(self.state.hovering)
      r.add(self.state.ready)
      r.add(self.state.expired)
      r.add(self.state.retries)
      r.add(self.rowHovered?())
      r.add(self.hiddenWhen?())
      r.add(self.showWhen?())
      r.add(self.externalHover?())
      r.add(self.helpText?())
      if self.isActive {
        r.add(self.rows())
        r.add(self.app?.palette.resolvedColorScheme)
      }
      return r
    }, changed: { [weak self] _ in
      self?.syncHelp()
      self?.hiddenChanged()
      self?.rowChanged()
      self?.zoneChanged()
      self?.externalHoverChanged()
      self?.update()
    })
  }

  /// The pointer is on the control or its bubble is up: what it shows matters now. Not hovered, `ready` is false
  /// (`DewToolTipSession.hover` resets it), so `shouldShow` is false and there's no bubble to keep.
  private var isActive: Bool { state.hovering || window != nil }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  deinit {
    pointerWatch?.invalidate()
    let down = takeDown, end = endSession
    guard down != nil || end != nil else { return }
    if Thread.isMainThread {
      MainActor.assumeIsolated { down?(); end?() }
    } else {
      Task { @MainActor in down?(); end?() }
    }
  }

  /// One row, or none for an empty text: the only form whose text is also the control's VoiceOver help. A rows tooltip
  /// sets none, even with one row.
  convenience init(on host: NSView, app: AppState?, text: @escaping () -> String, shortcut: @escaping () -> [String] = { [] },
                   side: DewToolTipSide = .below, kind: DewToolTipKind = .hint, layer: DewToolTipLayer = .base) {
    self.init(on: host, app: app, side: side, kind: kind, layer: layer) {
      let title = text()
      return title.isEmpty ? [] : [DewToolTip(title, shortcut: shortcut())]
    }
    helpText = text
    // Observed again with the text in it: at rest it's the one thing the help follows.
    observe()
    syncHelp()
  }

  /// The control's VoiceOver help kept to the tooltip's text (a one-text tooltip): written when it changes, unless the
  /// control's owner set another help by hand since the last write.
  private func syncHelp() {
    guard let helpText, let host else { return }
    let text = helpText()
    guard text != writtenHelp else { return }
    let current = host.accessibilityHelp() ?? ""
    if !current.isEmpty, current != writtenHelp, current != text { return }
    host.setAccessibilityHelp(text.isEmpty ? nil : text)
    writtenHelp = text
  }

  // Pointer action: none — shows a control's tooltip
  override func mouseEntered(with event: NSEvent) {
    guard externalHover?() == nil else { return }
    droppedByRow = false
    state.hover(true, kind: kind, layer: shownLayer, inLane: inLane, hidden: hiddenWhen?() == true)
  }

  // Pointer action: none — shows a control's tooltip
  override func mouseExited(with event: NSEvent) {
    guard externalHover?() == nil else { return }
    droppedByRow = false
    state.hover(false, kind: kind, layer: shownLayer, inLane: inLane, hidden: false)
  }

  /// `DewToolTipModifier`'s `onChange(of: externalHover)`: the owner's hover came or went.
  private func externalHoverChanged() {
    let now = externalHover?()
    guard now != lastExternalHover else { return }
    lastExternalHover = now
    if let now { state.hover(now, kind: kind, layer: shownLayer, inLane: inLane, hidden: now && hiddenWhen?() == true) }
  }

  /// `DewToolTipModifier`'s `onAppear` with `showOnAppear`: the control's calls this as it comes into a window.
  func appeared() {
    guard showOnAppear, externalHover?() == true, !state.hovering else { return }
    lastExternalHover = true
    state.hover(true, kind: kind, layer: shownLayer, inLane: inLane, hidden: hiddenWhen?() == true)
  }

  /// `DewToolTipModifier`'s `onChange(of: hidden)`: hidden under a still pointer, no exit comes, and it would be back as
  /// it shows again.
  private func hiddenChanged() {
    let now = hiddenWhen?() ?? false
    guard now != lastHiddenWhen else { return }
    lastHiddenWhen = now
    if now { state.dismiss() }
  }

  /// `DewToolTipModifier`'s `onChange(of: rowHovered)`: the row lost the list's hover with the control still hovered, so
  /// it isn't any more; back on the row with that still so, hovered again. (Not the other way: the control's own enter
  /// starts the wait, whichever of the two hears the pointer first.)
  private func rowChanged() {
    let now = rowHovered?()
    guard lastRowHovered.map({ $0 != now }) ?? true else { return }
    let first = lastRowHovered == nil
    lastRowHovered = .some(now)
    guard !first else { return }
    if now == false, state.hovering {
      state.hover(false, kind: kind, layer: shownLayer, inLane: inLane, hidden: false)
      droppedByRow = true
    } else if now == true, droppedByRow {
      droppedByRow = false
      state.hover(true, kind: kind, layer: shownLayer, inLane: inLane, hidden: hiddenWhen?() == true)
    }
  }

  /// The row's hover changed, for a `rowHovered` that reads what its row kept (the page, folder and divider rows'
  /// `shown.hovered`), not observable state, so this tooltip's observation can't see it change: the row tells it here
  /// (`onChange(of: rowHovered)`). The list taking the hover off the row under a still pointer (`SidebarHover.clear()`)
  /// takes its tooltip away, and the hover coming back to it (`reconcileHover()`) starts its wait again.
  func rowHoveredChanged() {
    rowChanged()
    update()
  }

  /// The control went away or was hidden under the pointer.
  func dismiss() { state.dismiss() }

  /// A one-text tooltip's text reads something its observation can't see change (its owner's plain property, such as
  /// a card's state): its calls this when it changed, and the help is written again and the text observed again with
  /// what it reads now.
  func textChanged() {
    observe()
    syncHelp()
  }

  /// The lane it's in (`dewToolTipLane`): its own `lane`, else the innermost marked row its control is in.
  private var shownLane: NSView? { lane ?? ToolTipLane.around(host) }

  /// Inside a lane (`dewToolTipLane`): it always waits its full delay (`DewToolTipSession.alwaysWaits`).
  private var inLane: Bool { shownLane != nil }

  /// A control a panel can float over (`dewToolTipUnderPanel`): it, or a view it's in, is marked.
  private var underPanel: Bool {
    var view = host
    while let current = view {
      if current is ToolTipUnderPanel { return true }
      view = current.superview
    }
    return false
  }

  /// `showWhen` changed (for one that reads no observable state, its calls this): its zone came under the pointer.
  func showWhenChanged() {
    zoneChanged()
    update()
  }

  /// `DewToolTipModifier`'s `onChange(of: showWhen)`: its zone came under the pointer (the title pill's title) while the
  /// control has it and nothing shows: the wait starts there, not where the pointer first came onto the control (the
  /// tooltip showed at once on reaching the zone).
  private func zoneChanged() {
    let now = showWhen?()
    let old = lastShowWhen
    lastShowWhen = now
    if now == true, old != true, state.hovering, !state.presented {
      state.hover(true, kind: kind, layer: shownLayer, inLane: inLane, hidden: hiddenWhen?() == true)
    }
  }

  private func update() {
    // At rest nothing can show and nothing is up to close (`isActive`): its rows, which can measure text or work out key
    // caps, aren't worked out for nothing.
    guard let host, isActive else { return }
    let rows = self.rows()
    let shows = state.shouldShow(rows: rows, hidden: host.isHiddenOrHasHiddenAncestor || hiddenWhen?() == true, showWhen: showWhen?(),
                                 rowHovered: rowHovered?())
    guard shows, let parent = host.window, layer == .standalone || PanelKeyboard.appIsActive, ToolTipState.gate(parent, shownLayer) else {
      // Closed as it showed: one that showed at once (straight after another) goes at once too.
      close(animated: AnimationPolicy.app.enabled && !state.instant)
      return
    }
    let anchor = parent.convertToScreen(host.convert(host.bounds, to: nil))
    let screens = NSScreen.screens.map { (frame: $0.frame, visible: $0.visibleFrame) }
    guard let screen = DewToolTipLayout.screen(for: anchor, screens: screens, fallback: (parent.screen ?? NSScreen.main)?.visibleFrame) else { return }
    // The bubble takes the frame's scheme, not the control's.
    let dark = app.map { $0.palette.resolvedColorScheme == .dark } ?? (parent.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
    let body = ToolTipBubble.bodySize(rows, lines: lines, palette: app?.palette, appearance: appearance)
    let laneRect = shownLane.flatMap { lane -> CGRect? in
      guard lane.window === parent, !lane.isHiddenOrHasHiddenAncestor else { return nil }
      return parent.convertToScreen(lane.convert(lane.bounds, to: nil))
    }
    // In a sidebar on the window's right a side asked for on a control's trailing side opens toward the page
    // (`DewToolTipCenter.mirroredSides`).
    let anchorInWindow = host.convert(host.bounds, to: nil)
    let mirrored = DewToolTipCenter.shared.mirroredSides(parent, NSPoint(x: anchorInWindow.midX, y: anchorInWindow.midY))
    let placedSide: DewToolTipSide = !mirrored ? side : side == .trailing ? .leading : side == .leading ? .trailing : side
    guard let layout = DewToolTipLayout.place(body: body, anchor: anchor, lane: laneRect, screen: screen, side: placedSide) else {
      close(animated: false)
      return
    }
    if let shown, shown.rows == rows, shown.layout == layout, shown.dark == dark, window != nil { return }
    // Not unless the pointer is on the control, with nothing over it: the hover can still say it is after the pointer
    // left (a control that moved or was hidden under a still pointer), or see it through what covers the control (a
    // mini-window, the floating sidebar over the top bar). One bubble at a time: another up whose control the pointer
    // is on keeps it, and this one doesn't show. The pointer already past the control (moving fast along a row of
    // buttons) is a leave: the next control's tooltip still shows at once.
    if window == nil {
      let found = pointerFound(slack: 2, hitTest: false)
      if found != .onControl || !state.mayPresent() {
        Task { @MainActor [weak self] in self?.state.pointerChecked(found == .left ? .left : .lost) }
        return
      }
    }
    shown = (rows, layout, dark)
    let isNew = window == nil
    let window = self.window ?? ToolTipWindow()
    window.appearance = appearance
    window.layout = layout
    window.rows = rows
    window.setFrame(layout.window, display: false)
    let bubble = (window.contentView as? ToolTipBubble) ?? ToolTipBubble()
    window.contentView = bubble
    bubble.show(rows, lines: lines, bubble: CGRect(x: layout.bubble.minX - layout.window.minX, y: layout.window.maxY - layout.bubble.maxY,
                                                  width: layout.bubble.width, height: layout.bubble.height),
                palette: app?.palette, appearance: appearance)
    if isNew {
      let animates = AnimationPolicy.app.enabled && !state.instant
      window.level = parent.level
      window.alphaValue = 1
      // A 0.12 s fade-in, in Core Animation (no `.animator()`): the window is at full alpha and the bubble fades
      // in on its layer, added before the window is ordered in so its first frame is clear; it fades out on that layer
      // too (`ToolTipState.fadeOut`).
      if animates { Self.fadeIn(bubble) }
      ToolTipState.flushFading()
      parent.addChildPanel(window, ordered: .above)
      self.window = window
      state.closeNow = { [weak self] in self?.close(animated: false) }
      state.presented = true
      ToolTipState.refuse("")
      observe(parent)
      watchPointer()
      nonisolated(unsafe) let observers = parentObservers
      takeDown = { [state] in
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        state.presented = false
        let animated = AnimationPolicy.app.enabled && !state.instant && window.parent?.isVisible == true
        window.parent?.removeChildWindow(window)
        if animated { ToolTipState.fadeOut(window) } else { window.orderOut(nil) }
      }
    }
    window.displayIfNeeded()
  }

  /// The bubble's fade-in: its layer's opacity from 0 to 1 over 0.12 s, with `NSAnimationContext`'s default timing.
  /// Unverified on a real screen: whether the glass in it reads the same while its layer is part clear.
  private static func fadeIn(_ bubble: NSView) {
    guard let layer = bubble.layer else { return }
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0
    fade.toValue = 1
    fade.duration = Motion.duration(0.12)  // at the app's length
    fade.timingFunction = CAMediaTimingFunction(name: .default)
    layer.add(fade, forKey: "dew.toolTip.fadeIn")
  }

  private func close(animated: Bool) {
    for observer in parentObservers { NotificationCenter.default.removeObserver(observer) }
    parentObservers = []
    pointerWatch?.invalidate()
    pointerWatch = nil
    takeDown = nil
    shown = nil
    guard let window else { return }
    self.window = nil
    state.presented = false
    window.parent?.removeChildWindow(window)
    if animated { ToolTipState.fadeOut(window) } else { window.orderOut(nil) }
  }

  /// While the bubble is up, five times a second: the pointer is still on the control (give or take a tracking area's
  /// reach past it), else the bubble goes. A missed exit kept a bubble up beside a control the pointer had left. The
  /// first check comes right after the bubble shows: one covered then goes before it's seen.
  private func watchPointer() {
    pointerWatch?.invalidate()
    pointerWatch = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.checkPointer(slack: 8) }
    }
    DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.checkPointer(slack: 2) } }
  }

  /// The pointer gone off the control before its hover's exit came (a quick move along a row of buttons) is a leave:
  /// the next button's tooltip still shows at once (`DewToolTipTiming.warmWindow`). Covered, hidden or gone, the next
  /// one waits.
  private func checkPointer(slack: CGFloat) {
    guard window != nil else { return }
    state.pointerChecked(pointerFound(slack: slack, hitTest: true))
  }

  /// Where the pointer is for the control: on it with nothing over it; off it, past the slack (a leave); or where the
  /// control is but not seen there (covered, hidden, its window gone).
  private func pointerFound(slack: CGFloat, hitTest: Bool) -> ToolTipState.Pointer {
    let onControl = pointerIsOnControl(slack: slack, hitTest: hitTest)
    guard !onControl, let host, let window = host.window, window.isVisible, !host.isHiddenOrHasHiddenAncestor else {
      return ToolTipState.pointer(onControl: onControl, control: nil, pointer: .zero, slack: slack)
    }
    return ToolTipState.pointer(onControl: false, control: host.convert(host.bounds, to: nil),
                                    pointer: window.mouseLocationOutsideOfEventStream, slack: slack)
  }

  /// The pointer is on the control, within `slack` points, and nothing is over the control there: no other window (a
  /// mini-window over the sidebar), not the floating sidebar over the top bar or a page (`ToolTipUnderPanel`), nothing
  /// else of this window's over a list cell's control (a card laid over the list), and the control isn't hidden. In
  /// hidden-desktop test runs the pointer is the tests' (`mouseLocationOutsideOfEventStream`), and other windows aren't
  /// asked (theirs are on another desktop); the window's own hit test is, as on a real screen.
  private func pointerIsOnControl(slack: CGFloat, hitTest: Bool) -> Bool {
    func refuse(_ why: @autoclosure () -> String) -> Bool {
      ToolTipState.refuse(why())
      return false
    }
    guard let host, let window = host.window, window.isVisible, !host.isHiddenOrHasHiddenAncestor else {
      return refuse("no visible anchor")
    }
    let point = window.mouseLocationOutsideOfEventStream
    let rect = host.convert(host.bounds, to: nil)
    guard rect.insetBy(dx: -slack, dy: -slack).contains(point) else { return refuse("pointer \(point) off the control \(rect)") }
    let top = NSWindow.windowNumber(at: window.convertPoint(toScreen: point), belowWindowWithWindowNumber: 0)
    if !ToolTipState.hiddenDesktopTest, !window.ignoresMouseEvents, top != window.windowNumber {
      let over = NSApp.windows.first { $0.windowNumber == top }.map { "\(type(of: $0))" } ?? "another app's"
      return refuse("window \(top) (\(over)) over the control's \(window.windowNumber)")
    }
    // The floating sidebar over the top bar and the page: their tracking areas still hear the pointer through it.
    if underPanel, DewToolTipCenter.shared.coveredByPanel(window, point) { return refuse("under the floating sidebar") }
    guard hitTest else { return true }
    // A list cell's control (each list cell is checked on its own): what the window hits there is in that cell, not a
    // card laid over the list. Elsewhere the app's controls are a few views each with their own hit routing (a sibling
    // takes the clicks), so a finer check would refuse controls nothing covers. From the frame view, as a click goes.
    guard let cell = Self.listCell(around: host), let content = window.contentView,
          let hit = (content.superview ?? content).hitTest(point) else { return true }
    return hit === cell || hit.isDescendant(of: cell) || cell.isDescendant(of: hit) ? true : refuse("hit \(type(of: hit)), the control's cell \(type(of: cell))")
  }

  /// The list cell `view` is in (the sidebar's rows, `HostingCellView`), if any.
  private static func listCell(around view: NSView) -> NSView? {
    var current: NSView? = view
    while let candidate = current {
      if candidate is NSTableCellView { return candidate }
      current = candidate.superview
    }
    return nil
  }

  /// The pointer is on the control itself, nothing over it there (which of two bubbles stays, `mayPresent`): no slack, or
  /// two neighbors (a title and its row's lock) would both claim it.
  private var pointerIsOnHost: Bool {
    guard let host, let window = host.window, window.isVisible, !host.isHiddenOrHasHiddenAncestor else { return false }
    let point = NSEvent.mouseLocation
    guard window.convertToScreen(host.convert(host.bounds, to: nil)).contains(point) else { return false }
    return NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == window.windowNumber
  }

  private var pointerIsOverHost: Bool {
    guard let host, let window = host.window else { return false }
    return window.convertToScreen(host.convert(host.bounds, to: nil)).insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation)
  }

  private func observe(_ parent: NSWindow) {
    let center = NotificationCenter.default
    parentObservers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: parent, queue: nil) { [weak self] _ in
      MainActor.assumeIsolated { self?.close(animated: false) }
    })
    for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
      parentObservers.append(center.addObserver(forName: name, object: parent, queue: nil) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          if self.pointerIsOverHost { self.shown = nil; self.update() } else { self.state.dismiss() }
        }
      })
    }
  }
}

/// A row marked with `ToolTipLane.mark(_:)`: the tooltips of the controls inside a marked view keep clear of its whole
/// frame and always wait. A control finds its row by going up its own views (the innermost marked one, itself
/// included), so a row it isn't in is never its lane and no hover is needed. Marked views are held weakly.
@MainActor
enum ToolTipLane {
  private static let marked = NSHashTable<NSView>.weakObjects()

  /// Marks `row` as a lane for the controls inside it. Once, at its creation.
  static func mark(_ row: NSView) { marked.add(row) }

  /// The innermost marked view `view` is in, `view` itself included.
  static func around(_ view: NSView?) -> NSView? {
    var current = view
    while let candidate = current {
      if marked.contains(candidate) { return candidate }
      current = candidate.superview
    }
    return nil
  }
}

/// Marks a view whose controls a panel can float over in the same window (`dewToolTipUnderPanel`: the floating sidebar
/// over the top bar and the page cards): no tooltip of theirs while the pointer is on the panel
/// (`DewToolTipCenter.coveredByPanel`). Their tracking areas are geometric, so they hear the pointer through the panel.
protocol ToolTipUnderPanel: AnyObject {}

extension ToolTip {
  /// A cut-off text's reveal: the whole of `text` in a tooltip (`.reveal`: after 0.8 s, 1.5 s with "Reduce hints", up
  /// to `lines` lines) while `shown`, set in `font` at the text's width, runs taller than the host shows it (by more
  /// than 1 pt), or whenever `shown` isn't `text`. Measured each time the tooltip's state changes (only a hover's
  /// result shows). A label's text is 4 pt narrower than its frame (its cell pads 2 pt each side).
  static func reveal(on host: NSView, app: AppState?, text: @escaping () -> String, shown: (() -> String)? = nil, font: @escaping () -> NSFont?,
                     lines: Int = 3, side: DewToolTipSide = .below) -> ToolTip {
    let tip = ToolTip(on: host, app: app, side: side, kind: .reveal) { [weak host] in
      guard let host else { return [] }
      let whole = text()
      guard !whole.isEmpty else { return [] }
      let visible = shown?() ?? whole
      if visible != whole { return [DewToolTip(whole)] }
      let width = max(0, host.bounds.width - (host is NSTextField ? 4 : 0))
      var attributes: [NSAttributedString.Key: Any] = [:]
      if let font = font() { attributes[.font] = font }
      let height = (visible as NSString).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                      options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes).height
      return ceil(height) > host.bounds.height + 1 ? [DewToolTip(whole)] : []
    }
    tip.lines = lines
    return tip
  }
}

/// The tooltip's window (`ToolTipWindow`): borderless, see-through, never key, clicks go through; no window shadow (the
/// bubble draws the emboss's).
final class ToolTipWindow: NSPanel {
  /// Where it is, and what it says (`ToolTipWindow`'s, read by the E2E tests).
  fileprivate(set) var layout: DewToolTipLayout?
  fileprivate(set) var rows: [DewToolTip] = []

  init() {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    ignoresMouseEvents = true
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    animationBehavior = .none
    collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .transient]
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

/// The bubble (`DewToolTipBubble`, `DewToolTipBackground`, `DewToolTipBody`).
@MainActor
final class ToolTipBubble: NSView {
  private var glass: GlassView?
  /// Apple's thin edge line over the glass's fill (`maxGlassRim`, the small glass's); our glass only.
  private var rim: MaxGlassRimView?
  private let fill = StillLayer()
  private let hairline = StillShapeLayer()
  private let emboss = Emboss()
  /// Flipped: its rows are laid out top-down (a plain view put a single row 2.5 pt low and would list several
  /// bottom-up).
  private let content = PasswordsFlipped()
  private static let fontSize: CGFloat = 13
  /// A row's icon column: 20 pt, grown as the icon is with Text size (`DewType.icon`).
  private static var iconSlot: CGFloat { 20 + DewType.icon(fontSize) - fontSize }

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    // No `layerUsesCoreImageFilters`: nothing in the bubble needs Core Image (our glass and rim use Core Animation's
    // filters), and with it the glass fill's color came out a level off in blue, as an opaque fill under alphaValue
    // does (light 255,252,250 against the reference capture's 249 at alpha 166; dark 31 for 29), where the popovers'
    // same fill matches.
    content.wantsLayer = true
    hairline.fillColor = nil
    hairline.lineWidth = 0.5
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Inline markdown at the tooltip's size, in the primary.
  private static func markdown(_ text: String) -> NSAttributedString {
    let base = DewType.font(fontSize)
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    guard let parsed = try? AttributedString(markdown: text, options: options) else {
      return NSAttributedString(string: text, attributes: [.font: base, .foregroundColor: NSColor.labelColor])
    }
    let out = NSMutableAttributedString()
    for run in parsed.runs {
      let intent = run.inlinePresentationIntent ?? []
      var font = base
      if intent.contains(.code) { font = DewType.font(fontSize, design: .monospaced) }
      var traits: NSFontDescriptor.SymbolicTraits = []
      if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
      if intent.contains(.emphasized) { traits.insert(.italic) }
      if !traits.isEmpty { font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: DewType.size(fontSize)) ?? font }
      out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
    }
    return out
  }

  private static func wraps(_ title: String) -> Bool {
    title.contains("\n") || (title as NSString).size(withAttributes: [.font: DewType.font(fontSize)]).width > DewToolTipMetrics.maxTextWidth
  }

  private struct Row {
    var icon: SymbolImages.Rendered?
    var title: NSTextField
    var caps: [Keycap.Drawn]
    var size: CGSize
  }

  /// The rows laid out: each `HStack` row 3 pt above and below (26 pt tall at least with key caps), all as wide as the
  /// widest; the body 10 pt in at the sides, 6 (2 with key caps) above and below, 35 pt tall at least.
  private static func layOut(_ tips: [DewToolTip], lines: Int, palette: Palette?, appearance: NSAppearance, scale: CGFloat) -> (rows: [Row], size: CGSize, withCaps: Bool) {
    let withCaps = tips.contains { !$0.shortcut.isEmpty }
    var rows: [Row] = []
    for tip in tips {
      // Measured without the markdown's marks (`DewToolTipBubble.wraps(_:markdown:)`).
      let wraps = Self.wraps(tip.markdown ? tip.title.filter { !"*_`".contains($0) } : tip.title)
      // One line: a `Label`, whose natural width holds the cell's 2 pt either side; a wrapping label's didn't on
      // macOS 26, so "Show left panel" broke after "Show" and its bubble came out 12 pt narrow.
      let label: NSTextField = wraps ? WrapLabel(wrappingLabelWithString: tip.title) : Label(labelWithString: tip.title)
      DewType.track(label, fontSize)
      label.textColor = .labelColor
      label.isSelectable = false
      // `Text(LocalizedStringKey(tip.title))`: a Settings tile's explanation, its **bold**, *italic* and `code` runs.
      if tip.markdown {
        // Its runs carry their own fonts (made at the size now): a refont would flatten them.
        DewType.untrack(label)
        label.attributedStringValue = Self.markdown(tip.title)
      }
      label.maximumNumberOfLines = wraps ? (tip.shortcut.isEmpty ? lines : min(lines, 3)) : 1
      label.preferredMaxLayoutWidth = wraps ? DewToolTipMetrics.maxTextWidth : 10_000
      var textSize = label.intrinsicContentSize
      if wraps { textSize.width = DewToolTipMetrics.maxTextWidth + 4 }
      let icon = tip.icon.flatMap { SymbolImages.image($0, pointSize: DewType.icon(fontSize), color: .labelColor, appearance: appearance, scale: scale) }
      let caps = ShortcutModifiers.menuOrdered(tip.shortcut).compactMap {
        Keycap.image($0, size: 20, style: tip.shortcut.contains("shift") || tip.shortcut.contains("arrow.right") ? .secondary : .primary,
                         palette: palette, appearance: appearance, scale: scale)
      }
      let capsWidth = caps.reduce(0) { $0 + $1.layout.width }
      // `Spacer()` between the title and the keys whenever a row has keys: its least length is 8 pt (the bubble was 8 pt
      // narrow, its keys hard against the words).
      let width = (icon != nil ? iconSlot + 5 : 0) + textSize.width - 4 + (withCaps ? 8 : 0) + capsWidth
      let height = max(textSize.height, caps.map(\.layout.height).max() ?? 0, withCaps ? 20 : 0) + 6
      rows.append(Row(icon: icon, title: label, caps: caps, size: CGSize(width: width, height: max(height, withCaps ? 26 : 0))))
    }
    let width = (rows.map(\.size.width).max() ?? 0) + 20
    let height = max(35, rows.reduce(0) { $0 + $1.size.height } + (withCaps ? 4 : 12))
    return (rows, CGSize(width: ceil(width), height: ceil(height)), withCaps)
  }

  static func bodySize(_ tips: [DewToolTip], lines: Int, palette: Palette?, appearance: NSAppearance) -> CGSize {
    layOut(tips, lines: lines, palette: palette, appearance: appearance, scale: 2).size
  }

  func show(_ tips: [DewToolTip], lines: Int, bubble: CGRect, palette: Palette?, appearance: NSAppearance) {
    let scale = window?.backingScaleFactor ?? 2
    let radius = DewToolTipMetrics.cornerRadius
    let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let background = palette?.background ?? .windowBackgroundColor
    // The background: the frame's glass, or the solid frame color and its hairline.
    let glassy = palette?.glassFrame ?? true
    if glassy {
      let glassView = glass ?? GlassView()
      if glass == nil { addSubview(glassView, positioned: .below, relativeTo: nil); glass = glassView }
      glassView.frame = bubble
      glassView.cornerRadius = radius
      let fillView = glassView.contentView ?? GlassFillView()
      fillView.wantsLayer = true
      glassView.contentView = fillView
      // The opacity in the color, as the frame's glass has it.
      let fillOpacity = palette?.incognito == true ? InkGlass.glassFillOpacity : Palette.glassFillOpacity(dark: dark)
      fillView.layer?.backgroundColor = background.opacity(fillOpacity).cgColor(in: appearance)
      fillView.alphaValue = 1
      fill.removeFromSuperlayer()
      hairline.removeFromSuperlayer()
      let rimView = rim ?? MaxGlassRimView()
      if rim == nil { addSubview(rimView, positioned: .above, relativeTo: glassView); rim = rimView }
      rimView.frame = bubble
      rimView.shape = { Shapes.continuous($0, radius: radius) }
    } else {
      glass?.removeFromSuperview()
      glass = nil
      rim?.removeFromSuperview()
      rim = nil
      fill.frame = bubble
      fill.cornerRadius = radius
      fill.cornerCurve = .continuous
      fill.backgroundColor = background.cgColor(in: appearance)
      hairline.frame = bounds
      hairline.path = Shapes.continuous(bubble.insetBy(dx: 0.25, dy: 0.25), radius: radius - 0.25)
      hairline.strokeColor = NSColor.labelColor.opacity(0.3).cgColor(in: appearance)
      if fill.superlayer == nil { layer?.insertSublayer(fill, at: 0) }
      if hairline.superlayer == nil { layer?.addSublayer(hairline) }
    }
    if emboss.shadow.superlayer == nil { layer?.insertSublayer(emboss.shadow, at: 0) }
    if emboss.light.superlayer == nil { layer?.addSublayer(emboss.light) }
    emboss.update(rect: bubble, cornerRadius: radius, dark: dark, isOn: true)
    // The body.
    content.subviews.forEach { $0.removeFromSuperview() }
    content.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
    content.frame = bubble
    if content.superview == nil { addSubview(content) }
    emboss.light.zPosition = 5
    let (rows, size, withCaps) = Self.layOut(tips, lines: lines, palette: palette, appearance: appearance, scale: scale)
    // The rows centered in the bubble's 35 pt least height (the rows' own height, not the clamped size less the padding:
    // one row with keys sat 2.5 pt off).
    var y = (bubble.height - rows.reduce(0) { $0 + $1.size.height }) / 2
    var capLayers: [CALayer] = []
    for row in rows {
      var x: CGFloat = 10
      if let icon = row.icon {
        let l = StillLayer()
        l.contents = icon.image
        l.contentsScale = icon.scale
        l.frame = CGRect(x: x + (Self.iconSlot - icon.size.width) / 2, y: y + (row.size.height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height)
        content.layer?.addSublayer(l)
        x += Self.iconSlot + 5
      }
      let ts = row.title.intrinsicContentSize
      let tw = Self.wraps(row.title.stringValue) ? DewToolTipMetrics.maxTextWidth + 4 : ts.width
      row.title.frame = CGRect(x: x - 2, y: y + (row.size.height - ts.height) / 2, width: tw, height: ts.height)
      content.addSubview(row.title)
      if !row.caps.isEmpty, let host = content.layer {
        let capsWidth = row.caps.reduce(0) { $0 + $1.layout.width }
        Keycap.place(row.caps, in: &capLayers, parent: host, x: bubble.width - 10 - capsWidth, midY: y + row.size.height / 2, scale: scale)
      }
      y += row.size.height
    }
  }
}
