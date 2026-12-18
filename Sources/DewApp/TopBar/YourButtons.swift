import AppKit
import DewCore

// "Your buttons": the state, the edits and what a place shows are shared (ButtonEditing.swift, TopBarButtons.swift);
// these are the views: a place's buttons with their "…", and while customizing each button's −, its drag, its outline
// and VoiceOver's actions.

// MARK: - The pieces every editable button wears

/// The −: a minus on a small disc of the window's background, with a hairline shadow (`RemoveBadge`): 14 pt, the disc 13,
/// `minus.circle.fill` at 11 pt semibold in the secondary ink. A button "Remove" to VoiceOver.
@MainActor
final class RemoveBadge: NSView {
  var action: (() -> Void)?
  /// On its way out (customizing ended, or its button went): it takes no clicks, isn't a control to VoiceOver and isn't
  /// where an E2E test finds it (out of the tree at once, its fade only drawn); back, it is.
  var leaving = false {
    didSet {
      guard leaving != oldValue else { return }
      if leaving { ViewAnchors.untag(self) } else { ViewAnchors.tag(self, frameID) }
    }
  }
  /// Its E2E frame's name (`buttonEditor.remove.<id>`).
  private let frameID: String
  private let disc = StillShapeLayer()
  private let glyph = StillLayer()
  /// The disc and the glyph, scaled about the badge's center as it comes and goes (`.transition(.scale…)`).
  let content = StillLayer()

  init(identifier: String, label: String = "Remove") {
    frameID = identifier
    super.init(frame: CGRect(x: 0, y: 0, width: 14, height: 14))
    wantsLayer = true
    disc.shadowColor = NSColor.black.cgColor
    disc.shadowOpacity = 0.25
    disc.shadowRadius = 1
    layer?.addSublayer(content)
    content.addSublayer(disc)
    content.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(label)
    setAccessibilityIdentifier(identifier)
    ViewAnchors.tag(self, identifier)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func isAccessibilityElement() -> Bool { !leaving }

  /// `.contentShape(Circle())`.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !leaving else { return nil }
    let local = convert(point, from: superview)
    return hypot(local.x - bounds.midX, local.y - bounds.midY) <= bounds.width / 2 ? self : nil
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let discRect = CGRect(x: bounds.midX - 6.5, y: bounds.midY - 6.5, width: 13, height: 13)
    content.bounds = bounds
    content.position = CGPoint(x: bounds.midX, y: bounds.midY)
    disc.frame = bounds
    disc.path = CGPath(ellipseIn: discRect, transform: nil)
    disc.fillColor = NSColor.windowBackgroundColor.cgColor(in: appearance)
    // `.shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)`, 0.5 pt down on screen.
    // 0.5 pt down the screen (`Shadow.offset`; the old -0.5 drew it up).
    disc.shadowOffset = Shadow.offset(down: 0.5, for: disc)
    let scale = window?.backingScaleFactor ?? 2
    if let image = SymbolImages.image("minus.circle.fill", pointSize: 11, weight: .semibold, color: .secondaryLabelColor,
                                     appearance: appearance, scale: scale) {
      image.apply(to: glyph)
      glyph.bounds = CGRect(origin: .zero, size: image.size)
      glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    action?()
  }

  override func accessibilityPerformPress() -> Bool {
    action?()
    return true
  }
}

/// Over a bar's button while customizing (and only then): it takes the mouse (the button underneath doesn't run), and a
/// drag past 3 pt moves the button (`ButtonDragSurface`). It never moves the window. Points go out as the window
/// content's, from its top left. Its top-left corner stays the − badge's.
@MainActor
final class ButtonDragSurface: NSView {
  var onDrag: ((CGPoint) -> Void)?
  var onEnd: ((CGPoint) -> Void)?
  /// Its button left the bar mid-drag (a sync folded or took it away): its mouse-up won't come.
  var onCancel: (() -> Void)?
  /// The button's right-click menu (`.contextMenu` is on the whole button, the surface included).
  var contextMenu: (() -> NSMenu?)?
  private var start: NSPoint?
  private var dragging = false

  override var mouseDownCanMoveWindow: Bool { false }
  override var isFlipped: Bool { true }

  /// Out of its window mid-drag, the mouse-up goes nowhere: the drag ends here, changing nothing.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window == nil, dragging else { return }
    start = nil
    dragging = false
    onCancel?()
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard bounds.contains(local) else { return nil }
    // The − badge's disc (13 pt, centered at 8, 8: its 14 pt frame at 1, 1) clicks as the −, not a drag.
    if hypot(local.x - 8, local.y - 8) < 6.5 { return nil }
    return self
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  // Pointer action: button-right-click
  override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }

  // Pointer action: buttons-customize-drag
  override func mouseDown(with event: NSEvent) {
    start = event.locationInWindow
    dragging = false
  }

  // Pointer action: buttons-customize-drag
  override func mouseDragged(with event: NSEvent) {
    guard let start else { return }
    let p = event.locationInWindow
    if !dragging, hypot(p.x - start.x, p.y - start.y) < 3 { return }
    dragging = true
    onDrag?(global(p))
  }

  // Pointer action: buttons-customize-drag
  override func mouseUp(with event: NSEvent) {
    defer { start = nil; dragging = false }
    guard dragging else { return }
    onEnd?(global(event.locationInWindow))
  }

  /// Window points (bottom left) as the content's, from its top left.
  private func global(_ p: NSPoint) -> CGPoint {
    CGPoint(x: p.x, y: (window?.contentView?.bounds.height ?? 0) - p.y)
  }
}

/// A space between two buttons (`ButtonSpaceSlot`): a gap about a button wide; while customizing, a dashed slot (5 pt
/// corners, 1 pt dashes of 3 and 2, the primary at 35 %, 4 pt in from the top and bottom). "Space" to VoiceOver, while
/// customizing only.
@MainActor
final class SpaceSlot: NSView {
  /// In the top bar and the sidebar's row, and in the title pill.
  static let barWidth: CGFloat = 24
  static let pillWidth: CGFloat = 16
  var editing = false { didSet { if editing != oldValue { needsLayout = true } } }
  var contextMenu: (() -> NSMenu?)?
  private let dash = StillShapeLayer()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    dash.fillColor = nil
    dash.lineWidth = 1
    dash.lineDashPattern = [3, 2]
    layer?.addSublayer(dash)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Space")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func isAccessibilityElement() -> Bool { editing && !isHiddenOrHasHiddenAncestor }
  // Pointer action: button-right-click
  override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    dash.isHidden = !editing
    guard editing else { return }
    dash.frame = bounds
    // `.strokeBorder` inside the slot's frame less 4 pt top and bottom.
    dash.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 4.5), radius: 4.5)
    dash.strokeColor = NSColor.labelColor.opacity(0.35).cgColor(in: effectiveAppearance)
  }
}

