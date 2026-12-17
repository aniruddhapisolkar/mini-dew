import AppKit
import DewCore

/// The workspace's title with the workspace row on (`WorkspaceRowTitle`, its bubble `WorkspaceTitleBubble`), laid out
/// as a page row: the workspace's icon where a page's favicon is, then its name and a ⋯ (the pinned extensions are in
/// the top bar's title pill).
/// - The **icon and name** (and the room after them) are the workspaces button: hovering swaps the workspace icon in
///   place with a downward chevron without opening the row (nothing moves sideways); a click opens and pins the row and
///   the chevron goes back to the icon (a click again closes it). The row's drop falls from the icon's circle. A dot on
///   the icon when another workspace has something unread.
/// - The **⋯**, shown while the title is hovered, opens the workspace's settings popover
///   (`WorkspaceSettingsPresenter`).
///
/// It reports its places to `WorkspaceRowController` (`titleLaidOut`) in the column's coordinates (the swipe view's),
/// and its bubble is the controller's `glyphAnchor`.
@MainActor
final class WorkspaceRowTitle: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  /// The name's paragraph style: shown as `TailCut` cut it, never cut again by AppKit.
  static let clipping: NSParagraphStyle = {
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byClipping
    return style
  }()
  /// The title's fill: a layer's own background in Core Animation's continuous corner, for
  /// `RoundedRectangle(style: .continuous).fill` (a test harness: 0 px off the reference at six sizes;
  /// a drawn path, `Shapes.continuous`, was 33-54 levels off at every corner).
  private let fill = StillLayer()
  /// The ⋯ lit in the accent while the tour's Workspaces card names it.
  private let tourLit = CAShapeLayer()
  private let name = Label(labelWithString: "")
  private let icon = StillLayer()
  /// The downward chevron in the icon's place while the closed title is hovered (`showsChevron`).
  private let chevron = StillLayer()
  /// The chevron's picture's key, and how far down its picture its ink's middle sits (points).
  private var drawnChevron: (appearance: NSAppearance.Name, scale: CGFloat, inkMid: CGFloat)?
  private var shownChevron: Bool?
  /// The E2E frames of the icon's slot, the chevron (only while it shows) and the name (`workspaceRow.icon`,
  /// `workspaceRow.chevron`, `workspaceRow.titleText`): drawn nothing, never hit.
  private let iconMark = Mark()
  private let chevronMark = Mark()
  private let nameMark = Mark()
  private let hat = StillLayer()
  private let dot = StillLayer()
  private let bubble = Bubble()
  private let more = MoreButton()
  /// The workspaces button's frame for the E2E suites (`workspaceRow.toggle`): drawn nothing, never hit.
  private let switcherMark = Mark()
  private var hovering = false
  /// Short hover-intent wait before swapping the workspace icon to the chevron and sliding `⋯` in.
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var hoverSettled: Bool { hoverIntent.isActive && hovering }
  private var tracking: NSTrackingArea?
  private var observation: StateObservation?
  /// Whether Tips can point at the title for the row (the row isn't open over it).
  private var hintObservation: StateObservation?
  private let settings: WorkspaceSettingsPresenter
  private var shownWorkspaceID: UUID?
  /// A click on the ⋯ while the popover is open closes it (the popover's own outside-click close comes first).
  private var closedAt: Date?
  private var shownSettings: Bool?
  /// Each show or hide of the ⋯: a fade-out's end hides it only if nothing showed it since.
  private var moreFadeGeneration = 0
  private var shownFill: Bool?
  private var shownPressed: Bool?
  private var mouseDownInSwitcher = false
  private var mouseDownInMore = false
  /// The workspaces button: the icon, the name and the room after them (the title less the ⋯).
  private var switcherFrame: CGRect = .zero
  /// The ⋯ column's frame as last laid out (used for fast clicks during the hover-intent dwell).
  private var lastMoreFrame: CGRect = .zero

  private var row: WorkspaceRowController { app.workspaceRow }

  /// The circle the icon lifts on, centered on the name's middle line.
  static let bubble: CGFloat = 30
  /// From the icon's column (a page row's favicon column) to the name: a page row's 5 pt, so the name starts where the
  /// pages' names do.
  static let nameGap: CGFloat = 5
  static var moreWidth: CGFloat { RowSize.iconSlot }
  static var nameFont: NSFont { DewType.font(15, weight: .semibold) }
  /// The incognito hat's picture's key, and how far down it its ink's middle sits (points).
  private var drawnHat: (appearance: NSAppearance.Name, scale: CGFloat, inkMid: CGFloat)?

  /// A name label's middle line in its superview (flipped): the middle of its capitals, half the cap height above its
  /// baseline (design rule S6: a name most often starts with a capital, so the row's icon, hat and chevron stay on its
  /// capitals whatever the name).
  static func middleLine(of label: NSTextField) -> CGFloat {
    label.frame.minY + label.firstBaselineOffsetFromTop - nameFont.capHeight / 2
  }

  /// The top of an icon's box (flipped) that puts the middle of `drawn`'s ink (`inkMid` down its frame) on `line`.
  static func iconBoxTop(_ drawn: WorkspaceIconImage.Drawn, inkMid: CGFloat, on line: CGFloat) -> CGFloat {
    line - drawn.frame.minY - inkMid
  }

  /// How far down a symbol's picture the middle of its ink sits (points).
  static func inkMiddle(_ symbol: SymbolImages.Rendered) -> CGFloat {
    inkMiddle(symbol.image, height: symbol.size.height)
  }

  /// How far down a drawn icon's frame the middle of its ink sits (points): an SF Symbol's own (where `apply(to:)`
  /// puts it, `symbolOrigin`), else its picture's.
  static func inkMiddle(_ drawn: WorkspaceIconImage.Drawn) -> CGFloat {
    if let symbol = drawn.symbol { return drawn.symbolOrigin.y + inkMiddle(symbol) }
    return inkMiddle(drawn.image, height: drawn.frame.height)
  }

  /// How far down `image` (`height` points tall) the middle of its ink sits, in points; the box's middle when it draws none.
  static func inkMiddle(_ image: CGImage, height: CGFloat) -> CGFloat {
    let w = image.width, h = image.height
    guard w > 0, h > 0, height > 0 else { return height / 2 }
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drew else { return height / 2 }
    // The context's rows run from the top of the picture.
    var top = h, bottom = -1
    for row in 0..<h {
      for x in 0..<w where pixels[row * w * 4 + x * 4 + 3] > 32 {
        top = min(top, row); bottom = max(bottom, row)
        break
      }
    }
    guard bottom >= top else { return height / 2 }
    return CGFloat(top + bottom + 1) / 2 * height / CGFloat(h)
  }

  init(app: AppState) {
    self.app = app
    settings = WorkspaceSettingsPresenter(app: app)
    super.init(frame: .zero)
    // A new Text size: the name, the hat, the icon and the chevron drawn again at it.
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      self.drawnHat = nil
      self.drawnIcon = nil
      self.drawnChevron = nil
      self.shownName = nil
      self.needsLayout = true
    }
    ToolTipLane.mark(self)  // `WorkspaceRowTitle`'s `.dewToolTipLane()`: its controls' tooltips keep clear of the whole row.
    hoverIntent.onChange = { [weak self] _ in self?.needsLayout = true }
    wantsLayer = true
    fill.actions = ["bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull()]
    fill.cornerCurve = .continuous
    layer?.addSublayer(fill)
    tourLit.actions = ["path": NSNull(), "hidden": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull()]
    tourLit.lineWidth = 1
    tourLit.isHidden = true
    layer?.addSublayer(tourLit)
    addSubview(bubble)
    for l in [icon, chevron, hat, dot] {
      l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull(), "backgroundColor": NSNull()]
      layer?.addSublayer(l)
    }
    icon.zPosition = 5
    chevron.zPosition = 5
    chevron.opacity = 0
    hat.zPosition = 5
    dot.zPosition = 6
    dot.cornerRadius = 2.5
    name.lineBreakMode = .byTruncatingTail
    name.maximumNumberOfLines = 1
    name.isSelectable = false
    addSubview(name)
    more.app = app
    more.action = { [weak self] in self?.moreClicked() }
    // It toggles the settings: a click on it that cancels a new workspace goes through (`NewWorkspaceClickCancel`).
    NewWorkspaceClickCancel.markToggle(more)
    more.wantsLayer = true
    more.layer?.opacity = 0
    addSubview(more)
    addSubview(switcherMark)
    ViewAnchors.tag(switcherMark, "workspaceRow.toggle")
    for (mark, id) in [(iconMark, "workspaceRow.icon"), (chevronMark, "workspaceRow.chevron"), (nameMark, "workspaceRow.titleText")] {
      addSubview(mark)
      ViewAnchors.tag(mark, id)
    }
    chevronMark.isHidden = true
    row.glyphAnchor = bubble
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityIdentifier("workspaceRow.toggle")
    ViewAnchors.tag(self, "sidebar.workspaceTitle")
    // Closed by AppKit (a click outside) while still editing: `closedAt` is set before that close cancels a new
    // workspace, so a click on the ⋯ that closed it doesn't open the settings again.
    settings.onClosedByClick = { [weak self] in self?.closedAt = Date() }
    shown = readShown()
    observation = StateObservation(value: { [weak self] in self?.readShown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = self.readShown()
      self.sync()
      self.needsLayout = true
    })
    sync()
    // Tips point at the workspaces from the title while the row isn't open (`.hintAnchor(.workspaceRow, when:
    // !app.workspaceRow.isInteractive)`).
    hintObservation = StateObservation(value: { [weak self] in self?.app.workspaceRow.isInteractive ?? false }, changed: { [weak self] _ in
      guard let self else { return }
      HintAnchors.tag(self, .workspaceRow, when: !self.app.workspaceRow.isInteractive)
    })
    HintAnchors.tag(self, .workspaceRow, when: !app.workspaceRow.isInteractive)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// `rect` (this view's, top-down) moved so its top-left corner is on the window's pixels: a half-pixel goes right and
  /// down the screen (measured 19 Nov: the 21 × 17 house centered in the 16 pt box sat at −0.5 pt, half a pixel
  /// above the reference at 1x). In the window's backing pixels, as the row's tiles do it
  /// (`WorkspaceRowTileBase.onWindowPixels`).
  private func onWindowPixels(_ rect: CGRect) -> CGRect {
    guard let window else { return rect }
    let p = window.convertPointToBacking(convert(rect.origin, to: nil))
    let snapped = convert(window.convertPointFromBacking(CGPoint(x: (p.x + 0.5).rounded(.down), y: (p.y - 0.5).rounded(.up))), from: nil)
    return CGRect(origin: snapped, size: rect.size)
  }

  /// Puts `layer` at `rect` by its bounds and position, not its frame: its transform (the chevron swap's 80 %) stays
  /// about its center.
  private static func place(_ layer: CALayer, _ rect: CGRect) {
    layer.bounds = CGRect(origin: .zero, size: rect.size)
    layer.position = CGPoint(x: rect.midX, y: rect.midY)
  }

  /// The icon's place before its snap, so a move of the title snaps it again without a layout.
  private var iconUnsnapped: CGRect?

  /// The title moved (not resized): its icon back onto the window's pixels.
  private func resnapIcon() {
    guard let iconUnsnapped else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    Self.place(icon, onWindowPixels(iconUnsnapped))
    CATransaction.commit()
  }

  /// What the title shows (WorkspaceRowTitle's inputs), read in its observation and kept: `layout()` reads only this.
  private struct Shown: Equatable {
    var workspace: UUID?
    var title = ""
    var isPrivate = false
    var incognitoIcon = false
    var icon: WorkspaceIcon?
    /// Dew's own workspaces' tile glyph, drawn in the icon's place (`SpecialWorkspaceGlyph`).
    var glyph: SpecialWorkspaceGlyph?
    /// The icon's picture once it has loaded.
    var loaded: NSImage?
    var editing: WorkspaceLiveState.EditingAttribute?
    /// The Agents workspace: Dew's own, its name, icon and profile not the person's to change (`editWorkspace` refuses
    /// them), so its settings never show.
    var isAgents = false
    /// Another visible workspace has something unread (its tile's dot is hidden in the closed row).
    var othersUnread = false
    var bubbleRaised = false
    var pinned = false
    var rowVisible = false
    var dragging = false
    var frameHighlight = NSColor.clear
    var background = NSColor.clear
    var accent = NSColor.clear
    /// On a glass frame, how much of the background fills the bubble's glass, light and dark; nil on a solid frame.
    var glassOpacityLight: Double?
    var glassOpacityDark: Double?
    var sidebarShown = true
    /// The tour's Workspaces card names the ⋯: it shows without the pointer, lit (`HintSystem.tourShowsWorkspaceMenu`).
    var tourPointsAtSettings = false
    /// Visual hover-chevron → click-press cue on the closed title during the Workspaces walkthrough step.
    var tourTitleCue: HintSystem.WorkspaceTitleCue?
  }

  private var shown = Shown()

  private func readShown() -> Shown {
    var shown = Shown()
    let palette = app.palette
    shown.bubbleRaised = row.bubbleRaised
    shown.pinned = row.isPinned
    shown.rowVisible = row.isVisible
    shown.dragging = app.sidebar.isDragging
    shown.frameHighlight = palette.frameHighlight
    shown.background = palette.background
    shown.accent = palette.accent
    if palette.glassFrame {
      shown.glassOpacityLight = palette.frameGlassFillOpacity(dark: false)
      shown.glassOpacityDark = palette.frameGlassFillOpacity(dark: true)
    }
    shown.sidebarShown = app.layout.sidebarVisible
    shown.tourPointsAtSettings = app.hints?.tourShowsWorkspaceMenu(inWindow: app.window?.windowNumber) == true
    shown.tourTitleCue = app.hints?.tourWorkspaceTitleCue(inWindow: app.window?.windowNumber)
    guard let ws = app.currentWorkspace else { return shown }
    shown.workspace = ws.id
    shown.title = ws.displayTitle
    shown.isPrivate = ws.isPrivate
    shown.incognitoIcon = Workspace.isIncognitoIcon(ws.icon)
    shown.icon = ws.workspaceIcon
    shown.glyph = SpecialWorkspaceGlyph.glyph(for: ws)
    shown.loaded = WorkspaceIconImage.loadedImage(ws.workspaceIcon)
    shown.editing = ws.liveState.editingAttribute
    shown.isAgents = ws.isAgents
    shown.othersUnread = app.library.visibleWorkspaces.contains { $0 !== ws && $0.showBadge }
    return shown
  }

  private var editing: WorkspaceLiveState.EditingAttribute? { shown.editing }
  /// The ⋯ shows once hover settles or while its settings are open, and while the tour's card names it; never on
  /// Agents.
  private var settingsShown: Bool { (hoverSettled || editing != nil || shown.tourPointsAtSettings) && !shown.isAgents }

  /// Outside layout, after each change (`.onChange(of: workspace.id)` and the popover's binding): another workspace in the
  /// column ends the old one's editing; the settings popover opens or closes with the
  /// attribute; the button's accessibility follows.
  private func sync() {
    guard let id = shown.workspace, let ws = app.currentWorkspace, ws.id == id else { return }
    if shownWorkspaceID != id {
      // Another workspace shown here: its settings' close isn't this one's, unless the click that closed them canceled
      // the workspace (`closedByClickOutside`, the old one gone): its release on the ⋯ would open the previous
      // workspace's settings.
      if let old = shownWorkspaceID {
        if let old = app.library.workspace(withID: old) {
          old.liveState.editingAttribute = nil
          closedAt = nil
        }
      } else {
        closedAt = nil
      }
      shownWorkspaceID = id
    }
    // The settings' own flag: another sidebar popover's hold (a folder's icon picker) isn't these settings.
    let wasOpen = app.layout.showingSidebarSettingsPopover
    settings.update(anchor: self, workspace: ws, sidebarShown: shown.sidebarShown)
    if wasOpen, !app.layout.showingSidebarSettingsPopover { closedAt = Date() }
    if row.glyphAnchor !== bubble { row.glyphAnchor = bubble }
    let label = shown.rowVisible ? "Hide workspaces" : "\(shown.title), show workspaces"
    if accessibilityLabel() != label { setAccessibilityLabel(label) }
    let help = shown.othersUnread ? "Another workspace has something new." : ""
    if accessibilityHelp() != help { setAccessibilityHelp(help) }
  }

  /// The icon as last drawn and what from (drawn again only when one of them changed).
  /// The drawn icon, and how far down its frame its ink's middle sits (points).
  private var drawnIcon: (key: IconKey, drawn: WorkspaceIconImage.Drawn, inkMid: CGFloat)?
  private struct IconKey: Equatable {
    var icon: WorkspaceIcon
    var glyph: SpecialWorkspaceGlyph?
    var loaded: NSImage?
    var appearance: NSAppearance.Name
    var scale: CGFloat
  }
  /// The name's words and look as last set.
  private var shownName: String?

  override func layout() {
    super.layout()
    let shown = self.shown
    guard shown.workspace != nil else { return }
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let dark = ColorMath.isDark(appearance)
    let motion = AnimationPolicy.app(.easeInOut(duration: 0.12))
    // The title's fill (`isHighlighted`): the frame's highlight while hovered (not during a drag), during the Workspaces
    // tour hover/click cue, or while its settings are open — one fill for the whole title.
    let activeCue = !shown.rowVisible && !shown.dragging && editing == nil ? shown.tourTitleCue : nil
    let tourHovered = activeCue == .hoverChevron || activeCue == .clickPress
    let tourPressed = activeCue == .clickPress
    let filled = editing != nil || (hovering || tourHovered) && !shown.dragging
    Self.place(fill, bounds)
    fill.cornerRadius = min(Metrics.tabRowCornerRadius, bounds.height / 2)
    let fillColor = (filled ? shown.frameHighlight : .clear).cgColor(in: appearance)
    if shownFill == nil || shownFill == filled { LayerMotion.replace(fill, "backgroundColor", to: fillColor, animation: nil) }
    else { LayerMotion.replace(fill, "backgroundColor", to: fillColor, animation: motion) }
    shownFill = filled
    let pressMotion = AnimationPolicy.app(.easeOut(duration: 0.08))
    let pressedChanged = shownPressed != nil && shownPressed != tourPressed
    shownPressed = tourPressed
    let pressTransform = NSValue(caTransform3D: tourPressed ? CATransform3DMakeScale(0.985, 0.96, 1) : CATransform3DIdentity)
    LayerMotion.replace(fill, "transform", to: pressTransform, animation: pressedChanged ? pressMotion : nil)
    // The ⋯ (a page row's action: its whole box the button).
    hoverIntent.setHovering(hovering && !shown.dragging && window != nil && !isHiddenOrHasHiddenAncestor)
    let showsMore = settingsShown
    let moreFrame = CGRect(x: bounds.width - Metrics.tabPadding - Self.moreWidth, y: 0, width: Self.moreWidth, height: bounds.height)
    // `.padding(.vertical, RowSize.pillPadding)` round the button: its chip and its clicks inside that.
    more.frame = moreFrame.insetBy(dx: 0, dy: RowSize.pillPadding)
    lastMoreFrame = more.frame
    more.editing = editing != nil
    // Lit in the accent while the tour's card names it: a 22 % fill with a 1 pt accent line, `RowSize.pillPadding` in from
    // the title's top and bottom.
    tourLit.isHidden = !shown.tourPointsAtSettings
    if shown.tourPointsAtSettings {
      let lit = moreFrame.insetBy(dx: 0, dy: RowSize.pillPadding)
      tourLit.frame = bounds
      tourLit.path = Shapes.continuousAsSwiftUI(lit.insetBy(dx: 0.5, dy: 0.5), radius: Metrics.tabActionCornerRadius - 0.5)
      tourLit.fillColor = shown.accent.opacity(0.22).cgColor(in: appearance)
      tourLit.strokeColor = shown.accent.cgColor(in: appearance)
    }
    if shownSettings != showsMore {
      let animated = shownSettings != nil
      shownSettings = showsMore
      // `.transition(.opacity.combined(with: .offset(x: 6)))`: the ⋯ (and its `workspaceRow.settings` frame) goes once
      // it has faded out; shown again, it's there at once.
      moreFadeGeneration += 1
      let generation = moreFadeGeneration
      if showsMore { more.isHidden = false }
      CATransaction.begin()
      if !showsMore {
        CATransaction.setCompletionBlock { [weak self] in
          MainActor.assumeIsolated {
            guard let self, self.moreFadeGeneration == generation, self.shownSettings == false else { return }
            self.more.isHidden = true
          }
        }
      }
      LayerMotion.set(more.layer!, "opacity", to: showsMore ? 1 : 0, animation: animated ? motion : nil)
      LayerMotion.replace(more.layer!, "transform", to: NSValue(caTransform3D: showsMore ? CATransform3DIdentity : CATransform3DMakeTranslation(6, 0, 0)),
                              animation: animated ? motion : nil)
      CATransaction.commit()
      more.isEnabledButton = showsMore
    }
    // The workspaces button: the title less the ⋯ when it shows.
    let trailing = showsMore ? moreFrame.minX : bounds.width - Metrics.tabPadding
    let switcher = CGRect(x: Metrics.tabPadding, y: 0, width: max(0, trailing - Metrics.tabPadding), height: bounds.height)
    if switcher != switcherFrame {
      switcherFrame = switcher
      noteFocusRingMaskChanged()
    }
    switcherMark.frame = switcherFrame
    let column = CGRect(x: Metrics.tabPadding, y: 0, width: RowSize.iconSlot, height: bounds.height)
    // Incognito with an icon of its own: the hat and glasses after the icon (14 pt, primary at 80 %), 3 pt closer to the name.
    var x = column.maxX + Self.nameGap
    hat.isHidden = !(shown.isPrivate && !shown.incognitoIcon)
    // `DewImage.symbol(.incognito).font(.system(size: 14))`: the custom symbol at its 14 pt symbol size, sized by its
    // font, not squeezed into 14 pt of height (squeezed, it drew too small and the name too far left).
    var hatPlace: (rect: CGRect, inkMid: CGFloat)?
    if !hat.isHidden, let image = SymbolImages.image(DewSymbol.incognito.rawValue, pointSize: RowSize.symbol(14),
                                                    color: NSColor.labelColor.opacity(0.8), appearance: appearance, scale: scale) {
      image.apply(to: hat)
      if drawnHat?.appearance != appearance.name || drawnHat?.scale != scale {
        drawnHat = (appearance.name, scale, Self.inkMiddle(image))
      }
      hatPlace = (CGRect(x: x, y: 0, width: image.size.width, height: image.size.height), drawnHat?.inkMid ?? image.size.height / 2)
      x += image.size.width - 3 + Self.nameGap
    }
    // The name: 15 pt semibold, kerned 0.1, primary at 90 %.
    // Its room: the button's room less another 5 pt gap after the name (without it the name comes out 6 pt wider than
    // designed).
    let room = max(0, switcherFrame.maxX - x - Self.nameGap)
    // Cut by `TailCut`, shown as it is: AppKit's own tail cut keeps more of the words.
    let words = TailCut.cut(shown.title, attributes: [
      .font: Self.nameFont,
      .kern: 0.1,
      .foregroundColor: NSColor.labelColor.opacity(0.9),
      .paragraphStyle: Self.clipping,
    ], width: room)
    if shownName != words.string {
      shownName = words.string
      name.attributedStringValue = words
      // Read whole, however it's cut.
      name.setAccessibilityValue(shown.title)
    }
    let size = name.intrinsicContentSize
    // The name's room, left-aligned (a label draws its words 2 pt in from its frame).
    name.frame = CGRect(x: x - 2, y: (bounds.height - ceil(size.height)) / 2, width: room + 4, height: ceil(size.height))
    let nameMiddleY = Self.middleLine(of: name)
    // The hat's ink on the name's middle line too (design rule S6).
    if let hatPlace { hat.frame = onWindowPixels(hatPlace.rect.offsetBy(dx: 0, dy: nameMiddleY - hatPlace.inkMid)) }
    // The name's own frame: its words' width, the title's height.
    nameMark.frame = CGRect(x: x, y: (bounds.height - RowSize.title) / 2, width: min(room, ceil(words.size().width)),
                            height: RowSize.title)
    // Center the larger workspace icon in the page rows' favicon column.
    let box = RowSize.workspaceTitleIcon
    if let workspaceIcon = shown.icon {
      let key = IconKey(icon: workspaceIcon, glyph: shown.glyph, loaded: shown.loaded, appearance: appearance.name, scale: scale)
      if drawnIcon?.key != key,
         let drawn = WorkspaceIconImage.draw(workspaceIcon, glyph: shown.glyph, loaded: shown.loaded, color: nil,
                                            fontSize: RowSize.workspaceTitleSymbol, weight: .regular, box: box, imageCornerRadius: 4,
                                            maxGlyphWidth: RowSize.workspaceTitleGlyphWidth, appearance: appearance, scale: scale) {
        drawnIcon = (key, drawn, Self.inkMiddle(drawn))
        drawn.apply(to: icon)
        icon.contentsScale = scale
      }
    }
    let drawn = drawnIcon?.drawn
    // The icon's ink centered on the name's middle line (design rule S6), its circle, chevron and dot with it. Placed by
    // its box, 1.5 pt above the title's middle, its ink would sit 2.75 pt above the words' middle.
    var glyph = CGRect(x: column.midX - box / 2, y: nameMiddleY - box / 2, width: box, height: box)
    if let drawn, let inkMid = drawnIcon?.inkMid {
      // The glyph's box, centered in the column (a wider glyph takes its own width).
      let w = max(box, drawn.frame.width)
      glyph = CGRect(x: column.midX - w / 2, y: Self.iconBoxTop(drawn, inkMid: inkMid, on: nameMiddleY), width: w, height: box)
      var place = drawn.frame.offsetBy(dx: glyph.minX + (w - box) / 2, dy: glyph.minY)
      // A symbol: its own frame centered in the column (`SidebarIconView(ignoreSizeForIcons:)`).
      if let x = drawn.ownWidthMinX(centeredOn: column.midX) { place.origin.x = x }
      iconUnsnapped = place
      Self.place(icon, onWindowPixels(place))
    }
    icon.isHidden = drawn == nil
    // Hovering the closed title (not during a drag or while editing) swaps the icon in place with a downward chevron
    // (`showsChevron`): chevron.down, 12 pt semibold, primary at 75 %, centered in the icon's slot; the icon
    // fades to 0 and shrinks to 80 %, the chevron fades in from 80 % (`.transition(.opacity.combined(with: .scale(0.8)))`),
    // on the 0.12 s ease. The row open (`row.isVisible`), it's the icon again.
    let showsChevron = (hoverSettled || activeCue != nil) && !shown.rowVisible && !shown.dragging && editing == nil
    let chevronChanged = shownChevron != nil && shownChevron != showsChevron
    let chevronMotion = chevronChanged ? motion : nil
    shownChevron = showsChevron
    if drawnChevron?.appearance != appearance.name || drawnChevron?.scale != scale,
       let image = SymbolImages.image("chevron.down", pointSize: RowSize.symbol(12), weight: .semibold, color: NSColor.labelColor.opacity(0.75),
                                     appearance: appearance, scale: scale) {
      image.apply(to: chevron)
      chevron.bounds = CGRect(origin: .zero, size: image.size)
      drawnChevron = (appearance.name, scale, Self.inkMiddle(image))
    }
    let shrunk = NSValue(caTransform3D: CATransform3DMakeScale(0.8, 0.8, 1))
    let pressedChevron = NSValue(caTransform3D: CATransform3DMakeScale(0.88, 0.88, 1))
    let whole = NSValue(caTransform3D: CATransform3DIdentity)
    let chevronTransform = showsChevron ? (tourPressed ? pressedChevron : whole) : shrunk
    let chevronTransformMotion = chevronChanged ? motion : (pressedChanged ? pressMotion : nil)
    LayerMotion.set(chevron, "opacity", to: showsChevron ? 1 : 0, animation: chevronMotion)
    LayerMotion.replace(chevron, "transform", to: chevronTransform, animation: chevronTransformMotion)
    LayerMotion.set(icon, "opacity", to: showsChevron ? 0 : 1, animation: chevronMotion)
    LayerMotion.replace(icon, "transform", to: showsChevron ? shrunk : whole, animation: chevronMotion)
    chevronMark.isHidden = !showsChevron
    // The icon's slot: the favicon column, the title's height, centered on the title.
    iconMark.frame = CGRect(x: column.minX, y: (bounds.height - RowSize.title) / 2, width: column.width, height: RowSize.title)
    // The bubble: a 30 pt circle centered on the glyph's ink: across on the glyph, down on the name's middle line.
    bubble.frame = CGRect(x: glyph.midX - Self.bubble / 2, y: nameMiddleY - Self.bubble / 2, width: Self.bubble, height: Self.bubble)
    let raised = (shown.bubbleRaised || shown.pinned) && editing == nil && !shown.dragging
    bubble.update(fill: shown.background, glassOpacity: dark ? shown.glassOpacityDark : shown.glassOpacityLight,
                  dark: dark, raised: raised, animated: AnimationPolicy.app.enabled,
                  reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    // The dot when another workspace has something new and the row is closed: 5 pt, the accent, 4 right and 3 up from the
    // glyph's top-right corner.
    dot.isHidden = !(shown.othersUnread && !shown.rowVisible)
    dot.backgroundColor = shown.accent.cgColor(in: appearance)
    // Anchor the dot to the column for symbols so wide glyphs never push it into the name.
    var dotRight = glyph.maxX
    if case .symbolOrEmoji(let name)? = shown.icon, case .symbol = SidebarGlyph.resolve(name) {
      dotRight = column.maxX
    }
    dot.frame = onWindowPixels(CGRect(x: dotRight - 5 + 4, y: glyph.minY - 3, width: 5, height: 5))
    // The chevron's ink centered on the name's middle line (design rule S6: one line through the middle of both). By its
    // picture's box, 1.5 pt up with the icon, it would sit 3 pt above the words' middle.
    let chevronSize = chevron.bounds.size
    let chevronInkMid = drawnChevron?.inkMid ?? chevronSize.height / 2
    let chevronPlace = onWindowPixels(CGRect(x: column.midX - chevronSize.width / 2, y: nameMiddleY - chevronInkMid,
                                             width: chevronSize.width, height: chevronSize.height))
    chevron.position = CGPoint(x: chevronPlace.midX, y: chevronPlace.midY)
    chevronMark.frame = chevronPlace
    scheduleReport()
  }

  private var reportQueued = false

  /// Its places go to the controller just after this layout, not inside it: the controller reads and writes its own
  /// state as it takes them.
  private func scheduleReport() {
    guard !reportQueued else { return }
    reportQueued = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.reportQueued = false
      self.report()
    }
  }

  /// The whole workspaces button is the hover's area and the icon's: on it the row drops 120 ms after the circle is up.
  private func report() {
    let column: NSView? = (row.swipe.view as NSView?) ?? row.sidebarAnchor
    guard let column, column.window === window, window != nil else { return }
    let title = convert(bounds, to: column)
    let switcher = convert(switcherFrame, to: column)
    row.titleLaidOut(title: title, identity: switcher, name: .zero, icon: switcher)
  }

  /// Taken out of the window by the sidebar (the workspace row turned on or off): its settings close without canceling
  /// a new workspace (`WorkspaceSettingsPresenter.anchorWillLeave`).
  func settingsAnchorWillLeave() { settings.anchorWillLeave() }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // The popover shows only beside a title in a window.
    if window != nil {
      sync()
    } else {
      hovering = false
      hoverIntent.reset()
      mouseDownInSwitcher = false
      mouseDownInMore = false
    }
    needsLayout = true
    resnapIcon()
  }

  override func viewDidHide() {
    super.viewDidHide()
    hovering = false
    hoverIntent.reset()
    mouseDownInSwitcher = false
    mouseDownInMore = false
  }

  // MARK: Keyboard (the workspaces button is a Button: Full Keyboard Access tabs to it, Space presses it)

  override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled && !Sidebar.isParked(self) }
  override var canBecomeKeyView: Bool { NSApp.isFullKeyboardAccessEnabled }
  override var focusRingMaskBounds: NSRect { switcherFrame }
  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: switcherFrame, xRadius: Metrics.tabRowCornerRadius, yRadius: Metrics.tabRowCornerRadius).fill()
  }

  override func keyDown(with event: NSEvent) {
    // Space (or Return) on the focused button: the press, from the keyboard, so ← → Return work on the row.
    if event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
       event.isSpaceKey || event.keyCode == 36 || event.keyCode == 76 {
      row.iconClicked()
      return
    }
    super.keyDown(with: event)
  }

  override func setFrameOrigin(_ newOrigin: NSPoint) {
    super.setFrameOrigin(newOrigin)
    // Moved without resizing (the favorites above changed): the controller hears the new place.
    needsLayout = true
    resnapIcon()
  }

  // MARK: Pointer

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // One hover for the whole title.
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

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if !shown.isAgents, !shown.dragging, editing == nil, !hoverSettled, lastMoreFrame.contains(point) {
      hoverIntent.activateNow()
      layoutSubtreeIfNeeded()
      mouseDownInMore = true
      mouseDownInSwitcher = false
      return
    }
    mouseDownInMore = false
    mouseDownInSwitcher = switcherFrame.contains(point)
  }

  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if mouseDownInMore {
      mouseDownInMore = false
      if lastMoreFrame.contains(point) { moreClicked() }
      return
    }
    defer { mouseDownInSwitcher = false }
    guard mouseDownInSwitcher, switcherFrame.contains(point) else { return }
    row.iconClicked()
  }

  override func accessibilityPerformPress() -> Bool {
    row.iconClicked()
    return true
  }

  /// The ⋯ shows only on hover: VoiceOver and the keyboard reach the settings from here too.
  override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
    [NSAccessibilityCustomAction(name: "Workspace settings") { [weak self] in
      if let ws = self?.app.currentWorkspace, !ws.isAgents { ws.liveState.editingAttribute = .settings }
      return true
    }]
  }

  // Pointer action: workspace-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    guard let ws = app.currentWorkspace, switcherFrame.contains(convert(event.locationInWindow, from: nil)) else { return nil }
    return Menus.menu(WorkspaceMenu.items(for: ws, app: app))
  }

  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(switcherFrame, cursor: .pointingHand)
  }

  private func moreClicked() {
    guard let ws = app.currentWorkspace else { return }
    if let closedAt, Date().timeIntervalSince(closedAt) < 0.3 { return }
    ws.liveState.editingAttribute = ws.liveState.editingAttribute == nil ? .settings : nil
  }

  // MARK: Pieces

  final class Mark: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
  }

  /// The ⋯ (`.buttonStyle(.tabIcon)`: a page row's ⋯, bold 13, upright dots), its tooltip "Workspace settings" while
  /// hovered and the settings closed. The page rows' action button (`TabActionButton`, `tabActionStyle(.icon)`):
  /// primary 60 % at 85 % until hovered, on primary 8 % when hovered (measured 19 Nov: it drew label / secondary
  /// dots with no hover chip).
  final class MoreButton: TabActionButton {
    weak var app: AppState?
    var isEnabledButton = false { didSet { isEnabled = isEnabledButton } }
    var editing = false { didSet { if editing != oldValue { tooltip?.dismiss() } } }
    private var tooltip: ToolTip?

    init() {
      super.init(symbol: "ellipsis", rotation: -.pi / 2)
      isEnabled = false
      setAccessibilityLabel("Workspace settings")
      setAccessibilityIdentifier("workspaceTitle.settings")
      ViewAnchors.tag(self, "workspaceRow.settings")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if tooltip == nil, window != nil {
        // Beside it, not below it over Tidy and Clear.
        tooltip = ToolTip(on: self, app: app, side: .trailing) { [weak self] in
          guard let self, self.hovering, !self.editing else { return [] }
          return [DewToolTip("Workspace settings")]
        }
      }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
      super.viewWillMove(toWindow: newWindow)
      // Gone from under the pointer (the settings closed with the title unhovered): no exit comes.
      if newWindow == nil { resetHover() }
    }

    override func accessibilityPerformPress() -> Bool { action?(); return true }
  }

  /// `WorkspaceTitleBubbleView`: the circle the icon lifts on, the row's own material (the sidebar's color, the frame's
  /// glass on a glass frame) with the sidebar's emboss; its opacity (0.09 s) and its scale (0.85 → 1, ease out, 0.09 s;
  /// none with Reduce Motion) on Core Animation. Its native bounds are the drip's live anchor. Never takes the pointer.
  final class Bubble: NSView {
    private let motion = NSView()
    private let circle = StillShapeLayer()
    private let emboss = Emboss()
    private var glass: GlassView?
    private let glassFill = GlassFillView()
    private var raised: Bool?
    private var dark = false

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      motion.wantsLayer = true
      addSubview(motion)
      circle.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
      motion.layer?.addSublayer(emboss.shadow)
      motion.layer?.addSublayer(circle)
      motion.layer?.addSublayer(emboss.light)
      emboss.light.zPosition = 10
      glassFill.wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
      super.layout()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      // Unclipped, here, once it's in its window: the emboss's shadow reaches past the circle's square, and AppKit sets a
      // view's clipsToBounds back to true when it's added, so the init's false never held (a capture and an
      // experiment, 20 Nov 2026: the shadow was cut at the bubble's 30 pt square).
      clipsToBounds = false
      motion.clipsToBounds = false
      motion.frame = bounds
      // Scaled about its center.
      motion.layer?.anchorPoint = CGPoint(x: 0.5, y: 0.5)
      motion.layer?.position = CGPoint(x: bounds.midX, y: bounds.midY)
      circle.frame = motion.bounds
      circle.path = CGPath(ellipseIn: motion.bounds, transform: nil)
      glass?.frame = motion.bounds
      glassFill.frame = glass?.bounds ?? .zero
      // The circle's emboss: its shadow's shape a circle too (`Emboss`'s `circular`).
      emboss.update(rect: motion.bounds, cornerRadius: bounds.width / 2, dark: dark, isOn: true, circular: true)
      CATransaction.commit()
    }

    func update(fill: NSColor, glassOpacity: Double?, dark: Bool, raised: Bool, animated: Bool, reduceMotion: Bool) {
      let appearance = effectiveAppearance
      if self.dark != dark { self.dark = dark; needsLayout = true }
      if let glassOpacity {
        let view = glass ?? {
          let view = GlassView()
          view.overDesktop = true   // on the frame: clear over wallpaper glass
          view.contentView = glassFill
          motion.addSubview(view)
          glass = view
          needsLayout = true
          return view
        }()
        view.cornerRadius = WorkspaceRowTitle.bubble / 2
        // `FrameGlass(shape: Circle())`: a circle, not a 15 pt continuous corner (a rounded square).
        view.circularCorners = true
        // `FrameGlass`: `fill.opacity(glassOpacity)` on one layer, as the row's rest background (measured 19 Nov).
        glassFill.layer?.backgroundColor = fill.opacity(glassOpacity).cgColor(in: appearance)
        glassFill.alphaValue = 1
        circle.isHidden = true
      } else {
        glass?.removeFromSuperview()
        glass = nil
        circle.isHidden = false
        circle.fillColor = fill.cgColor(in: appearance)
      }
      guard self.raised != raised, let layer = motion.layer else { return }
      let first = self.raised == nil
      self.raised = raised
      let opacity: Float = raised ? 1 : 0
      let scale: CGFloat = raised || reduceMotion ? 1 : 0.85
      let oldOpacity = layer.presentation()?.opacity ?? layer.opacity
      let oldScale = layer.presentation()?.value(forKeyPath: "transform.scale") ?? 1
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.removeAllAnimations()
      layer.opacity = opacity
      layer.transform = CATransform3DMakeScale(scale, scale, 1)
      if animated && !first {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = oldOpacity
        fade.toValue = opacity
        fade.duration = Motion.duration(0.09)
        layer.add(fade, forKey: "bubble.opacity")
        if !reduceMotion {
          let zoom = CABasicAnimation(keyPath: "transform.scale")
          zoom.fromValue = oldScale
          zoom.toValue = scale
          zoom.duration = Motion.duration(0.09)
          zoom.timingFunction = CAMediaTimingFunction(name: .easeOut)
          layer.add(zoom, forKey: "bubble.scale")
        }
        ShellPerfCounters.motion(fade.duration)
      }
      CATransaction.commit()
    }
  }
}
