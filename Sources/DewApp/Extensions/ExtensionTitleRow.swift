import Accessibility
import AppKit
import DewCore

/// The workspace's extensions at the trailing edge of the main page's controls (`ExtensionPillCluster`):
/// `[ghost] [pinned (up to 3, newest leftmost, oldest nearest puzzle)] [puzzle]`, each a uniform 28 × 28 pt plate with
/// 4 pt gaps (`32 pt` pitch). The persistent puzzle sits at the trailing end whenever extensions are installed and never
/// consumes a pin slot. Icons coming and going fade on the change's curve; without one, at once.
@MainActor
final class ExtensionPillCluster: NSView {
  private let app: AppState
  private let system: ExtensionsSystem
  /// The workspace in front (`app.currentWorkspace`), set by the pill.
  var workspaceID: UUID {
    didSet {
      guard workspaceID != oldValue else { return }
      // Each icon, the puzzle and the ghost act on their own workspace: the old workspace's go at once, with no fade,
      // and the new one's are made at their places.
      removeChildren()
      observation?.resync()
      sync()
    }
  }
  /// Band ink for uniform plates and puzzle glyph legibility across light, dark, Magic, and Incognito bands.
  var ink: ToolbarInk? {
    didSet {
      guard ink != oldValue else { return }
      for view in icons.values { view.ink = ink }
      puzzle?.ink = ink
    }
  }
  /// Maximum inline pinned icons allowed by current toolbar width (`0...3`), folding newest-first into the puzzle.
  private var _maxInlinePins: Int = ExtensionPillLayout.maxPlaces
  var maxInlinePins: Int {
    get { _maxInlinePins }
    set {
      let clamped = max(0, min(newValue, ExtensionPillLayout.maxPlaces))
      guard clamped != _maxInlinePins else { return }
      _maxInlinePins = clamped
      sync()
    }
  }

  /// Tears down every icon, puzzle, ghost, observation and anchor before moving or removing the cluster.
  func leave() {
    observation?.cancel()
    observation = nil
    removeChildren()
    ViewAnchors.untag(self)
  }

  /// Handed to the other page's pill while the pages move: it stays as drawn, inert (no clicks, no anchors, no frames
  /// reported, no popover), until its pill takes it out once the move is over.
  func retire() {
    observation?.cancel()
    observation = nil
    for view in icons.values { view.leave() }
    puzzle?.leave()
    ViewAnchors.untag(self)
  }

  /// Back from a fading hand-off (`TitlePill`'s resting cluster, focus moving between the pages in split screen): its
  /// icons and puzzle take clicks, anchors, frames and VoiceOver again, and it reads the extensions as they are now (pins
  /// or a workspace that changed while it rested).
  func wake() {
    ViewAnchors.tag(self, "topbar.extensions")
    for view in icons.values { view.wake() }
    puzzle?.wake()
    observation = StateObservation(value: { [weak self] in self?.readShown() }, changed: { [weak self] motion in self?.sync(motion: motion) })
    sync()
  }

  /// Every icon, the puzzle and the ghost (and any still fading out) gone at once: no frame reported, no popover left.
  private func removeChildren() {
    for view in icons.values { view.leave() }
    puzzle?.leave()
    icons = [:]
    puzzle = nil
    ghost = nil
    order = []
    for view in subviews { view.removeFromSuperview() }
  }
  /// The pinned icons and the open, unpinned one, by id (`t:` before the open one's: a pin that comes while it's open
  /// fades the open one out and the pinned one in, as two buttons).
  private var icons: [String: ExtensionIconButton] = [:]
  private var puzzle: ExtensionPillOverflowButton?
  private var ghost: ExtensionGhost?
  private var order: [NSView] = []
  private var observation: StateObservation?
  /// The icons it makes room for (`ExtensionPillLayout.places`), as last laid out.
  private(set) var places = 0

  init(app: AppState, system: ExtensionsSystem, workspaceID: UUID) {
    self.app = app
    self.system = system
    self.workspaceID = workspaceID
    super.init(frame: .zero)
    wantsLayer = true
    ViewAnchors.tag(self, "topbar.extensions")
    observation = StateObservation(value: { [weak self] in self?.readShown() }, changed: { [weak self] motion in self?.sync(motion: motion) })
    sync()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// What `sync` builds from, value-compared: a refresh that writes the same extensions back lays nothing out.
  private struct Shown: Equatable {
    var layout: ExtensionPillLayout
    var installed: [ExtensionInfo]
  }

  private func readShown() -> Shown {
    Shown(layout: system.pillLayout(in: workspaceID, maxInline: maxInlinePins), installed: system.model.installed)
  }

  override var isFlipped: Bool { true }

  /// The icons as the model has them now; with `motion` (the change's animation), the ones that come and go fade in and
  /// out on it.
  private func sync(motion: Animation? = nil) {
    let model = system.model
    let layout = system.pillLayout(in: workspaceID, maxInline: maxInlinePins)
    var shown: [NSView] = []
    if let id = layout.ghost, let info = model.info(id) {
      if ghost?.info.id != id {
        ghost?.removeFromSuperview()
        let view = ExtensionGhost(app: app, system: system, info: info, workspaceID: workspaceID)
        addSubview(view)
        ghost = view
      }
      shown.append(ghost!)
    } else if let old = ghost {
      ghost = nil
      old.removeFromSuperview()
    }
    var keep: Set<String> = []
    func button(_ info: ExtensionInfo, temporary: Bool) -> ExtensionIconButton {
      let key = (temporary ? "t:" : "") + info.id
      keep.insert(key)
      let view = icons[key] ?? {
        let view = ExtensionIconButton(app: app, system: system, workspaceID: workspaceID)
        view.ink = ink
        addSubview(view)
        icons[key] = view
        Self.fadeIn(view, motion: motion)
        return view
      }()
      view.ink = ink
      view.show(info, isTemporary: temporary)
      return view
    }
    if let id = layout.temporary, let info = model.info(id) { shown.append(button(info, temporary: true)) }
    // Inline pins sit to the puzzle's left, oldest nearest the puzzle so pinning or folding newest-first never moves surviving pins.
    for info in layout.inline.reversed().compactMap(model.info) { shown.append(button(info, temporary: false)) }
    if layout.showPuzzle {
      let view = puzzle ?? {
        let view = ExtensionPillOverflowButton(app: app, system: system, workspaceID: workspaceID)
        view.ink = ink
        addSubview(view)
        puzzle = view
        Self.fadeIn(view, motion: motion)
        return view
      }()
      view.ink = ink
      view.inlineIDs = Set(layout.inline)
      shown.append(view)
    } else if let old = puzzle {
      puzzle = nil
      old.leave()
      Self.fadeOut(old, motion: motion)
    }
    for (key, view) in icons where !keep.contains(key) {
      icons[key] = nil
      view.leave()
      Self.fadeOut(view, motion: motion)
    }
    order = shown
    places = layout.places
    invalidateIntrinsicContentSize()
    needsLayout = true
    superview?.needsLayout = true
  }

  /// A fade in on `motion`: from clear to full; at once without one.
  private static func fadeIn(_ view: NSView, motion: Animation?) {
    guard let motion, let layer = view.layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.opacity = 0
    CATransaction.commit()
    LayerMotion.set(layer, "opacity", to: 1, animation: motion)
  }

  /// `.opacity` removal on `motion`: it stays where it was, taking no clicks, until it has faded; at once without one.
  private static func fadeOut(_ view: NSView, motion: Animation?) {
    guard let motion, let layer = view.layer, view.window != nil else {
      view.removeFromSuperview()
      return
    }
    LayerMotion.set(layer, "opacity", to: 0, animation: motion)
    DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration) { [weak view] in view?.removeFromSuperview() }
  }

  /// Each place is a uniform 28 × 28 pt plate (`Metrics.topBarButtonMaxWidth`), separated by 4 pt (`Metrics.topBarPlateGap`).
  static let placeWidth: CGFloat = Metrics.topBarButtonMaxWidth
  static let gap: CGFloat = Metrics.topBarPlateGap

  /// The cluster's width for `places` buttons (28 pt each with 4 pt gaps), nothing without one.
  static func width(places: Int) -> CGFloat {
    places > 0 ? CGFloat(places) * placeWidth + CGFloat(places - 1) * gap : 0
  }

  override var fittingSize: NSSize { NSSize(width: Self.width(places: order.count), height: order.isEmpty ? 0 : Metrics.topBarRowHeight) }

  override var intrinsicContentSize: NSSize { fittingSize }

  override func layout() {
    super.layout()
    var x: CGFloat = 0
    let size = Self.placeWidth
    let y = (bounds.height - Metrics.topBarButtonHeight) / 2
    for view in order {
      view.frame = CGRect(x: x, y: y, width: size, height: Metrics.topBarButtonHeight)
      x += size + Self.gap
    }
  }
}