@MainActor
enum YourButtons {
  /// A place's dashed outline while customizing (`ButtonEditing.outline`): 8 pt continuous corners, 1 pt dashes of 3
  /// and 3, the primary at 30 %, inside the place's own frame. A place that grows or shrinks while customizing takes
  /// its outline along on `motion`, following the buttons' frame on each frame of the glide. It comes and goes with
  /// customizing: an opacity fade on the change's curve (customizing starting or ending, the fast snap), fading in
  /// where it lands and out where it was; at once with none.
  static func outline(_ layer: CAShapeLayer, in rect: CGRect, shown: Bool, appearance: NSAppearance, motion: Animation? = nil) {
    let leaving = (layer.value(forKey: outlineLeavingKey) as? Bool) ?? false
    let generation = ((layer.value(forKey: outlineGenerationKey) as? Int) ?? 0) + 1
    guard shown else {
      // Already gone, or going (a later pass with no curve leaves the fade to finish).
      guard !layer.isHidden, !leaving else { return }
      layer.setValue(generation, forKey: outlineGenerationKey)
      guard let motion else {
        layer.isHidden = true
        return
      }
      layer.setValue(true, forKey: outlineLeavingKey)
      // Hidden when the fade is over (a fade whose end never comes leaves it clear, and the next arrival turns it back).
      CATransaction.begin()
      CATransaction.setCompletionBlock { [weak layer] in
        MainActor.assumeIsolated {
          guard let layer, (layer.value(forKey: YourButtons.outlineGenerationKey) as? Int) == generation else { return }
          layer.setValue(false, forKey: YourButtons.outlineLeavingKey)
          layer.isHidden = true
          LayerMotion.set(layer, "opacity", to: 1, animation: nil)
        }
      }
      LayerMotion.set(layer, "opacity", to: 0, animation: motion)
      CATransaction.commit()
      return
    }
    let arriving = layer.isHidden
    if arriving || leaving {
      layer.setValue(generation, forKey: outlineGenerationKey)
      layer.setValue(false, forKey: outlineLeavingKey)
    }
    layer.isHidden = false
    layer.fillColor = nil
    layer.lineWidth = 1
    layer.lineDashPattern = [3, 3]
    let move = arriving ? nil : motion
    LayerMotion.set(layer, frame: rect, animation: move)
    LayerMotion.set(layer, path: Shapes.continuous(CGRect(origin: .zero, size: rect.size).insetBy(dx: 0.5, dy: 0.5), radius: 7.5),
                        animation: move)
    layer.strokeColor = NSColor.labelColor.opacity(0.3).cgColor(in: appearance)
    // In from clear where it lands; turned back while leaving, from where it shows (the motions add).
    if arriving, motion != nil { LayerMotion.set(layer, "opacity", to: 0, animation: nil) }
    LayerMotion.set(layer, "opacity", to: 1, animation: motion)
  }

  private static let outlineLeavingKey = "outlineLeaving"
  private static let outlineGenerationKey = "outlineGeneration"

  /// A button's right-click (`EditableButton`'s `.contextMenu`): Remove Button (Remove Space), then Customize Buttons.
  static func menu(_ item: ButtonLayout.Item, in place: ButtonLayout.Place, app: AppState) -> NSMenu {
    Menus.menu([
      .button(item.isSpace ? "Remove Space" : "Remove Button") { [weak app] in
        guard let app else { return }
        ButtonEditing.remove(item, from: place, app: app)
      },
      .divider,
      .button("Customize Buttons") { [weak app] in app?.customizeButtons() },
    ])
  }

  /// To another place's end, without dragging (VoiceOver), or why not.
  static func move(_ item: ButtonLayout.Item, from place: ButtonLayout.Place, to other: ButtonLayout.Place, app: AppState) {
    if let refusal = app.preferences.buttonLayout.place(item, in: other, from: place, counting: BarButtons.counting(app)) {
      ButtonEditing.say(refusal, app: app)
    }
  }

  static func action(_ name: String, _ perform: @escaping @MainActor () -> Void) -> NSAccessibilityCustomAction {
    NSAccessibilityCustomAction(name: name) {
      MainActor.assumeIsolated { perform() }
      return true
    }
  }

  /// VoiceOver's actions on a bar's button while customizing (`EditableButton.accessibilityActions`).
  static func editActions(_ item: ButtonLayout.Item, in place: ButtonLayout.Place, app: AppState) -> [NSAccessibilityCustomAction] {
    var actions = [
      action("Move left") { [weak app] in _ = app?.preferences.buttonLayout.step(item, in: place, by: -1) },
      action("Move right") { [weak app] in _ = app?.preferences.buttonLayout.step(item, in: place, by: 1) },
    ]
    // A space goes between two buttons: moved by dragging, or along its place.
    if item != .builtIn(.backForward), !item.isSpace {
      for other in ButtonLayout.Place.bars where other != place {
        actions.append(action("Move to the \(other.title.lowercased())") { [weak app] in
          guard let app else { return }
          move(item, from: place, to: other, app: app)
        })
      }
    }
    if !item.isSpace {
      actions.append(action("Add a space after") { [weak app] in
        guard let app else { return }
        app.buttonEditing.addSpace(after: item, in: place, app: app)
      })
    }
    actions.append(action("Remove") { [weak app] in
      guard let app else { return }
      ButtonEditing.remove(item, from: place, app: app)
    })
    return actions
  }
}

// MARK: - One editable button

/// What a bar's button wears for "Your buttons" (`EditableButton`): any time, a right-click's Remove Button; while
/// customizing, its frame registered (where drops land), a − in its top-left corner, a surface over it that drags it (the
/// button doesn't run), its glyph a little smaller, at 30 % while it's the one dragged, and VoiceOver's Move left / Move
/// right / Move to / Add a space after / Remove. Laid out by the view that holds the button (`update`).
@MainActor
final class EditableDecor {
  let item: ButtonLayout.Item
  let place: ButtonLayout.Place
  private unowned let app: AppState
  private(set) weak var host: NSView?
  private let badge: RemoveBadge
  private let surface = ButtonDragSurface()
  private var editing = false
  private var registered = false
  /// Each change of the badge's showing: a fade out removes it only if nothing came after.
  private var generation = 0

  init(item: ButtonLayout.Item, place: ButtonLayout.Place, app: AppState, host: NSView, id: String) {
    self.item = item
    self.place = place
    self.app = app
    self.host = host
    badge = RemoveBadge(identifier: "buttonEditor.remove.\(id)")
    let menu: () -> NSMenu? = { [weak app] in app.map { YourButtons.menu(item, in: place, app: $0) } }
    surface.contextMenu = menu
    if let button = host as? TopBarButton { button.contextMenu = menu }
    if let button = host as? PillIconButton { button.contextMenu = menu }
    if let slot = host as? SpaceSlot { slot.contextMenu = menu }
    badge.action = { [weak app] in
      guard let app else { return }
      ButtonEditing.remove(item, from: place, app: app)
    }
    surface.onDrag = { [weak app] p in app?.buttonEditing.dragChanged(item, from: place, at: p) }
    surface.onEnd = { [weak app] p in
      guard let app else { return }
      app.buttonEditing.dragEnded(at: p, app: app)
    }
    surface.onCancel = { [weak app] in app?.buttonEditing.cancelDrag() }
  }

