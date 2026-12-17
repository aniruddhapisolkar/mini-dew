import AppKit
import DewCore

/// A section's label in the page list (Rows/TabListRowsViews.swift's `TabListDividerView`, in AppKit): "Main" or "Side"
/// at 12 pt semibold, primary at 60 %, the section's color (accent, accentAlt for Side) while that area has the
/// focus, and then its symbol 6 pt after it, coming in at 80 % on the interactive spring; on the frame's fill, its text
/// 1 pt short of the page rows' inset, 11 pt down (3 at the list's top).
@MainActor
final class SectionLabel: NSView {
  private let app: AppState
  private(set) var section: TabListSection
  private(set) var atTop: Bool
  private let label = Label(labelWithString: "")
  /// The symbol: comes and goes as a whole (opacity, scale); inside it, the shown glyph and the one fading out under it
  /// (two stacked glyph layers, each fading on the change's curve).
  private let icon = StillLayer()
  private let glyph = StillLayer()
  private let fading = StillLayer()
  private var observation: StateObservation?
  private var wasFocused: Bool?
  /// The curve of the change that last asked for a layout (AnimationTransaction's: the change's own animation; nil
  /// under `.disablesAnimations`): a symbol change moves on it. The label takes the change's own transaction, not
  /// RootView's fastSnap (opening the split swaps it at once; ⌘ or the handle closing it fades on their fastSnap; focus
  /// mode's toggle on slowSmooth).
  private var changeMotion: Animation?
  private var laidSymbol: String?
  /// The icon's drawn side (it's placed from the label on every layout, drawn or not).
  private var iconSide: CGFloat = 0