/// A pinned icon (`ExtensionIconButton`): 16 pt icon centered in a uniform 28 × 28 pt r6 toolbar plate, with neutral
/// Settings-style hover/press/open fills (`ToolbarInk`-aware) and `ExtensionBadge` over the corner.
@MainActor
final class ExtensionIconButton: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  /// Uniform main-toolbar plate width.
  static let width: CGFloat = Metrics.topBarButtonMaxWidth
  private let app: AppState
  private let system: ExtensionsSystem
  private let workspaceID: UUID?
  private let interactive: Bool
  private(set) var info: ExtensionInfo?
  private var isTemporary = false
  var ink: ToolbarInk? { didSet { if ink != oldValue { needsLayout = true } } }
  /// A click on a non-interactive icon (the ghost's).
  var onTap: (() -> Void)?
  /// `.grayscale(_:)` on the icon (the ghost's 0.8), baked into its picture.
  var grayscale: CGFloat {
    get { icon.grayscale }
    set { icon.grayscale = newValue }
  }
  private let hover = StillLayer()
  private let icon: ExtensionIcon
  private var badge: ExtensionBadge?
  private var hovering = false
  /// The hover as last laid out: only a change of it eases the fill (0.1 s ease-out).
  private var shownPlateOpacity: Double?
  private var pressed = false { didSet { if pressed != oldValue { needsLayout = true } } }
  private let pressBounce = PressBounce(scale: 0.97)
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?
  private var observation: StateObservation?
  private var reported = false
  /// What it shows, read by `observation` (`layout()` reads only this).
  private var state = State()

  /// The page's action state, whether its popup is open, and whether it reports its frame (`reportsFrame`).
  private struct State: Equatable {
    var action: ExtensionsSystem.ActionAppearance?
    var isOpen = false
    var needsApproval = false
    var reportsFrame = false
    /// Runs for this workspace's pages: Chrome has it on (`ExtensionInfo.isEnabled`, read live from the model, not
    /// waiting on new permissions) and Dew's scope has it on here (`ExtensionsModel.isActive`, all workspaces or this
    /// one). Its accessibility value, interactive buttons only.
    var isActive = false
  }

  init(app: AppState, system: ExtensionsSystem, workspaceID: UUID?, interactive: Bool = true) {
    self.app = app
    self.system = system
    self.workspaceID = workspaceID
    self.interactive = interactive
    icon = ExtensionIcon(system: system, id: "", size: 16)
    icon.cornerRadius = 3
    super.init(frame: .zero)
    wantsLayer = true
    hover.cornerRadius = Metrics.topBarButtonCornerRadius
    hover.cornerCurve = .continuous
    hover.actions = ["bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(hover)
    addSubview(icon)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    Pointer.button(self)
    tip = ToolTip(on: self, app: app, side: .below) { [weak self] in
      guard let self, let info = self.info else { return [] }
      let action = self.interactive ? self.system.actionAppearance(info.id, in: self.workspaceID, observe: false) : nil
      return [DewToolTip(Self.toolTip(name: info.name, title: action?.title), shortcut: self.app.keycaps(.favoriteExtensionsLauncher))]
    }
  }

  /// What the button shows follows the page's action state, the open popup, the approval look and which window and
  /// workspace are active; tracked once it knows its extension, laid out again only when one of them changed.
  private func observe() {
    if let observation {
      takeState()
      observation.resync()
      return
    }
    observation = StateObservation(value: { [weak self] in self?.readState() }, changed: { [weak self] _ in self?.takeState() })
    takeState()
  }

  private func readState() -> State {
    guard let info else { return State() }
    var state = State()
    state.action = interactive ? system.actionAppearance(info.id, in: workspaceID) : nil
    state.isOpen = interactive && workspaceID.flatMap(system.openExtensionID(in:)) == info.id
    state.needsApproval = system.model.info(info.id)?.needsPermissionApproval == true
    state.reportsFrame = interactive && app.isActiveWindow && workspaceID != nil && workspaceID == system.currentWorkspaceID
    if interactive, let live = system.model.info(info.id), live.isEnabled, !live.needsPermissionApproval {
      state.isActive = system.model.isActive(info.id, in: workspaceID)
    }
    return state
  }

  private func takeState() {
    let old = state
    state = readState()
    badgeContent = Self.badgeContent(state.action?.badgeText ?? "")
    if info != nil, old.isActive != state.isActive || old.action?.badgeText != state.action?.badgeText {
      NSAccessibility.post(element: self, notification: .valueChanged)
    }
    needsLayout = true
  }

  // MARK: Accessibility

  /// For the speed runner outside the app, which reads only ids and a few set values: whether it runs here, in two words
  /// (`.accessibilityValue(interactive ? (isActive ? "active" : "inactive") : "")`). The ghost's has none.
  override func accessibilityValue() -> Any? { interactive ? (state.isActive ? "active" : "inactive") : "" }

  /// The badge, which VoiceOver reads as the button's custom content ("Badge", importance high; none without a badge),
  /// not as its value. Kept from `takeState`, read by accessibility.
  private nonisolated(unsafe) var badgeContent: [AXCustomContent] = []

  private static func badgeContent(_ text: String) -> [AXCustomContent] {
    guard !text.isEmpty else { return [] }
    let content = AXCustomContent(label: "Badge", value: text)
    content.importance = .high
    return [content]
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The extension's name, or the title it set for the page (setTitle) when that says more, as Chrome's tooltip does.
  static func toolTip(name: String, title: String?) -> String {
    guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty, title != name else { return name }
    return title
  }

  func show(_ info: ExtensionInfo, isTemporary: Bool) {
    let changed = self.info?.id != info.id
    self.info = info
    self.isTemporary = isTemporary
    icon.id = info.id
    setAccessibilityLabel(info.name)
    observe()
    if changed, interactive {
      for view in subviews where view !== icon && view !== badge { view.removeFromSuperview() }
      // By the extension's id, never its name (the runner's check: how many are known, how many active).
      setAccessibilityIdentifier("extension.\(info.id)")
      ViewAnchors.tag(self, "extension.pinned.\(workspaceID?.uuidString ?? "global").\(info.id)")
    }
    needsLayout = true
  }

  /// Fading out of the cluster (`ExtensionPillCluster.fadeOut`): it's gone for clicks, VoiceOver, the popup's
  /// anchor and the E2E frames, and draws as it last did.
  private var leaving = false

  func leave() {
    leaving = true
    observation?.cancel()
    ancestorObservers.removeAll()
    ViewAnchors.untag(self)
    if let badge { ViewAnchors.untag(badge) }
    setAccessibilityElement(false)
    if reported, let info {
      system.reportIconFrame(info.id, frame: nil, owner: owner)
      reported = false
      lastReported = nil
    }
  }

  /// Back from `leave` (its cluster waking, `ExtensionPillCluster.wake`): clicks, VoiceOver, its anchors and its frame
  /// again, its state read as it is now.
  func wake() {
    guard leaving else { return }
    leaving = false
    setAccessibilityElement(true)
    if interactive, let info {
      ViewAnchors.tag(self, "extension.pinned.\(workspaceID?.uuidString ?? "global").\(info.id)")
      if let badge { ViewAnchors.tag(badge, "extension.badge.\(workspaceID?.uuidString ?? "global").\(info.id)") }
    }
    observe()
    watchAncestors()
    needsLayout = true
  }

  override func hitTest(_ point: NSPoint) -> NSView? { leaving ? nil : super.hitTest(point) }

  private var isOpen: Bool { state.isOpen }

  /// The active window's icons only (more windows: the popup hangs from the window it opened in).
  private var reportsFrame: Bool { state.reportsFrame }

  override func layout() {
    super.layout()
    guard let info, !leaving else { return }
    // Unclipped, here, once it's in its window: the badge hangs past the button's bottom-right corner (1.5 pt past its
    // right edge in the pill's 24 pt), and a view that clips to its bounds (AppKit's default, set back to true when the
    // view is added) masks its layer to the rounded 7 pt corner below, which cut the badge's right end and corner off.
    // The open fill is the layer's own rounded background and the hover its own rounded sublayer.
    if clipsToBounds { clipsToBounds = false }
    let appearance = effectiveAppearance
    let action = state.action
    icon.image = action?.icon
    icon.frame = CGRect(x: (bounds.width - 16) / 2, y: (bounds.height - 16) / 2, width: 16, height: 16)
    layer?.cornerRadius = Metrics.topBarButtonCornerRadius
    layer?.cornerCurve = .continuous
    layer?.backgroundColor = nil
    hover.frame = bounds
    hover.cornerRadius = Metrics.topBarButtonCornerRadius
    let plateOpacity: Double = pressed ? (ink?.pressPlateOpacity ?? 0.14)
      : isOpen ? (ink?.openPlateOpacity ?? 0.10)
      : hovering ? (ink?.hoverPlateOpacity ?? 0.08) : 0
    let plateChanged = shownPlateOpacity.map { $0 != plateOpacity } ?? false
    shownPlateOpacity = plateOpacity
    LayerMotion.replace(hover, "backgroundColor", to: NSColor.labelColor.opacity(plateOpacity).cgColor(in: appearance),
                            animation: plateChanged ? AnimationPolicy.app(.easeOut(duration: 0.1)) : nil)
    icon.fallbackColor = ink?.strong == true ? .labelColor : .secondaryLabelColor
    icon.needsLayout = true
    if let action, !action.badgeText.isEmpty {
      if badge == nil {
        let view = ExtensionBadge()
        addSubview(view)
        badge = view
        ViewAnchors.tag(view, "extension.badge.\(workspaceID?.uuidString ?? "global").\(info.id)")
      }
      badge?.show(text: action.badgeText, background: action.badgeBackground, foreground: action.badgeTextColor)
      let s = badge!.fittingSize
      // Over the icon's corner as Chrome's: its middle on the icon's bottom edge, its right end 5 pt past the icon's,
      // longer badges growing leftward (`.overlay(alignment: .bottomTrailing)`'s guides).
      badge?.frame = CGRect(x: icon.frame.maxX + 5 - s.width, y: icon.frame.maxY - s.height / 2, width: s.width, height: s.height)
    } else {
      badge?.removeFromSuperview()
      badge = nil
    }
    report()
  }

  private var lastReported: CGRect?
  private let ancestorObservers = ObserverBag()
  /// This icon, as the reporter (`IconFrameReporter`'s owner): going, it clears the frame only if it's still its own (the
  /// same extension's icon coming in its place, as an open one gets pinned, may have reported first).
  private let owner = UUID()

  /// `onGeometryChange(.global)`: the frame in the window's content (top left), again whenever it changes.
  private func report() {
    guard let info, !leaving else { return }
    if reportsFrame, !foldedAway, let window, let content = window.contentView {
      let inWindow = convert(bounds, to: nil)
      let frame = CGRect(x: inWindow.minX, y: content.bounds.height - inWindow.maxY, width: inWindow.width, height: inWindow.height)
      guard frame != lastReported else { return }
      lastReported = frame
      system.reportIconFrame(info.id, frame: frame, owner: owner)
      reported = true
    } else if reported {
      system.reportIconFrame(info.id, frame: nil, owner: owner)
      reported = false
      lastReported = nil
    }
  }

  /// A move of any view it sits in (the sidebar sliding, a scroll, the window resizing) moves the icon too: it reports
  /// from its next layout, once every view has its place.
  private func watchAncestors() {
    ancestorObservers.removeAll()
    guard window != nil, !leaving else { return }
    var view = superview
    while let ancestor = view {
      for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
        ancestorObservers.add(NotificationCenter.default.addObserver(forName: name, object: ancestor, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.needsLayout = true }
        })
      }
      view = ancestor.superview
    }
  }

  /// Moved in its row at the same size (no layout of its own): it reports again.
  override func setFrameOrigin(_ newOrigin: NSPoint) {
    super.setFrameOrigin(newOrigin)
    needsLayout = true
  }

  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    watchAncestors()
  }

  /// Hidden, or its cluster is (folded into its row's "…"): its frame goes, so a popup doesn't hang from where it last
  /// showed. A row hidden as a whole (the top bar hiding, a Peek's cover) keeps it: an open popup keeps pointing at it.
  private var foldedAway: Bool { isHidden || superview?.isHidden == true }

  override func viewDidHide() {
    super.viewDidHide()
    report()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    watchAncestors()
    if window == nil, reported, let info {
      system.reportIconFrame(info.id, frame: nil, owner: owner)
      reported = false
      lastReported = nil
    } else {
      needsLayout = true
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hover(true) }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hover(false) }

  /// The hover fill fades in `layout()`; the puzzle piece's ink (primary 50 → 60 %) crossfades on the same 0.1 s ease
  /// (a picture icon isn't tinted).
  private func hover(_ on: Bool) {
    hovering = on
    if let info, AnimationPolicy.app.enabled, icon.image == nil, system.icon(info.id) == nil, let layer = icon.layer {
      let fade = CATransition()
      fade.type = .fade
      fade.duration = Motion.duration(0.1)
      fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      layer.add(fade, forKey: "dew.tint")
    }
    needsLayout = true
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {
    pressed = true
    pressBounce.down(self)
  }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) {
    guard pressed else { return }
    pressBounce.dragged(event, in: self)
  }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    let wasPressed = pressed
    pressed = false
    pressBounce.up(self)
    guard wasPressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    click()
  }
  override func accessibilityPerformPress() -> Bool { click(); return true }

  private func click() {
    guard let info, !leaving else { return }
    if interactive {
      report()
      system.togglePopup(info.id)
    } else {
      onTap?()
    }
  }

  // Pointer action: extension-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    guard interactive, let info else { return nil }
    var items: [DewMenuItem] = [.button(info.name, image: system.icon(info.id).map { MenuImages.resized($0, to: 16) }, enabled: false) {}]
    if isTemporary {
      items.append(.button("Pin", systemImage: "pin") { [weak self] in self?.system.model.setPinned(info.id, in: self?.workspaceID, pinned: true) })
    } else {
      items.append(.button("Unpin", systemImage: "pin.slash") { [weak self] in self?.system.model.setPinned(info.id, in: self?.workspaceID, pinned: false) })
    }
    items.append(.divider)
    items.append(.button("Manage extensions", systemImage: "puzzlepiece.extension") { [weak self] in self?.system.toggleManager() })
    return Menus.menu(items)
  }
}