  /// Lays the decor out over `frame` (in `container`'s points) for `editing`; `dragged`: the button is the one dragged.
  /// `visible`: the button is laid out now (not folded into the "…").
  func update(editing: Bool, dragged: Bool, visible: Bool, frame: CGRect, in container: NSView, motion: Animation?) {
    guard let host else { return }
    let on = editing && visible
    // The glyph a little smaller while customizing, in its own place.
    if !item.isSpace {
      let scale = on ? ButtonEditing.glyphScale : 1
      if let button = host as? TopBarButton { button.setEditScale(scale, animation: motion) }
      if let button = host as? PillIconButton { button.setEditScale(scale, animation: motion) }
    }
    if let slot = host as? SpaceSlot { slot.editing = editing }
    // At 30 % while it's the one dragged; else as the button is (half when it can't run now).
    let rest: CGFloat = (host as? PillIconButton).map { $0.isEnabled ? 1 : 0.5 }
      ?? (host as? TopBarButton).map { $0.isEnabled ? 1 : StandardButtonMetrics.disabledOpacity } ?? 1
    host.alphaValue = on && dragged ? 0.3 : rest
    // Where it is, for drops: only while customizing.
    if on != registered {
      registered = on
      app.buttonEditing.setItemProbe(host, present: on, for: item, in: place)
    } else if on {
      app.buttonEditing.setItemProbe(host, present: true, for: item, in: place)
    }
    host.setAccessibilityCustomActions(on ? YourButtons.editActions(item, in: place, app: app) : [])
    if on {
      if surface.superview !== container { container.addSubview(surface, positioned: .above, relativeTo: host) }
      surface.frame = frame
      let arriving = badge.superview !== container || !self.editing
      if badge.superview !== container { container.addSubview(badge, positioned: .above, relativeTo: surface) }
      badge.leaving = false
      // Clear of the place's outline, which runs along the first button's edge and the buttons' tops; moving with its
      // button on the layout's curve (set at once it stood at its end while the button glided there).
      LayerMotion.set(badge, frame: CGRect(x: frame.minX + 1, y: frame.minY + 1, width: 14, height: 14),
                          animation: arriving ? nil : motion)
      generation += 1
      if arriving, let layer = badge.layer {
        // `.transition(.scale.combined(with: .opacity))`: from nothing at its center, and clear.
        if motion != nil {
          LayerMotion.set(layer, "opacity", to: 0, animation: nil)
          LayerMotion.set(badge.content, "transform.scale", to: 0, animation: nil)
        }
        LayerMotion.set(layer, "opacity", to: 1, animation: motion)
        LayerMotion.set(badge.content, "transform.scale", to: 1, animation: motion)
      }
    } else {
      surface.removeFromSuperview()
      // Going only when it was showing: a later pass (another observation's layout, with no curve) leaves an exit under
      // way to finish (it removed the − at once: the title pill's, as customizing ended).
      if badge.superview != nil, self.editing {
        if let motion {
          // Customizing ended with the button still here: `.transition(.scale.combined(with: .opacity))` to its center.
          // The button went (folded, or taken out): the − goes with it, on the button's own `.opacity`.
          fadeOutBadge(motion, scaled: visible)
        } else {
          generation += 1
          badge.removeFromSuperview()
        }
      }
    }
    self.editing = on
  }

  /// The button went (taken out of its place): everything it wore goes with it. Under `fading` (a layout change's
  /// curve) its − fades out with it, where it was (the − is part of the button, so it goes with the button's fade); its
  /// drag surface and where drops land go at once. Returns the − while it fades (its holder keeps it where it was), nil
  /// once it's gone.
  @discardableResult
  func remove(fading motion: Animation? = nil) -> NSView? {
    if registered, let host { app.buttonEditing.setItemProbe(host, present: false, for: item, in: place) }
    registered = false
    surface.removeFromSuperview()
    generation += 1
    guard let motion, editing, badge.superview != nil else {
      badge.removeFromSuperview()
      return nil
    }
    editing = false
    fadeOutBadge(motion, scaled: false)
    return badge
  }

  /// The − goes on `motion`: faded (and scaled to its center, `scaled`), out of the tree once the motion has run, unless
  /// it came back first. Timed, not on the fade's completion: a decor dropped with its button (or a layer not drawn)
  /// left the − in the tree for good.
  private func fadeOutBadge(_ motion: Animation, scaled: Bool) {
    generation += 1
    let current = generation
    badge.leaving = true
    if let layer = badge.layer { LayerMotion.set(layer, "opacity", to: 0, animation: motion) }
    if scaled { LayerMotion.set(badge.content, "transform.scale", to: 0, animation: motion) }
    let badge = self.badge
    DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration) { [weak self] in
      MainActor.assumeIsolated {
        if let self, self.generation != current { return }
        badge.removeFromSuperview()
      }
    }
  }
}

// MARK: - A place's buttons: the top bar's and the sidebar's row

/// A place's buttons as wide as the room lets them be (`TopBarRightButtons` for the top bar, `TopBarLeftSegment.row` for
/// the sidebar's row): the first of `ButtonFold.variants` that fits, its "…" listing the rest (a popover, Dew's own,
/// `ButtonOverflowList`). A built-in in its own place is drawn by the bar's own button for it (`home`); anything
/// else as `TopBarItemButton` (a built-in moved here runs its command; one of the person's own; a space). The top bar
/// spaces its buttons evenly (8 pt apart, with the Downloads hairline centered in the 8 pt gap; 2026-12-07) and keeps
/// the packed strip's 1 pt Downloads hairline; the sidebar's row has its buttons 5 pt apart. While customizing it's laid out as at rest, every button editable, a
/// drop area even when empty (a button wide), with its dashed outline.
@MainActor
final class ButtonCluster: NSView {
  let place: ButtonLayout.Place
  private unowned let app: AppState
  /// The bar's own buttons for its built-ins at home (the top bar's focus mode, Dew Agent, downloads and split screen; the
  /// sidebar's row's Lazy Search).
  private let home: [ButtonLayout.BuiltIn: TopBarButton]
  /// Customizable here: not the strip's row while the floating panel covers it (the panel's is), nor the panel's while it's
  /// hidden.
  /// Set from the owner's layout: it reads again and lays itself out, without asking the owner for another layout.
  var editable = true { didSet { if editable != oldValue { refresh(animation: nil, notify: false) } } }
  /// Narrower than `TopBar.wholeRowWidth`, the sidebar's row hides what has no room, with no "…".
  /// Off, its list goes too if open: it hung from a "…" that's gone.
  var showsOverflow = true {
    didSet {
      guard showsOverflow != oldValue else { return }
      if !showsOverflow { overflowPopover?.close() }
      needsLayout = true
    }
  }

  /// Items of its place it doesn't show here (the strip's row leaves out Lazy Search: its + opens a new page in it);
  /// all of them while customizing, so a drop lands where the layout says. Empty by default.
  var leavesOut: Set<ButtonLayout.Item> = [] { didSet { if leavesOut != oldValue { refresh(animation: nil, notify: false) } } }
  /// A local page whose project button folded into this "…" (`SidebarRowFold`, the side page's beside a right sidebar's
  /// row): the "…" shows for it alone too, its list has its row first, and `openProject` opens its card from the "…".
  var overflowProject: BrowserTab? {
    didSet {
      guard overflowProject !== oldValue else { return }
      overflowList?.project = overflowProject
      if overflowProject == nil, fitted?.fold.folded.isEmpty != false { overflowPopover?.close() }
      needsLayout = true
    }
  }
  var openProject: ((NSView) -> Void)?
  /// The folded buttons of the row just before this one, whose own "…" would sit right beside this one's
  /// (`SidebarStrip`: the sidebar's buttons before the title row's, with every one of the title row's folded). That row
  /// draws no "…", and its folded buttons are listed here first, as the rows read. Nil: none. Set after this row's `fit`:
  /// it only adds to a "…" that shows for this row's own folded buttons.
  var joined: ButtonOverflowList.Joined? {
    didSet {
      guard joined != oldValue else { return }
      overflowList?.joined = joined
      needsLayout = true
    }
  }

  /// Every one of its buttons folded into its "…": only the "…" shows (`fit`'s last choice).
  var showsOnlyOverflow: Bool {
    guard let fold = fitted?.fold else { return false }
    return fold.shown.isEmpty && !fold.folded.isEmpty
  }

  /// The buttons its last `fit` (or `show`) folded.
  var folded: [ButtonLayout.Item] { fitted?.fold.folded ?? [] }

  /// The "…" shows for `fold`: something folded, or the project (`overflowProject`).
  private func hasMore(_ fold: ButtonFold) -> Bool { place == .topBar || !fold.folded.isEmpty || overflowProject != nil }