  init(app: AppState, section: TabListSection, atTop: Bool) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("sectionLabel.init", launchTally) }
    self.app = app
    self.section = section
    self.atTop = atTop
    super.init(frame: .zero)
    wantsLayer = true
    DewType.track(label, 12, weight: .semibold)
    label.lineBreakMode = .byTruncatingTail
    addSubview(label)
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    for l in [fading, glyph] {
      l.contentsGravity = .resizeAspect
      icon.addSublayer(l)
    }
    fading.opacity = 0
    shown = readShown()
    observation = StateObservation(value: { [weak self] in self?.readShown() ?? Shown() }, changed: { [weak self] motion in
      guard let self else { return }
      self.shown = self.readShown()
      // Kept only for a change the label can show now: one it wasn't on screen for shows at once when it comes back.
      let disables = (self.observation?.flags ?? []).contains(.disablesAnimations)
      self.changeMotion = disables || self.window == nil || self.isHiddenOrHasHiddenAncestor ? nil : motion
      self.needsLayout = true
    })
  }

  /// A swipe preview's title: its workspace's pane with the keyboard and split as they will be once it's current, not
  /// the window's now.
  private var previewLook: PreviewLook?

  func showPreview(_ look: PreviewLook) {
    guard look != previewLook else { return }
    previewLook = look
    shown = readShown()
    needsLayout = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("sectionLabel.moveToWindow", launchTally) }
    super.viewDidMoveToWindow()
    changeMotion = nil
  }

  func show(_ section: TabListSection, atTop: Bool) {
    if section != self.section {
      wasFocused = nil
      changeMotion = nil
      ViewAnchors.untag(label, id: Self.e2eID(self.section))
    }
    self.section = section
    self.atTop = atTop
    needsLayout = true
  }

  /// The title as it showed in `old`, over it, fading out on `motion` and gone when its fade ends (in the layer's own
  /// time). Named as `LayerMotion`'s stills are, for E2E's `expectMotion`.
  private func fadeTint(from old: NSColor, motion: Animation) {
    let copy = Label(labelWithString: label.stringValue)
    copy.font = label.font
    copy.lineBreakMode = label.lineBreakMode
    copy.textColor = old
    copy.frame = label.frame
    copy.setAccessibilityElement(false)
    copy.wantsLayer = true
    addSubview(copy, positioned: .above, relativeTo: label)
    guard let layer = copy.layer else { return copy.removeFromSuperview() }
    layer.name = "dew.fading"
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak copy] in MainActor.assumeIsolated { copy?.removeFromSuperview() } }
    LayerMotion.set(layer, "opacity", to: 0, animation: motion)
    CATransaction.commit()
  }

  /// E2E: the title is lit (its pane has the keyboard).
  var focusedForTesting: Bool { isFocused }

  /// The title's E2E id (`TabListDividerView`'s).
  static func e2eID(_ section: TabListSection) -> String { section == .main ? "sidebar.section.main" : "sidebar.section.side" }

  private var title: String {
    switch section {
    case .main: return "Main"
    case .side: return "Side"
    }
  }

  private var symbol: String {
    switch section {
    case .main: return shown.splitSide ? "rectangle.lefthalf.inset.fill" : "rectangle.inset.fill"
    case .side: return "rectangle.righthalf.inset.fill"
    }
  }

  private var isFocused: Bool {
    switch section {
    case .main: return shown.focus == .primary
    case .side: return shown.focus == .secondary
    }
  }

  /// What the label shows, read in its observation: `layout()` reads only this.
  private struct Shown: Equatable {
    var focus: FocusedPane?
    var splitSide = false
    var colors = PaletteColors()
  }

  private var shown = Shown()

  private func readShown() -> Shown {
    guard let look = previewLook else {
      return Shown(focus: app.currentWorkspace?.liveState.focusedOn, splitSide: app.splitScreenWillShowSideTab, colors: PaletteColors(app.palette))
    }
    return Shown(focus: look.focus, splitSide: look.splitShowsSide, colors: PaletteColors(app.palette))
  }

  /// A swipe is under way: the list's title takes what changes then at once (the pane with the keyboard moves as a
  /// workspace lands, while its preview stands in), so the swipe hands over to it as its preview drew it.
  private var underSwipe: Bool {
    let swipe = app.workspaceRow.swipe
    return swipe.isActive || swipe.view?.isCovered == true
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("sectionLabel.layout", launchTally) }
    super.layout()
    let appearance = effectiveAppearance
    let colors = shown.colors
    layer?.backgroundColor = colors.frameFill.cgColor(in: appearance)
    let focused = isFocused
    let color: NSColor = focused ? (section == .side ? colors.accentAlt : colors.accent) : NSColor.labelColor.opacity(0.6)
    if label.stringValue != title { label.stringValue = title }
    // The title tints on the interactive spring as its area takes or loses the focus: a copy of the title in its old
    // tint fades out over it as it fades in, a blend of the two colors. A live copy, not a still: the title draws with
    // the sidebar's vibrancy, which a still of it lost (60 % gray came out near black). Any other change of color (the
    // theme's) is at once, and so is any change under a swipe (`underSwipe`).
    let springs = window != nil && wasFocused != nil && wasFocused != focused && !underSwipe
    let tint = springs ? AnimationPolicy.app(.interactiveSpring()) : nil
    if label.textColor != color {
      if let tint, let old = label.textColor { fadeTint(from: old, motion: tint) }
      label.textColor = color
      if tint != nil { LayerMotion.fadeIn(label, animation: tint) }
    }
    ViewAnchors.tag(label, Self.e2eID(section))
    let s = label.intrinsicContentSize
    let x = Metrics.tabContentInset - 1 - 2
    let blockTop = max(0, bounds.height - TabListRowMetrics.dividerHeight(atTop: atTop))
    let top = blockTop + TabListRowMetrics.sectionLabelTop(atTop: atTop)
    label.frame = CGRect(x: x, y: top, width: min(s.width, max(0, bounds.width - x - Metrics.tabContentInset)), height: s.height)
    // The symbol, on the title's line, coming in and out at 80 % (`.opacity.combined(with: .scale(0.8))`). It shows
    // only while its area has the focus: drawn then, and left as it was while it fades out (the leaving icon keeps its
    // color). A new symbol while it shows (Main's as split screen opens or closes) cross-fades, the old over
    // the new, on the change's own curve (above); at once without one, or for a change the label wasn't laid out for while in a
    // window.
    let scale = window?.backingScaleFactor ?? 2
    // The change's own curve already plays at the app's length (design rule M1: the factor applies once).
    let motion = window == nil || !AnimationPolicy.app.enabled ? nil : changeMotion
    changeMotion = nil
    if focused || glyph.contents == nil,
       let image = SymbolImages.image(symbol, pointSize: RowSize.symbol(12), weight: .semibold, color: color, appearance: appearance,
                                      scale: scale) {
      // Drawn again only when the image is another (SymbolImages caches by symbol, resolved color and scale): a layout in
      // between leaves a cross-fade running; a new scale or appearance draws it again.
      if glyph.contents as AnyObject? !== image.image {
        if let laid = laidSymbol, laid != symbol, wasFocused == true, focused, glyph.contents != nil, let motion {
          // The old glyph fades out from where it shows as the new one fades in over it, each on the change's curve.
          fading.contents = glyph.contents
          fading.contentsScale = glyph.contentsScale
          let shown = CGFloat(glyph.presentation()?.opacity ?? glyph.opacity)
          LayerMotion.set(fading, "opacity", to: shown, animation: nil)
          LayerMotion.set(fading, "opacity", to: 0, animation: motion)
          glyph.contents = image.image
          LayerMotion.set(glyph, "opacity", to: 0, animation: nil)
          LayerMotion.set(glyph, "opacity", to: 1, animation: motion)
        } else {
          LayerMotion.set(fading, "opacity", to: 0, animation: nil)
          LayerMotion.set(glyph, "opacity", to: 1, animation: nil)
          image.apply(to: glyph)
        }
        laidSymbol = symbol
      }
      glyph.contentsScale = image.scale
      iconSide = max(image.size.width, image.size.height)
    }
    // Placed from the label on every layout: a leaving icon moves with its row (a section re-used at the list's top).
    icon.bounds = CGRect(x: 0, y: 0, width: iconSide, height: iconSide)
    icon.position = CGPoint(x: label.frame.maxX - 2 + 6 + iconSide / 2, y: label.frame.midY)
    for l in [fading, glyph] { l.frame = icon.bounds }
    let animation = springs ? AnimationPolicy.app(.interactiveSpring()) : nil
    wasFocused = focused
    LayerMotion.set(icon, "opacity", to: focused ? 1 : 0, animation: animation)
    LayerMotion.replace(icon, "transform.scale", to: focused ? 1 : 0.8, animation: animation)
  }
}