/// Images resized as the menus show them (`NSImage.resized(to:)` of ExtensionTitleRowViews.swift).
enum MenuImages {
  static func resized(_ image: NSImage, to side: CGFloat) -> NSImage {
    NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
      image.draw(in: rect)
      return true
    }
  }
}

extension ExtensionIconButton: AXCustomContentProvider {
  nonisolated var accessibilityCustomContent: [AXCustomContent]! {
    get { badgeContent }
    set { badgeContent = newValue ?? [] }
  }
}

/// An extension's badge (chrome.action.setBadgeText) drawn like Chrome's: at most four characters, 8.5 pt semibold,
/// monospaced digits, 2.5 pt in, at least 12 × 11 pt and at most as wide as the button from its left edge to the badge's
/// right end (27 pt: wider text shrinks, to 60 %, rather than covering the next icon or losing characters), r3.5, in the extension's colors (drawn opaque), else a
/// neutral one with the most contrasting text. The text is drawn here, centered by its own width and line height: an
/// `NSTextField` label set it 1.5-2 pt right of the middle (its cell's insets), which showed once the badge was no
/// longer cut off.
@MainActor
final class ExtensionBadge: NSView {
  private var text = ""
  private var font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold)  // text-size: the top-bar badge keeps its size
  private var background: RGBA?
  private var foreground: RGBA?

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.cornerRadius = 3.5
    layer?.cornerCurve = .continuous
    layerContentsRedrawPolicy = .onSetNeedsDisplay
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// The room from the pinned button's left edge to the badge's right end, 5 pt past the centered 16 pt icon's, so a full
  /// badge, growing leftward, stays inside its button.
  static let maxWidth: CGFloat = ExtensionIconButton.width / 2 + 8 + 5
  private static let fontSize: CGFloat = 8.5

  private static func width(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }

  func show(text: String, background: RGBA?, foreground: RGBA?) {
    let shown = String(text.prefix(4))
    if self.text != shown {
      self.text = shown
      // `.minimumScaleFactor(0.6)`: the text's room is the badge's most less its 2.5 pt either side.
      // text-size: an extension's badge on its top-bar button (the top bar keeps its size).
      let full = NSFont.monospacedDigitSystemFont(ofSize: Self.fontSize, weight: .semibold)
      let natural = Self.width(shown, full)
      let room = Self.maxWidth - 5
      // text-size: the badge's text shrunk into its fixed room.
      font = natural > room ? NSFont.monospacedDigitSystemFont(ofSize: Self.fontSize * max(0.6, room / natural), weight: .semibold) : full
      needsDisplay = true
    }
    if self.background != background || self.foreground != foreground {
      self.background = background
      self.foreground = foreground
      needsLayout = true
      needsDisplay = true
    }
  }

  /// Chrome's default (`kColorExtensionIconBadgeBackgroundDefault`).
  private func fill(dark: Bool) -> RGBA {
    if let background { return RGBA(r: background.r, g: background.g, b: background.b) }
    return dark ? RGBA(r: 0x47 / 255, g: 0x47 / 255, b: 0x47 / 255) : RGBA(r: 0xE3 / 255, g: 0xE3 / 255, b: 0xE3 / 255)
  }

  static func relativeLuminance(_ c: RGBA) -> Double {
    func channel(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b)
  }

  /// `.frame(minWidth: 12, maxWidth: 27, minHeight: 11).fixedSize()` round the text and its 2.5 pt either side: as wide
  /// as the text at full size, capped (the text then shrinks into it).
  override var fittingSize: NSSize {
    // text-size: the top-bar badge's own size, as above.
    let full = NSFont.monospacedDigitSystemFont(ofSize: Self.fontSize, weight: .semibold)
    let lineHeight = (text as NSString).size(withAttributes: [.font: font]).height
    return NSSize(width: min(Self.maxWidth, max(12, Self.width(text, full) + 5)), height: max(11, lineHeight))
  }

  private var dark: Bool { ColorMath.isDark(effectiveAppearance) }

  override func layout() {
    super.layout()
    layer?.backgroundColor = fill(dark: dark).nsColor.cgColor
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    let fill = fill(dark: dark)
    let ink = foreground ?? (Self.relativeLuminance(fill) > 0.18 ? RGBA(r: 0, g: 0, b: 0) : RGBA(r: 1, g: 1, b: 1))
    // The fill under the text too (the layer's rounded clip trims it), so the text is drawn on an opaque fill.
    fill.nsColor.setFill()
    bounds.fill()
    let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink.nsColor])
    let s = string.size()
    string.draw(at: NSPoint(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2))
  }
}

/// The persistent trailing extensions puzzle (`ExtensionPillOverflowButton`): Dew's upright classic puzzle outline
/// (`SymbolImages.extensionsPuzzleSymbol`) at 16 pt in a uniform 28 × 28 pt r6 toolbar plate (`TopBarButton` with
/// `usesPlateStyle = true`). Its popover shows every active extension in the workspace as compact icon tiles
/// (`ExtensionSettingsTile`, pinned first in pin order, then unpinned A-Z) plus the `+` add/manage tile
/// (`AddExtensionTile`). Unpinned and folded popups hang from it (`ExtensionsSystem.reportPuzzleFrame`).
@MainActor
final class ExtensionPillOverflowButton: NSView, NSPopoverDelegate {
  private let app: AppState
  private let system: ExtensionsSystem
  private let workspaceID: UUID
  /// Inline pinned ids shown beside the puzzle (any open extension NOT in this set lights the puzzle chip).
  var inlineIDs: Set<String> = [] {
    didSet {
      guard inlineIDs != oldValue else { return }
      takeState()
    }
  }
  var ink: ToolbarInk? {
    didSet {
      guard ink != oldValue else { return }
      button.ink = ink
    }
  }
  private let button = TopBarButton(symbol: SymbolImages.extensionsPuzzleSymbol, identifier: "extension.overflow")
  private var popover: DewPopover?
  private var list: ExtensionPillOverflowList?
  private var tip: ToolTip?
  private var observation: StateObservation?
  private var state = State()
  private var leaving = false
  /// This puzzle, as the reporter: going, it clears the frame only if it's still its own (another window's may have
  /// reported since).
  private let owner = UUID()
  private var lastReported: CGRect?
  private let ancestorObservers = ObserverBag()

  /// Whether the open popup hangs from this puzzle, and whether it reports its frame (the active window's current workspace).
  private struct State: Equatable {
    var open = false
    var reports = false
  }