  /// On the right, exchange the trailing Side Page with the sidebar toggle. Keep custom ordering
  /// and the editor's drop targets intact when Side Page is elsewhere or folded away.
  var sidePageLeads = false { didSet { if sidePageLeads != oldValue { needsLayout = true } } }
  var hasLeadingSidePage: Bool {
    sidePageLeads && !state.editing && fitted?.fold.shown.last == .builtIn(.splitScreen) && folded.isEmpty
  }

  /// The "…" goes just before this one when it shows (`SidebarRowFold`: a right sidebar's row beside the side page puts
  /// it before Lazy Search); at the end otherwise.
  var overflowBefore: ButtonLayout.Item? { didSet { if overflowBefore != oldValue { needsLayout = true } } }
  /// The band's ink and look (nil: the window's).
  var ink: ToolbarInk? { didSet { if ink != oldValue { applyInk() } } }
  /// The curve its buttons' new ink or look fades over on (`TopBarButton.changeMotion`), set around a move to a band
  /// of the other scheme; nil: at once.
  var changeMotion: Animation? {
    didSet {
      overflow.changeMotion = changeMotion
      for view in views.values { (view as? TopBarButton)?.changeMotion = changeMotion }
      for button in home.values { button.changeMotion = changeMotion }
    }
  }
  /// The curve the next layout's moves run on (the bar's, or a change of the layout's).
  var layoutMotion: Animation?
  /// Moved to or from the floating panel's header (the top bar's page buttons changing home, `TopBar.moveRightCluster`):
  /// its next placement (`place(at:put:)`) puts it, and its buttons, where they end at once. Its frame was still in the
  /// old home's coordinates, so a glide from it flew it across the window; its new home's own motion carries it instead.
  var rehomed = false {
    didSet {
      guard rehomed else { return }
      foldAtOnce = true
      needsLayout = true
    }
  }
  /// Its frame from its host: at once after a move to another view (`rehomed`), by `put` otherwise.
  func place(at frame: CGRect, put: (NSView, CGRect) -> Void) {
    guard rehomed else { return put(self, frame) }
    rehomed = false
    LayerMotion.set(self, frame: frame, animation: nil)
    // A glide its old home started (unchanged frames leave motions running).
    if let layer {
      LayerMotion.stop(layer, "bounds.size")
      LayerMotion.stop(layer, "position")
    }
  }
  /// Where drops land in this place (`setBarProbe`): itself, or the owner's (the sidebar's whole row, the toggle with it).
  weak var barProbe: NSView?
  /// The layout changed what the cluster shows: the owner lays the bar out again, under `motion` (already at the app's
  /// length: as given).
  var onChange: ((Animation?) -> Void)?
  /// A tooltip shows only while this says so (the segment it's in is live).
  var tipsShowWhen: (() -> Bool)?

  private let overflow: TopBarButton
  private var overflowPopover: DewPopover?
  /// This row's hold on a floating sidebar while its "…" list is open (`LayoutState.sidebarButtonOverflowID`).
  private let overflowHoldID = UUID()
  private var overflowHoldWatch: StateObservation?
  private var overflowList: ButtonOverflowList?
  private let outline = StillShapeLayer()
  private let downloadsDivider = StillLayer()
  private var views: [ButtonLayout.Item: NSView] = [:]
  private var decors: [ButtonLayout.Item: EditableDecor] = [:]
  private var tips: [ButtonLayout.Item: ToolTip] = [:]
  private var overflowTip: ToolTip?
  private var observation: StateObservation?
  private var iconsWatch: CommandIconsWatch?
  private(set) var state = State()
  /// The variant last fitted (`fit`), and its width.
  private var fitted: (fold: ButtonFold, width: CGFloat)?
  private var registeredBar = false

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// Everything it lays out from, read in its observation and compared as a whole.
  struct State: Equatable {
    var items: [ButtonLayout.Item] = []
    var editing = false
    var dragged: ButtonLayout.Item?
    var looks: [ButtonLayout.Item: Look] = [:]
    var layout = ButtonLayout.standard
  }

  /// A `TopBarItemButton`'s glyph and whether it runs now.
  struct Look: Equatable {
    var icon: IconSpec
    var enabled: Bool
  }

  init(place: ButtonLayout.Place, app: AppState, home: [ButtonLayout.BuiltIn: TopBarButton]) {
    self.place = place
    self.app = app
    self.home = home
    overflow = TopBarButton(symbol: "ellipsis", identifier: "topbar.overflow.\(place.rawValue)")
    overflow.usesPlateStyle = true
    super.init(frame: .zero)
    wantsLayer = true
    overflow.setAccessibilityLabel("More buttons")
    overflow.action = { [weak self] in self?.toggleOverflow() }
    addSubview(overflow)
    for (_, view) in home {
      view.usesPlateStyle = true
      addSubview(view)
    }
    downloadsDivider.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(downloadsDivider)
    outline.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "strokeColor": NSNull()]
    layer?.addSublayer(outline)
    overflowTip = ToolTip(on: overflow, app: app) { [DewToolTip("More buttons")] }
    overflowTip?.showWhen = { [weak self] in self?.tipsShowWhen?() ?? true }
    state = read()
    observation = StateObservation(value: { [weak self] in self?.read() ?? State() }, changed: { [weak self] animation in
      self?.refresh(animation: animation)
    })
    rebuild()
    // What the person's icons draw changed outside the layout (`CommandIcons.changed`): read again, and the home buttons
    // drawn again.
    iconsWatch = CommandIconsWatch { [weak self] in
      guard let self else { return }
      self.refresh(animation: nil)
      for view in self.home.values { view.redrawIcon() }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }

  /// Faded out behind a Peek by its host (`TopBar`, `cover`): no clicks, no tooltips and not in the accessibility tree.
  private(set) var covered = false
  /// Hidden by `cover` once its fade out ended: nothing that looks for a shown control finds it (`UIAnchors`: Help's
  /// pointer, Tips), however often its home lays it out meanwhile (`hiddenByLayout`).
  private var hiddenByCover = false
  private var coverGeneration = 0
  /// Hidden by its home's layout: it doesn't fit there, or isn't shown (`TopBar.placePageActions`). Hidden while either
  /// this or a cover says so.
  var hiddenByLayout = false { didSet { isHidden = hiddenByLayout || hiddenByCover } }

  /// Behind a Peek or not (its host's `TopBar.layout`, and at once when it moves home): faded on `motion`, then hidden
  /// once the fade out ends; shown at once as it comes back, then faded in. The one writer of its layer's opacity while
  /// covered: its home's move (`TopBar.moveRightCluster`) ends a cover at once before it sets its own fade.
  func cover(_ on: Bool, motion: Animation?) {
    guard on != covered else { return }
    covered = on
    coverGeneration += 1
    let generation = coverGeneration
    if !on, hiddenByCover {
      hiddenByCover = false
      isHidden = hiddenByLayout
    }
    guard let layer else { return }
    CATransaction.begin()
    if on {
      CATransaction.setCompletionBlock { [weak self] in
        guard let self, self.covered, self.coverGeneration == generation else { return }
        self.hiddenByCover = true
        self.isHidden = true
      }
    }
    LayerMotion.set(layer, "opacity", to: on ? 0 : 1, animation: motion)
    CATransaction.commit()
  }

  override func accessibilityChildren() -> [Any]? { covered ? [] : super.accessibilityChildren() }

  override func hitTest(_ point: NSPoint) -> NSView? {
    if covered { return nil }
    let hit = super.hitTest(point)
    // A button fading out takes no clicks.
    if let hit, fading.values.contains(where: { hit === $0.view || hit.isDescendant(of: $0.view) }) { return nil }
    return hit === self ? nil : hit
  }

