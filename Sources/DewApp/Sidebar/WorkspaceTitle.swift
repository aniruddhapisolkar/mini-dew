import AppKit
import DewCore

/// The workspace's title above its pages: its name at 15 pt semibold, kerned 0.1, primary at 90 %, its first letter on
/// the page favicons' edge, its icon 5 pt after; a 36 pt pill that fills with the frame's highlight while hovered (an
/// interactive spring; 60 % while held), and the workspace settings' ⋯ at its end while hovered (0.12 s ease). A click
/// opens the workspace's settings.
///
/// The settings open in a popover beside it (`WorkspaceSettings`).
///
/// Incognito: the hat and glasses lead the name.
///
/// The ⋯ says "Workspace settings" in a tooltip while its settings aren't open; it slides in from 6 pt as it fades.
///
/// To accessibility: the title a button ("Incognito" before the name in an incognito workspace) that opens the
/// settings, then the ⋯ ("Workspace settings", `workspaceTitle.more`). Its pinned extensions are in the top bar's title
/// pill (`ExtensionPillCluster`).
///
/// It names the workspace the column lists.
@MainActor
final class WorkspaceTitle: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  /// The pill's fill: a layer's background in Core Animation's continuous corner, as `WorkspaceRowTitle`'s fill.
  private let fill = StillLayer()
  private let title = Label(labelWithString: "")
  private let icon = StillLayer()
  /// Incognito's hat and glasses before the name (14 pt, primary at 80 %).
  private let hat = StillLayer()
  private var hatSize = CGSize.zero
  /// The icon as last drawn (`redraw`), from the top left of its box.
  private var iconFrame: CGRect?
  private let more = StillLayer()
  /// Holds the ⋯: its offset is the ⋯'s slide.
  private let moreSlide = StillLayer()
  /// The ⋯'s box, for its tooltip, its frame and accessibility; clicks go to the title.
  private let moreHost = TitleAXButton()
  /// The title's button to accessibility, round the hat, the name and the icon.
  private let titleButton = TitleAXButton()
  private var moreTip: ToolTip?
  private var hovering = false
  /// Held (`PillPressButtonStyle`): the pill at 60 % of the highlight.
  private var pressed = false
  /// Short hover-intent wait before sliding `⋯` in while the subtle pill highlight stays immediate.
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var hoverSettled: Bool { hoverIntent.isActive && hovering }
  private var tracking: NSTrackingArea?
  private var observation: StateObservation?
  private let settings: WorkspaceSettingsPresenter
  private var shownWorkspaceID: UUID?
  /// Closed by a click on this title (the popover's own outside click): that click doesn't open it again.
  private var closedAt: Date?
  /// The ⋯ shown at the last layout (its slide and fade run on a change).
  private var moreShown: Bool?
  /// The hover the pill's fill was last laid out for (its spring runs when it changes).
  private var fillHovering: Bool?

  init(app: AppState) {
    self.app = app
    settings = WorkspaceSettingsPresenter(app: app)
    super.init(frame: .zero)
    // A new Text size: the name, the hat and the icon drawn again at it.
    DewType.observe(self) { [weak self] in
      self?.shownTitle = nil
      self?.redraw()
    }
    ToolTipLane.mark(self)  // `WorkspaceTitleView`'s `.dewToolTipLane()`: its controls' tooltips keep clear of the whole row.
    hoverIntent.onChange = { [weak self] _ in self?.needsLayout = true }
    wantsLayer = true
    fill.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull()]
    fill.cornerCurve = .continuous
    layer?.addSublayer(fill)
    title.lineBreakMode = .byTruncatingTail
    title.maximumNumberOfLines = 1
    // Read as the title's button, not as its own text.
    title.setAccessibilityElement(false)
    addSubview(title)
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    hat.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull()]
    layer?.addSublayer(hat)
    more.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    more.opacity = 0
    moreSlide.actions = ["bounds": NSNull(), "position": NSNull()]
    moreSlide.addSublayer(more)
    layer?.addSublayer(moreSlide)
    titleButton.setAccessibilityIdentifier("workspaceTitle.settings")
    titleButton.press = { [weak self] in self?.toggleSettings() }
    titleButton.showMenu = { [weak self] in self.map { AccessibilityFixes.showContextMenu(of: $0, at: $0.titleButton) } ?? false }
    addSubview(titleButton)
    moreHost.setAccessibilityLabel("Workspace settings")
    moreHost.press = { [weak self] in self?.toggleSettings() }
    moreHost.isHidden = true
    addSubview(moreHost)
    ViewAnchors.tag(moreHost, "workspaceTitle.more")
    // Both toggle the settings: a click on either that cancels a new workspace goes through (`NewWorkspaceClickCancel`).
    NewWorkspaceClickCancel.markToggle(titleButton)
    NewWorkspaceClickCancel.markToggle(moreHost)
    // Beside it, not below it over Tidy and Clear.
    moreTip = ToolTip(on: moreHost, app: app, side: .trailing) { [weak self] in
      guard let self, !self.shown.editing, !self.moreHost.isHidden else { return [] }
      return [DewToolTip("Workspace settings")]
    }
    ViewAnchors.tag(self, "workspaceTitle.settings")
    ViewAnchors.tag(self, "sidebar.workspaceTitle")
    settings.onClosedByClick = { [weak self] in self?.closedAt = Date() }
    shown = readShown()
    syncWorkspace()
    observation = StateObservation(value: { [weak self] in self?.readShown() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      let old = self.shown
      self.shown = self.readShown()
      self.syncWorkspace()
      if self.shown.icon != old.icon || self.shown.glyph != old.glyph || self.shown.loadedIcon !== old.loadedIcon || self.shown.isPrivate != old.isPrivate
        || self.shown.incognitoIcon != old.incognitoIcon { self.redraw() }
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }

  /// The column's workspace: the current one (`Sidebar.columnWorkspace`).
  private var shownWorkspace: Workspace? { Sidebar.columnWorkspace(app) }

  /// What the title shows, read in its observation and kept: `layout()` reads only this.
  private struct Shown: Equatable {
    var workspace: UUID?
    var title = ""
    var isPrivate = false
    var icon: WorkspaceIcon?
    /// Dew's own workspaces' tile glyph, drawn in the icon's place (`SpecialWorkspaceGlyph`).
    var glyph: SpecialWorkspaceGlyph?
    /// The icon is the incognito hat (not drawn a second time).
    var incognitoIcon = false
    /// Its image once loaded (`WorkspaceIconImage.loadedImage`): drawn again then, and handed to the drawing.
    var loadedIcon: NSImage?
    var editing = false
    /// The Agents workspace: its settings are Dew's (`editWorkspace` refuses them), so neither the ⋯ nor a click opens them.
    var isAgents = false
    /// What's edited: the icon picker grows the popover (`fittingSize`), which follows only when the presenter is asked
    /// again (the 🚀 cell sat below a popover still the settings' size, and a click there closed it).
    var editingAttribute: WorkspaceLiveState.EditingAttribute?
    var frameHighlight = NSColor.clear
    var dragging = false
    /// The sidebar on screen (`\.sidebarShown`): the settings open only then.
    var sidebarShown = true
  }

  private var shown = Shown()

  private func readShown() -> Shown {
    var shown = Shown()
    shown.frameHighlight = app.palette.frameHighlight
    shown.dragging = app.sidebar.isDragging
    shown.sidebarShown = app.layout.sidebarVisible
    guard let ws = shownWorkspace else { return shown }
    shown.workspace = ws.id
    shown.title = ws.displayTitle
    shown.isPrivate = ws.isPrivate
    shown.icon = ws.workspaceIcon
    shown.glyph = SpecialWorkspaceGlyph.glyph(for: ws)
    shown.incognitoIcon = Workspace.isIncognitoIcon(ws.icon)
    shown.loadedIcon = WorkspaceIconImage.loadedImage(ws.workspaceIcon)
    shown.editing = ws.liveState.editingAttribute != nil
    shown.editingAttribute = ws.liveState.editingAttribute
    shown.isAgents = ws.isAgents
    return shown
  }

  /// Outside layout, after each change: the column shows another workspace (the popover closes, the one it was open for
  /// no longer edited), and the settings popover opens or closes with the attribute.
  private func syncWorkspace() {
    if shownWorkspaceID != shown.workspace {
      // A click that closed the old one's settings doesn't swallow the next workspace's, unless that click canceled it
      // (`closedByClickOutside`, the old one gone): its release on this title or ⋯ would open the previous workspace's
      // settings.
      if let old = shownWorkspaceID {
        if let old = app.library.workspace(withID: old) {
          old.liveState.editingAttribute = nil
          closedAt = nil
        }
      } else {
        closedAt = nil
      }
      shownWorkspaceID = shown.workspace
      redraw()
    }
    titleButton.setAccessibilityLabel((shown.isPrivate ? "Incognito, " : "") + shown.title)
    settings.update(anchor: self, workspace: shownWorkspace, sidebarShown: shown.sidebarShown)
  }

  /// Taken out of the window by the sidebar (the workspace row turned on or off): its settings close without canceling
  /// a new workspace (`WorkspaceSettingsPresenter.anchorWillLeave`).
  func settingsAnchorWillLeave() { settings.anchorWillLeave() }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    redraw()
    // The popover shows only beside a title in a window.
    if window != nil {
      settings.update(anchor: self, workspace: shownWorkspace, sidebarShown: shown.sidebarShown)
    } else {
      hovering = false
      hoverIntent.reset()
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    redraw()
    needsLayout = true
  }

  /// The hat and the icon drawn for the workspace, its appearance and the screen's scale (not in each layout).
  private func redraw() {
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    hat.isHidden = !shown.isPrivate
    hatSize = .zero
    if shown.isPrivate, let drawn = SymbolImages.image(DewSymbol.incognito.rawValue, imageHeight: RowSize.symbol(14), color: NSColor.labelColor.opacity(0.8),
                                                        appearance: appearance, scale: scale) {
      drawn.apply(to: hat)
      hatSize = drawn.size
    }
    // Omit the icon when it would repeat the incognito hat.
    let box = RowSize.workspaceTitleIcon
    let drawn = shown.icon.flatMap { icon in
      !(shown.isPrivate && shown.incognitoIcon)
        ? WorkspaceIconImage.draw(icon, glyph: shown.glyph, loaded: shown.loadedIcon, color: nil, fontSize: RowSize.workspaceTitleSymbol,
                                  weight: .regular, box: box, imageCornerRadius: 4, maxGlyphWidth: RowSize.workspaceTitleGlyphWidth,
                                  appearance: appearance, scale: scale) : nil
    }
    icon.isHidden = drawn == nil
    icon.contents = drawn?.image
    icon.contentsScale = scale
    iconFrame = drawn?.frame
    needsLayout = true
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("workspaceTitle.layout", launchTally) }
    super.layout()
    let shown = self.shown
    guard shown.workspace != nil else { return }
    let appearance = effectiveAppearance
    let editing = shown.editing
    fill.frame = bounds
    fill.cornerRadius = min(Metrics.tabRowCornerRadius, bounds.height / 2)
    let color: NSColor = pressed ? shown.frameHighlight.opacity(0.6)
      : editing || hovering && !shown.dragging ? shown.frameHighlight : .clear
    // `.animationWrapper(.interactiveSpring(), value: hovering)` over the pill's fill: a change in the layout the
    // pointer came or went in springs (whatever else changed with it); a press, the settings opening alone or a theme
    // change is at once.
    let hoverChanged = fillHovering != nil && fillHovering != hovering
    fillHovering = hovering
    LayerMotion.replace(fill, "backgroundColor", to: color.cgColor(in: appearance), animation: hoverChanged ? AnimationPolicy.app(.interactiveSpring()) : nil)
    // Incognito: the hat and glasses first, 5 pt before the name.
    var hatWidth: CGFloat = 0
    if shown.isPrivate, hatSize != .zero {
      hat.frame = Pixel.origin(CGRect(x: Metrics.tabContentInset - 1, y: (bounds.height - hatSize.height) / 2, width: hatSize.width,
                                      height: hatSize.height), scale: window?.backingScaleFactor ?? 2)
      hatWidth = hatSize.width + 5
    }
    setTitle(shown.title)
    let box = RowSize.workspaceTitleIcon
    let iconWidth: CGFloat = iconFrame == nil ? 0 : box
    hoverIntent.setHovering(hovering && !shown.dragging && window != nil && !isHiddenOrHasHiddenAncestor)
    let showsMore = (hoverSettled || editing) && !shown.isAgents
    let moreWidth: CGFloat = showsMore ? RowSize.iconSlot : 0
    let leading = Metrics.tabContentInset - 1 + hatWidth
    let textSize = title.intrinsicContentSize
    let available = bounds.width - leading - Metrics.tabPadding - moreWidth - (iconWidth > 0 ? 5 + iconWidth : 0)
    let textWidth = min(ceil(textSize.width), max(0, available))
    // The label draws its text 2 pt in from its frame (`Label`): framed 2 pt early, the name starts at `leading` (pixel
    // sweep: it was 2 px right).
    title.frame = CGRect(x: leading - 2, y: (bounds.height - textSize.height) / 2, width: textWidth, height: ceil(textSize.height))
    if let iconFrame {
      // 5 pt after the name's own end (the label's frame is 1 pt past where its words end: measured), its
      // origin on whole pixels (it was a pixel high).
      let scale = window?.backingScaleFactor ?? 2
      let origin = CGPoint(x: title.frame.maxX + 2 - 1 + 5, y: Pixel.round((bounds.height - box) / 2, scale: scale))
      icon.frame = Pixel.origin(iconFrame.offsetBy(dx: origin.x, dy: origin.y), scale: scale)
    }
    // The title's button: the hat, the name and the icon, up to the ⋯.
    titleButton.frame = CGRect(x: 0, y: 0, width: max(0, bounds.width - Metrics.tabPadding - moreWidth), height: bounds.height)
    // ⋯ turned upright, in the page rows' icon slot at the end; it slides in from 6 pt as it fades in (0.12 s ease).
    if let image = SymbolImages.image("ellipsis", pointSize: RowSize.symbol(13), weight: .regular, color: .secondaryLabelColor, appearance: appearance,
                                     scale: window?.backingScaleFactor ?? 2) {
      image.apply(to: more)
      more.bounds = CGRect(origin: .zero, size: image.size)
      more.position = CGPoint(x: bounds.width - Metrics.tabPadding - RowSize.iconSlot / 2, y: bounds.midY)
      more.setAffineTransform(CGAffineTransform(rotationAngle: .pi / 2))
    }
    let motion = moreShown == nil ? nil : AnimationPolicy.app(.easeInOut(duration: 0.12))
    // Bounds and position, not `frame`: set while the slide's 6 pt translation is on, `frame` moves the layer's position
    // to make up for it, and the ⋯ ended 6 pt left once the slide came back to 0 (measured on a hovered title).
    moreSlide.bounds = CGRect(origin: .zero, size: bounds.size)
    moreSlide.position = CGPoint(x: bounds.midX, y: bounds.midY)
    // `.transition(.opacity.combined(with: .offset(x: 6)))`: in from 6 pt to the right, out to there.
    LayerMotion.set(moreSlide, "transform.translation.x", to: showsMore ? 0 : 6, animation: motion)
    moreShown = showsMore
    LayerMotion.set(more, "opacity", to: showsMore ? 1 : 0, animation: motion)
    moreHost.isHidden = !showsMore
    moreHost.frame = CGRect(x: bounds.width - Metrics.tabPadding - RowSize.iconSlot, y: 0, width: RowSize.iconSlot, height: bounds.height)
  }

  /// The name, its face and color, set only when one of them changed.
  private func setTitle(_ text: String) {
    guard text != shownTitle else { return }
    shownTitle = text
    title.attributedStringValue = NSAttributedString(string: text, attributes: [
      .font: DewType.font(15, weight: .semibold),
      .kern: 0.1,
      .foregroundColor: NSColor.labelColor.opacity(0.9),
    ])
  }

  private var shownTitle: String?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) {
    hovering = true
    hoverIntent.setHovering(true)
    needsLayout = true
  }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) {
    hovering = false
    hoverIntent.setHovering(false)
    needsLayout = true
  }
  override func viewDidHide() {
    super.viewDidHide()
    hovering = false
    hoverIntent.reset()
  }

  // Held: the pill at 60 % while the pointer is down on it (`PillPressButtonStyle`).
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { setPressed(true) }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) { setPressed(bounds.contains(convert(event.locationInWindow, from: nil))) }

  private func setPressed(_ on: Bool) {
    guard on != pressed else { return }
    pressed = on
    needsLayout = true
  }

  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    setPressed(false)
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    toggleSettings()
  }

  /// `toggleSettings`: a click that just closed the popover (outside it, on this title) doesn't open it again.
  private func toggleSettings() {
    guard let ws = shownWorkspace, !ws.isAgents else { return }
    if let closedAt, Date().timeIntervalSince(closedAt) < 0.3 { self.closedAt = nil; return }
    ws.liveState.editingAttribute = ws.liveState.editingAttribute == nil ? .settings : nil
  }

  // Pointer action: workspace-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    guard let ws = shownWorkspace else { return nil }
    return Menus.menu(WorkspaceMenu.items(for: ws, app: app))
  }

  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(bounds, cursor: .pointingHand)
  }
}

/// A button to accessibility over part of the title (its name, its ⋯): clicks go through to the title under it.
@MainActor
final class TitleAXButton: NSView {
  var press: (() -> Void)?
  /// VoiceOver's "show menu" (the title's `.contextMenu`): nil, none.
  var showMenu: (() -> Bool)?
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { true }
  /// Enabled to an assistive app (`NSView`'s own answer reads as dimmed); it's never disabled.
  override func isAccessibilityEnabled() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .button }
  override func accessibilityPerformPress() -> Bool {
    press?()
    return press != nil
  }
  override func accessibilityPerformShowMenu() -> Bool { showMenu?() ?? false }
  override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
    selector == #selector(accessibilityPerformShowMenu) ? showMenu != nil : super.isAccessibilitySelectorAllowed(selector)
  }
}