  init(app: AppState, system: ExtensionsSystem, workspaceID: UUID) {
    self.app = app
    self.system = system
    self.workspaceID = workspaceID
    super.init(frame: .zero)
    wantsLayer = true
    button.usesPlateStyle = true
    button.setAccessibilityLabel("Extensions")
    button.action = { [weak self] in self?.toggle() }
    button.keyboardFocusable = true
    addSubview(button)
    tip = ToolTip(on: button, app: app) { [DewToolTip("Extensions")] }
    ViewAnchors.tag(self, "extension.overflow.\(workspaceID.uuidString)")
    observation = StateObservation(value: { [weak self] in self?.readState() }, changed: { [weak self] _ in self?.takeState() })
    state = readState()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }
  override func hitTest(_ point: NSPoint) -> NSView? { leaving ? nil : super.hitTest(point) }

  private func readState() -> State {
    let openID = system.openExtensionID(in: workspaceID)
    let anchoredHere = openID.map { !inlineIDs.contains($0) } ?? false
    return State(open: anchoredHere, reports: app.isActiveWindow && workspaceID == system.currentWorkspaceID)
  }

  private func takeState() {
    let old = state
    state = readState()
    if state.reports != old.reports {
      if !state.reports {
        if lastReported != nil { system.reportPuzzleFrame(nil, owner: owner) }
        // Close the list automatically if the active workspace or owning window changes so a stale click cannot act on another workspace.
        popover?.close()
      }
      lastReported = nil
    }
    needsLayout = true
  }

  /// Fading out of the pill: gone for clicks, VoiceOver, the popup's anchor and the E2E frames; its dropdown closes.
  func leave() {
    leaving = true
    observation?.cancel()
    ancestorObservers.removeAll()
    ViewAnchors.untag(self)
    button.setAccessibilityElement(false)
    button.keyboardFocusable = false
    popover?.close()
    system.reportPuzzleFrame(nil, owner: owner)
    lastReported = nil
  }

  /// Back from `leave` (its cluster waking, `ExtensionPillCluster.wake`): clicks, VoiceOver, keyboard, its anchor and its
  /// frame again.
  func wake() {
    guard leaving else { return }
    leaving = false
    ViewAnchors.tag(self, "extension.overflow.\(workspaceID.uuidString)")
    button.setAccessibilityElement(true)
    button.keyboardFocusable = true
    observation = StateObservation(value: { [weak self] in self?.readState() }, changed: { [weak self] _ in self?.takeState() })
    takeState()
    watchAncestors()
  }

  override func layout() {
    super.layout()
    button.frame = bounds
    button.isOpen = (popover?.isShown == true) || state.open
    report()
    // Its dropdown hangs from it: moved in the window (the pill folding again, the window resizing), it follows.
    if let popover, popover.isShown, window != nil {
      let inWindow = convert(bounds, to: nil)
      if inWindow != placedAt {
        placedAt = inWindow
        popover.reposition()
      }
    }
  }

  /// Where in its window the open dropdown was last placed from.
  private var placedAt: CGRect?

  /// `onGeometryChange(.global)`: the frame in the window's content (top left), again whenever it changes.
  private func report() {
    guard !leaving, state.reports, let window, let content = window.contentView else { return }
    // Hidden with its cluster (folded into its row's "…"): its frame goes (`viewDidHide`).
    guard !foldedAway else { return }
    let inWindow = convert(bounds, to: nil)
    let frame = CGRect(x: inWindow.minX, y: content.bounds.height - inWindow.maxY, width: inWindow.width, height: inWindow.height)
    guard frame != lastReported else { return }
    lastReported = frame
    system.reportPuzzleFrame(frame, owner: owner)
  }

  override func setFrameOrigin(_ newOrigin: NSPoint) {
    super.setFrameOrigin(newOrigin)
    needsLayout = true
  }

  /// A move of any view it sits in (the window resizing, the pill re-centering) moves the puzzle too.
  private func watchAncestors() {
    ancestorObservers.removeAll()
    guard window != nil, !leaving else { return }
    var view = superview
    while let ancestor = view {
      for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
        ancestorObservers.add(NotificationCenter.default.addObserver(forName: name, object: ancestor, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.needsLayout = true }
        })
      }
      view = ancestor.superview
    }
  }

  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    watchAncestors()
  }

  /// Hidden, or its cluster is (folded into its row's "…", whose own frame stands for it then): its frame goes. It reports
  /// again from its next layout once it shows. A row hidden as a whole (the top bar hiding, a Peek's cover) keeps it: an
  /// open popup keeps pointing at it.
  private var foldedAway: Bool { isHidden || superview?.isHidden == true }

  override func viewDidHide() {
    super.viewDidHide()
    guard foldedAway else { return }
    if lastReported != nil { system.reportPuzzleFrame(nil, owner: owner) }
    lastReported = nil
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    watchAncestors()
    if window == nil {
      system.reportPuzzleFrame(nil, owner: owner)
      lastReported = nil
      popover?.close()
    } else {
      needsLayout = true
    }
  }

  /// Opens or closes the extensions list popover under the puzzle piece.
  private func toggle() {
    if let popover, popover.isShown {
      popover.close()
      return
    }
    let (popover, content) = ExtensionPillOverflowList.present(app: app, system: system, workspaceID: workspaceID, from: self,
                                                                delegate: self)
    self.popover = popover
    list = content
    placedAt = window.map { _ in convert(bounds, to: nil) }
    if let first = content.firstKeyView { content.window?.makeFirstResponder(first) }
    needsLayout = true
  }

  func popoverDidClose(_ notification: Notification) {
    popover = nil
    list = nil
    placedAt = nil
    needsLayout = true
  }
}

/// The puzzle's icon-tile popover: shows every active extension in the workspace as Workspace Settings' compact tiles
/// (`ExtensionSettingsTile`: 48 × 32 pt r8 plates with 18 pt icon, hover tooltip, and corner pin/unpin badge), pinned
/// first in pin order then unpinned A-Z on open (keeping order steady while pinning/unpinning), followed by the `+`
/// add/manage tile (`AddExtensionTile`), on frosted theme glass. Wraps neatly at 4 columns (scrolling past 3 rows).
@MainActor
final class ExtensionPillOverflowList: NSView {
  /// The list in a popover under `anchor`: the puzzle, or a page's "…" holding the extensions while its row is too
  /// narrow for the puzzle (`TitlePill`). The popover closes itself when a tile is chosen.
  @discardableResult
  static func present(app: AppState, system: ExtensionsSystem, workspaceID: UUID, from anchor: NSView,
                      delegate: NSPopoverDelegate?) -> (DewPopover, ExtensionPillOverflowList) {
    let popover = DewPopover()
    let content = ExtensionPillOverflowList(app: app, system: system, workspaceID: workspaceID) { [weak popover] in popover?.close() }
    let controller = NSViewController()
    controller.view = content
    popover.behavior = .transient
    content.appearanceChanged = { [weak popover] in popover?.appearance = $0 }
    content.followAppearance()
    popover.contentViewController = controller
    popover.contentSize = content.fittingSize
    content.sizeChanged = { [weak popover, weak content] in
      guard let content else { return }
      content.frame.size = content.fittingSize
      popover?.contentSize = content.fittingSize
    }
    popover.delegate = delegate
    popover.show(relativeTo: anchor.bounds, of: anchor, side: .bottom)
    return (popover, content)
  }

  private static let maxPerRow = 4
  private static let maxVisibleRows = 3
  private static let colGap: CGFloat = 8
  private static let rowGap: CGFloat = 10
  private static let inset: CGFloat = 12
  private static let badgeOverhang: CGFloat = 5

  private let app: AppState
  private let system: ExtensionsSystem
  private let workspaceID: UUID
  private let close: () -> Void
  /// Snapshot order captured on open so toggling pins never jumps tiles under the pointer.
  private var snapshot: [String] = []
  private var tiles: [String: ExtensionSettingsTile] = [:]
  private var ordered: [NSView] = []
  private let add: AddExtensionTile
  private let scroll = NSScrollView()
  private let grid = ExtensionSuggestionsFlipped()
  /// The tile under the pointer (`TileHover`): past three rows the grid scrolls, and AppKit sends no entry or exit to a
  /// tile scrolled under or out from under a still pointer.
  private lazy var hover: ScrollHover<String> = ScrollHover(scroll, row: { [weak self] sample in
    TileHover.key(at: sample.windowPoint, in: self?.ordered ?? [])
  }, changed: { [weak self] old, new in TileHover.show(old, new, in: self?.ordered ?? []) })
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?
  private var activeObservation: StateObservation?
  var sizeChanged: (() -> Void)?
  var appearanceChanged: ((NSAppearance?) -> Void)?