  /// Right-click on the top bar's buttons' empty part: "Customize Buttons" (`TopBarRightButtons.contextMenu`).
  // Pointer action: button-right-click
  override func menu(for event: NSEvent) -> NSMenu? {
    guard place == .topBar else { return nil }
    return Menus.menu([.button("Customize Buttons") { [weak app] in app?.customizeButtons() }])
  }

  private func read() -> State {
    var s = State()
    s.layout = app.preferences.buttonLayout
    s.items = BarButtons.shown(place, app: app)
    // Read whether editable or not, so the observation hears customizing start once this place becomes editable.
    let editing = app.buttonEditing.isEditing
    s.editing = editable && editing
    if !s.editing, !leavesOut.isEmpty { s.items.removeAll { leavesOut.contains($0) } }
    if let drag = app.buttonEditing.drag, drag.source == place { s.dragged = drag.item }
    let env = app.commandSystem?.env
    for item in s.items where homeView(item) == nil {
      switch item {
      case .builtIn(let b):
        s.looks[item] = Look(icon: BarButtons.liveIcon(b, app: app), enabled: true)
      case .command(let id):
        let row = env?.row(id)
        s.looks[item] = Look(icon: BarButtons.icon(id, row: row), enabled: !(row?.disabled ?? true))
      default:
        break
      }
    }
    return s
  }

  /// What it shows read again (the owner changed `editable`, or the observation fired), and the bar laid out again: under
  /// the change's own curve, or fastSnap for a new layout ("Your buttons"' `.animationWrapper(.fastSnap, value:
  /// buttonLayout)`) and the editor coming and going (`customizeButtons`' `withAppAnimation(.fastSnap)`).
  func refresh(animation: Animation?, notify: Bool = true) {
    let old = state
    state = read()
    observation?.resync()
    guard state != old else { return }
    // The change's own curve already plays at the app's length (`withAppAnimation`); a new layout's fastSnap is put there
    // here, once, and the owner's layout takes the motion as given (design rule M1: the factor applies once).
    let motion = AnimationPolicy.app.enabled
      ? animation ?? (state.layout != old.layout || state.editing != old.editing ? AnimationPolicy.app(.fastSnap) : nil) : nil
    rebuild(motion: motion)
    needsLayout = true
    if notify { onChange?(motion) }
  }

  private func homeView(_ item: ButtonLayout.Item) -> TopBarButton? {
    guard case .builtIn(let b) = item else { return nil }
    return home[b]
  }

  /// The views for what it shows now: made for new items, kept for the same, gone for the ones that went. One that went
  /// under `motion` fades out where it was, its − with it (the `HStack`'s `.opacity` removal, on the layout's
  /// `.animationWrapper(.fastSnap, value: buttonLayout)`), as the others glide over its place.
  private func rebuild(motion: Animation? = nil) {
    let items = Set(state.items)
    for (item, view) in views where !items.contains(item) {
      if let badge = decors[item]?.remove(fading: motion) { holdInPlace(badge) }
      if motion != nil, !view.isHidden { holdInPlace(view) }
      decors[item] = nil
      tips[item] = nil
      // A home button stays in the tree, hidden (it comes back when its built-in does); a made one goes.
      if homeView(item) != nil {
        fadeOut(view, motion: motion) { [weak view] in view?.isHidden = true }
      } else {
        fadeOut(view, motion: motion) { [weak view] in view?.removeFromSuperview() }
      }
      views[item] = nil
    }
    for item in state.items {
      let view: NSView
      if let existing = views[item] {
        view = existing
      } else if let homeButton = homeView(item) {
        view = homeButton
        views[item] = view
        cancelFade(homeButton, motion: motion)
        if homeButton.superview !== self { addSubview(homeButton, positioned: .below, relativeTo: overflow) }
      } else if let made = make(item) {
        view = made
        views[item] = view
        addSubview(view, positioned: .below, relativeTo: overflow)
        // Made at the row's start (its init frame): it arrives where it's laid out, not gliding in from there.
        made.isHidden = true
      } else {
        continue
      }
      if let look = state.looks[item], let button = view as? TopBarButton {
        button.icon = look.icon
        if case .command = item { button.setAccessibilityLabel(BarButtons.title(item, app: app)) }
        button.isEnabled = look.enabled
      }
      if decors[item] == nil {
        decors[item] = EditableDecor(item: item, place: place, app: app, host: view, id: "\(place == .topBar ? "topBar" : "sidebar").\(item.id)")
      }
    }
    // The person's icon on a built-in's own button here (`BarButtons.chosen`).
    for (b, view) in home { view.chosen = BarButtons.chosen(b, app: app) }
    // A home button not shown here (hidden, moved, or its rule hides it) isn't drawn.
    for (b, view) in home where !items.contains(.builtIn(b)) && fading[ObjectIdentifier(view)] == nil {
      view.isHidden = true
      decors[.builtIn(b)]?.remove()
      decors[.builtIn(b)] = nil
    }
    // A folded list open shows what folds now.
    overflowList?.items = fitted?.fold.folded ?? []
  }

  /// `TopBarItemButton`: a built-in moved here (it runs its command), one of the person's own, or a space.
  private func make(_ item: ButtonLayout.Item) -> NSView? {
    switch item {
    case .builtIn(let b):
      let button = TopBarButton(symbol: "command", identifier: "topbar.\(b.anchorName)")
      button.usesPlateStyle = true
      button.icon = BarButtons.liveIcon(b, app: app)
      button.setAccessibilityLabel(b.title)
      button.action = { [weak app] in if let app { BarButtons.run(item, app: app) } }
      // Moved out of its own place (or, for Lazy Search, into the top bar): its guide anchor comes with it.
      if let anchor = b.anchorID { ViewAnchors.anchor(button, anchor) }
      let tip = ToolTip(on: button, app: app) { [weak app] in app.map { [BarButtons.toolTip(b, app: $0)] } ?? [] }
      tip.showWhen = { [weak self] in self?.tipsShowWhen?() ?? true }
      tips[item] = tip
      button.ink = ink
      return button
    case .command(let id):
      let button = TopBarButton(symbol: "command", identifier: "topbar.own.\(id.rawValue)")
      button.usesPlateStyle = true
      button.setAccessibilityLabel(BarButtons.title(item, app: app))
      button.action = { [weak app] in app?.commandSystem?.env.run(id) }
      let tip = ToolTip(on: button, app: app) { [weak app] in
        guard let app else { return [] }
        let env = app.commandSystem?.env
        return [DewToolTip(BarButtons.title(item, app: app), shortcut: env?.row(id).flatMap { env?.rowShortcutStrings(id, row: $0) } ?? [])]
      }
      tip.showWhen = { [weak self] in self?.tipsShowWhen?() ?? true }
      tips[item] = tip
      button.ink = ink
      return button
    case .space:
      return SpaceSlot(frame: CGRect(x: 0, y: 0, width: SpaceSlot.barWidth, height: Metrics.topBarButtonHeight))
    case .unknown:
      return nil
    }
  }

  private func applyInk() {
    overflow.ink = ink
    for (item, view) in views where homeView(item) == nil { (view as? TopBarButton)?.ink = ink }
  }

  // MARK: Fitting

  /// A view's width at rest: a button's whole 35 pt, a space's 24.
  /// Ask Dew on its key (the sidebar's row): as wide as its words, or its glyph in a `compact` variant.
  private func fullWidth(_ item: ButtonLayout.Item, compact: Bool = false) -> CGFloat {
    if let key = keyButton(item) { return key.keyWidth(compact: compact) }
    return item.isSpace ? SpaceSlot.barWidth : Metrics.topBarButtonMaxWidth
  }

  /// The home button that's a raised key (Ask Dew in the sidebar's row), when `item` is one.
  private func keyButton(_ item: ButtonLayout.Item) -> TopBarButton? {
    guard let button = homeView(item), button.keyTitle != nil else { return nil }
    return button
  }