/// "New Page" / "New Side Page" (Rows/TabListRowsViews.swift's `CreatePageButtonView`, in AppKit): a pill-tall row 2 pt
/// in from top and bottom, ＋ (15 pt medium in a 15 pt column) then the name in secondary, at 80 % until hovered;
/// hovered, the ＋ takes the accent (accentAlt in Side) and the row its color at 10 % (r10); 0.2 s ease between. Its
/// keys in a tooltip on its right. With the Pinned section (Classic sidebar off) it's always there, reads "New Main Page"
/// next to a Side section, stays while a page is dragged and is lit when it's the drop's target with no slot to show;
/// with Classic sidebar on, as before: hidden during a drag and when the section already holds a fresh New Page.
@MainActor
final class CreatePageRow: NSView, HoversUnderModal {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  /// nil: the empty workspace's button.
  private(set) var section: TabListSection?
  /// True while dragging: hides "+ New Page" and keeps clean quiet air (lighting up only if hovered with no page slot).
  private(set) var hidesForDrag = false
  private var lastHidesForDrag: Bool?
  private var lastRestHeight: CGFloat = RowSize.pitch
  private let contentHost = CreatePageContentView()
  private let plus = StillLayer()
  private let label = Label(labelWithString: "")
  private let chip = StillLayer()
  private var hovering = false
  private var tracking: NSTrackingArea?
  private var observation: StateObservation?
  private var hoverTip: ToolTip?
  /// The workspace whose list it's in when that isn't the one shown (a swipe's neighbor preview,
  /// `CreatePageButtonView.workspace`): its label is that workspace's.
  weak var workspace: Workspace? {
    didSet {
      guard workspace !== oldValue else { return }
      observeState()
      readState()
      tagForTips()
    }
  }
  private var shownWorkspace: Workspace? { workspace ?? app.currentWorkspace }