  init(app: AppState, system: ExtensionsSystem, workspaceID: UUID, close: @escaping () -> Void) {
    self.app = app
    self.system = system
    self.workspaceID = workspaceID
    self.close = close
    colors = PaletteColors(app.palette)
    add = AddExtensionTile(app: app, system: system, workspaceID: workspaceID, onDismiss: close)
    super.init(frame: .zero)
    wantsLayer = true
    ViewAnchors.tag(self, "extension.overflow.list")
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Extensions")
    setAccessibilityIdentifier("extension.overflow.list")

    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.verticalScrollElasticity = .allowed
    scroll.documentView = grid
    addSubview(scroll)
    grid.addSubview(add)
    _ = hover
    add.pointerCrossed = { [weak self] in self?.hover.sync() }

    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      self?.colors = colors
      self?.followAppearance()
      self?.needsLayout = true
    }
    activeObservation = StateObservation(
      value: { [weak self] in self?.activeIDs() ?? [] },
      changed: { [weak self] _ in self?.rebuild(preserveOrder: true) }
    )
    rebuild(preserveOrder: false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func followAppearance() {
    let dark = app.palette.resolvedColorScheme == .dark
    let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    let look = NSAppearance(named: contrast ? (dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
                            : (dark ? .darkAqua : .aqua))
    guard appearance?.name != look?.name else { return }
    appearance = look
    appearanceChanged?(look)
    needsLayout = true
  }

  /// The first tile, when it takes the keyboard (Full Keyboard Access on).
  var firstKeyView: NSView? { ordered.first.flatMap { $0.acceptsFirstResponder ? $0 : nil } }

  private func activeIDs() -> [String] {
    system.model.activeExtensions(in: workspaceID).map(\.id)
  }

  private func orderedExtensions(preserveOrder: Bool) -> [ExtensionInfo] {
    let active = system.model.activeExtensions(in: workspaceID)
    let byID = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })
    if preserveOrder, !snapshot.isEmpty {
      var result = snapshot.compactMap { byID[$0] }
      let seen = Set(result.map(\.id))
      let added = active.filter { !seen.contains($0.id) }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
      result.append(contentsOf: added)
      snapshot = result.map(\.id)
      return result
    }
    let pinnedIDs = system.model.pinnedExtensions(in: workspaceID).map(\.id)
    let pinned = pinnedIDs.compactMap { byID[$0] }
    let pinnedSet = Set(pinned.map(\.id))
    let unpinned = active.filter { !pinnedSet.contains($0.id) }
      .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    let all = pinned + unpinned
    snapshot = all.map(\.id)
    return all
  }

  private func rebuild(preserveOrder: Bool) {
    let infos = orderedExtensions(preserveOrder: preserveOrder)
    var keep: Set<String> = []
    var views: [NSView] = infos.map { info in
      keep.insert(info.id)
      let tile = tiles[info.id] ?? {
        let tile = ExtensionSettingsTile(app: app, system: system, workspaceID: workspaceID, iconCornerRadius: 3)
        tile.onOpen = { [weak self] in self?.close() }
        tile.pointerCrossed = { [weak self] in self?.hover.sync() }
        grid.addSubview(tile)
        tiles[info.id] = tile
        return tile
      }()
      tile.show(info)
      return tile
    }
    for (id, tile) in tiles where !keep.contains(id) {
      tile.removeFromSuperview()
      tiles[id] = nil
    }
    views.append(add)
    ordered = views
    let size = fittingSize
    if frame.size != size {
      frame.size = size
      sizeChanged?()
    }
    needsLayout = true
    // Tiles come, go or move under a still pointer: the hover is read again once they're laid out.
    hover.syncSoon()
  }

  private var columnCount: Int { max(1, min(Self.maxPerRow, ordered.count)) }
  private var rowCount: Int { max(1, (ordered.count + columnCount - 1) / columnCount) }

  private var contentGridSize: NSSize {
    let tile = PinnedExtensionsSection.tile
    let cols = CGFloat(columnCount), rows = CGFloat(rowCount)
    let w = cols * tile.width + max(0, cols - 1) * Self.colGap + Self.badgeOverhang
    let h = rows * tile.height + max(0, rows - 1) * Self.rowGap + Self.badgeOverhang
    return NSSize(width: w, height: h)
  }

  private var visibleGridHeight: CGFloat {
    let tile = PinnedExtensionsSection.tile
    let shownRows = CGFloat(min(rowCount, Self.maxVisibleRows))
    return shownRows * tile.height + max(0, shownRows - 1) * Self.rowGap + Self.badgeOverhang
  }

  override var fittingSize: NSSize {
    NSSize(width: Self.inset * 2 + contentGridSize.width, height: Self.inset * 2 + visibleGridHeight)
  }

  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    DewPopoverFill.paint(.frost, DewPopoverFill.Colors(colors), under: self, appearance: effectiveAppearance)
    let tile = PinnedExtensionsSection.tile
    let full = contentGridSize
    let shownH = visibleGridHeight
    scroll.frame = CGRect(x: Self.inset, y: Self.inset, width: full.width, height: shownH)
    grid.frame = CGRect(x: 0, y: 0, width: full.width, height: full.height)
    let cols = columnCount
    for (index, view) in ordered.enumerated() {
      let col = index % cols, row = index / cols
      view.frame = CGRect(x: CGFloat(col) * (tile.width + Self.colGap),
                          y: CGFloat(row) * (tile.height + Self.rowGap),
                          width: tile.width + Self.badgeOverhang,
                          height: tile.height + Self.badgeOverhang)
    }
  }
}

/// The grayed icon of a just-installed extension (`NewExtensionGhost`, 80 % gray at 50 %) anchoring "New extension!"
/// under the title pill, once the top bar is on screen (0.4 s after; a floating one is held shown for it,
/// `ExtensionsSystem.holdTopBarForPrompt`, until it's answered or gone). Not while Dew is behind another app: it would take
/// the person's keyboard there (`PanelKeyboard`); it waits, and greets them when they come back to Dew. A click pins it
/// and opens its popup.
@MainActor
final class ExtensionGhost: NSView, NSPopoverDelegate {
  let info: ExtensionInfo
  private let app: AppState
  private let system: ExtensionsSystem
  private let workspaceID: UUID
  private let button: ExtensionIconButton
  /// Whether the top bar is on screen (`currentShowTopBar`, an observable read: the popover hides while it's away and comes
  /// back with it).
  private var topBarShown: Bool { app.layout.currentShowTopBar }
  private var popover: DewPopover?
  private var timer: DispatchWorkItem?
  /// `presented`: the popover is wanted (shown while the sidebar is on screen).
  private var presented = false
  private var sidebarWatch: StateObservation?

  init(app: AppState, system: ExtensionsSystem, info: ExtensionInfo, workspaceID: UUID) {
    self.info = info
    self.app = app
    self.system = system
    self.workspaceID = workspaceID
    button = ExtensionIconButton(app: app, system: system, workspaceID: workspaceID, interactive: false)
    super.init(frame: .zero)
    wantsLayer = true
    button.show(info, isTemporary: false)
    button.onTap = { [weak self] in self?.pinAndOpen() }
    addSubview(button)
    // `.grayscale(0.8).opacity(0.5)`: the gray baked into its icon (no Core Image filter at rest); the rest of
    // the ghost is gray already (its hover fill is primary at 8 %, it has no badge).
    button.grayscale = 0.8
    alphaValue = 0.5
    ViewAnchors.tag(self, "extension.newGhost.\(workspaceID.uuidString).\(info.id)")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    button.frame = bounds
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    timer?.cancel()
    // Gone from the window (another workspace, the row rebuilt): the popover goes, the "new" state stays; back, it shows
    // again if it was wanted. Pinned or gone some other way (Workspace Settings' badge, an uninstall): the top bar is free
    // to hide again (`.onDisappear { releaseTopBar() }`).
    guard window != nil else {
      closeQuietly()
      releaseTopBar()
      return
    }
    watchSidebar()
    sidebarChanged()
  }

  /// `.task(id: [topBarShown, front.isFront])`: the top bar's check and whether Dew is in front (`PanelKeyboard.FrontApp`).
  private func watchSidebar() {
    sidebarWatch = StateObservation(value: { [weak self] in [self?.topBarShown ?? false, PanelKeyboard.FrontApp.shared.isFront] },
                                   changed: { [weak self] _ in self?.sidebarChanged() })
  }

  /// `.popover(isPresented: presented && topBarShown)` and `.task(id: [topBarShown, front.isFront])`.
  private func sidebarChanged() {
    guard window != nil else { return }
    if topBarShown {
      if presented, popover == nil { present() } else if !presented { schedule() }
    } else {
      closeQuietly()
    }
  }

  /// `.task(id: [topBarShown, front.isFront])`: wanted 0.4 s after the top bar is on screen with Dew in front.
  private func schedule() {
    timer?.cancel()
    guard topBarShown, PanelKeyboard.FrontApp.shared.isFront, !presented else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.window != nil, self.popover == nil, self.topBarShown, PanelKeyboard.FrontApp.shared.isFront else { return }
      self.presented = true
      self.present()
    }
    timer = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
  }

  private func present() {
    let content = NewExtensionPopover(app: app, system: system, info: info, workspaceID: workspaceID) { [weak self] in self?.close() }
    let controller = NSViewController()
    controller.view = content
    let popover = DewPopover()
    // The new-extension ghost holds other controls: its click closes it and goes on.
    popover.anchorClickOnlyCloses = false
    popover.behavior = .transient
    popover.contentViewController = controller
    popover.contentSize = content.fittingSize
    popover.delegate = self
    // `arrowEdge: .bottom`: under the title pill.
    popover.show(relativeTo: bounds, of: self, side: .bottom)
    self.popover = popover
  }

  /// The person's close (Pin, a click on the ghost): `presented` goes false.
  private func close() {
    presented = false
    popover?.close()
  }

  /// Closed by the ghost itself (the sidebar went, the ghost left), not by the person: detached first, so its fade-out's
  /// close reaches no one.
  private func closeQuietly() {
    guard let popover else { return }
    popover.delegate = nil
    self.popover = nil
    popover.close()
  }

  func popoverDidClose(_ notification: Notification) {
    popover = nil
    // A transient close is the person's too. `.onChange(of: presented) { if !shown { dismissNewExtension(); releaseTopBar() } }`.
    presented = false
    system.model.dismissNewExtension()
    releaseTopBar()
  }

  /// Lets go of this window's top bar only (another window's prompt may hold its own).
  private func releaseTopBar() {
    if app.layout.showingExtensionPrompt { withAppAnimation(.fastSnap) { app.layout.showingExtensionPrompt = false } }
  }

  private func pinAndOpen() {
    close()
    system.model.setPinned(info.id, in: workspaceID, pinned: true)
    system.model.dismissNewExtension()
    system.togglePopup(info.id)
  }
}