  /// Its ideal width, what `ViewThatFits` measures: a button's glyph and 5 pt each side (at most 35), a space's 24.
  private func idealWidth(_ item: ButtonLayout.Item, compact: Bool = false) -> CGFloat {
    if item.isSpace { return SpaceSlot.barWidth }
    if let key = keyButton(item) { return key.keyWidth(compact: compact) }
    guard let button = views[item] as? TopBarButton else { return Metrics.topBarButtonMaxWidth }
    return min(Metrics.topBarButtonMaxWidth, button.intrinsicContentSize.width)
  }

  /// The variant's width with each button `width(item)` wide: uniform plate gaps (`TopBar.topBarButtonGap` on the top
  /// bar and Top/Bottom strips, or `Metrics.topBarPlateGap` in the sidebar's row), plus the "…" after them.
  /// `more`: whether the "…" counts (nil: as it shows, `hasMore`).
  private func width(_ fold: ButtonFold, _ width: (ButtonLayout.Item) -> CGFloat, overflowWidth: CGFloat, more: Bool? = nil) -> CGFloat {
    let gap: CGFloat = place == .topBar ? TopBar.topBarButtonGap : Metrics.topBarPlateGap
    var parts: [CGFloat] = []
    if place == .topBar {
      for group in BarButtons.groups(fold.shown) {
        parts.append(group.reduce(0) { $0 + width($1) })
      }
    } else {
      parts = fold.shown.map(width)
    }
    if more ?? (showsOverflow && hasMore(fold)) { parts.append(overflowWidth) }
    return parts.reduce(0, +) + CGFloat(max(0, parts.count - 1)) * gap
  }

  /// `proposal` shared out by `HStack`'s rule: the spacing first, then its children from the least flexible (widest
  /// less least) to the most, each offered an even share of what's left and taking it within its least and widest. The
  /// last ones keep their least even past `proposal`, so a short row runs over it (at 720 pt the top bar gives the "…"
  /// its 35 pt and focus mode and Ask Dew theirs, the next group only its least: 210 pt in a 195 pt room, and the
  /// title pill, left less than its least, folds copy link).
  static func stack(_ parts: [(least: CGFloat, most: CGFloat)], spacing: CGFloat, proposal: CGFloat) -> [CGFloat] {
    var sizes = [CGFloat](repeating: 0, count: parts.count)
    var left = proposal - spacing * CGFloat(max(0, parts.count - 1))
    let order = parts.indices.sorted { a, b in
      let fa = parts[a].most - parts[a].least, fb = parts[b].most - parts[b].least
      return fa != fb ? fa < fb : a < b
    }
    for (n, i) in order.enumerated() {
      let offer = left / CGFloat(parts.count - n)
      sizes[i] = min(max(offer, parts[i].least), parts[i].most)
      left -= sizes[i]
    }
    return sizes
  }

  /// `fold`'s widths in `proposal`, shared out by `stack`: uniform plate gaps between top-bar buttons and before the
  /// "…". Each shown item's width, the "…"'s, and the whole.
  private func widths(_ fold: ButtonFold, proposal: CGFloat, more: Bool? = nil) -> (items: [ButtonLayout.Item: CGFloat], overflow: CGFloat, total: CGFloat) {
    let gap: CGFloat = place == .topBar ? TopBar.topBarButtonGap : Metrics.topBarPlateGap
    let groups: [[ButtonLayout.Item]] = place == .topBar ? BarButtons.groups(fold.shown) : fold.shown.map { [$0] }
    let groupParts: [[(item: ButtonLayout.Item?, least: CGFloat, most: CGFloat)]] = groups.map { group in
      group.map { item in
        (item, idealWidth(item, compact: fold.compactDewAgent), fullWidth(item, compact: fold.compactDewAgent))
      }
    }
    var outer: [(least: CGFloat, most: CGFloat)] = groupParts.map {
      (least: $0.reduce(0) { $0 + $1.least }, most: $0.reduce(0) { $0 + $1.most })
    }
    let more = more ?? (showsOverflow && hasMore(fold))
    if more { outer.append((least: min(Metrics.topBarButtonMaxWidth, overflow.intrinsicContentSize.width), most: Metrics.topBarButtonMaxWidth)) }
    let outerSizes = Self.stack(outer, spacing: gap, proposal: proposal)
    var items: [ButtonLayout.Item: CGFloat] = [:]
    for (g, parts) in groupParts.enumerated() {
      let inner = Self.stack(parts.map { ($0.least, $0.most) }, spacing: 0, proposal: outerSizes[g])
      for (part, size) in zip(parts, inner) where part.item != nil { items[part.item!] = size }
    }
    let total = outerSizes.reduce(0, +) + CGFloat(max(0, outerSizes.count - 1)) * gap
    return (items, more ? outerSizes[outerSizes.count - 1] : 0, total)
  }

  /// Its buttons all out, as wide as it lays them out with room for all (`widths` with no limit: each button its whole
  /// 35 pt and the gaps; its ideal widths came out 11 pt narrower than the row it lays out): worked out only (nothing
  /// laid out, no popover closed).
  var wholeWidth: CGFloat {
    guard let all = ButtonFold.variants(state.items).first else { return 0 }
    return place == .topBar ? width(all, { self.fullWidth($0) }, overflowWidth: Metrics.topBarButtonMaxWidth) : widths(all, proposal: .infinity).total
  }

  /// How much wider Ask Dew's key is with its words than with its glyph, nil when it isn't among the row's (`keyButton`).
  var dewAgentWordsExtra: CGFloat? {
    guard state.items.contains(.builtIn(.dewAgent)), keyButton(.builtIn(.dewAgent)) != nil else { return nil }
    return fullWidth(.builtIn(.dewAgent), compact: false) - fullWidth(.builtIn(.dewAgent), compact: true)
  }

  /// Its width showing `shown` and, when `overflow`, the "…", as it lays them out with room for all (`wholeWidth`):
  /// worked out only, for a fold decided outside it (`SidebarRowFold`).
  /// `compact`: Ask Dew's key (the sidebar's row) with its glyph, not its words.
  func wholeWidth(shown: [ButtonLayout.Item], overflow: Bool, compact: Bool = true) -> CGFloat {
    let fold = ButtonFold(shown: shown, folded: [])
    let gap: CGFloat = place == .topBar ? TopBar.topBarButtonGap : Metrics.topBarPlateGap
    // With room for all, each its whole width (what `widths` with no limit comes to, without asking each button its
    // ideal width: this is worked out for every way the side card's row can fold).
    let buttons = width(fold, { self.fullWidth($0, compact: compact) }, overflowWidth: 0, more: false)
    return buttons + (overflow ? Metrics.topBarButtonMaxWidth + (shown.isEmpty ? 0 : gap) : 0)
  }

  /// Shows `fold` as it is (decided outside it, `SidebarRowFold`): its buttons, and its "…" listing its `folded` (which
  /// may be another place's too); returns its width, laid out with room for all (`wholeWidth(shown:overflow:)`). Changes
  /// within it glide, as a fold that stays does.
  @discardableResult
  func show(_ fold: ButtonFold) -> CGFloat {
    let w = wholeWidth(shown: fold.shown, overflow: showsOverflow && hasMore(fold), compact: fold.compactDewAgent)
    let foldChanged = fitted.map { $0.fold.folded != fold.folded || $0.fold.shown != fold.shown || $0.fold.compactDewAgent != fold.compactDewAgent } ?? true
    fitted = (fold, w)
    // Ask Dew's key: its words, or its glyph (`SidebarRowFold`'s first step).
    if let key = keyButton(.builtIn(.dewAgent)) { key.keyCompact = fold.compactDewAgent }
    if foldChanged {
      overflowList?.items = fold.folded
      if !hasMore(fold) { overflowPopover?.close() }
      needsLayout = true
    }
    return w
  }