  init(app: AppState, section: TabListSection?) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("createPage.init", launchTally) }
    self.app = app
    self.section = section
    super.init(frame: .zero)
    ToolTipLane.mark(self)  // `CreatePageButtonView`'s `.dewToolTipLane()`: its controls' tooltips keep clear of the whole row.
    wantsLayer = true
    clipsToBounds = false
    layer?.masksToBounds = false
    chip.cornerRadius = 10
    chip.cornerCurve = .continuous
    chip.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(chip)
    contentHost.wantsLayer = true
    contentHost.layer?.actions = ["opacity": NSNull(), "transform": NSNull(), "bounds": NSNull(), "position": NSNull()]
    addSubview(contentHost)
    plus.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    contentHost.layer?.addSublayer(plus)
    DewType.track(label, 13)
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    contentHost.addSubview(label)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    Pointer.button(self)
    hoverTip = ToolTip(on: self, app: app, side: .trailing) { [weak self] in
      guard let self, !self.isHiddenForFreshPage else { return [] }
      let keys = self.app.keycaps(self.inSide ? .newPageInSide : .newPage)
      return keys.isEmpty ? [] : [DewToolTip("or just use", shortcut: keys)]
    }
    observeState()
    readState()
    tagForTips()
  }

  /// Tips, the tour's Lazy Search step and Help's guides point at the main list's New Page (not New Side Page's), and
  /// never at a swipe's neighbor preview's (`workspace` set): those sit laid out behind the list, and the tour's ring went
  /// round one, a row above the New Page in sight. Nor while it hides for a fresh New Page (Classic sidebar): there's
  /// nothing to ring, and the tour's card shows without one.
  private func tagForTips() {
    let tagged = section != .side && workspace == nil && !isHiddenForFreshPage
    HintAnchors.tag(self, .newPageButton, when: tagged)
    ViewAnchors.anchor(self, "sidebar.newPage", when: tagged)
  }

  private let observeLater = ObserveLater()

  /// Watches what the button shows, for its workspace now; made on the next turn: a swipe's preview and a reused cell set
  /// its workspace inside a layout (`ObserveLater`). `readState` reads it at once meanwhile.
  private func observeState() {
    observation?.cancel()
    observation = nil
    observeLater.start { [weak self] in
      self?.startObserving()
      self?.readState()
      self?.needsLayout = true
    }
  }

  private func startObserving() {
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.hasFreshNewPage
      _ = self.app.sidebar.isDragging
      _ = self.app.palette.accent
      _ = self.app.palette.accentAlt
      _ = self.app.preferences.pinnedSectionEnabled
      _ = self.app.currentWorkspace
      _ = self.shownWorkspace?.secondaryTabs.isEmpty
      _ = self.app.sidebar.tabDrag?.hoveredTarget
      _ = self.app.sidebar.tabDrag?.draggedPosition
    }, changed: { [weak self] _ in
      self?.readState()
      self?.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Its words are the button's name: no text element of their own.
  override func accessibilityChildren() -> [Any]? { [] }
  /// To accessibility the button is the pill, 2 pt in from the row's top (an accessibility dump: `[60,417 247x36]` in
  /// a 40 pt row; it was the whole row).
  override func accessibilityFrame() -> NSRect {
    guard let window else { return super.accessibilityFrame() }
    return window.convertToScreen(convert(CGRect(x: 0, y: RowSize.pillInset, width: bounds.width, height: RowSize.pill), to: nil))
  }
  /// VoiceOver's press: the click's New Page.
  override func accessibilityPerformPress() -> Bool {
    guard !isHiddenForFreshPage else { return false }
    app.actions.newPage(inSide: inSide)
    return true
  }

  func show(_ section: TabListSection?, hidesForDrag: Bool = false) {
    // Another section: what it watches is that section's (its fresh New Page).
    if section != self.section {
      self.section = section
      observeState()
      tagForTips()
    }
    self.hidesForDrag = hidesForDrag
    readState()
    needsLayout = true
  }

  private var inSide: Bool { section == .side }
  private var hasFreshNewPage: Bool { shownWorkspace?.holdsFreshNewPage(inSide: inSide) ?? false }

  /// What layout shows, read in `readState` (never in `layout`).
  private struct Shown: Equatable {
    /// Classic sidebar on: no Pinned section, the button as it was before it.
    var classicSidebar = true
    var hasSidePages = false
    /// The drag's target with no slot to show (its list has no other page): the button itself is where the page goes.
    var lit = false
    var dragging = false
    var freshPage = false
    var accent = NSColor.clear
    var accentAlt = NSColor.clear
  }
  private var shown = Shown()
  private var isHiddenForFreshPage: Bool { shown.classicSidebar && shown.freshPage }

  /// "New Page", or with a Side section "New Main Page" / "New Side Page" (`CreatePageButtonView.title`).
  static func title(for section: TabListSection?, hasSidePages: Bool) -> String {
    if section == .side { return "New Side Page" }
    return hasSidePages && section == .main ? "New Main Page" : "New Page"
  }

  private var title: String { Self.title(for: section, hasSidePages: !shown.classicSidebar && shown.hasSidePages) }

  private func readState() {
    let drag = app.sidebar.tabDrag
    let now = Shown(classicSidebar: !app.preferences.pinnedSectionEnabled,
                    hasSidePages: shownWorkspace?.secondaryTabs.isEmpty == false,
                    lit: section.map { drag?.hoveredTarget == .createPage($0) && drag?.draggedPosition == nil } ?? false,
                    dragging: app.sidebar.isDragging, freshPage: hasFreshNewPage,
                    accent: app.palette.accent, accentAlt: app.palette.accentAlt)
    guard now != shown else { return }
    shown = now
    tagForTips()
    if now.dragging, hovering { hovering = false }
    needsLayout = true
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("createPage.layout", launchTally) }
    super.layout()
    let appearance = effectiveAppearance
    let transitioned = lastHidesForDrag != nil && lastHidesForDrag != hidesForDrag
    lastHidesForDrag = hidesForDrag
    if !hidesForDrag, bounds.height >= RowSize.pill { lastRestHeight = bounds.height }
    // Keep `contentHost` at full resting height while sliding out so the outgoing "+ New Page" isn't clipped on frame 0
    // when the row shrinks to `mainDragStripHeight`.
    contentHost.frame = CGRect(x: 0, y: 0, width: bounds.width, height: hidesForDrag ? max(bounds.height, lastRestHeight) : bounds.height)

    // Keep "+ New Page" laid out at its resting row geometry inside `contentHost` so it can glide cleanly down & out on
    // drag start and back up & in on drag end with zero frame-0 jump.
    let pill = CGRect(x: 0, y: RowSize.pillInset, width: bounds.width, height: RowSize.pill)
    let on = !hidesForDrag && (hovering || shown.lit)
    let iconColor: NSColor = on ? (inSide ? shown.accentAlt : shown.accent) : .secondaryLabelColor
    let title = self.title
    let scale = window?.backingScaleFactor ?? 2
    if let image = SymbolImages.image("plus", pointSize: RowSize.symbol(15), weight: .medium, color: iconColor, appearance: appearance,
                                     scale: scale) {
      image.apply(to: plus)
      // Centered on whole pixels (it was a pixel high), where a page's favicon is.
      plus.frame = Pixel.centered(image.size, on: CGPoint(x: Metrics.tabContentInset + RowSize.favicon / 2, y: pill.midY), scale: scale)
    }
    if label.stringValue != title { label.stringValue = title }
    label.textColor = .secondaryLabelColor
    let s = label.intrinsicContentSize
    let x = Metrics.tabContentInset + RowSize.favicon + 10 - 2
    label.frame = CGRect(x: x, y: pill.midY - s.height / 2, width: min(s.width, max(0, bounds.width - x)), height: s.height)

    if hidesForDrag {
      let targetTransform = CATransform3DMakeTranslation(0, 14, 0)
      let litOn = shown.lit
      chip.isHidden = !litOn
      if litOn {
        let accent = inSide ? shown.accentAlt : shown.accent
        chip.cornerRadius = bounds.height >= RowSize.pitch ? 10 : 6
        let chipInset: CGFloat = bounds.height >= RowSize.pitch ? RowSize.pillInset : 1
        chip.frame = CGRect(x: 0, y: chipInset, width: bounds.width, height: max(0, bounds.height - 2 * chipInset))
        chip.backgroundColor = accent.opacity(0.14).cgColor(in: appearance)
        chip.opacity = 1
      }
      if transitioned, !isHiddenForFreshPage, window != nil, AnimationPolicy.app.enabled, let cl = contentHost.layer {
        // Compensate for any instant row-top downward shift (when Pin expanded above) so the glide starts from the exact
        // resting screen pixel of "+ New Page" and smoothly animates down & out.
        let delta = max(0, lastRestHeight - bounds.height)
        let fromT = CATransform3DMakeTranslation(0, -delta, 0)
        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = NSValue(caTransform3D: fromT)
        move.toValue = NSValue(caTransform3D: targetTransform)
        move.duration = Motion.duration(0.20)
        move.timingFunction = timing
        cl.add(move, forKey: "dew.newPageSlide")
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = cl.presentation()?.opacity ?? 1
        fade.toValue = Float(0)
        fade.duration = Motion.duration(0.18)
        fade.timingFunction = timing
        cl.add(fade, forKey: "dew.newPageFade")
      }
      contentHost.isHidden = isHiddenForFreshPage
      contentHost.layer?.transform = targetTransform
      contentHost.layer?.opacity = 0
      layer?.opacity = 1
      setAccessibilityIdentifier("sidebar.mainDragStrip")
      setAccessibilityLabel(inSide ? "Top of Side" : "Top of Main")
      setAccessibilityElement(false)
      return
    }
    chip.cornerRadius = 10
    let hidden = isHiddenForFreshPage
    contentHost.isHidden = hidden
    chip.isHidden = hidden
    setAccessibilityIdentifier(inSide ? "sidebar.newSidePage" : "sidebar.newPage")
    setAccessibilityLabel(title)
    // Hidden (`EmptyView()`): no button to accessibility either.
    setAccessibilityElement(!hidden)
    guard !hidden else { return }
    chip.frame = pill
    chip.backgroundColor = iconColor.opacity(on ? 0.1 : 0).cgColor(in: appearance)
    let targetOpacity: Float = shown.classicSidebar && shown.dragging ? 0 : 1
    if transitioned, window != nil, AnimationPolicy.app.enabled, let cl = contentHost.layer {
      let timing = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
      let move = CABasicAnimation(keyPath: "transform")
      move.fromValue = NSValue(caTransform3D: CATransform3DMakeTranslation(0, 10, 0))
      move.toValue = NSValue(caTransform3D: CATransform3DIdentity)
      move.duration = Motion.duration(0.20)
      move.timingFunction = timing
      cl.add(move, forKey: "dew.newPageSlide")
      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = cl.presentation()?.opacity ?? 0
      fade.toValue = targetOpacity
      fade.duration = Motion.duration(0.18)
      fade.timingFunction = timing
      cl.add(fade, forKey: "dew.newPageFade")
    }
    contentHost.layer?.transform = CATransform3DIdentity
    contentHost.layer?.opacity = targetOpacity
    // Quiet until hovered (or lit); with Classic sidebar on, gone during a drag.
    layer?.opacity = 1
    chip.opacity = targetOpacity
    // The label's own alpha (its layer may not be made yet: "New Side Page" stayed at full ink).
    plus.opacity = on ? 1 : 0.8
    label.alphaValue = on ? 1 : 0.8
  }

  private func setHover(_ on: Bool) {
    let on = on && !app.sidebar.isDragging
    guard on != hovering else { return }
    hovering = on
    let fade = CATransition()
    fade.duration = AnimationPolicy.app.enabled ? Motion.duration(0.2) : 0
    fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    layer?.add(fade, forKey: "dew.hover")
    needsLayout = true
  }

  override func updateTrackingAreas() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("createPage.trackingAreas", launchTally) }
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// In the list's scroll its hover is read from where the pointer is (`ScrollHoverRows`): a scroll moves the row under or
  /// off a still pointer, and AppKit's entry and exit come late or not at all. The sticky copy out of the scroll keeps its
  /// own.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    ScrollHoverRows.attach(self) { [weak self] on in self?.setHover(on) }
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { ScrollHoverRows.pointerCrossed(self, entered: true) { setHover($0) } }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { ScrollHoverRows.pointerCrossed(self, entered: false) { setHover($0) } }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard !isHiddenForFreshPage, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    app.actions.newPage(inSide: inSide)
  }
}

/// Flipped pass-through host for `+ New Page` content so it can glide down/out and up/in independently of the row frame.
@MainActor
private final class CreatePageContentView: NSView {
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