/// "New extension!" (`NewExtensionPopover`): its title (14 pt bold) and the name (caption 2, secondary, one line) 2 pt
/// apart, the icon (28 pt) on the right; 10 pt down, "📌 Pin to top bar" (main-alt). 220 pt, 15 × 17 pt in, on the
/// popover's own glass filled with the theme's background.
@MainActor
final class NewExtensionPopover: NSView {
  private let app: AppState
  private let title = wrappingLabel("New extension!", size: 14, weight: .bold, lines: 1)
  private let name = wrappingLabel("", size: 10, color: .secondaryLabelColor, lines: 1)
  private let icon: ExtensionIcon
  private let pin: ExtensionNavButton
  private var tip: ToolTip?
  /// The theme's colors (read by `paletteObservation`, not in `layout()`).
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?

  init(app: AppState, system: ExtensionsSystem, info: ExtensionInfo, workspaceID: UUID, dismiss: @escaping () -> Void) {
    self.app = app
    colors = PaletteColors(app.palette)
    icon = ExtensionIcon(system: system, id: info.id, size: 28)
    pin = ExtensionNavButton(app: app, title: "Pin to top bar", icon: "pin.fill", style: .mainAlt)
    super.init(frame: CGRect(x: 0, y: 0, width: 220, height: 100))
    wantsLayer = true
    name.stringValue = info.name
    // `.dewToolTipReveal(name)`: the whole name when it's cut off.
    tip = ToolTip(on: name, app: app) { [weak name] in
      guard let name, name.intrinsicContentSize.width > name.frame.width + 0.5 else { return [] }
      return [DewToolTip(info.name)]
    }
    pin.action = { [weak system] in
      system?.model.setPinned(info.id, in: workspaceID, pinned: true)
      system?.model.dismissNewExtension()
      dismiss()
    }
    for view in [title, name, icon, pin] as [NSView] { addSubview(view) }
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      self?.colors = colors
      self?.needsLayout = true
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var topHeight: CGFloat {
    max(28, ceil(title.intrinsicContentSize.height) + 2 + ceil(name.intrinsicContentSize.height))
  }

  override var fittingSize: NSSize { NSSize(width: 220, height: 17 + topHeight + 10 + pin.fittingSize.height + 17) }

  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    // `popoverFill(theme.background)`: the theme's background at the frame's glass fill on the popover's frame view (the
    // bubble's clip), so it covers the arrow too, as Workspace Settings' does; on this view alone the arrow was left
    // empty (an outline only).
    DewPopoverFill.paint(.frost, DewPopoverFill.Colors(colors), under: self,
                         appearance: effectiveAppearance)
    let inner = bounds.insetBy(dx: 15, dy: 17)
    icon.frame = CGRect(x: inner.maxX - 28, y: inner.minY, width: 28, height: 28)
    let t = title.intrinsicContentSize
    title.frame = CGRect(x: inner.minX - 2, y: inner.minY, width: min(t.width, inner.width - 36 + 4), height: ceil(t.height))
    let n = name.intrinsicContentSize
    name.frame = CGRect(x: inner.minX - 2, y: title.frame.maxY + 2, width: min(n.width, inner.width - 36 + 4), height: ceil(n.height))
    let p = pin.fittingSize.height
    pin.frame = CGRect(x: inner.minX, y: inner.minY + topHeight + 10, width: inner.width, height: p)
  }
}