  /// Picks the first variant that fits `room` (else the last: all of them in the "…"), and returns the width it takes
  /// there. The sidebar's row measures its variants' ideal widths and takes the picked one's shared out (`widths`): its
  /// buttons up to their whole 35 pt, less when the room is short, and past the room when its last parts can't give
  /// more. The top bar picks from widths worked out, not measured (`width`): each button (the
  /// "…" too) its whole 35 pt, a space 24, downloads' hairline and the 8 pt between groups and before the "…"; a hair
  /// over still fits, and the cluster is exactly that wide, the last variant's width even past the room. While
  /// customizing an empty place is a button wide (44 pt) to drop onto.
  @discardableResult
  func fit(room: CGFloat) -> CGFloat {
    let variants = ButtonFold.variants(state.items, dewAgentWords: place == .sidebar)
    var chosen = variants.last ?? ButtonFold(shown: [], folded: [])
    var w: CGFloat
    if place == .topBar {
      let full = Metrics.topBarButtonMaxWidth
      for variant in variants where width(variant, { self.fullWidth($0) }, overflowWidth: full) <= room + 0.01 {
        chosen = variant
        break
      }
      w = width(chosen, { self.fullWidth($0) }, overflowWidth: full)
    } else {
      let overflowIdeal = min(Metrics.topBarButtonMaxWidth, overflow.intrinsicContentSize.width)
      for variant in variants where width(variant, { self.idealWidth($0, compact: variant.compactDewAgent) }, overflowWidth: overflowIdeal) <= room {
        chosen = variant
        break
      }
      w = widths(chosen, proposal: room).total
    }
    if state.editing, state.items.isEmpty { w = max(w, 44) }
    let foldChanged = fitted.map { $0.fold.folded != chosen.folded || $0.fold.shown != chosen.shown || $0.fold.compactDewAgent != chosen.compactDewAgent } ?? true
    fitted = (chosen, w)
    // Ask Dew's key: its words, or its glyph where they don't fit.
    if let key = keyButton(.builtIn(.dewAgent)) { key.keyCompact = chosen.compactDewAgent }
    // On the top bar another fold shows at once: its buttons at their places, the one it replaces gone; within one fold
    // (a download starting) they glide.
    if foldChanged, place == .topBar { foldAtOnce = true }
    if foldChanged {
      overflowList?.items = chosen.folded
      if chosen.folded.isEmpty { overflowPopover?.close() }
      needsLayout = true
    }
    return w
  }

  /// The width `fit` last chose.
  var fittedWidth: CGFloat { fitted?.width ?? 0 }

  /// The width it takes with nothing folded (its first variant), measured as `fit` measures it, changing nothing: the
  /// strip keeps this for its buttons before favorites past six take room (`StripRow`, `FavoriteStripFit`).
  var unfoldedWidth: CGFloat {
    let variants = ButtonFold.variants(state.items, dewAgentWords: place == .sidebar)
    guard let first = variants.first else { return state.editing ? 44 : 0 }
    if place == .topBar { return width(first, { self.fullWidth($0) }, overflowWidth: Metrics.topBarButtonMaxWidth) }
    let overflowIdeal = min(Metrics.topBarButtonMaxWidth, overflow.intrinsicContentSize.width)
    return width(first, { self.idealWidth($0, compact: first.compactDewAgent) }, overflowWidth: overflowIdeal)
  }
  /// The top bar's last `fit` changed its fold: the next layout places everything at once (`fit`).
  private var foldAtOnce = false

  // MARK: Layout

  private func put(_ view: NSView, _ frame: CGRect) {
    LayerMotion.set(view, frame: frame, animation: layoutMotion)
  }

  override func layout() {
    super.layout()
    // Another fold of the top bar's: at its places at once, no glide and no fade-in (`fit`).
    if foldAtOnce {
      foldAtOnce = false
      layoutMotion = nil
    }
    let fold = fitted?.fold ?? ButtonFold(shown: state.items, folded: [])
    let height = bounds.height
    let shownSet = Set(fold.shown)
    // Its width shared out (`widths`).
    let sized = widths(fold, proposal: bounds.width)
    func w(_ item: ButtonLayout.Item) -> CGFloat { sized.items[item] ?? idealWidth(item, compact: fold.compactDewAgent) }
    var x: CGFloat = 0
    let gap: CGFloat = place == .topBar ? TopBar.topBarButtonGap : Metrics.topBarPlateGap
    downloadsDivider.isHidden = true
    let appearance = effectiveAppearance
    // The buttons' own height (the outline goes round them, not round the row).
    var contentHeight: CGFloat = 0
    func lay(_ item: ButtonLayout.Item) {
      guard let view = views[item] else { return }
      let width = w(item)
      // A space is a button tall (`ButtonSpaceSlot`'s 28 pt in the top bar and the sidebar's row), not the row's height.
      let size = CGSize(width: width, height: item.isSpace ? min(height, Metrics.topBarButtonHeight)
                                                           : (view as? TopBarButton)?.intrinsicContentSize.height ?? height)
      let frame = CGRect(x: x, y: (height - size.height) / 2, width: size.width, height: size.height)
      contentHeight = max(contentHeight, size.height)
      let arriving = view.isHidden
      view.isHidden = false
      if arriving || view.frame.isEmpty { LayerMotion.set(view, frame: frame, animation: nil) } else { put(view, frame) }
      decors[item]?.update(editing: state.editing, dragged: state.dragged == item, visible: true, frame: frame, in: self,
                           motion: layoutMotion)
      // One arriving under a change fades in where it lands (the HStack's insertion, `.opacity`), as the others glide.
      if arriving, let motion = layoutMotion, let layer = view.layer {
        let shown = CGFloat(layer.opacity)
        LayerMotion.set(layer, "opacity", to: 0, animation: nil)
        LayerMotion.set(layer, "opacity", to: shown, animation: motion)
      }
      x += width
    }
    var overflowLaid = false
    func layOverflow() {
      let size = CGSize(width: sized.overflow, height: overflow.intrinsicContentSize.height)
      let frame = CGRect(x: x, y: (height - size.height) / 2, width: size.width, height: size.height)
      if overflow.isHidden || overflow.frame.isEmpty { LayerMotion.set(overflow, frame: frame, animation: nil) } else { put(overflow, frame) }
      contentHeight = max(contentHeight, size.height)
      x += size.width
    }
    if self.place == .topBar {
      let groups = BarButtons.groups(fold.shown)
      let scale = window?.backingScaleFactor ?? 2
      // The sidebar can be much wider than the buttons. Keep the middle controls beside the toggle,
      // leaving the spare space after Side Page. The divider after Downloads stays in its original gap.
      let leading = hasLeadingSidePage
      if leading {
        lay(.builtIn(.splitScreen))
        x += max(0, bounds.width - sized.total) + gap
      }
      for (g, group) in groups.dropLast(leading ? 1 : 0).enumerated() {
        if g > 0 { x += gap }
        for item in group {
          lay(item)
          if item == .builtIn(.downloads), g < groups.count - 1 {
            // 1 pt hairline centered in the button gap without changing button pitch.
            downloadsDivider.isHidden = false
            let dividerX = Pixel.round(x + (gap - 1) / 2, scale: scale)
            downloadsDivider.frame = CGRect(x: dividerX, y: 5, width: 1, height: height - 10)
            downloadsDivider.backgroundColor = NSColor.separatorColor.opacity(0.5).cgColor(in: appearance)
          }
        }
      }
    } else {
      // The "…" before `overflowBefore` (laid where its turn comes), else after them all, below.
      let before = showsOverflow && hasMore(fold) ? overflowBefore.flatMap { fold.shown.firstIndex(of: $0) } : nil
      for (i, item) in fold.shown.enumerated() {
        if i > 0 { x += gap }
        if i == before {
          layOverflow()
          x += gap
        }
        lay(item)
      }
      overflowLaid = before != nil
    }
    for (item, view) in views where !shownSet.contains(item) {
      view.isHidden = true
      decors[item]?.update(editing: state.editing, dragged: false, visible: false, frame: .zero, in: self, motion: nil)
    }
    let showsMore = showsOverflow && hasMore(fold)
    overflow.isHidden = !showsMore
    if showsMore, !overflowLaid {
      if !fold.shown.isEmpty { x += gap }
      layOverflow()
    }
    // Folded into the "…", a built-in's guide anchor is on the "…" (the row before's too, when its folded are listed here).
    let anchors = ButtonLayout.anchorIDs(showsMore ? (joined?.items ?? []) + fold.folded : [])
    if anchors != taggedAnchors {
      // Each id's host is made once and kept, hidden while its button is out (a hidden view isn't found by its anchor):
      // a row folding and unfolding with each toggle of a right sidebar made and dropped them every time.
      let wanted = Set(anchors)
      for (id, host) in overflowAnchorHosts where !wanted.contains(id) && !host.isHidden { host.isHidden = true }
      for id in anchors {
        if let host = overflowAnchorHosts[id] {
          if host.isHidden { host.isHidden = false }
        } else {
          let host = AnchorHost()
          host.frame = overflow.bounds
          host.autoresizingMask = [.width, .height]
          overflow.addSubview(host)
          ViewAnchors.anchor(host, id)
          overflowAnchorHosts[id] = host
        }
      }
      taggedAnchors = anchors
    }
    placeHeld()
    // While customizing: the outline inside the buttons' own frame (28 pt, centered in the row; at least a button tall
    // when empty), not the row's (that was 1 px over and under the reference: a capture).
    let outlineHeight = min(height, contentHeight > 0 ? contentHeight : Metrics.topBarButtonHeight)
    YourButtons.outline(outline, in: CGRect(x: 0, y: (height - outlineHeight) / 2, width: bounds.width, height: outlineHeight),
                            shown: state.editing, appearance: appearance, motion: layoutMotion)
    let probe = barProbe ?? self
    if state.editing != registeredBar || state.editing {
      registeredBar = state.editing
      app.buttonEditing.setBarProbe(probe, present: state.editing, for: self.place)
    }
  }

  private var taggedAnchors: [String] = []
  private var overflowAnchorHosts: [String: NSView] = [:]

  /// Buttons on their way out (`.opacity` removal under the layout's curve): each fades where it was, then goes (a made
  /// one) or hides (a home one), unless it came back first. `rest`: its opacity before the fade.
  private var fading: [ObjectIdentifier: (view: NSView, generation: Int, rest: Float)] = [:]
  private var fadeGeneration = 0

  /// `view` fades out where it is on `motion`, then `gone` runs; at once without a motion, or off screen.
  private func fadeOut(_ view: NSView, motion: Animation?, gone: @escaping @Sendable @MainActor () -> Void) {
    guard let motion, let layer = view.layer, !view.isHidden, view.window != nil else {
      fading[ObjectIdentifier(view)] = nil
      gone()
      return
    }
    let id = ObjectIdentifier(view)
    let rest = fading[id]?.rest ?? layer.opacity
    fadeGeneration += 1
    let current = fadeGeneration
    fading[id] = (view, current, rest)
    LayerMotion.set(layer, "opacity", to: 0, animation: motion)
    // Once the motion has run (timed: a fade's completion never comes for a layer that isn't drawn).
    DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration) { [weak self, weak view] in
      MainActor.assumeIsolated {
        guard let self, let view, self.fading[id]?.generation == current else { return }
        self.fading[id] = nil
        gone()
        // Whole again for when it comes back (an arrival fades it in from clear itself).
        if let layer = view.layer { LayerMotion.set(layer, "opacity", to: CGFloat(rest), animation: nil) }
      }
    }
  }

  /// Views fading out where they were (a button taken out, its −), each at its place in the bar (the superview's
  /// points): as the cluster's own frame glides to its new width, each is moved against it on the same curve, so on
  /// screen it stays put while the others slide over its place (moved with the cluster, it drifted).
  private var heldInPlace: [ObjectIdentifier: (view: NSView, origin: CGPoint)] = [:]

  private func holdInPlace(_ view: NSView) {
    heldInPlace[ObjectIdentifier(view)] = (view, CGPoint(x: frame.minX + view.frame.minX, y: frame.minY + view.frame.minY))
  }

  /// Keeps the held views where they were (`heldInPlace`), on the layout's curve; drops the ones that went.
  private func placeHeld() {
    for (id, held) in heldInPlace {
      guard held.view.superview === self, !held.view.isHidden else {
        heldInPlace[id] = nil
        continue
      }
      let local = CGRect(origin: CGPoint(x: held.origin.x - frame.minX, y: held.origin.y - frame.minY), size: held.view.frame.size)
      LayerMotion.set(held.view, frame: local, animation: layoutMotion)
    }
  }

  /// A home button fading out came back: its fade turns round from where it shows, on `motion`.
  private func cancelFade(_ view: NSView, motion: Animation?) {
    heldInPlace[ObjectIdentifier(view)] = nil
    guard let entry = fading.removeValue(forKey: ObjectIdentifier(view)), let layer = view.layer else { return }
    LayerMotion.set(layer, "opacity", to: CGFloat(entry.rest), animation: motion)
  }

  // MARK: The "…"

  private func toggleOverflow() {
    if let popover = overflowPopover, popover.isShown {
      popover.close()
      return
    }
    let list = ButtonOverflowList(app: app, place: place, items: fitted?.fold.folded ?? [])
    list.joined = joined
    list.project = overflowProject
    list.openProject = { [weak self] in if let self { self.openProject?(self.overflow) } }
    overflowList = list
    let hold = overflowHoldID
    let popover = list.present(from: overflow) { [weak self, weak app = app] in
      self?.overflowList = nil
      self?.overflowHoldWatch = nil
      if let app, app.layout.sidebarButtonOverflowID == hold { app.layout.sidebarButtonOverflowID = nil }
    }
    overflowPopover = popover
    // The floating sidebar panel's header (`PanelHeader`: its row, and the page's buttons it shows) holds the panel out
    // while its overflow list is open, as the sidebar's other popovers do: the pointer going down the list, past the
    // panel's edge, could hide the panel from under it (2026-12-07).
    let layout = app.layout
    if popover.isShown, layout.leftPanelFloatingEnabled, layout.showLeftPanel,
       sequence(first: self as NSView, next: \.superview).contains(where: { $0 is PanelHeader }) {
      layout.sidebarButtonOverflowID = hold
      // Taken back (the panel hidden on purpose, `LayoutState.showLeftPanel`): the list goes with the panel.
      overflowHoldWatch = StateObservation(value: { [weak layout] in layout?.sidebarButtonOverflowID }, changed: { [weak self, weak popover] _ in
        guard let self, let popover, self.overflowPopover === popover, popover.isShown, layout.sidebarButtonOverflowID == nil else { return }
        self.overflowHoldWatch = nil
        popover.close()
      })
    }
  }
}

/// Holds an anchor's probe on a view that carries several (`.uiAnchors`): draws nothing, takes no clicks.
@MainActor
final class AnchorHost: NSView {
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