/// `ExtensionNavButton`: its symbol and title 4 pt apart (13 pt semibold; 12 pt bloated), full width,
/// 8 pt in (10 bloated), r7; main / main-alt / a color: the background on it, a step lighter hovered; cancel: secondary on
/// the background two steps up; hollow: a 1.5 pt edge in the color.
@MainActor
final class ExtensionNavButton: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  enum Style { case main, mainAlt, cancel, plainFilled(NSColor), hollow(NSColor) }
  var action: (() -> Void)?
  private let app: AppState
  private let style: Style
  private let bloated: Bool
  /// A `Label`: its natural width holds the cell's 2 pt either side (a plain label's is the bare text's on macOS 26,
  /// which cut its title short).
  private let label = Label(labelWithString: "")
  private let glyph = StillLayer()
  private let icon: String?
  private let edge = StillShapeLayer()
  private var hovered = false
  private var tracking: NSTrackingArea?
  /// The theme's colors (read by `paletteObservation`, not in `layout()`).
  private var palette: PaletteColors
  private var paletteObservation: StateObservation?

  init(app: AppState, title: String, icon: String?, style: Style, bloated: Bool = false) {
    self.app = app
    palette = PaletteColors(app.palette)
    self.style = style
    self.bloated = bloated
    self.icon = icon
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 7
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true
    label.stringValue = title
    DewType.track(label, bloated ? 12 : 13, weight: .semibold)
    label.lineBreakMode = .byTruncatingTail
    addSubview(label)
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    edge.fillColor = nil
    edge.lineWidth = 1.5
    layer?.addSublayer(edge)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(title)
    Pointer.button(self)
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      self?.palette = colors
      self?.needsLayout = true
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var pad: CGFloat { bloated ? 10 : 8 }

  /// The symbol's size at the title's point size and weight (its color doesn't change it).
  private var glyphSize: CGSize {
    guard let icon, let g = SymbolImages.image(icon, pointSize: bloated ? 12 : 13, weight: .semibold, color: .labelColor,
                                              appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) else { return .zero }
    return g.size
  }

  /// The row's height is its taller part's: `pin.fill` at 13 pt stands taller than the title's line (34 pt, not 32).
  override var fittingSize: NSSize {
    let g = glyphSize
    let content = CGSize(width: label.intrinsicContentSize.width + (g.width > 0 ? g.width + 4 : 0),
                         height: max(ceil(label.intrinsicContentSize.height), ceil(g.height)))
    return NSSize(width: content.width + pad * 2, height: content.height + pad * 2)
  }

  private var colors: (background: NSColor, foreground: NSColor) {
    switch style {
    case .main: return (palette.accent.highlighted(hovered ? .low : nil), palette.background)
    case .mainAlt: return (palette.accentAlt.highlighted(hovered ? .low : nil), palette.background)
    case .cancel: return (palette.background.highlighted(.low).highlighted(hovered ? .low : nil), .secondaryLabelColor)
    case .plainFilled(let color): return (color.highlighted(hovered ? .low : nil), palette.background)
    case .hollow(let color): return (.clear, color)
    }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let c = colors
    layer?.backgroundColor = c.background.cgColor(in: appearance)
    label.textColor = c.foreground
    if case .hollow(let color) = style {
      edge.isHidden = false
      edge.frame = bounds
      edge.path = Shapes.continuous(bounds.insetBy(dx: 0.75, dy: 0.75), radius: 6.25)
      edge.strokeColor = color.cgColor(in: appearance)
    } else {
      edge.isHidden = true
    }
    let l = label.intrinsicContentSize
    var gw: CGFloat = 0
    if let icon, let g = SymbolImages.image(icon, pointSize: bloated ? 12 : 13, weight: .semibold, color: c.foreground, appearance: appearance,
                                           scale: window?.backingScaleFactor ?? 2) {
      g.apply(to: glyph)
      gw = g.size.width + 4
      let x = ((bounds.width - gw - (l.width - 4)) / 2).rounded()
      glyph.frame = CGRect(x: x, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
    }
    let start = gw > 0 ? glyph.frame.maxX + 4 : ((bounds.width - (l.width - 4)) / 2).rounded()
    label.frame = CGRect(x: start - 2, y: (bounds.height - l.height) / 2, width: min(l.width, bounds.width - pad * 2 - gw + 4), height: l.height)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // `.cmdHover`: the hover look while the pointer is on it.
  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovered = true; needsLayout = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovered = false; needsLayout = true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }
  override func accessibilityPerformPress() -> Bool { action?(); return true }
}

// MARK: - Workspace settings

/// The workspace settings popover's "Extensions" section (`PinnedExtensionsSettingsSection`): its title (headline, medium),
/// a line when none are on, then the workspace's extensions as 48 × 32 tiles (8 pt apart, rows 10 pt apart; 5 pt kept on
/// the right and below for the pin badges), "+" last; past three rows it scrolls, three rows high. A click on a tile opens
/// the extension (the settings close first: its popup hangs from the top bar); its badge pins or unpins it.
@MainActor
final class PinnedExtensionsSection: NSView {
  static let tile = CGSize(width: 48, height: 32)
  static let perRow = 5
  static let scrollHeight = 3 * tile.height + 2 * 10 + 5
  private let app: AppState
  private let system: ExtensionsSystem
  private let workspaceID: UUID
  private let title = wrappingLabel("Extensions", size: 13, weight: .medium, lines: 1)
  private let empty = wrappingLabel("", size: 13, color: .secondaryLabelColor)
  private let scroll = NSScrollView()
  private let grid = ExtensionSuggestionsFlipped()
  private var tiles: [String: ExtensionSettingsTile] = [:]
  private var ordered: [NSView] = []
  private let add: AddExtensionTile
  /// The tile under the pointer (`TileHover`): past three rows the grid scrolls, and AppKit sends no entry or exit to a
  /// tile scrolled under or out from under a still pointer.
  private lazy var hover: ScrollHover<String> = ScrollHover(scroll, row: { [weak self] sample in
    TileHover.key(at: sample.windowPoint, in: self?.ordered ?? [])
  }, changed: { [weak self] old, new in TileHover.show(old, new, in: self?.ordered ?? []) })
  private var observation: StateObservation?

  init(app: AppState, system: ExtensionsSystem, workspaceID: UUID) {
    self.app = app
    self.system = system
    self.workspaceID = workspaceID
    add = AddExtensionTile(app: app, system: system, workspaceID: workspaceID)
    super.init(frame: .zero)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.documentView = grid
    addSubview(title)
    addSubview(empty)
    addSubview(scroll)
    grid.addSubview(add)
    _ = hover
    add.pointerCrossed = { [weak self] in self?.hover.sync() }
    observation = StateObservation(value: { [weak self] in self?.readShown() }, changed: { [weak self] _ in self?.sync() })
    sync()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// What `sync` builds from, value-compared (the tiles show `ExtensionInfo`s: a renamed one rebuilds).
  private struct Shown: Equatable {
    var active: [ExtensionInfo]
    var noneInstalled: Bool
    var listed: Bool
    var pinned: [String]
  }

  private func readShown() -> Shown {
    Shown(active: system.model.activeExtensions(in: workspaceID), noneInstalled: system.model.installed.isEmpty,
          listed: system.model.isInstalledListCurrent,
          pinned: system.model.pinnedExtensions(in: workspaceID).map(\.id))
  }

  override var isFlipped: Bool { true }

  private func sync() {
    let active = system.model.activeExtensions(in: workspaceID).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    // Only once the engine has listed them (`isInstalledListCurrent`): before its first listing after launch the
    // list is empty, and "No extensions are on…" showed until it came, then went, the popover shrinking 24 pt.
    empty.isHidden = !active.isEmpty || !system.model.isInstalledListCurrent
    empty.stringValue = system.model.installed.isEmpty ? "You have no extensions installed." : "No extensions are on in this workspace."
    var keep: Set<String> = []
    ordered = active.map { info in
      keep.insert(info.id)
      let tile = tiles[info.id] ?? {
        let tile = ExtensionSettingsTile(app: app, system: system, workspaceID: workspaceID)
        tile.pointerCrossed = { [weak self] in self?.hover.sync() }
        grid.addSubview(tile)
        tiles[info.id] = tile
        return tile
      }()
      tile.show(info)
      return tile
    } + [add]
    for (id, tile) in tiles where !keep.contains(id) {
      tile.removeFromSuperview()
      tiles[id] = nil
    }
    needsLayout = true
    superview?.needsLayout = true
    // Tiles come, go or move under a still pointer: the hover is read again once they're laid out.
    hover.syncSoon()
  }

  private func gridHeight(width: CGFloat) -> CGFloat {
    let columns = max(1, Int((width - 5 + 8) / (Self.tile.width + 8)))
    let rows = (ordered.count + columns - 1) / columns
    return CGFloat(rows) * Self.tile.height + CGFloat(max(0, rows - 1)) * 10 + 5
  }

  /// The section's height at a width.
  func height(width: CGFloat) -> CGFloat {
    var h = ceil(title.intrinsicContentSize.height) + 8
    if !empty.isHidden {
      empty.preferredMaxLayoutWidth = width
      h += ceil(empty.intrinsicContentSize.height) + 8
    }
    h += ordered.count > Self.perRow * 3 ? Self.scrollHeight : gridHeight(width: width)
    return h
  }

  override func layout() {
    super.layout()
    let t = title.intrinsicContentSize
    title.frame = CGRect(x: -2, y: 0, width: t.width, height: ceil(t.height))
    var y = ceil(t.height) + 8
    if !empty.isHidden {
      empty.preferredMaxLayoutWidth = bounds.width
      let h = ceil(empty.intrinsicContentSize.height)
      empty.frame = CGRect(x: -2, y: y, width: bounds.width + 4, height: h)
      y += h + 8
    }
    let full = gridHeight(width: bounds.width)
    let shown = ordered.count > Self.perRow * 3 ? Self.scrollHeight : full
    scroll.frame = CGRect(x: 0, y: y, width: bounds.width, height: shown)
    grid.frame = CGRect(x: 0, y: 0, width: bounds.width, height: full)
    // `LazyVGrid(.adaptive(minimum: 48), spacing: 8)` in the width less the badges' 5 pt: columns at equal widths, each tile
    // at its leading edge.
    let usable = bounds.width - 5
    let columns = max(1, Int((usable + 8) / (Self.tile.width + 8)))
    let columnWidth = (usable - CGFloat(columns - 1) * 8) / CGFloat(columns)
    for (index, view) in ordered.enumerated() {
      let column = index % columns, row = index / columns
      view.frame = CGRect(x: CGFloat(column) * (columnWidth + 8), y: CGFloat(row) * (Self.tile.height + 10),
                          width: Self.tile.width + 5, height: Self.tile.height + 5)
    }
  }
}

/// The hover of the extension tiles in a grid that scrolls (Workspace Settings' section, the puzzle's popover), for its
/// `ScrollHover`: keyed by extension id, `addKey` for "+".
@MainActor
private enum TileHover {
  static let addKey = "+"

  /// The tile whose 48 × 32 plate is under `point` (in the window): its badge's overhang isn't, as its own tracking
  /// rect's wasn't.
  static func key(at point: NSPoint, in tiles: [NSView]) -> String? {
    let plate = CGRect(origin: .zero, size: PinnedExtensionsSection.tile)
    for view in tiles where view.window != nil && !view.isHiddenOrHasHiddenAncestor {
      guard plate.contains(view.convert(point, from: nil)) else { continue }
      if let tile = view as? ExtensionSettingsTile { return tile.hoverKey }
      if view is AddExtensionTile { return addKey }
    }
    return nil
  }

  /// The hover moved from `old` to `new`: those two tiles are drawn so.
  static func show(_ old: String?, _ new: String?, in tiles: [NSView]) {
    for view in tiles {
      if let tile = view as? ExtensionSettingsTile, let key = tile.hoverKey, key == old || key == new { tile.setHover(key == new) }
      if let add = view as? AddExtensionTile, addKey == old || addKey == new { add.setHover(addKey == new) }
    }
  }
}

/// A flipped plain view (a scroll view's document; the extension popover's glass host).
final class ExtensionSuggestionsFlipped: NSView {
  override var isFlipped: Bool { true }
}

/// One extension of the workspace (`ExtensionSettingsTile`): its icon (18 pt) on a 48 × 32 tile of primary at 6 % (10 %
/// hovered, easing 0.1 s; r8); its pin badge (15 pt circle, 5 pt past the bottom right corner: the accent with the pin in the
/// background color when pinned, else the background with a primary 18 % edge and the pin at 55 %).
@MainActor
final class ExtensionSettingsTile: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  private let system: ExtensionsSystem
  private let workspaceID: UUID
  private let plate = StillLayer()
  private let icon: ExtensionIcon
  private let pin = PinBadge()
  private var info: ExtensionInfo?
  /// Closes what the tile is in before the extension opens (the pill's puzzle dropdown); nil: Workspace Settings.
  var onOpen: (() -> Void)?
  private var hovered = false
  /// Its entry and exit, handed to its grid's hover (`TileHover`); unset, it sets its own.
  var pointerCrossed: (() -> Void)?
  /// Its extension: its key in its grid's hover.
  var hoverKey: String? { info?.id }
  /// The hover as last laid out: only a change of it eases the plate.
  private var shownHovered: Bool?
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?
  /// Whether it's pinned here and the theme's colors, read by `observation` (not in `layout()`).
  private var look = Look()
  private var observation: StateObservation?

  private struct Look: Equatable {
    var pinned = false
    var colors = PaletteColors()
  }

  init(app: AppState, system: ExtensionsSystem, workspaceID: UUID, iconCornerRadius: CGFloat = 0) {
    self.app = app
    self.system = system
    self.workspaceID = workspaceID
    icon = ExtensionIcon(system: system, id: "", size: 18)
    icon.cornerRadius = iconCornerRadius
    super.init(frame: .zero)
    wantsLayer = true
    plate.cornerRadius = 8
    plate.cornerCurve = .continuous
    plate.actions = ["bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(plate)
    addSubview(icon)
    addSubview(pin)
    pin.tap = { [weak self] in
      guard let self, let info = self.info else { return }
      self.system.model.setPinned(info.id, in: workspaceID, pinned: !self.system.model.isPinned(info.id, in: workspaceID))
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityHelp("Opens the extension")
    tip = ToolTip(on: self, app: app) { [weak self] in self?.info.map { [DewToolTip($0.name)] } ?? [] }
    observation = StateObservation(value: { [weak self] in self?.readLook() }, changed: { [weak self] _ in self?.takeLook() })
    look = readLook()
  }

  private func readLook() -> Look {
    Look(pinned: info.map { system.model.isPinned($0.id, in: workspaceID) } ?? false, colors: PaletteColors(app.palette))
  }

  private func takeLook() {
    look = readLook()
    needsLayout = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func show(_ info: ExtensionInfo) {
    let first = self.info == nil
    self.info = info
    icon.id = info.id
    setAccessibilityLabel(info.name)
    if first {
      ViewAnchors.tag(self, "workspaceSettings.extension.\(info.id)")
      ViewAnchors.tag(pin, "workspaceSettings.extensionPin.\(info.id)")
    }
    look = readLook()
    observation?.resync()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    guard let info else { return }
    let appearance = effectiveAppearance
    let tile = CGRect(origin: .zero, size: PinnedExtensionsSection.tile)
    plate.frame = tile
    // Only when the hover changed: a theme switch or any other layout gives the new color at once, as does the first.
    let hoverChanged = shownHovered.map { $0 != hovered } ?? false
    shownHovered = hovered
    LayerMotion.replace(plate, "backgroundColor", to: NSColor.labelColor.opacity(hovered ? 0.1 : 0.06).cgColor(in: appearance),
                            animation: hoverChanged ? AnimationPolicy.app(.easeInOut(duration: 0.1)) : nil)
    icon.frame = CGRect(x: (tile.width - 18) / 2, y: (tile.height - 18) / 2, width: 18, height: 18)
    pin.show(pinned: look.pinned, accent: look.colors.accent, background: look.colors.background, name: info.name)
    pin.frame = CGRect(x: tile.maxX - 15 + 5, y: tile.maxY - 15 + 5, width: 15, height: 15)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    if pin.frame.contains(local) { return pin }
    return CGRect(origin: .zero, size: PinnedExtensionsSection.tile).contains(local) ? self : nil
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: CGRect(origin: .zero, size: PinnedExtensionsSection.tile),
                              options: [.mouseEnteredAndExited, .activeAlways, .cursorUpdate], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// Hovered or not: its plate eases to primary 10 %.
  func setHover(_ on: Bool) {
    guard on != hovered else { return }
    hovered = on
    needsLayout = true
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHover(true) } }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHover(false) } }
  /// `.dewPointerStyle(.link)`.
  override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    if CGRect(origin: .zero, size: PinnedExtensionsSection.tile).contains(convert(event.locationInWindow, from: nil)) { open() }
  }
  override func accessibilityPerformPress() -> Bool { open(); return true }

  // With Full Keyboard Access a Tab stop (then its pin badge), AppKit's focus ring round the tile's r8 plate; Space or
  // Return opens it.
  override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled && info != nil }
  // Not under Workspace Settings' icon picker, which fades the section to 0 over it.
  override var canBecomeKeyView: Bool { acceptsFirstResponder && AccessibilityFixes.isDrawn(self) }
  override var focusRingMaskBounds: NSRect { CGRect(origin: .zero, size: PinnedExtensionsSection.tile) }
  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: CGRect(origin: .zero, size: PinnedExtensionsSection.tile), xRadius: 8, yRadius: 8).fill()
  }
  override func keyDown(with event: NSEvent) {
    guard ExtensionSettingsTile.isPress(event) else { return super.keyDown(with: event) }
    open()
  }

  /// Space or Return with no ⌘, ⌥ or ⌃: a focused button's press.
  static func isPress(_ event: NSEvent) -> Bool {
    event.modifierFlags.intersection([.command, .option, .control]).isEmpty && (event.isSpaceKey || event.charactersIgnoringModifiers == "\r")
  }

  /// The settings close first: the extension's popup hangs from the top bar, under them.
  private func open() {
    guard let info else { return }
    if let onOpen { onOpen() } else { app.library.workspace(withID: workspaceID)?.liveState.editingAttribute = nil }
    let id = info.id
    Task { @MainActor [weak system] in system?.togglePopup(id) }
  }

  final class PinBadge: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var tap: (() -> Void)?
    private let circle = StillShapeLayer()
    private let glyph = StillLayer()
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      circle.lineWidth = 1
      for layer in [circle, glyph] as [CALayer] { layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "path": NSNull()] }
      layer?.addSublayer(circle)
      layer?.addSublayer(glyph)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(pinned: Bool, accent: NSColor, background: NSColor, name: String) {
      Self.paint(circle, glyph, symbol: pinned ? "pin.fill" : "pin", on: pinned, accent: accent, background: background, ink: background,
                 appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2)
      setAccessibilityLabel(pinned ? "Unpin \(name)" : "Pin \(name)")
      setAccessibilitySelected(pinned)
    }

    /// The badge's look in a 15 pt square at `circle`'s origin: on, the accent with `symbol` in the given ink;
    /// off, the background with a primary 18 % edge and `symbol` at 55 %. The pin badge's, and the Theme row's check on
    /// its chosen tile (`WorkspaceSettings.ThemeStrip`), which also gives it a `cutout` edge in the popover's color where
    /// it lies over a color.
    static func paint(_ circle: CAShapeLayer, _ glyph: CALayer, symbol: String, on: Bool, accent: NSColor, background: NSColor,
                      ink: NSColor, cutout: CGFloat = 0, appearance: NSAppearance, scale: CGFloat) {
      let origin = circle.frame.origin
      circle.frame = CGRect(origin: origin, size: CGSize(width: 15, height: 15))
      let edge = cutout > 0 ? cutout : 1
      circle.lineWidth = edge
      circle.path = CGPath(ellipseIn: CGRect(x: edge / 2, y: edge / 2, width: 15 - edge, height: 15 - edge), transform: nil)
      circle.fillColor = (on ? accent : background).cgColor(in: appearance)
      circle.strokeColor = cutout > 0 ? background.cgColor(in: appearance) : on ? nil : NSColor.labelColor.opacity(0.18).cgColor(in: appearance)
      if let g = SymbolImages.image(symbol, pointSize: 7.5, weight: .bold, color: on ? ink : NSColor.labelColor.opacity(0.55),
                                   appearance: appearance, scale: scale) {
        g.apply(to: glyph)
        glyph.frame = CGRect(x: origin.x + (15 - g.size.width) / 2, y: origin.y + (15 - g.size.height) / 2,
                             width: g.size.width, height: g.size.height)
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the pointer's look
      let area = NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { tap?() }
    }
    override func accessibilityPerformPress() -> Bool { tap?(); return true }

    // A key stop of its own: with Full Keyboard Access a stop after its tile, ringed round its circle; Space or Return
    // pins or unpins.
    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled && tap != nil }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && AccessibilityFixes.isDrawn(self) }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(ovalIn: bounds).fill() }
    override func keyDown(with event: NSEvent) {
      guard ExtensionSettingsTile.isPress(event) else { return super.keyDown(with: event) }
      tap?()
    }
  }
}

/// "+" (`AddExtensionTile`): 14 pt medium at primary 75 % on the tile's plate; its menu: another installed extension added to
/// this workspace, "Find extensions" (the Chrome Web Store), "Manage extensions".
@MainActor
final class AddExtensionTile: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  private let system: ExtensionsSystem
  private let workspaceID: UUID
  private let onDismiss: (() -> Void)?
  private let plate = StillLayer()
  private let glyph = StillLayer()
  private var hovered = false
  /// Its entry and exit, handed to its grid's hover (`TileHover`); unset, it sets its own.
  var pointerCrossed: (() -> Void)?
  /// The hover as last laid out: only a change of it eases the plate.
  private var shownHovered: Bool?
  private var tracking: NSTrackingArea?

  init(app: AppState, system: ExtensionsSystem, workspaceID: UUID, onDismiss: (() -> Void)? = nil) {
    self.app = app
    self.system = system
    self.workspaceID = workspaceID
    self.onDismiss = onDismiss
    super.init(frame: .zero)
    wantsLayer = true
    plate.cornerRadius = 8
    plate.cornerCurve = .continuous
    plate.actions = ["bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(plate)
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("Add extensions")
    opensMenu { [weak self] in self?.items ?? [] }
    ViewAnchors.tag(self, "workspaceSettings.addExtension")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let tile = CGRect(origin: .zero, size: PinnedExtensionsSection.tile)
    plate.frame = tile
    // Only when the hover changed: a theme switch or any other layout gives the new color at once, as does the first.
    let hoverChanged = shownHovered.map { $0 != hovered } ?? false
    shownHovered = hovered
    LayerMotion.replace(plate, "backgroundColor", to: NSColor.labelColor.opacity(hovered ? 0.1 : 0.06).cgColor(in: appearance),
                            animation: hoverChanged ? AnimationPolicy.app(.easeInOut(duration: 0.1)) : nil)
    if let g = SymbolImages.image("plus", pointSize: 14, weight: .medium, color: NSColor.labelColor.opacity(0.75), appearance: appearance,
                                 scale: window?.backingScaleFactor ?? 2) {
      g.apply(to: glyph)
      glyph.frame = CGRect(x: (tile.width - g.size.width) / 2, y: (tile.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
    }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    CGRect(origin: .zero, size: PinnedExtensionsSection.tile).contains(convert(point, from: superview)) ? self : nil
  }

  private var items: [DewMenuItem] {
    var items: [DewMenuItem] = []
    let others = system.model.disabled(in: workspaceID)
    let workspaceID = workspaceID
    if !others.isEmpty {
      items.append(.section("Add to this workspace", others.map { info in
        .button(info.name, image: system.icon(info.id).map { MenuImages.resized($0, to: 17) }) { [weak system] in
          guard let system else { return }
          system.model.enableInWorkspace(info.id, workspace: workspaceID)
          // Chrome's on/off follows, as from the manager (for the workspace in front; these settings may be another's):
          // added to the workspace in front, it runs in its pages now, not after the next workspace switch.
          Task { await system.model.syncChromeEnabledState(for: system.currentWorkspaceID) }
        }
      }))
      items.append(.divider)
    }
    let onDismiss = onDismiss
    items.append(.button("Find extensions", systemImage: "magnifyingglass") { [weak app] in
      onDismiss?()
      app?.library.workspace(withID: workspaceID)?.liveState.editingAttribute = nil
      app?.createTab(url: URL(string: "https://chromewebstore.google.com")!, options: TabOpenOptions(workspaceID: workspaceID))
    })
    items.append(.button("Manage extensions", systemImage: "puzzlepiece.extension") { [weak app, weak system] in
      onDismiss?()
      app?.library.workspace(withID: workspaceID)?.liveState.editingAttribute = nil
      system?.toggleManager()
    })
    return items
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: CGRect(origin: .zero, size: PinnedExtensionsSection.tile),
                              options: [.mouseEnteredAndExited, .activeAlways, .cursorUpdate], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// Hovered or not: its plate eases to primary 10 %.
  func setHover(_ on: Bool) {
    guard on != hovered else { return }
    hovered = on
    needsLayout = true
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHover(true) } }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHover(false) } }
  override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
  /// `.opensMenu(items)`: the menu opens on the press, under the tile.
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {
    Menus.menu(items).popUp(positioning: nil, at: CGPoint(x: 0, y: PinnedExtensionsSection.tile.height + 2), in: self)
  }
  override func accessibilityPerformPress() -> Bool {
    Menus.menu(items).popUp(positioning: nil, at: CGPoint(x: 0, y: PinnedExtensionsSection.tile.height + 2), in: self)
    return true
  }
}

/// Notification observers removed when the bag goes (with the view that holds it).
final class ObserverBag {
  private var tokens: [NSObjectProtocol] = []

  func add(_ token: NSObjectProtocol) { tokens.append(token) }

  func removeAll() {
    for token in tokens { NotificationCenter.default.removeObserver(token) }
    tokens = []
  }

  deinit { removeAll() }
}
