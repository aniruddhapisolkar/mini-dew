import AppKit
import DewCore
import os

/// The top bar (TopBar/TopBarView.swift, in AppKit): 46 pt, its 30 pt row on the cards' band 3 pt under the top margin
/// and 5 pt above the page (`rowTop`). The left segment (stoplights, sidebar toggle and Ask Dew) heads a docked sidebar on the frame, or sits on the
/// main card's band; then the page's row; the right-hand buttons end 15 pt from the window's right edge.
///
/// Built so far: the left segment and the right-hand buttons with their tooltips, the page's row (back / forward, the
/// title pill), the split screen's side row, the downloads button, and how the segments come and go: the page's row and the
/// right-hand buttons wiped from the top, the left segment in the way its change brings or takes it (`TopBarSegment`).
@MainActor
final class TopBar: NSView, WindowMoveHolding {
  private let app: AppState
  private let lights: TrafficLights
  private let sidebarToggle: TopBarButton
  private let focusMode: TopBarButton
  private let dewAgent: TopBarButton
  /// Ask Dew in the sidebar's row (`TopBarDewAgentButton`, its default place): the same button as the top
  /// bar's, drawn by whichever place has it.
  private let sidebarDewAgent: TopBarButton
  private let splitScreen: TopBarButton
  /// While there are downloads: the Downloads side view's button (`DownloadsGlyph`); its hairline is the cluster's.
  private let downloads: TopBarButton
  /// "Your buttons": the right-hand buttons in the person's order with their own among them (`TopBarRightButtons`), the
  /// four built-ins above drawn at home there; and the sidebar's row after the toggle (`TopBarLeftSegment.row`), Ask Dew
  /// at home there.
  private let rightCluster: ButtonCluster
  private let sidebarRow: ButtonCluster
  /// The left segment's buttons, the toggle and the row (`topbar.sidebarRow`): where drops land in the sidebar's row.
  private let sidebarProbe = AnchorHost()
  weak var addressSidebar: Sidebar? { didSet { updateRows() } }
  private let mainPill: TitlePill
  /// Split screen: the side page's back / forward and title pill, before the right-hand buttons over the side card.
  /// Built lazily on first split screen so single-pane windows don't pay for a second 2,000-line title pill at launch.
  private var sidePill: TitlePill?
  /// Present only when the sidebar mirrors the page in focus above two independent page bars.
  private var focusedAddress: TitlePill?
  /// An extension's side panel's title in the side row (`ExtensionSidePanelTitle`), by extension, with its
  /// `.transition(.opacity)`.
  private var extensionTitle: (id: String, view: NSView, fade: OpacityTransition)?
  /// Titles taken out of the side row, to fade out in the next layout (on its curve) and then go.
  private var leavingTitles: [(view: NSView, fade: OpacityTransition)] = []
  private var geometry: ShellGeometry?
  private var observation: StateObservation?
  /// Redraws the person's icons on its own buttons when they may draw differently (`CommandIcons.changed`).
  private var iconsWatch: CommandIconsWatch?
  private var tintObservation: StateObservation?
  /// The buttons' tooltips (TopBarView's `dewToolTip`s).
  private var toolTips: [ToolTip] = []
  /// The window's drag surface, double-click zoom and "Always show top bar" menu (`TopBarChromeNSView`), under each
  /// segment; the left one's hover keeps a shown sidebar open. Each is an accessibility group with its identifier
  /// (`topbar.dragStrip.left`, `topbar.dragStrip` under the page's row, `topbar.dragStrip.right` under the right-hand
  /// buttons), so a test or runner outside the app finds the strip it drags.
  private let leftChrome = TopBarChromeNSView()
  private let mainChrome = TopBarChromeNSView()
  private let rightChrome = TopBarChromeNSView()
  /// The window's top margin, above the cards (`topbar.dragStrip.margin`): it drags and zooms the
  /// window wherever the segments don't (a hidden top bar, a Peek, above a floating sidebar's panel), behind them,
  /// never over a card. No right-click menu.
  private let marginChrome = TopBarChromeNSView()
  /// The left segment (its chrome, the stoplights, the sidebar toggle) and the page's row with the right-hand
  /// buttons, each one layer that comes and goes as a whole (TopBarView's transitions).
  private let leftSegment = TopBarSegment()
  private let mainSegment = TopBarSegment()
  /// The left segment's ways (`TopBarLeftSegmentMotion.Box`): the one it came by, kept while it shows; the one it would
  /// leave by, the last laid-out update's that showed it.
  private var leftArrived: TopBarSegment.Way?
  private var leftLeaving: TopBarSegment.Way = .moveLeading
  /// The floating panel showed in the last layout (TopBarView's `panelWasShown`: a docked sidebar taking over from it hands off).
  private var panelWasShown = false
  /// The left segment's width as last laid out (its controls stay put while it leaves).
  private var laidLeftWidth: CGFloat = 0
  /// The main card's right edge at the last layout (bar points): where a side card sliding in starts, the handle's gutter
  /// past it (`SideCardHostView`), so the side row's cut starts at the same place.
  private var laidMainMaxX: CGFloat?
  /// Which page's row had the pinned extensions at the last layout (true: the side page's; nil: neither).
  private var laidPinsOnSide: Bool?
  /// The pinned extensions a row hands to the other as the cards' edge moves, over both rows until the move is over.
  private let pinsOverGap = PinsOverGap()
  /// Focus moving between the pages: the curve the pinned extensions crossfade between the rows on, whether or not the
  /// rows' own buttons glide (not with Reduce Motion).
  private var pinsCrossfade: Animation?
  /// A focus change's glide (nil with Reduce Motion) and crossfade, for the next layout: at the next frame, with whatever
  /// else asks for one then, rather than in the change itself.
  private var refocusMotion: (layout: Animation?, crossfade: Animation?)?
  /// On the right, the page controls precede the sidebar toggle and Ask Dew. When the column is hidden
  /// the same controls sit inline at the right end of the page band.
  private let sidebarSegment = FlippedSegment()
  private let sidebarChrome = TopBarChromeNSView()
  private let sidebarFade = OpacityTransition()
  private enum ButtonsHome { case left, sidebar, inline }
  private var buttonsHome = ButtonsHome.left
  /// The page's buttons on the page's row coming from or going to the strip (`holdButtonsInStrip`).
  private let stripFade = OpacityTransition()
  /// The right sidebar's inline buttons are covered when the floating panel shows its own.
  private var inlineCovered = false
  /// Page-level controls (Focus, Downloads, Side Page) sit to the left of Ask Dew in a docked right sidebar.
  private weak var panelHost: PanelHeader?
  private var clusterHome = ButtonsHome.inline
  private var clusterInSidebar: Bool { panelHost != nil || clusterHome != .inline }
  private var lightsHome = AppState.StoplightPlacement.left
  private var island: StoplightIsland?

  /// Space between a card's leading edge and its first control (8 pt plate inset puts `<` optically 16 pt from card edge).
  static let cardInset: CGFloat = 8
  /// Uniform gap between adjacent top bar buttons (32 pt center to center for 28 pt plates).
  static let topBarButtonGap: CGFloat = Metrics.topBarPlateGap
  /// Equal halves of `topBarButtonGap` on each side of the page/sidebar boundary when the sidebar is on the right,
  /// keeping Side Page and the sidebar toggle at the same center-to-center pitch as the page buttons.
  static let rightBoundaryInset: CGFloat = topBarButtonGap / 2
  static let rightToggleInset: CGFloat = Metrics.appMargin
  /// Space between the rightmost card's trailing edge and the right-hand cluster when no right sidebar sits beside it
  /// (14 pt plate inset puts wide glyphs optically 17 pt from the card edge, matching the left inset).
  static let rightCardInset: CGFloat = 14
  /// The title row's ends with a strip (`TopBar.layout`), matching Left/Right optical margins.
  static let stripRowLeading: CGFloat = cardInset
  static let stripRowTrailing: CGFloat = rightCardInset
  /// Space between the window's edge and the first control on the frame when there are no stoplights before it: the
  /// sidebar toggle in full screen, a right sidebar's toggle from the window's right edge (on the 4 pt ladder).
  static let edgeInset: CGFloat = 16
  /// Gap between stoplights and the sidebar toggle (16 pt, on the 4 pt ladder).
  static let lightsGap: CGFloat = 16
  /// Uniform gap between trailing top-bar controls so Copy Link, extensions, Focus, Side Page, and the right sidebar
  /// toggle all share one even 32 pt center-to-center pitch (`28 pt` plate + `4 pt` gap).
  static let groupGap: CGFloat = Metrics.topBarPlateGap
  /// The stoplights on the window's frame (over a docked sidebar, the floating panel docking): the close light's center
  /// `Metrics.stoplightCenterInset` from the window's edge (19 pt to its edge on macOS 26, 20 on 15), kept fixed so
  /// `SignInAppPreview.swift:724` stays pixel-identical (design rule P4).
  static let stoplightsInset: CGFloat = Metrics.stoplightCenterInset - Metrics.stoplightSize / 2
  /// On the main card's band (the sidebar hidden, the floating panel): as far in as the split-screen glyph's ink is from
  /// the window's right edge.
  static let cardStoplightsInset: CGFloat = 23
  /// `toolTips`' first ones, the left segment's: the sidebar toggle's and its Ask Dew's.
  private static let leftTipCount = 2
  /// Standalone extensions puzzle hosted in `mainSegment` when an empty workspace has no page (`mainPill.tab == nil`)
  /// or when an extreme-narrow split main card (< 44 pt) moves the puzzle to the side band before `rightCluster`.
  /// Main-page overflow trigger hosted on the side band before `rightCluster` when an extreme-narrow split main card
  /// (< 76 pt) cannot fit both main overflow and the puzzle; actions still target the main page.
  private var sideBandMainOverflow: TopBarButton?

  init(app: AppState) {
    self.app = app
    lights = TrafficLights(app: app)
    sidebarToggle = TopBarButton(symbol: "sidebar.left", identifier: "topbar.sidebarToggle")
    sidebarToggle.usesPlateStyle = true
    focusMode = TopBarButton(symbol: "circle.circle", identifier: "topbar.focusMode")
    focusMode.usesPlateStyle = true
    dewAgent = DewAgentButton.make(app: app)
    dewAgent.usesPlateStyle = true
    sidebarDewAgent = DewAgentButton.make(app: app, raised: true)
    splitScreen = TopBarButton(symbol: BarButtons.sidePageSymbol, identifier: "topbar.splitScreen")
    splitScreen.usesPlateStyle = true
    downloads = TopBarButton(symbol: "arrow.down.circle", identifier: "topbar.downloads")
    downloads.usesPlateStyle = true
    downloads.progressFrameID = "topbar.downloads.progress"
    mainPill = TitlePill(app: app, side: false)
    rightCluster = ButtonCluster(place: .topBar, app: app, home: [.focusMode: focusMode, .dewAgent: dewAgent, .downloads: downloads,
                                                                      .splitScreen: splitScreen])
    sidebarRow = ButtonCluster(place: .sidebar, app: app, home: [.dewAgent: sidebarDewAgent])
    super.init(frame: .zero)
    WindowMoveHold.watch(self)
    wantsLayer = true
    addSubview(marginChrome)
    addSubview(mainSegment)
    addSubview(leftSegment)
    addSubview(sidebarSegment)
    sidebarSegment.isHidden = true
    sidebarSegment.wantsLayer = true
    sidebarSegment.autoresizingMask = [.width, .height]
    sidebarSegment.addSubview(sidebarChrome)
    sidebarSegment.isLive = { [weak self] in self.map { $0.sidebarSegmentLive } ?? false }
    sidebarChrome.setAccessibilityIdentifier("topbar.dragStrip.sidebar")
    marginChrome.setAccessibilityIdentifier("topbar.dragStrip.margin")
    for view in [leftChrome, lights, sidebarProbe, sidebarToggle, sidebarRow] as [NSView] { leftSegment.addSubview(view) }
    for view in [mainChrome, rightChrome, mainPill, rightCluster] as [NSView] { mainSegment.addSubview(view) }
    // Over both pages' rows (the side page's is put above `rightChrome`), under the right-hand buttons.
    pinsOverGap.frame = mainSegment.content.bounds
    pinsOverGap.autoresizingMask = [.width, .height]
    mainSegment.insertControl(pinsOverGap, positioned: .below, relativeTo: rightCluster)
    ViewAnchors.tag(sidebarProbe, "topbar.sidebarRow")
    // TopBarRightButtons' `.e2eFrame("topbar.buttons")`: the right-hand cluster, exactly as wide as what it draws.
    ViewAnchors.tag(rightCluster, "topbar.buttons")
    // Tips point at Dew Agent's and Focus mode's buttons (`.dewAgentButton`, `.focusModeButton`).
    // (The tour asks for a closed sidebar back here: `TourScript.openSidebar`.)
    HintAnchors.tag(sidebarToggle, .sidebarToggle)
    // Ask Dew's: the one in its place, the sidebar's row's only while it's live (`tagDewAgent`).
    tagDewAgent()
    HintAnchors.tag(focusMode, .focusModeButton)
    sidebarRow.barProbe = sidebarProbe
    for cluster in [rightCluster, sidebarRow] {
      cluster.onChange = { [weak self] motion in self?.relayout(motion) }
    }
    rightCluster.tipsShowWhen = { [weak self] in self?.rightClusterLive ?? false }
    sidebarRow.tipsShowWhen = { [weak self] in self?.sidebarButtonsLive ?? false }
    // A card narrower than its row cuts the row off (`.frame(minWidth: 0, maxWidth: .infinity).clipped()`) rather than
    // drawing past it, over the stoplights or the right-hand buttons: each pill lays out at least its minimum wide and is
    // cut at its row's edge (`rowClip`, set in layout). Its minimum changing (back coming in) lays the row out again.
    mainPill.onMinimumWidthChange = { [weak self] in self?.needsLayout = true }
    leftSegment.isHidden = true
    mainSegment.isHidden = true
    // Gone after its slide out: the page's buttons it kept go to their next home (`leftKeepsCluster`).
    leftSegment.onGone = { [weak self] in
      guard let self, self.leftKeepsCluster else { return }
      let was = self.layoutMotion
      self.layoutMotion = nil
      self.needsLayout = true
      self.layoutSubtreeIfNeeded()
      self.layoutMotion = was
    }
    // Behind a Peek, its row's controls hidden once faded out: laid out again so the page's extensions stop being hosted.
    mainSegment.onContentHiddenByCover = { [weak self] in self?.needsLayout = true }
    for segment in [leftSegment, mainSegment] { segment.autoresizingMask = [.width, .height] }
    downloads.action = { [weak app] in app?.toggleSideView(.downloadManager) }
    leftChrome.setAccessibilityIdentifier("topbar.dragStrip.left")
    mainChrome.setAccessibilityIdentifier("topbar.dragStrip")
    rightChrome.setAccessibilityIdentifier("topbar.dragStrip.right")
    for chrome in [leftChrome, sidebarChrome] {
      chrome.onHover = { [weak app] inside in
        guard let app else { return }
        app.layout.hoveringLeftPanel = inside && app.layout.showLeftPanel
      }
    }
    // Pointer action: sidebar-toggle-menu
    sidebarToggle.contextMenu = { [weak app] in app.map { TopBar.sidebarPositionMenu($0) } }
    for chrome in [leftChrome, mainChrome, rightChrome, sidebarChrome] {
      // The right-click menu's "Customize Buttons" ("Your buttons": the bar's empty space and the sidebar's row too).
      chrome.customizeButtons = { [weak app] in app?.customizeButtons() }
      chrome.setAlwaysShowTopBar = { [weak app] on in
        guard let app else { return }
        // Every window follows (`preferenceDidChange`), not just this one.
        app.setBoolPreference(.enableAutoHideTopbar, !on)
      }
    }
    sidebarToggle.action = { [weak app] in
      guard let app else { return }
      let wasShowing = app.layout.showLeftPanel
      if !app.toggleSidebarFocusIfNeeded() { withAppAnimation(.fastSnap) { app.layout.toggleLeftPanel(focusMode: app.focus.focusMode) } }
      // Tips learn the sidebar was hidden by hand (TopBarView's `.signal(.sidebarHidden)`), not by focus mode.
      if wasShowing && !app.layout.showLeftPanel && !app.focus.focusMode {
        app.actions.hints.signal(.sidebarHidden)
      }
    }
    focusMode.action = { [weak app] in app.map { Self.toggleFocusMode($0) } }
    splitScreen.action = { [weak app] in app?.toggleSidePage() }
    shown = readShown()
    tints = readTints()
    laidFullScreen = shown.fullScreen
    iconsWatch = CommandIconsWatch { [weak self] in self?.sidebarToggle.redrawIcon() }
    observation = StateObservation(value: { [weak self] in self?.readShown() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      let was = self.shown
      self.shown = self.readShown()
      // Focus moving between the pages in split screen (the same side page): the pinned extensions go to the focused
      // page's row, and both rows re-lay out around them on the layout spring, their own buttons gliding. Only the
      // focused side flipping counts: another page in the focused pane (a sidebar click, ⌘1–9, a new page) changes its
      // row at once.
      let refocused = self.split && was.sideTab.tab != nil && was.sideTab == self.shown.sideTab
        && (was.focusedTab == was.sideTab) != (self.shown.focusedTab == self.shown.sideTab)
        && was.fullScreen == self.shown.fullScreen
      // The bands' tints as they are now too, so this layout (full screen's glide) has them as one pass did before
      // they had their own observation; that one then finds nothing new.
      self.tints = self.readTints()
      self.tintObservation?.resync()
      self.updateRows()
      // `.animationWrapper(.fastSnap, value: app.isFullScreen)` (the strip's and the left segment's): full screen taking the
      // stoplights away or bringing them back, the buttons after them and the page's row glide (PanelHeader's too).
      if refocused {
        // With Reduce Motion every button is at its new place at once (design rule M7); the pinned extensions still
        // crossfade between the rows.
        let spring = AnimationPolicy.app(.fastSnap)
        self.refocusMotion = (Motion.reduceMotion ? nil : spring, spring)
        self.needsLayout = true
        return
      }
      // Another page or workspace in the same frame as a focus click (⌘1–9 right after it), or a Peek: laid out at once,
      // as without the click; its glide was for its own rows.
      if was.workspaceID != self.shown.workspaceID || was.mainPaneTab != self.shown.mainPaneTab || was.sideTab != self.shown.sideTab
        || was.splitShowsSide != self.shown.splitShowsSide || was.peek != self.shown.peek {
        self.refocusMotion = nil
      }
      guard self.shown.fullScreen != self.laidFullScreen else { self.needsLayout = true; return }
      self.laidFullScreen = self.shown.fullScreen
      self.layoutMotion = AnimationPolicy.app(.fastSnap)
      self.needsLayout = true
      self.layoutSubtreeIfNeeded()
      self.layoutMotion = nil
    })
    // The bands' tints in their own observation: a page's load phase (read for its error) flips loading <-> loaded at
    // every load start and end, iframes' too, and each read the whole strip again; now it re-reads only the tints, and
    // those from `tintMemo` while the page's look is the same.
    tintObservation = StateObservation(value: { [weak self] in self?.readTints() ?? Tints() }, changed: { [weak self] _ in
      guard let self else { return }
      self.tints = self.readTints()
      self.needsLayout = true
    })
    split = readSplit()
    splitObservation = StateObservation(value: { [weak self] in self?.readSplit() ?? false }, changed: { [weak self] _ in
      self?.resplit()
    })
    updateRows()
    toolTips = [
      ToolTip(on: sidebarToggle, app: app) { [weak app] in
        guard let app else { return [] }
        return [DewToolTip(Self.sidebarToggleTitle(app), shortcut: app.keycaps(.toggleLeftPanel))]
      },
      ToolTip(on: focusMode, app: app) { [weak app] in
        guard let app else { return [] }
        let on = app.focus.focusMode
        return [DewToolTip("\(on ? "Leave" : "Enter") focus mode",
                           shortcut: on ? app.keycaps(Shortcut(.escape, .command)) : app.keycaps(.focusMode))]
      },
      DewAgentButton.toolTip(on: dewAgent, app: app),
      ToolTip(on: downloads, app: app) { [weak app] in
        guard let app else { return [] }
        let showing = app.rightPanel.showing && app.rightPanel.sideViewType == .downloadManager
        return [DewToolTip(showing ? "Hide downloads" : "Show downloads")]
      },
      ToolTip(on: splitScreen, app: app) { [weak app] in
        guard let app else { return [] }
        return [BarButtons.toolTip(.splitScreen, app: app)]
      },
    ]
    // The left segment's two (the toggle and its Ask Dew) first.
    toolTips.insert(DewAgentButton.toolTip(on: sidebarDewAgent, app: app), at: Self.leftTipCount - 1)
    // The sidebar's buttons' tooltips: while their segment is live and uncovered by the floating panel.
    for tip in toolTips.prefix(Self.leftTipCount) { tip.showWhen = { [weak self] in self?.sidebarButtonsLive ?? false } }
    // The page row's: while their host segment shows (not under its wipe or fade).
    for tip in toolTips.dropFirst(Self.leftTipCount) { tip.showWhen = { [weak self] in self?.rightClusterLive ?? false } }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Focus mode's button (here, and the strip's while it has the right-hand buttons): in or out, its toast, and Tips
  /// learn it was entered.
  static func toggleFocusMode(_ app: AppState) {
    let toast = withFocusModeToggle { app.focus.toggleFocusMode() }
    if app.focus.focusMode { app.actions.hints.signal(.focusModeEntered) }
    DispatchQueue.main.async { MainActor.assumeIsolated { app.toasts.post(toast) } }
  }

  /// "Your buttons" changed what a place shows: the bar laid out again at once, its buttons gliding on `motion` (the
  /// layout's `.animationWrapper(.fastSnap, value: buttonLayout)`, already at the app's length).
  private func relayout(_ motion: Animation?) {
    let was = layoutMotion
    layoutMotion = motion
    // Each row (the pages' and the buttons') lays its buttons out on the curve now, whether or not its own observation
    // has told it yet.
    func relay(_ view: NSView) {
      if view is TitlePill || view is ButtonCluster { view.needsLayout = true }
      view.subviews.forEach(relay)
    }
    relay(self)
    needsLayout = true
    layoutSubtreeIfNeeded()
    layoutMotion = was
  }

  override var isFlipped: Bool { true }

  /// In reading order, not the segments' stacking (the page's row is under the left segment): the stoplights, the
  /// sidebar toggle and Lazy Search, the left strip; the title pills, the page's strip; Focus mode, Dew Agent, downloads
  /// and Split View; the right strip. A control's cell counts as its control (the title's text and the fig light's
  /// system button are read through their cells: they sorted last before).
  override func accessibilityChildren() -> [Any]? {
    // The floating right panel has its own toggle and Ask Dew row.
    let children = (super.accessibilityChildren() ?? []).filter { child in
      !(inlineCovered && (AccessibilityFixes.isIn(child, sidebarToggle) || AccessibilityFixes.isIn(child, sidebarRow)))
    }
    return AccessibilityFixes.ordered(children) { child in
      if AccessibilityFixes.isIn(child, leftChrome) { return 1 }
      if AccessibilityFixes.isIn(child, leftSegment) { return 0 }
      if AccessibilityFixes.isIn(child, mainChrome) { return 3 }
      if AccessibilityFixes.isIn(child, rightChrome) { return 5 }
      if AccessibilityFixes.isIn(child, sidebarSegment) { return 6 }
      if buttonsHome == .inline,
         AccessibilityFixes.isIn(child, sidebarToggle) || AccessibilityFixes.isIn(child, sidebarRow)
           || AccessibilityFixes.isIn(child, rightCluster) { return 6 }
      if child is TitlePill || AccessibilityFixes.view(of: child).flatMap({ TitlePill.pill(of: $0) }) != nil { return 2 }
      return 4
    }
  }

  // The bar keeps its frame while it's hidden (the page shows through it), so it takes no click of its own: its chromes
  // (`TopBarChromeNSView`) take the bar's clicks, drags and double-clicks while their segment shows. (It keeps AppKit's
  // default for the title bar's drag margins: the window's top margin still drags with the bar gone.)
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    if inlineCovered, let hit, hit.isDescendant(of: sidebarToggle) || hit.isDescendant(of: sidebarRow) { return nil }
    // Fading out to the strip: no clicks.
    if stripFade.leaving, let hit, hit.isDescendant(of: rightCluster) { return nil }
    return hit === self ? nil : hit
  }

  /// The sidebar's buttons on the left, over the docked right column, or on the exposed right-hand page band.
  private var sidebarButtonsLive: Bool {
    if panelHost != nil { return mainPill.sidebarAgent != nil && geometry?.sidebarPanelShown == true }
    switch buttonsHome {
    case .left: return leftSegment.isLive
    case .sidebar: return sidebarSegmentLive
    case .inline: return mainSegment.isLive && !inlineCovered
    }
  }

  /// The right column's segment shows and isn't sliding out with the column (`rightHold`).
  private var sidebarSegmentLive: Bool { sidebarFade.isShown(sidebarSegment) && rightHold == nil }

  private var rightClusterLive: Bool {
    if panelHost != nil { return geometry?.sidebarPanelShown == true }
    switch clusterHome {
    case .left: return leftSegment.isLive && !rightCluster.covered
    case .sidebar: return sidebarSegmentLive && !rightCluster.covered
    case .inline: return mainSegment.isLive
    }
  }

  /// Between the bar's segments (each the whole bar, so one frame means the same place in all of them) it glides on as
  /// laid out. To or from the floating panel's header, its frame is in the other one's coordinates: it's placed in the
  /// new one at once, and its new home's own motion brings it. If it showed in its old home as the last layout left it,
  /// it fades in at its new place on the change's curve `motion` (the header's own buttons may still be leaving that
  /// place, its sidebar button gliding to beside the stoplights as the panel docks).
  private func moveRightCluster(to home: ButtonsHome, panel: PanelHeader?, motion: Animation?) {
    guard home != clusterHome || panelHost !== panel else { return }
    let otherSpace = panelHost !== panel
    clusterHome = home
    panelHost?.pageActions = nil
    panelHost = panel
    rightCluster.removeFromSuperview()
    // Whole in its new home: a fade the old one ran (the strip's hand-off, a Peek's cover) ends there.
    stripFade.show(rightCluster, true, animation: nil)
    rightCluster.cover(false, motion: nil)
    let fadesIn = otherSpace && tipsRightClusterLive && motion != nil
    if otherSpace { rightCluster.rehomed = true }
    if fadesIn { LayerMotion.set(rightCluster.layer!, "opacity", to: 0, animation: nil) }
    LayerMotion.set(rightCluster.layer!, "opacity", to: 1, animation: fadesIn ? motion : nil)
    if let panel {
      panel.pageActions = rightCluster
      return
    }
    switch home {
    case .left: leftSegment.insertControl(rightCluster, positioned: .above, relativeTo: leftChrome)
    case .sidebar: sidebarSegment.addSubview(rightCluster, positioned: .above, relativeTo: sidebarProbe)
    case .inline: mainSegment.insertControl(rightCluster, positioned: .above, relativeTo: rightChrome)
    }
  }

  /// The island lives above both segments so it can come down while the page bar is hidden.
  /// Move the actual buttons with their actions and native zoom menu.
  private func moveLights(to home: AppState.StoplightPlacement) {
    guard home != lightsHome else { return }
    lightsHome = home
    if let island {
      island.dismiss()
      app.edgeReveal.stoplightIsland = nil
      island.removeFromSuperview()
      self.island = nil
    }
    lights.removeFromSuperview()
    switch home {
    case .left:
      leftSegment.insertControl(lights, positioned: .above, relativeTo: leftChrome)
    case .rightSidebar:
      sidebarSegment.addSubview(lights, positioned: .above, relativeTo: sidebarChrome)
    case .island:
      Self.look(lights, nil)
      let island = StoplightIsland(app: app, lights: lights)
      addSubview(island)
      self.island = island
      app.edgeReveal.stoplightIsland = island
    }
  }

  /// The sidebar's Ask Dew on its band (`ink`, `look`), or the sidebar's own while it sits beside the address's navigation
  /// in the sidebar (`TitlePill.sidebarAgent`): moved there with the address, it kept the page band's ink until the
  /// column's segment took over, drawn dim on the sidebar for the whole dock.
  private func showSidebarDewAgent(_ s: Shown, ink: ToolbarInk?, look: NSAppearance?) {
    let inSidebar = mainPill.sidebarAgent === sidebarDewAgent
    Self.look(sidebarDewAgent, inSidebar ? nil : look)
    DewAgentButton.show(sidebarDewAgent, active: s.dewAgentActive, rewording: s.rewording, ink: inSidebar ? nil : ink,
                        appearance: inSidebar ? effectiveAppearance : look ?? effectiveAppearance)
  }

  /// Configure Focus, Ask Dew, Downloads and Side Page symbols, ink and appearance for their current host band.
  private func configureRightButtons(shown s: Shown, ink: ToolbarInk?, look: NSAppearance?, motion: Animation?) {
    for button in [splitScreen, dewAgent, focusMode, downloads] {
      button.changeMotion = motion
      Self.look(button, look)
    }
    Self.look(rightCluster, look)
    focusMode.symbol = s.focusMode ? "target" : "circle.circle"
    focusMode.setAccessibilityLabel(s.focusMode ? "Leave focus mode" : "Enter focus mode")
    DewAgentButton.show(dewAgent, active: s.dewAgentActive, rewording: s.rewording, ink: ink,
                        appearance: look ?? effectiveAppearance, pulse: false)
    splitScreen.symbol = BarButtons.panelSymbol(s.panelOpen)
    splitScreen.setAccessibilityLabel(BarButtons.panelTitle(app))
    splitScreen.isEnabled = s.hasWorkspace
    for button in [splitScreen, dewAgent, focusMode, downloads] { button.ink = ink }
    rightCluster.ink = ink
    lookDownloads(ink: ink, look: look)
    for button in [splitScreen, dewAgent, focusMode, downloads] { button.changeMotion = nil }
    dewAgent.pulsing = s.rewording
  }

  /// Move the sidebar's buttons (probe, toggle and row) between segments as the sidebar changes placement or docks,
  /// keeping them inside each segment's moving content layer above its drag chrome.
  private func moveSidebarButtons(to home: ButtonsHome) {
    buttonsHome = home
    for view in [sidebarProbe, sidebarToggle, sidebarRow] as [NSView] { view.removeFromSuperview() }
    switch home {
    case .left:
      leftSegment.insertControl(sidebarProbe, positioned: .above, relativeTo: leftChrome)
      leftSegment.insertControl(sidebarToggle, positioned: .above, relativeTo: sidebarProbe)
      leftSegment.insertControl(sidebarRow, positioned: .above, relativeTo: sidebarToggle)
    case .sidebar:
      sidebarSegment.addSubview(sidebarProbe, positioned: .above, relativeTo: sidebarChrome)
      sidebarSegment.addSubview(sidebarToggle, positioned: .above, relativeTo: sidebarProbe)
      sidebarSegment.addSubview(sidebarRow, positioned: .above, relativeTo: sidebarToggle)
    case .inline:
      mainSegment.insertControl(sidebarProbe, positioned: .above, relativeTo: nil)
      mainSegment.insertControl(sidebarToggle, positioned: .above, relativeTo: nil)
      mainSegment.insertControl(sidebarRow, positioned: .above, relativeTo: nil)
    }
    inlineCovered = false
    for view in [sidebarToggle, sidebarRow] as [NSView] {
      LayerMotion.set(view.layer!, "opacity", to: 1, animation: nil)
    }
  }

  // MARK: The title-bar strip's drag

  // The window's top 32 pt (the title-bar strip) was the window server's to drag, over the bar's buttons too: a click
  // with a normal click's small wobble on Lazy Search ran it and moved the window a few points with the pointer, and a
  // drag of the strip lost its first step to the window server's own drag threshold (`ui/title bar drag`). So the top
  // bar's empty space and the window's top margin drag and zoom the window themselves (`TopBarChromeNSView`'s
  // `performDrag`), on public API: while the pointer is over anything of the bar (a control, the empty strip, the
  // margin), the window isn't movable (`NSWindow.isMovable`), so the window server moves it from none of it and the
  // chromes' `performDrag` does; off the bar it is again. While the sign-in or setup card shows
  // (`MainWindow.movesByBackground`) the strip stays the window server's.
  private var stripTracking: NSTrackingArea?
  /// The window this bar made unmovable, to give back.
  private weak var heldWindow: NSWindow?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let stripTracking { removeTrackingArea(stripTracking) }
    // Pointer action: none — whether a press here may move the window
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    stripTracking = area
  }

  // Pointer action: none — whether a press here may move the window
  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    holdWindow(at: event.locationInWindow)
  }
  // Pointer action: none — whether a press here may move the window
  override func mouseMoved(with event: NSEvent) {
    super.mouseMoved(with: event)
    holdWindow(at: event.locationInWindow)
  }
  // Pointer action: none — whether a press here may move the window
  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    releaseWindow()
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow !== window { releaseWindow() }
    super.viewWillMove(toWindow: newWindow)
  }

  /// Not movable while `point` (window coordinates) is over something of the bar that takes a press (a control, a
  /// chrome), not the hidden bar's nothing.
  private func holdWindow(at point: NSPoint) {
    guard let window, (window as? MainWindow)?.movesByBackground != true, let superview else {
      releaseWindow()
      return
    }
    // Over the fig light's system zoom button the window stays movable: macOS's window menu leaves out Move & Resize and
    // Fill & Arrange for a window that can't move (only Full Screen showed). The button takes its own press, so the
    // window server drags nothing from it.
    if let hit = hitTest(superview.convert(point, from: nil)), !hit.isInNativeZoomButton {
      // Shared with the sidebar strip's hold (`WindowMoveHold`): the bar's exit doesn't free the window under the strip.
      WindowMoveHold.hold(window, by: self)
      heldWindow = window
    } else {
      releaseWindow()
    }
  }

  private func releaseWindow() {
    guard let held = heldWindow else { return }
    heldWindow = nil
    WindowMoveHold.release(held, by: self)
  }

  func recheckWindowHold(at point: NSPoint) { holdWindow(at: point) }

  /// Called inside the root's layout: reads only what's stored (the rows' pages were set in the observation, from the
  /// same split screen the geometry has).
  ///
  /// The same geometry with no motion lays nothing out again: every root layout forced the whole bar through a layout
  /// here, compared or not. What the bar shows changing marks it for layout itself (its observations).
  ///
  /// With Reduce Motion a sidebar change comes with no `motion` and a `fade` (`Motion.sidebarChange`): every control is
  /// at its new place at once, and the segments that come or go with it crossfade instead of sliding or wiping.
  func place(_ geometry: ShellGeometry, motion: Animation?, fade: Animation? = nil) {
    // A held hide (`fadeOutLeaving`) turned back, or over: what it faded is whole again, on the change's curve (before the
    // same-geometry return below: turned back with no motion, the bar's geometry is the one it held).
    leftSegment.comeBack(fade ?? motion)
    mainSegment.comeBack(fade ?? motion)
    if sidebarSegmentFadedAway, let layer = sidebarSegment.layer {
      sidebarSegmentFadedAway = false
      LayerMotion.set(layer, "opacity", to: 1, animation: sidebarFade.isShown(sidebarSegment) ? fade ?? motion : nil)
    }
    if motion == nil, fade == nil, geometry == self.geometry { return }
    // The shell's change with no curve of its own (a window resized in the same frame as a focus click) is at once: the
    // pinned extensions still crossfade.
    if motion == nil { refocusMotion?.layout = nil }
    self.geometry = geometry
    layoutMotion = motion
    layoutFade = fade
    LayerMotion.set(self, frame: geometry.topBar, animation: motion)
    needsLayout = true
    // At once, under the change's curve, so the bar's insides move with it on every frame.
    layoutSubtreeIfNeeded()
    layoutMotion = nil
    layoutFade = nil
  }

  /// Its layout resolves colors in its appearance (the downloads' tint, the divider, Dew Agent's): a new one lays it out
  /// again, which a root layout's forced pass (`place`) did before.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  /// The sidebar docking in place from its floating panel (`Sidebar.holdsTopBarSegment`): the left segment (on the right,
  /// the sidebar's buttons at the cluster's end) stays covered, as under the panel, while the panel's header glides to its
  /// place; the docked segment shows once the panel lands (`releaseHeldSegment`), exactly where that header ended.
  var heldUnderPanel = false {
    didSet { if heldUnderPanel != oldValue { needsLayout = true } }
  }

  /// The panel docked in place has landed: the left segment shows now, at once, in the sidebar's commit. On the right the
  /// page's buttons go from the bar's end, where they were faded under the panel, to the docked header at once too: on the
  /// docking's curve they slid across the window from one to the other.
  func releaseHeldSegment() {
    guard heldUnderPanel else { return }
    heldUnderPanel = false
    let was = layoutMotion
    layoutMotion = nil
    layoutSubtreeIfNeeded()
    layoutMotion = was
  }

  /// Reduce Motion's hide with the shell's layout held (`RootView.heldHide`, design rule M7): the segments `geometry` takes
  /// away fade out where they show, on `fade`, and nothing moves. The next `place` lays the bar out at once, hiding them
  /// whole again, or brings them back if the hide was turned back.
  func fadeOutLeaving(_ geometry: ShellGeometry, fade: Animation) {
    if !geometry.showsTopBarLeftSegment { leftSegment.fadeAway(fade) }
    if !geometry.showsTopBarMainSegment { mainSegment.fadeAway(fade) }
    if !(geometry.showsTopBarSidebarSegment && geometry.topBarSidebarSegmentWidth != nil),
       sidebarFade.isShown(sidebarSegment), let layer = sidebarSegment.layer {
      sidebarSegmentFadedAway = true
      LayerMotion.set(layer, "opacity", to: 0, animation: fade)
    }
  }
  private var sidebarSegmentFadedAway = false

  /// The curve the next layout's moves run on (the shell's change), nil otherwise.
  private var layoutMotion: Animation?
  /// The sidebar on screen (docked or the floating panel) in the geometry last laid out.
  private var laidSidebarVisible = false
  /// With Reduce Motion, the crossfade the next layout's segments come and go on in place of their moves (design rule
  /// M7); its controls then move at once (`layoutMotion` nil).
  private var layoutFade: Animation?
  /// The right column's width as last laid out with the column there.
  private var laidRightColumnWidth: CGFloat?
  /// The right column's segment sliding out with the docked column, its controls (the stoplights, the sidebar button,
  /// the page's buttons) held in it until the slide ends (`holdRightColumn`): the column's width and whether it had the
  /// stoplights, as they were; `generation` tells its own end from a later one's.
  private struct RightHold { var width: CGFloat; var lights: Bool; var generation: Int }
  private var rightHold: RightHold?
  private var rightHoldGeneration = 0

  /// The right column's segment as the docked column leaves (the sidebar hidden, Focus) on `motion`, its controls not on
  /// screen afterwards (no page's row to take them: the top bar hidden): its controls stay in it, laid out as they were,
  /// and it slides out past the window's edge with the sidebar, as far as the sidebar goes and on its curve (the slide in
  /// `rightSlidesIn`, reversed); when the slide ends they go to their next homes at once, out of sight. Before, they moved
  /// home in the layout that started the slide, so they vanished in its first frame while the column slid off empty.
  /// The column coming back mid-slide slides it back from where it shows; anything else ends the hold at once (the edge
  /// showing the floating panel, whose header takes them; the top bar showing). Hidden into Focus the sidebar is a floating
  /// panel off screen: its header doesn't take them until the slide is over. Returns the hold in force for this layout.
  private func holdRightColumn(_ geometry: ShellGeometry, shows: Bool, motion: Animation?) -> RightHold? {
    let onRight = geometry.input.sidebarOnRight
    if let hold = rightHold {
      guard !shows, onRight, !heldUnderPanel, !geometry.sidebarPanelShown, !geometry.showsTopBarMainSegment,
            !geometry.input.sidebarVisible else {
        rightHold = nil
        if let layer = sidebarSegment.layer {
          if shows, motion != nil {
            // Back from where it shows, on the change's curve (the motions add).
            LayerMotion.set(layer, "sublayerTransform.translation.x", to: 0, animation: motion)
          } else {
            LayerMotion.stop(layer, "sublayerTransform.translation.x")
            LayerMotion.set(layer, "sublayerTransform.translation.x", to: 0, animation: nil)
          }
        }
        return nil
      }
      return hold
    }
    guard onRight, let motion, AnimationPolicy.app.enabled, !shows, buttonsHome == .sidebar, sidebarFade.isShown(sidebarSegment),
          let width = laidRightColumnWidth, !heldUnderPanel, !geometry.sidebarPanelShown, !geometry.showsTopBarMainSegment,
          !geometry.input.sidebarVisible, let layer = sidebarSegment.layer
    else { return nil }
    rightHoldGeneration &+= 1
    let hold = RightHold(width: width, lights: lightsHome == .rightSidebar, generation: rightHoldGeneration)
    rightHold = hold
    // As far as the sidebar goes (`Sidebar.place`'s hidden place, past the edge with its shadow), on its curve.
    let columnMinX = geometry.topBar.minX + bounds.width - width
    let slide = geometry.input.windowSize.width + Sidebar.shadowReach - columnMinX
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      MainActor.assumeIsolated { self?.endRightHold(hold.generation) }
    }
    LayerMotion.set(layer, "sublayerTransform.translation.x", to: slide, animation: motion)
    CATransaction.commit()
    return hold
  }

  /// The left segment slides out with the docked sidebar (into Focus, the top bar hidden) with its stoplights and sidebar
  /// button in it: the page's buttons in it stay too until it's gone (`TopBarSegment.onGone`), then go to their next home
  /// at once, out of sight. They went to the off-screen panel's header in the layout that started the slide, so they
  /// vanished in its first frame. Shown again, or the edge's panel or the top bar showing, ends it.
  private var leftKeepsCluster = false
  private func keepClusterInLeavingLeft(_ geometry: ShellGeometry, motion: Animation?) -> Bool {
    let away = !geometry.input.sidebarOnRight && !geometry.showsTopBarLeftSegment && !geometry.input.sidebarVisible
      && !geometry.sidebarPanelShown && !geometry.showsTopBarMainSegment && !heldUnderPanel
    if leftKeepsCluster {
      leftKeepsCluster = away && !leftSegment.isHidden
    } else {
      leftKeepsCluster = away && motion != nil && AnimationPolicy.app.enabled && clusterHome == .left && panelHost == nil
        && leftSegment.isShown
    }
    return leftKeepsCluster
  }

  /// The column's slide is over: its controls go to their homes at once (the segment out of sight), and it's back in place
  /// for its next arrival.
  private func endRightHold(_ generation: Int) {
    guard rightHold?.generation == generation else { return }
    rightHold = nil
    let was = layoutMotion
    layoutMotion = nil
    needsLayout = true
    layoutSubtreeIfNeeded()
    layoutMotion = was
    if let layer = sidebarSegment.layer {
      LayerMotion.stop(layer, "sublayerTransform.translation.x")
      LayerMotion.set(layer, "sublayerTransform.translation.x", to: 0, animation: nil)
    }
  }
  /// Full screen as last laid out: a change moves the bar's insides on fastSnap.
  private var laidFullScreen = false
  /// A Peek as last laid out: its coming or going fades the page's row and buttons on its spring.
  private var laidPeek = false

  /// Keep the sidebar buttons' ink transition through the move, including the appearance update from AppKit.
  private func fadeSidebarButtons(_ motion: Animation?, _ change: () -> Void) {
    guard let motion else { return change() }
    sidebarFadeToken &+= 1
    let token = sidebarFadeToken
    sidebarToggle.changeMotion = motion
    sidebarRow.changeMotion = motion
    change()
    DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration) { [weak self] in
      guard let self, self.sidebarFadeToken == token else { return }
      self.sidebarToggle.changeMotion = nil
      self.sidebarRow.changeMotion = nil
    }
  }
  private var sidebarFadeToken = 0

  /// A view of the side row that isn't a page's pill (an extension's side panel's title) cut at its card's left edge,
  /// `from` (view points, at once; nil goes on from where it is) to `to` on `motion`, as a pill's `wipeRowClip` cuts it.
  /// Uncut again once nothing moves it and the edge has passed its leading side.
  private static func cutAtCardEdge(_ view: NSView, from: CGFloat?, to: CGFloat, motion: Animation?) {
    guard let layer = view.layer else { return }
    let mask: CALayer
    if let current = layer.mask, current.name == "dew.cardEdge" {
      mask = current
    } else {
      mask = CALayer()
      mask.name = "dew.cardEdge"
      mask.backgroundColor = NSColor.black.cgColor
      mask.actions = ["bounds": NSNull(), "position": NSNull()]
      // Uncut until told otherwise: a cut going away from where the view shows whole starts there.
      LayerMotion.set(mask, frame: Self.cardEdgeCut(from ?? -40, in: view), animation: nil)
      layer.mask = mask
    }
    if let from { LayerMotion.set(mask, frame: Self.cardEdgeCut(from, in: view), animation: nil) }
    LayerMotion.set(mask, frame: Self.cardEdgeCut(to, in: view), animation: motion)
    LayerMotion.after(motion, on: mask) { [weak layer, weak mask] in
      guard let layer, let mask, layer.mask === mask, to <= 0,
            !(mask.animationKeys() ?? []).contains(where: { $0.hasPrefix("dew.") }) else { return }
      layer.mask = nil
    }
  }

  /// Everything from `x` (view points) rightwards, with room above, below and past the end.
  private static func cardEdgeCut(_ x: CGFloat, in view: NSView) -> CGRect {
    CGRect(x: x, y: -40, width: max(0, view.bounds.width + 40 - x), height: view.bounds.height + 80)
  }

  private func put(_ view: NSView, _ frame: CGRect) {
    let moves = view.frame != frame
    LayerMotion.set(view, frame: frame, animation: layoutMotion)
    // A pill lays its insides out on the same curve, when it moves or has something new to lay out: one with neither
    // would lay out again what it already shows.
    if let pill = view as? TitlePill, layoutMotion != nil, moves || pill.needsLayout {
      pill.layoutMotion = layoutMotion
      pill.foldsMerge = true
      pill.needsLayout = true
      pill.layoutSubtreeIfNeeded()
      pill.foldsMerge = false
      pill.layoutMotion = nil
    }
  }

  /// A page by identity (another one with the same fields is another one; one freed since reads as different).
  private struct PageRef: Equatable {
    weak var tab: BrowserTab?
    let id: ObjectIdentifier?
    init(_ tab: BrowserTab?) {
      self.tab = tab
      id = tab.map(ObjectIdentifier.init)
    }
    static func == (lhs: PageRef, rhs: PageRef) -> Bool {
      guard lhs.id == rhs.id else { return false }
      return lhs.id == nil || (lhs.tab != nil && rhs.tab != nil)
    }
  }

  /// Everything the strip lays out from, read in its observation and compared as a whole: the same value written again
  /// (a page's band re-measured while it runs, a load's progress) lays nothing out. `layout()` reads only this.
  private struct Shown: Equatable {
    var fullScreen = false
    var focusMode = false
    var alwaysShowTopBar = true
    /// Its menu offers "Always show top bar": not with the sidebar at the top (`SidebarPlacement.topBarHidesWithSidebar`).
    var offersAlwaysShowTopBar = true
    /// A Peek shows: the page's row and the right-hand buttons hide at once and take no clicks.
    var peek = false
    var dewAgentActive = false
    var rewording = false
    /// Ask Dew is in the sidebar's row (its default place), not the top bar's buttons.
    var dewAgentInSidebar = true
    var hasWorkspace = false
    var workspaceID: UUID?
    var hasInstalledExtensions = false
    var splitShowsSide = false
    var mainPaneTab = PageRef(nil)
    var focusedTab = PageRef(nil)
    var sideTab = PageRef(nil)
    /// An extension's side panel in the side card (its title in the side row).
    var extensionSidePanelID: String?
    var hasDownloads = false
    var downloadsProgress: Double?
    /// The downloads show beside side pages (the button is a globe).
    var downloadsGlobe = false
    /// The downloads bar's tint (a Magic page's accent can change with the bands' ink the same).
    var accent: NSColor = .accentMain
    /// The page's row's least width beside the right-hand buttons (`TopBarMainSegment`'s `MainRowMinimum`, without its
    /// card inset and spacing): the main pill's (`TitlePill.minimumWidth`).
    var mainPillMinimum: CGFloat = 0
    var stoplightPlacement = AppState.StoplightPlacement.left
    var addressInSidebar = false
    var toggleTitle = ""
    var panelOpen = false
    /// The sidebar's saved width (the row's room on the band, `TopBarLeftSegment.bandRoom`).
    var savedSidebarWidth: CGFloat = 0
    /// The person's icon for the sidebar button (`BarButtons.chosen`).
    var toggleIcon = ChosenGlyph()
    /// The sidebar toggle's symbol: the side the sidebar is on (`SidebarPlacement.toggleSymbol`).
    var toggleSymbol = "sidebar.left"
  }

  private var shown = Shown()

  /// The bands' ink and color scheme (`PaneToolbarTint`; a page's load state only as its error), read by
  /// `tintObservation` apart from `Shown`. `layout()` reads only this and `shown`.
  private struct Tints: Equatable {
    var mainInk: ToolbarInk?
    var mainScheme: ColorScheme?
    var sideInk: ToolbarInk?
    var sideScheme: ColorScheme?
  }

  private var tints = Tints()

  /// A band's tint made from a page's look (`PaneToolbarTint(tab:palette:)`'s `toolbarAppearance` branch), and that look.
  private struct TintMemo {
    var appearance: ToolbarAppearance
    var tint: PaneToolbarTint
  }

  private var mainTintMemo: TintMemo?
  private var sideTintMemo: TintMemo?

  /// The controls follow the visible surface in each pane. A swipe's wallpaper covers the displayed
  /// page's band, so bypass its memo without replacing the tint we need on a reversal.
  private func readTints() -> Tints {
    let palette = app.palette
    let band = LaunchMeasure.split == "band"
    let hold = band ? nil : app.presentationHold
    let main = Self.tint(page: band ? nil : app.displayedPrimaryTab, backdrop: hold?.mainBackdrop,
                         palette: palette, memo: &mainTintMemo) {
      PaneToolbarTint.main(app, palette: palette)
    }
    let sidePage = !band && PaneToolbarTint.sideShowsPage(app) ? app.displayedSecondaryTab : nil
    // A panel such as Downloads stays over the side card even when the landing has a side page.
    let side = Self.tint(page: sidePage, backdrop: sidePage == nil ? nil : hold?.sideBackdrop,
                         palette: palette, memo: &sideTintMemo) {
      PaneToolbarTint.side(app, palette: palette)
    }
    return Tints(mainInk: main.ink, mainScheme: main.colorScheme, sideInk: side.ink, sideScheme: side.colorScheme)
  }

  /// `build()`, or the tint it last made for the same look: a page's band whose tint comes from its look
  /// (`PaneToolbarTint(tab:palette:)`: not private, not a native page, not in a mini-window, no error, colors in) is made
  /// from that look alone, so the same look makes the same tint, and its `ToolbarInk` (9 samples along a gradient) isn't
  /// worked out again at each load start and end. It reads what `PaneToolbarTint(tab:palette:)` reads to get there, so the
  /// observation is told of the same changes. Every other band (or `page` nil: none, or the frame's) is built each time.
  private static func tint(page: BrowserTab?, backdrop: NewPage.Backdrop?, palette: Palette, memo: inout TintMemo?,
                           build: () -> PaneToolbarTint) -> PaneToolbarTint {
    if let backdrop { return PaneToolbarTint(backdrop: palette, frosted: backdrop == .frosted) }
    guard !palette.incognito, let page, !page.isNativePage else { return build() }
    let live = page.liveState
    guard live.miniWindowID == nil, live.loadError == nil, let appearance = live.toolbarAppearance else { return build() }
    if let memo, memo.appearance == appearance { return memo.tint }
    let tint = build()
    memo = TintMemo(appearance: appearance, tint: tint)
    return tint
  }

  /// What the strip shows, read (and so observed by `observation`).
  private func readShown() -> Shown {
    var s = Shown()
    s.toggleTitle = Self.sidebarToggleTitle(app)
    s.stoplightPlacement = app.stoplightPlacement
    s.addressInSidebar = app.showsSidebarAddress
    s.fullScreen = app.isFullScreen
    s.focusMode = app.focus.focusMode
    s.alwaysShowTopBar = !app.preferences.enableAutoHideTopBar
    s.offersAlwaysShowTopBar = !app.layout.sidebarPlacement.topBarHidesWithSidebar && !app.sidebarAddressSelected
    s.peek = ModalLayerPeek.peekShown(app)
    s.dewAgentActive = app.rightPanel.isShowingOrOpening && app.rightPanel.sideViewType == .assistant
    s.rewording = app.mainPaneTab?.liveState.isDewAgentRewording == true
    s.dewAgentInSidebar = app.preferences.buttonLayout.place(of: .dewAgent) == .sidebar && BarButtons.applies(.dewAgent, app: app)
    s.hasWorkspace = app.currentWorkspace != nil
    s.workspaceID = app.currentWorkspace?.id
    s.hasInstalledExtensions = TitlePill.hasExtensionPuzzle(app)
    s.splitShowsSide = app.splitScreenShowsSideTab
    s.mainPaneTab = PageRef(app.mainPaneTab)
    s.focusedTab = PageRef(app.focusedTab)
    s.sideTab = PageRef(s.splitShowsSide ? app.currentWorkspace?.secondaryTab : nil)
    s.extensionSidePanelID = app.rightPanel.extensionSidePanelID
    s.hasDownloads = app.downloads.hasDownloads
    if s.hasDownloads {
      // `DownloadsModel.glyphProgress`, written at most 4 times a second, not each download's bytes: the strip isn't read
      // and laid out again on every engine tick (`DEW_DOWNLOADS_GLYPH_EVERY_TICK=1`: the bytes, live).
      s.downloadsProgress = DownloadsModel.glyphEveryTick ? app.downloads.aggregateProgress : app.downloads.glyphProgress
      s.downloadsGlobe = app.rightPanel.showing && app.rightPanel.sideViewType == .downloadManager
        && app.currentWorkspace?.secondaryTabs.isEmpty == false
    }
    s.accent = app.palette.accent
    if let tab = s.focusedTab.tab {
      s.mainPillMinimum = TitlePill.rowMinimum(tab: tab, app: app)
    }
    s.savedSidebarWidth = app.layout.savedLeftPanelWidth
    s.toggleIcon = BarButtons.chosen(.sidebarToggle, app: app)
    s.toggleSymbol = BarButtons.sidebarSymbol(app)
    s.panelOpen = BarButtons.sidePageOpen(app)
    return s
  }

  /// Split screen: the side card shows, not over the page (ShellGeometry's `sideCard != nil && !rightPanelOverlay`). Opening
  /// or closing it changes which page the main row shows, and brings the side row. Read in its own observation
  /// (`splitObservation`), so the rows' pages change outside the root's layout, and a divider drag's width ticks don't read
  /// the whole strip again; and again as the root's size changes (`rootFrameObserver`), which no observation sees.
  private var split = false
  private var splitObservation: StateObservation?
  /// The root's frame changing (the window resized), observed while the bar is in it.
  private var rootFrameObserver: NSObjectProtocol?

  /// The root's own geometry, from its input at its size (`ShellGeometry.Input.rootShell`, the same function and the same
  /// size the root lays the shell out with): the side card is clamped there to what the window leaves past the docked
  /// sidebar and the handle, so a narrow window has no split screen in either.
  private func readSplit() -> Bool {
    guard app.rightPanel.showing, !app.rightPanel.showHover else { return false }
    let geometry = ShellGeometry(ShellGeometry.Input.rootShell(app, size: superview?.bounds.size ?? .zero))
    return geometry.sideCard != nil && !geometry.input.rightPanelOverlay
  }

  /// The split as it is now: a change sets the rows' pages (never inside the root's layout: from the observation, the
  /// root's frame change or the bar going into the root).
  private func resplit() {
    let now = readSplit()
    // What the observation compares the next change with (a resize changed it with no fire).
    splitObservation?.resync()
    guard now != split else { return }
    split = now
    updateRows()
  }

  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    rootFrameObserver.map(NotificationCenter.default.removeObserver)
    rootFrameObserver = nil
    if let root = superview {
      rootFrameObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: root,
                                                                 queue: nil) { [weak self] _ in
        MainActor.assumeIsolated { self?.resplit() }
      }
    }
    resplit()
  }

  /// Builds the side page's title pill on first split screen, outside layout (never during a layout pass).
  private func ensureSidePill() -> TitlePill {
    if let sidePill { return sidePill }
    let pill = TitlePill(app: app, side: true)
    pill.onMinimumWidthChange = { [weak self] in self?.needsLayout = true }
    pill.isHidden = true
    mainSegment.insertControl(pill, positioned: .above, relativeTo: rightChrome)
    sidePill = pill
    return pill
  }

  /// The rows' pages and the side row's extension title, from what it shows: set here, in the observations or init, never
  /// in layout (a pill taking a new page starts observing it).
  /// Which Ask Dew Tips point at, as last tagged (`tagDewAgent`).
  private var shownDewAgentInSidebar = true
  private var taggedDewAgentLive: Bool?
  /// The strip has the right-hand buttons (`ShellGeometry.stripHoldsTopBarButtons`): theirs are the ones found then.
  private var stripHoldsButtons = false
  private var taggedStripHolds: Bool?

  /// Tips point at the Ask Dew in its place: the top bar's buttons', or the sidebar's row's while its segment is live
  /// (under the floating panel, the panel header's copy has the tag; both registered, Tips could point at the covered one).
  /// The strip has the right-hand buttons or gives them back: the ones found (E2E frames, Tips) are where they show.
  private func holdButtonsInStrip(_ holds: Bool) {
    guard holds != stripHoldsButtons else { return }
    stripHoldsButtons = holds
    let ids: [(NSView, String)] = [(rightCluster, "topbar.buttons"), (focusMode, "topbar.focusMode"),
                                   (splitScreen, "topbar.splitScreen"), (downloads, "topbar.downloads"), (dewAgent, "topbar.dewAgent")]
    for (view, id) in ids {
      if holds { ViewAnchors.untag(view, id: id) } else { ViewAnchors.tag(view, id) }
    }
    HintAnchors.tag(focusMode, .focusModeButton, when: !holds)
    tagDewAgent()
  }

  private func tagDewAgent() {
    let live = sidebarButtonsLive
    guard shown.dewAgentInSidebar != shownDewAgentInSidebar || live != taggedDewAgentLive || stripHoldsButtons != taggedStripHolds
    else { return }
    shownDewAgentInSidebar = shown.dewAgentInSidebar
    taggedDewAgentLive = live
    taggedStripHolds = stripHoldsButtons
    HintAnchors.tag(dewAgent, .dewAgentButton, when: !shownDewAgentInSidebar && !stripHoldsButtons)
    HintAnchors.tag(sidebarDewAgent.hintTarget, .dewAgentButton, when: shownDewAgentInSidebar && live)
  }

  private func updateRows() {
    tagDewAgent()
    let split = self.split
    // `TopBarMainSegment(tab:)`'s `if let tab`: no page (an empty workspace, after a switch or a swipe chain), no row; the
    // pill kept drawing the last page's title and buttons (a swipe-chain run).
    let mainTab = split ? shown.mainPaneTab.tab : shown.focusedTab.tab
    let mirror = shown.addressInSidebar && split && shown.sideTab.tab != nil && addressSidebar != nil
    if !mirror, let pill = focusedAddress {
      pill.tab = nil
      pill.removeFromSuperview()
      addressSidebar?.addressBar = nil
      focusedAddress = nil
    }
    // Move the same control so editing, site details and extension popovers keep their real anchors.
    let move = shown.addressInSidebar && !mirror && mainTab != nil && addressSidebar != nil
    if move != mainPill.inSidebar {
      if move, let sidebar = addressSidebar {
        sidebar.addSubview(mainPill.sidebarNavigation)
        sidebar.addSubview(mainPill)
        sidebar.addressBar = mainPill
        mainPill.rowClip = nil
        mainPill.ink = nil
        Self.look(mainPill, nil)
      } else {
        mainPill.layer?.backgroundColor = nil
        mainPill.layer?.cornerRadius = 0
        mainPill.sidebarNavigation.removeFromSuperview()
        addressSidebar?.addressBar = nil
        mainSegment.insertControl(mainPill, positioned: .above, relativeTo: rightChrome)
      }
      mainPill.inSidebar = move
    }
    // Keep the original key, tooltip, shortcut and hint anchor. Leave custom header buttons in their own row.
    let besideNavigation = move && shown.dewAgentInSidebar
    if besideNavigation != (mainPill.sidebarAgent != nil) {
      if besideNavigation {
        sidebarRow.leavesOut = [.builtIn(.dewAgent)]
        mainPill.sidebarNavigation.addSubview(sidebarDewAgent)
        sidebarDewAgent.isHidden = false
        mainPill.sidebarAgent = sidebarDewAgent
        // In the sidebar's ink from the frame it shows there (not the band's it came from).
        showSidebarDewAgent(shown, ink: nil, look: nil)
      } else {
        mainPill.sidebarAgent = nil
        sidebarDewAgent.removeFromSuperview()
        sidebarRow.leavesOut = []
      }
      mainPill.needsLayout = true
    }
    if mirror, let sidebar = addressSidebar {
      if focusedAddress == nil {
        mainPill.hostsExtensions = false
        sidePill?.hostsExtensions = false
        let pill = TitlePill(app: app, side: false, mirrorsFocus: true)
        pill.inSidebar = true
        sidebar.addSubview(pill)
        sidebar.addressBar = pill
        focusedAddress = pill
      }
      focusedAddress?.tab = shown.focusedTab.tab
    }
    if mainPill.tab !== mainTab { mainPill.tab = mainTab }
    let sideTab = split ? shown.sideTab.tab : nil
    if let sideTab {
      let pill = ensureSidePill()
      if pill.tab !== sideTab { pill.tab = sideTab }
    } else if let pill = sidePill, pill.tab != nil {
      pill.tab = nil
    }
    // The side row: an extension's side panel's title over its side card (`ExtensionSidePanelTitle`).
    // One that goes fades out in the next layout; a new one fades in there (`.transition(.opacity)`).
    if split, sideTab == nil, let id = shown.extensionSidePanelID {
      if extensionTitle?.id != id {
        if let old = extensionTitle { leavingTitles.append((old.view, old.fade)) }
        extensionTitle = ExtensionShellSlots.sidePanelTitle(app: app).map { view in
          view.isHidden = true
          view.clipsToBounds = true
          view.layer?.masksToBounds = true
          mainSegment.addSubview(view)
          return (id, view, OpacityTransition())
        }
      }
    } else if let old = extensionTitle {
      leavingTitles.append((old.view, old.fade))
      extensionTitle = nil
    }
    needsLayout = true
  }

  /// The row's top in the strip (TopBarView's `rowTop`).
  /// `DownloadsGlyph`: arrow.down.circle (a globe while the downloads show beside side pages), a progress bar under it
  /// while downloads run, in the accent the band's ink allows.
  private func lookDownloads(ink: ToolbarInk?, look: NSAppearance?) {
    guard shown.hasDownloads else { return }
    // A count of the downloads glyph's updates (perf harness, UIDownloadsGlyphTests): the glyph placed from what the
    // strip shows.
    DownloadsModel.glyphBodies += 1
    downloads.symbol = self.shown.downloadsGlobe ? "globe" : "arrow.down.circle"
    downloads.ink = ink
    downloads.progress = self.shown.downloadsProgress
    downloads.progressTint = Ink.accent(self.shown.accent, on: ink, appearance: look ?? effectiveAppearance)
  }

  /// A top bar button's laid-out size (here and the floating panel's header): its whole 35 pt
  /// (`Metrics.topBarButtonMaxWidth`) by 28, the most the top bar's stacks give it, not the glyph's own 29-33 pt
  /// (`intrinsicContentSize`, its ideal width). That is its hit area and where its glyph is centered
  /// (`ui/sidebar bottom`'s "Lazy Search not squeezed").
  static func buttonSize(_ button: TopBarButton) -> CGSize {
    CGSize(width: Metrics.topBarButtonMaxWidth, height: button.intrinsicContentSize.height)
  }

  /// Between the sidebar toggle and the sidebar's row (8 pt on the 4 pt ladder).
  static let leftRowGap: CGFloat = 8
  /// The narrowest sidebar whose row keeps its buttons whole (about 75 pt after the toggle), and folds what
  /// has no room into a "…". Narrower (down to the narrowest sidebar, 180 pt), what has no room hides, with no "…":
  /// Ask Dew keeps its glyph.
  static let wholeRowWidth: CGFloat = 210

  /// The left segment's buttons after the stoplights (TopBarLeftSegment's `buttons`, here and the floating panel's
  /// header): the sidebar toggle at `x`, then the sidebar's row ("Your buttons", `TopBarLeftSegment.row`): over a sidebar
  /// `width` wide at the segment's end (`HStack(spacing: 10) { toggle; HStack(spacing: 0) { Spacer(minLength: 0); row } }`,
  /// one gap after the toggle, the row offered all the room after it, so it folds only when short of it); on the band (`width` nil) just after the toggle,
  /// folding as it would over the sidebar at its saved width (`bandRoom`). Left out when it has nothing to show (and
  /// isn't being customized). Narrower than `wholeRowWidth`, what has no room hides, with no "…". Returns where the
  /// buttons end (the segment grows past `width` to keep them, `AtLeastWidthLayout`).
  static func placeSidebarRow(toggle: TopBarButton?, row: ButtonCluster, probe: NSView, x: CGFloat, rowTop: CGFloat,
                              width: CGFloat?, bandRoom: CGFloat, reserveBeforeRow: CGFloat = 0, put: (NSView, CGRect) -> Void) -> CGFloat {
    let rowHeight = Metrics.topBarRowHeight
    var end = x
    if let toggle {
      let size = buttonSize(toggle)
      put(toggle, CGRect(x: x, y: rowTop + (rowHeight - size.height) / 2, width: size.width, height: size.height))
      end += size.width
    }
    let showsRow = !row.state.items.isEmpty || row.state.editing
    let wasOverflow = row.showsOverflow
    row.showsOverflow = (width ?? .infinity) >= wholeRowWidth
    row.isHidden = !showsRow
    if showsRow {
      let rowX: CGFloat, rowWidth: CGFloat
      if let width {
        let room = width - Metrics.appMargin - end - leftRowGap - reserveBeforeRow
        rowWidth = row.fit(room: max(0, room))
        rowX = max(end + leftRowGap, width - Metrics.appMargin - rowWidth)
      } else {
        rowWidth = row.fit(room: bandRoom)
        rowX = end + (toggle == nil ? 0 : leftRowGap)
      }
      let nextFrame = CGRect(x: rowX, y: rowTop, width: rowWidth, height: rowHeight)
      let sizeChanged = abs(row.frame.width - nextFrame.width) > 0.5 || abs(row.frame.height - nextFrame.height) > 0.5
      put(row, nextFrame)
      if sizeChanged || row.needsLayout || wasOverflow != row.showsOverflow {
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
      }
      // On the band too it is as wide as its buttons (`AtMostWidthLayout`): the page's row follows them, its back button
      // never alone where the hidden sidebar would end.
      end = rowX + rowWidth
    }
    // The whole row takes drops while customizing (left of the first: before it).
    probe.frame = CGRect(x: x, y: rowTop, width: max(0, end - x), height: rowHeight)
    return end
  }

  /// The same action name on either side of the window.
  static func sidebarToggleTitle(_ app: AppState) -> String {
    let layout = app.layout
    guard layout.showLeftPanel else { return "Show sidebar" }
    return (!app.focus.focusMode || app.sidebarAddressSelected) && layout.leftPanelFloatingEnabled ? "Pin sidebar" : "Collapse sidebar"
  }

  /// The sidebar toggle's right-click menu (`TopBarLeftSegment.toggle`'s `.contextMenu`): Sidebar Position, its choices,
  /// a check on the one shown.
  static func sidebarPositionMenu(_ app: AppState) -> NSMenu {
    let shown = app.layout.sidebarPlacementShown
    return Menus.menu([.menu("Sidebar Position", SidebarPlacement.allCases.map { placement in
      .button(placement.title, checked: placement == shown) { [weak app] in app?.sidebarPlacement = placement }
    }), .button("Address bar in sidebar", checked: app.preferences.addressBarInSidebar) { [weak app] in
      guard let app else { return }
      app.setBoolPreference(.addressBarInSidebar, !app.preferences.addressBarInSidebar)
    }])
  }

  /// Give up surplus spacing before folding a label. Keep a full plate gap beside both actions.
  static func actionGap(_ width: CGFloat) -> CGFloat {
    let fraction = min(1, max(0, (width - 280) / (Metrics.sidebarDefaultWidth - 280)))
    return topBarButtonGap + ((leftRowGap - topBarButtonGap) * fraction).rounded()
  }

  /// Make Ask Dew compact before folding the two page controls.
  private func actionReserve(width: CGFloat, room: CGFloat) -> CGFloat {
    Self.actionReserve(width: width, room: room, actions: rightCluster, row: sidebarRow)
  }

  /// `actionReserve` for a header's own page actions and row: the docked column's and the floating panel's (one rule).
  static func actionReserve(width: CGFloat, room: CGFloat, actions: ButtonCluster, row: ButtonCluster) -> CGFloat {
    guard width >= Self.wholeRowWidth, !actions.state.items.isEmpty else { return 0 }
    let plate = Metrics.topBarButtonMaxWidth
    let pair = 2 * plate + Self.topBarButtonGap
    let minimum = row.state.items.isEmpty ? 0 : plate + Self.leftRowGap
    // Both header helpers already deducted leftRowGap once for the toggle.
    return (room >= pair + minimum ? pair : plate) + 2 * Self.actionGap(width) - Self.leftRowGap
  }

  /// How far a sidebar header holding the page's buttons has eased its margins down, 0 to 1, as its width nears the
  /// narrowest (crossing a single breakpoint made the lights jump under the pointer). The docked column's and the
  /// floating panel's alike, so one lands where the other showed.
  static func headerCrowding(width: CGFloat) -> CGFloat {
    max(0, 1 - max(0, width - Metrics.sidebarMinWidth) / 60)
  }

  /// The gap before and after a header's page actions at `crowded` (`headerCrowding`).
  static func headerActionGap(width: CGFloat, crowded: CGFloat) -> CGFloat {
    actionGap(width) - ((topBarButtonGap - 2) * crowded).rounded()
  }

  /// The right stoplights' inset from the window's edge, and their gap to what's before them, at `crowded`.
  static func headerRightLights(crowded: CGFloat) -> (inset: CGFloat, gap: CGFloat) {
    (stoplightsInset - ((stoplightsInset - 12) * crowded).rounded(), 12 - ((12 - Metrics.appMargin) * crowded).rounded())
  }

  /// The right-hand buttons beside the side page's row, folding into that row's "…": the most of them, the last-placed
  /// folding first, that fit `room` with the side page's button, which never folds (it opens and closes the side page,
  /// as in the right sidebar's header, `placePageActions`); with none of the others, it alone, even past the room.
  static func sideRowFold(_ cluster: ButtonCluster, room: CGFloat) -> ButtonFold {
    let items = cluster.state.items
    let others = items.filter { $0 != .builtIn(.splitScreen) }
    for keep in stride(from: others.count, through: 0, by: -1) {
      let kept = Set(ButtonLayout.fold(others, keep: keep).shown)
      let shown = items.filter { $0 == .builtIn(.splitScreen) || kept.contains($0) }
      let folded = others.filter { !$0.isSpace && !kept.contains($0) }
      if keep == 0 || cluster.wholeWidth(shown: shown, overflow: false, compact: false) <= room + 0.01 {
        return ButtonFold(shown: ButtonLayout.spacedOut(shown), folded: folded)
      }
    }
    return ButtonFold(shown: [], folded: [])
  }

  static func placePageActions(_ actions: ButtonCluster, start: CGFloat, end: CGFloat, width: CGFloat, rowTop: CGFloat,
                               visible: Bool, put: (NSView, CGRect) -> Void) {
    let room = max(0, end - start)
    // Keep Side Page visible when the other actions no longer fit.
    let pageOnly = !actions.state.editing && actions.state.items.contains(.builtIn(.splitScreen))
      && room < 2 * Metrics.topBarButtonMaxWidth + Self.topBarButtonGap
    actions.showsOverflow = !pageOnly && width >= Self.wholeRowWidth
    let fitted = pageOnly ? actions.show(ButtonFold(shown: [.builtIn(.splitScreen)], folded: [])) : actions.fit(room: room)
    let fits = visible && fitted > 0 && fitted <= room
    // Hidden by a Peek's cover meanwhile, it stays hidden (`ButtonCluster.cover`), placed all the same.
    actions.hiddenByLayout = !fits
    if fits {
      let x = actions.hasLeadingSidePage ? start : end - fitted
      actions.place(at: CGRect(x: x, y: rowTop, width: end - x, height: Metrics.topBarRowHeight), put: put)
      actions.layoutSubtreeIfNeeded()
    }
  }

  /// When the header holds page controls, the toggle follows them. Otherwise it starts the floating panel.
  static func placeRightSidebarHeader(toggle: TopBarButton, row: ButtonCluster, probe: NSView, minX: CGFloat, width: CGFloat,
                                      rowTop: CGFloat, trailingEdge: CGFloat? = nil,
                                      reserveBeforeRow: CGFloat = 0, actionGap: CGFloat? = nil, put: (NSView, CGRect) -> Void) {
    let rowHeight = Metrics.topBarRowHeight
    let toggleSize = buttonSize(toggle)
    let start = minX + rightToggleInset
    let rightEdge = trailingEdge ?? (minX + width - Metrics.appMargin)
    let toggleEnd = start + toggleSize.width
    let showsRow = !row.state.items.isEmpty || row.state.editing
    let wasOverflow = row.showsOverflow
    row.showsOverflow = width >= wholeRowWidth
    row.isHidden = !showsRow
    if showsRow {
      let room = max(0, rightEdge - toggleEnd - leftRowGap - reserveBeforeRow)
      let rowWidth = row.fit(room: max(0, room))
      let rowX = max(toggleEnd + leftRowGap, rightEdge - rowWidth)
      let nextFrame = CGRect(x: rowX, y: rowTop, width: rowWidth, height: rowHeight)
      let sizeChanged = abs(row.frame.width - nextFrame.width) > 0.5 || abs(row.frame.height - nextFrame.height) > 0.5
      put(row, nextFrame)
      if sizeChanged || row.needsLayout || wasOverflow != row.showsOverflow {
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
      }
    }
    let toggleX = actionGap.map { gap in
      max(start, (showsRow ? row.frame.minX - gap : rightEdge) - toggleSize.width)
    } ?? start
    put(toggle, CGRect(x: toggleX, y: rowTop + (rowHeight - toggleSize.height) / 2, width: toggleSize.width, height: toggleSize.height))
    let end = showsRow ? row.frame.maxX : toggleX + toggleSize.width
    probe.frame = CGRect(x: toggleX, y: rowTop, width: end - toggleX, height: rowHeight)
  }

  /// Hidden right sidebar's inline buttons on the page band: Ask Dew's row at the far right (`maxX`), with the sidebar
  /// toggle `leftRowGap` before it so the page buttons can sit at the uniform `topBarButtonGap` before the toggle
  /// (2026-12-07). Returns the toggle's `minX`.
  @discardableResult
  static func placeRightSidebarInline(toggle: TopBarButton, row: ButtonCluster, probe: NSView, maxX: CGFloat, bandRoom: CGFloat,
                                      rowTop: CGFloat, put: (NSView, CGRect) -> Void) -> CGFloat {
    let rowHeight = Metrics.topBarRowHeight
    let toggleSize = buttonSize(toggle)
    let showsRow = !row.state.items.isEmpty || row.state.editing
    let wasOverflow = row.showsOverflow
    row.showsOverflow = true
    row.isHidden = !showsRow
    var toggleMaxX = maxX
    if showsRow {
      let rowWidth = row.fit(room: bandRoom)
      let rowX = maxX - rowWidth
      let nextFrame = CGRect(x: rowX, y: rowTop, width: rowWidth, height: rowHeight)
      let sizeChanged = abs(row.frame.width - nextFrame.width) > 0.5 || abs(row.frame.height - nextFrame.height) > 0.5
      put(row, nextFrame)
      if sizeChanged || row.needsLayout || wasOverflow != row.showsOverflow {
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
      }
      toggleMaxX = rowX - leftRowGap
    }
    let toggleX = toggleMaxX - toggleSize.width
    put(toggle, CGRect(x: toggleX, y: rowTop + (rowHeight - toggleSize.height) / 2, width: toggleSize.width, height: toggleSize.height))
    probe.frame = CGRect(x: toggleX, y: rowTop, width: max(0, maxX - toggleX), height: rowHeight)
    return toggleX
  }

  /// The sidebar's row's room on the band (`TopBarLeftSegment.bandRoom`): what it would have over the sidebar at its saved
  /// width, after the window's buttons, the toggle and their spacing.
  static func bandRoom(savedWidth: CGFloat, fullScreen: Bool) -> CGFloat {
    let lights = fullScreen ? 0 : CGFloat(3) * Metrics.stoplightSize + 2 * Metrics.stoplightSpacing + lightsGap
    return max(0, savedWidth - (fullScreen ? edgeInset : stoplightsInset) - lights - Metrics.topBarButtonMaxWidth - leftRowGap - Metrics.appMargin)
  }

  /// The side page's pill's least room in split screen, before the buttons after it fold (`TopBarView.sidePillReserve`).
  nonisolated static let sidePillReserve: CGFloat = 120

  /// The row's top in the bar: under the card's top (the margin, or a strip's 4 pt gap), centered in the rest of the
  /// bar's height, the column's row then lifted (`Metrics.topBarRowLift`): 3 pt under the window's margin and 5 pt above
  /// the band's end, the stoplights' center 26 pt down as in macOS's unified toolbar (edge to edge, with no margin: 7 pt and 9 pt). With a
  /// strip the slim row stays centered in its 36 pt band, 3 pt above and below.
  static func rowTop(_ geometry: ShellGeometry) -> CGFloat {
    let gap = geometry.topBarCardGap
    let lift = geometry.topBarLeftLightsOnly ? 0 : Metrics.topBarRowLift
    return (gap + (geometry.topBar.height - gap - Metrics.topBarRowHeight) / 2).rounded() - lift
  }

  /// A control's appearance: its band's color scheme (nil: the window's), set only when it changes (setting it lays
  /// the view out again).
  private static func look(_ view: NSView, _ appearance: NSAppearance?) {
    if view.appearance?.name != appearance?.name { view.appearance = appearance }
  }

  /// TopBarView's `leftSegmentWay`: with a docked sidebar it slides with it (taking over from the floating panel's header,
  /// it fades in from the card's stoplights' place); without one it's wiped with the page's row, or leaves past the
  /// leading edge.
  private func leftWay(_ geometry: ShellGeometry, docked: Bool) -> TopBarSegment.Way {
    let slide = -(geometry.dockedSidebarColumn.maxX + Sidebar.shadowReach)
    if docked, panelWasShown {
      return .handoff(shift: shown.fullScreen ? 0 : Self.cardStoplightsInset - Self.stoplightsInset, slide: slide)
    }
    if docked { return .slide(slide) }
    return geometry.showsTopBarMainSegment
      ? .wipe(TopBarSegment.wipeRange(fullScreen: shown.fullScreen, edgeToEdge: geometry.input.edgeToEdge)) : .moveLeading
  }

  /// Each segment's liveness as its tooltips last followed it (`tipsFollowSegments`).
  private var tipsSidebarButtonsLive = false
  private var tipsRightClusterLive = false

  /// A tooltip already up goes when its segment is covered or starts leaving (its gate is only read as one opens; the
  /// page row's buttons stay drawn under the wipe until it ends): `.onChange(of: hidden)`'s dismiss, once per change.
  /// The dismiss reads and writes the tooltips' observable state, so it runs after the layout, not in it.
  private func tipsFollowSegments() {
    let buttons = sidebarButtonsLive, cluster = rightClusterLive
    let buttonsWent = tipsSidebarButtonsLive && !buttons, clusterWent = tipsRightClusterLive && !cluster
    // Ask Dew's tag follows the sidebar buttons' segment (it registers with Tips, so after the layout too).
    if buttons != tipsSidebarButtonsLive { DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.tagDewAgent() } } }
    tipsSidebarButtonsLive = buttons
    tipsRightClusterLive = cluster
    guard buttonsWent || clusterWent else { return }
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        // Still gone (not back within the turn).
        if buttonsWent, !self.sidebarButtonsLive { self.toolTips.prefix(Self.leftTipCount).forEach { $0.dismiss() } }
        if clusterWent, !self.rightClusterLive { self.toolTips.dropFirst(Self.leftTipCount).forEach { $0.dismiss() } }
      }
    }
  }

  override func layout() {
    super.layout()
    guard let geometry else { return }
    // A focus change's curves, unless this layout has its own (the shell's change).
    var refocusSet = (layout: false, crossfade: false)
    if let refocus = refocusMotion {
      refocusMotion = nil
      if layoutMotion == nil, let motion = refocus.layout { layoutMotion = motion; refocusSet.layout = true }
      if pinsCrossfade == nil, let crossfade = refocus.crossfade { pinsCrossfade = crossfade; refocusSet.crossfade = true }
    }
    defer {
      if refocusSet.layout { layoutMotion = nil }
      if refocusSet.crossfade { pinsCrossfade = nil }
    }
    defer { laidSidebarVisible = geometry.input.sidebarVisible }
    let s = shown
    let t = tints
    let rowTop = Self.rowTop(geometry)
    let rowHeight = Metrics.topBarRowHeight
    let mainInk = t.mainInk
    // The band's tint: the controls on a card's band take its color scheme (nil: the window's), so a light page's band
    // in the Dark theme has dark ink (drawn in the window's appearance it was white on white).
    let mainLook = t.mainScheme?.appearance
    let sidebarVisible = geometry.topBarLeftSegmentWidth != nil

    leftSegment.frame = bounds
    marginChrome.isHidden = geometry.margin <= 0
    marginChrome.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, geometry.margin))
    mainSegment.frame = bounds
    // A segment coming back lays its controls out at their places at once: only the segment itself moves in. While it
    // was gone, its layout was left as it last was.
    let motion = layoutMotion
    defer { layoutMotion = motion }
    let leftArriving = geometry.showsTopBarLeftSegment && !leftSegment.isShown
    let mainArriving = geometry.showsTopBarMainSegment && !mainSegment.isShown

    // The stoplights stay with the page when the address is in the top bar.
    let onRight = geometry.input.sidebarOnRight
    // The right column's segment holds its controls while it slides out with the column (`holdRightColumn`).
    let rightShows = geometry.showsTopBarSidebarSegment && geometry.topBarSidebarSegmentWidth != nil && !heldUnderPanel
    let held = holdRightColumn(geometry, shows: rightShows, motion: motion)
    let rightColumnWidth = geometry.topBarSidebarSegmentWidth ?? held?.width
    if let width = geometry.topBarSidebarSegmentWidth { laidRightColumnWidth = width }
    let inline = onRight && (rightColumnWidth == nil || heldUnderPanel)
    let home: ButtonsHome = !onRight ? .left : inline ? .inline : .sidebar
    let buttonsSlideHome = buttonsHome == .inline && home == .sidebar
    // The right column's segment comes in with the docked sidebar. Opened from off screen with its buttons nowhere in
    // sight (the top bar hidden, as in Focus), it slides in from past the window's edge with the sidebar, its controls at
    // their places in it: the left segment's `.slide`, mirrored. Its buttons on screen on the page's row glide over and it
    // shows at once; so it does coming back while it fades out, or from the floating panel.
    let rightSlidesIn = rightShows && motion != nil && !laidSidebarVisible && sidebarSegment.isHidden
      && !(buttonsHome == .inline && mainSegment.isLive)
    // The column's segment arriving: what's laid out in it goes to its place at once, only the segment moving in.
    let columnArriving = onRight ? rightSlidesIn : leftArriving
    if home != buttonsHome { fadeSidebarButtons(motion) { moveSidebarButtons(to: home) } }
    sidebarToggle.setAccessibilityLabel(s.toggleTitle)
    sidebarToggle.symbol = s.toggleSymbol
    sidebarToggle.chosen = s.toggleIcon
    // Not once the island has them, even while a column that held them still slides: it places them itself.
    let dockLightsInRightSidebar = s.stoplightPlacement != .island && (held?.lights ?? (s.stoplightPlacement == .rightSidebar)) && buttonsHome == .sidebar && rightColumnWidth != nil
    // Not while the left segment or the right column still holds the page's buttons as it leaves (`leftKeepsCluster`,
    // `rightHold`): the floating panel is off screen then (hidden into Focus), and its header takes them once that's over.
    let leftKeeps = keepClusterInLeavingLeft(geometry, motion: motion)
    let floatingHeader = geometry.sidebarPanel != nil && s.addressInSidebar && held == nil && !leftKeeps
      ? addressSidebar?.panelHeader : nil
    // Docking in place, the panel's header is the one in sight until it lands (`heldUnderPanel`): it keeps the page's
    // buttons and Ask Dew beside navigation as it showed them, so nothing in it moves or doubles while it glides.
    let panel = floatingHeader ?? (heldUnderPanel && s.addressInSidebar ? addressSidebar?.panelHeader : nil)
    // (On the right it holds only the stoplights: not while the sliding column still has them.)
    let showsLeft = floatingHeader == nil && geometry.showsTopBarLeftSegment && s.stoplightPlacement == .left && !(onRight && s.fullScreen)
      && !(onRight && held?.lights == true)
    let covered = (geometry.sidebarPanelShown || heldUnderPanel) && !onRight
    layoutMotion = leftArriving ? nil : motion
    var rowEnd: CGFloat = 0
    // With a strip the sidebar's buttons are the strip's (`StripRow`), with only the stoplights at the bottom.
    let lightsOnly = geometry.topBarLeftLightsOnly
    holdButtonsInStrip(geometry.stripHoldsTopBarButtons)
    let inStrip = stripHoldsButtons
    // Behind a Peek the page's row and the page's buttons fade out on the Peek's own spring (its shadow's, `RootView`) and
    // take no clicks from its first frame; as it closes they fade back in where they are. They used to hide at once.
    let peekMotion = s.peek != laidPeek && AnimationPolicy.app.enabled
      ? AnimationPolicy.app(.spring(response: PeekSpring.response, dampingFraction: PeekSpring.dampingFraction)) : nil
    laidPeek = s.peek
    mainSegment.setCovered(s.peek, motion: peekMotion, hidesContent: true)
    // Its controls hidden once that fade ends (the next layout): the page's extensions stop being hosted, so no icon or
    // puzzle reports a frame for a popup to hang from under the Peek. Hosted again as it comes back, under its fade in.
    let peekHid = s.peek && mainSegment.contentHiddenByCover
    let dockClusterInRightSidebar = buttonsHome == .sidebar && rightColumnWidth != nil && !inStrip
    let dockLeft = sidebarVisible && s.addressInSidebar && !inStrip
    // Ease the margins down as room runs out. Crossing a single breakpoint made the lights jump under the pointer.
    let crowded = (dockLeft || dockClusterInRightSidebar) ? Self.headerCrowding(width: geometry.input.sidebarWidth) : 0
    let (lightsInset, rightLightsGap) = Self.headerRightLights(crowded: crowded)
    let lightsGap = Self.lightsGap - ((Self.lightsGap - Metrics.appMargin) * crowded).rounded()
    moveRightCluster(to: dockClusterInRightSidebar ? .sidebar : dockLeft || leftKeeps ? .left : .inline, panel: panel, motion: motion)
    let homeForLights: AppState.StoplightPlacement = dockLightsInRightSidebar ? .rightSidebar : .left
    moveLights(to: s.stoplightPlacement == .island ? .island : homeForLights)
    switch buttonsHome {
    case .left: sidebarRow.editable = showsLeft && !covered && !lightsOnly
    case .sidebar: sidebarRow.editable = geometry.showsTopBarSidebarSegment && rightColumnWidth != nil && !heldUnderPanel
    case .inline: sidebarRow.editable = geometry.showsTopBarMainSegment && !geometry.sidebarPanelShown && !heldUnderPanel
    }
    if showsLeft, onRight || lightsOnly {
      if lightsOnly {
        sidebarToggle.isHidden = true
        sidebarRow.isHidden = true
      }
      let x = s.fullScreen ? Self.stoplightsInset : Self.cardStoplightsInset
      lights.isHidden = s.fullScreen
      let size = lights.intrinsicContentSize
      put(lights, CGRect(x: x, y: rowTop + (rowHeight - size.height) / 2, width: size.width, height: size.height))
      Self.look(lights, mainLook)
      rowEnd = x + size.width + 5
    } else if showsLeft {
      var x = s.fullScreen ? Self.edgeInset : sidebarVisible ? lightsInset : Self.cardStoplightsInset
      lights.isHidden = s.fullScreen || geometry.topBarStoplightsInStrip
      if !s.fullScreen {
        let size = lights.intrinsicContentSize
        put(lights, CGRect(x: x, y: rowTop + (rowHeight - size.height) / 2, width: size.width, height: size.height))
        x = lights.frame.maxX + lightsGap
      }
      let segmentInk = sidebarVisible ? nil : mainInk
      let segmentLook = sidebarVisible ? nil : mainLook
      Self.look(lights, segmentLook)
      sidebarToggle.isHidden = false
      sidebarToggle.ink = segmentInk
      Self.look(sidebarToggle, segmentLook)
      sidebarRow.ink = segmentInk
      Self.look(sidebarRow, segmentLook)
      showSidebarDewAgent(s, ink: segmentInk, look: segmentLook)
      sidebarRow.layoutMotion = layoutMotion
      rowEnd = Self.placeSidebarRow(toggle: sidebarToggle, row: sidebarRow, probe: sidebarProbe, x: x,
                                    rowTop: rowTop, width: geometry.topBarLeftSegmentWidth,
                                    bandRoom: Self.bandRoom(savedWidth: s.savedSidebarWidth, fullScreen: s.fullScreen),
                                    reserveBeforeRow: dockLeft ? actionReserve(width: geometry.input.sidebarWidth,
                                      room: geometry.input.sidebarWidth - Metrics.appMargin - x - Self.buttonSize(sidebarToggle).width - Self.leftRowGap) : 0,
                                    put: put)
    }

    // Hidden sidebar: Ask Dew's pill right edge + 5 pt plate gap + 10.5 pt `<` inset = 16 pt exact visual group gap.
    let leftWidth = showsLeft ? max(geometry.topBarLeftSegmentWidth ?? 0, rowEnd + (sidebarVisible ? Metrics.appMargin : 5)) : 0
    if showsLeft {
      // Beside a strip's rail, its drag surface starts at the card's edge: the rail's tiles keep their clicks.
      let chromeStart = geometry.topBarStoplightsInStrip ? max(0, geometry.mainCard.minX - geometry.topBar.minX) : 0
      put(leftChrome, CGRect(x: chromeStart, y: 0, width: max(0, leftWidth - chromeStart), height: bounds.height))
      laidLeftWidth = leftWidth
    }
    // How it comes and goes: the way of the update that brings it, kept until it goes; it leaves by the last way it showed in.
    let way = leftWay(geometry, docked: sidebarVisible)
    if showsLeft {
      if leftArrived == nil { leftArrived = way }
      leftLeaving = way
    }
    layoutMotion = motion
    let fade = layoutFade
    // On the right it holds only the stoplights: when the right column (its docked header or the panel's) takes them, it
    // goes at once as they show there, so no frame has two sets.
    let lightsTaken = !showsLeft && onRight && s.stoplightPlacement != .left
    // Reduce Motion: it crossfades in and out in place (design rule M7).
    leftSegment.show(showsLeft, way: fade != nil ? .fade : showsLeft ? (leftArrived ?? way) : leftLeaving, width: laidLeftWidth,
                     motion: lightsTaken ? nil : fade ?? motion)
    if !showsLeft { leftArrived = nil }
    // Covered by the panel fades on the change's curve only while it shows: one coming in or gone is at once covered or
    // not, so a handoff doesn't fade in twice. A segment leaving keeps the opacity it last showed with; one gone takes
    // it on its next arrival.
    if showsLeft { leftSegment.setCovered(covered, motion: leftArriving ? nil : fade ?? motion) }
    panelWasShown = covered
    // A cut left by a wipe that outlasted the arrival that turned it back goes once nothing moves it.
    leftSegment.settle()
    mainSegment.settle()
    // Only reserve room for the stoplights when they are in this header.
    let actionGap = Self.headerActionGap(width: geometry.input.sidebarWidth, crowded: crowded)
    sidebarSegment.frame = bounds
    layoutMotion = columnArriving ? nil : motion
    if buttonsHome == .sidebar, let width = rightColumnWidth {
      let colMinX = bounds.width - width
      put(sidebarChrome, CGRect(x: colMinX, y: 0, width: width, height: bounds.height))
      sidebarToggle.isHidden = false
      fadeSidebarButtons(layoutMotion) {
        sidebarToggle.ink = nil
        sidebarRow.ink = nil
        for view in [sidebarToggle, sidebarRow, sidebarDewAgent] as [NSView] { Self.look(view, nil) }
      }
      DewAgentButton.show(sidebarDewAgent, active: s.dewAgentActive, rewording: s.rewording, ink: nil,
                          appearance: effectiveAppearance)
      sidebarRow.layoutMotion = layoutMotion
      var rightEdge = colMinX + width - Metrics.appMargin
      if dockLightsInRightSidebar { lights.isHidden = s.fullScreen }
      if dockLightsInRightSidebar && !s.fullScreen {
        let lightsSize = lights.intrinsicContentSize
        let lightsX = bounds.width - lightsInset - lightsSize.width
        put(lights, CGRect(x: lightsX, y: rowTop + (rowHeight - lightsSize.height) / 2, width: lightsSize.width, height: lightsSize.height))
        Self.look(lights, nil)
        rightEdge = lightsX - rightLightsGap
      }
      let reserve = actionReserve(width: width, room: rightEdge - colMinX - Self.rightToggleInset
        - Self.buttonSize(sidebarToggle).width - Self.leftRowGap)
      Self.placeRightSidebarHeader(toggle: sidebarToggle, row: sidebarRow, probe: sidebarProbe, minX: colMinX, width: width,
                                   rowTop: rowTop, trailingEdge: rightEdge, reserveBeforeRow: reserve, actionGap: actionGap, put: put)
    }
    rightCluster.sidePageLeads = onRight
    // On the right with the address on top, the floating panel's header shows its own copies of the page's buttons where
    // the docked header has them (`PanelHeader.showsOwnActions`), and the bar's fade out under it on the change's curve,
    // as the left segment does under a floating left panel (`setCovered`); nothing in the page's row moves.
    let ownActionsInPanel = onRight && !s.addressInSidebar && !inStrip
    addressSidebar?.panelHeader.showsOwnActions = ownActionsInPanel
    let clusterUnderPanel = ownActionsInPanel && clusterHome == .inline && (geometry.sidebarPanelShown || heldUnderPanel)
    if let panel {
      configureRightButtons(shown: s, ink: nil, look: nil, motion: nil)
      DewAgentButton.show(sidebarDewAgent, active: s.dewAgentActive, rewording: s.rewording, ink: nil,
                          appearance: effectiveAppearance)
      panel.agentBesideNavigation = mainPill.sidebarAgent != nil
      panel.needsLayout = true
    } else if clusterHome != .inline, !leftKeeps {
      configureRightButtons(shown: s, ink: nil, look: nil, motion: layoutMotion)
      rightCluster.editable = true
      let width = geometry.input.sidebarWidth
      rightCluster.layoutMotion = layoutMotion
      let start = onRight ? bounds.width - width + Self.rightToggleInset : sidebarToggle.frame.maxX + actionGap
      let end = onRight ? sidebarToggle.frame.minX - Self.topBarButtonGap
        : (sidebarRow.isHidden ? width - Metrics.appMargin : sidebarRow.frame.minX - actionGap)
      Self.placePageActions(rightCluster, start: start, end: end, width: width, rowTop: rowTop, visible: true, put: put)
    }
    // In the left segment or the right column (the floating panel's header keeps them, as it did).
    rightCluster.cover((s.peek && panel == nil && clusterHome != .inline) || clusterUnderPanel,
                       motion: clusterUnderPanel != rightCluster.covered && !s.peek ? fade ?? motion : peekMotion)
    layoutMotion = motion
    sidebarFade.show(sidebarSegment, rightShows || held != nil, animation: fade ?? (buttonsSlideHome || rightSlidesIn ? nil : motion))
    if rightSlidesIn, let layer = sidebarSegment.layer {
      // As far as the sidebar comes (`Sidebar.place`'s hidden place, past the edge with its shadow), on its curve.
      let slide = geometry.input.windowSize.width + Sidebar.shadowReach - geometry.dockedSidebarColumn.minX
      LayerMotion.set(layer, "sublayerTransform.translation.x", to: slide, animation: nil)
      LayerMotion.set(layer, "sublayerTransform.translation.x", to: 0, animation: motion)
    }
    if island == nil {
      let live = dockLightsInRightSidebar ? sidebarSegmentLive : leftSegment.isLive && !geometry.topBarStoplightsInStrip
      lights.zoomActive = live && !s.fullScreen
    }
    // The page's row and the right-hand buttons: wiped from the top as they come and go (`TopBarWipe`). Leaving, they keep
    // their last layout under the wipe.
    let wipe = TopBarSegment.wipeRange(fullScreen: s.fullScreen, edgeToEdge: geometry.input.edgeToEdge)
    mainSegment.show(geometry.showsTopBarMainSegment, way: fade != nil ? .fade : .wipe(wipe), width: bounds.width, motion: fade ?? layoutMotion)
    tipsFollowSegments()
    for chrome in [leftChrome, mainChrome, rightChrome, sidebarChrome] {
      chrome.alwaysShowTopBar = s.alwaysShowTopBar
      chrome.offersAlwaysShowTopBar = s.offersAlwaysShowTopBar
    }
    if mainPill.inSidebar {
      sidePill?.hostsExtensions = false
      mainPill.hostsExtensions = true
      mainPill.externalHostsOverflow = false
      mainPill.isHidden = false
    }
    let mainMaxX = geometry.mainCard.maxX - geometry.topBar.minX
    let previousMainMaxX = laidMainMaxX ?? mainMaxX
    laidMainMaxX = mainMaxX
    // Each page's row is cut at its card's edges, on the shell's curve. While the cards' edge moves (a side card sliding
    // in or out), the side row's buttons are uncovered and wiped at their places by its card's edge, not faded, and
    // pinned extensions handed between the rows stay where they are under the old row's cut (`TitlePill.wipeRowClip`).
    // With no edge moving (a side view turning into a page in an open panel), as before. Behind a Peek, at once.
    // On the shell's own curve: a segment coming in lays its controls out at once (`layoutMotion` nil), and the side row is
    // still uncovered by its card's edge as it comes.
    let wipes = motion != nil && AnimationPolicy.app.enabled && !s.peek && abs(mainMaxX - previousMainMaxX) > 0.5
    let edgeMotion: Animation? = wipes ? motion : nil
    let clipVertical = max(0, min(rowTop, bounds.height - rowTop - rowHeight))
    /// The side row and an extension's side panel's title as their card slides out: wiped where they rest by its left
    /// edge (past the window's edge at least as far as the main card's edge moves), hidden once the move is over.
    let windowRight = (superview?.bounds.width ?? bounds.width) - geometry.topBar.minX
    let away = max(mainMaxX + ShellGeometry.handleColumn, windowRight)
    // The side card going (split screen closing): what's over it goes with its edge. Otherwise, as before.
    let sideCardGoes = wipes && geometry.sideCard == nil
    func wipeSideRowAway(keepRow: Bool, keepTitle: Bool) {
      if let sidePill, !keepRow, sidePill.rowFade.isShown(sidePill) {
        let edge = away - sidePill.frame.minX
        sidePill.wipeRowClip(from: nil, to: CGRect(x: edge, y: -clipVertical, width: max(0, sidePill.bounds.width - edge),
                                                   height: rowHeight + 2 * clipVertical), motion: edgeMotion)
        sidePill.rowFade.show(sidePill, false, animation: edgeMotion, fades: false)
      }
      if let title = extensionTitle, !keepTitle, title.fade.isShown(title.view) {
        Self.cutAtCardEdge(title.view, from: previousMainMaxX + ShellGeometry.handleColumn - title.view.frame.minX,
                           to: away - title.view.frame.minX, motion: edgeMotion)
        title.fade.show(title.view, false, animation: edgeMotion, fades: false)
      }
    }
    /// Extensions' side panel titles leaving (`updateRows` takes the title away as split screen ends, before this
    /// layout): wiped by the side card's edge as it goes, else faded where they are; out of the view tree after.
    func letTitlesGo() {
      for leaving in leavingTitles {
        let gone: () -> Void = { [weak view = leaving.view] in
          DispatchQueue.main.async { MainActor.assumeIsolated { view?.removeFromSuperview() } }
        }
        if sideCardGoes, !leaving.view.isHidden {
          Self.cutAtCardEdge(leaving.view, from: previousMainMaxX + ShellGeometry.handleColumn - leaving.view.frame.minX,
                             to: away - leaving.view.frame.minX, motion: edgeMotion)
          leaving.fade.show(leaving.view, false, animation: edgeMotion, fades: false, gone: gone)
        } else {
          // Hidden at once or once faded; taken out of the view tree after this layout, not during it.
          leaving.fade.show(leaving.view, false, animation: leaving.view.isHidden ? nil : layoutMotion, gone: gone)
        }
      }
      leavingTitles.removeAll()
    }
    guard geometry.showsTopBarMainSegment else {
      // The page's segment going with the side card (the address in the sidebar): the side row still goes with its card.
      if sideCardGoes { wipeSideRowAway(keepRow: false, keepTitle: false) }
      letTitlesGo()
      return
    }
    layoutMotion = mainArriving ? nil : motion
    // Right-hand buttons: on the main band, or the side card's while split screen is open; 15 pt from the right edge.
    // Behind a Peek (covered, above) the band under them takes no drag or double-click zoom either.
    mainChrome.isHidden = s.peek
    rightChrome.isHidden = s.peek
    let sideInk = t.sideInk
    let sideLook = t.sideScheme?.appearance
    let split = geometry.sideCard != nil && !geometry.input.rightPanelOverlay
    let inlineEnd = bounds.width - Self.edgeInset
    var end = rightColumnWidth.map { bounds.width - $0 - (clusterInSidebar ? Self.cardInset : Self.rightBoundaryInset) }
      ?? (onRight ? inlineEnd : bounds.width - geometry.margin - Self.rightCardInset)
    let sideMinX = mainMaxX + ShellGeometry.handleColumn
    let onSide = split
    let rightInk = onSide ? sideInk : mainInk
    let rightLook = onSide ? sideLook : mainLook
    let inlineInk = split ? sideInk : mainInk
    let inlineLook = split ? sideLook : mainLook
    if !clusterInSidebar {
      configureRightButtons(shown: s, ink: rightInk, look: rightLook, motion: layoutMotion)
    }
    inlineCovered = false
    if buttonsHome == .inline, panel != nil {
      sidebarToggle.isHidden = true
      sidebarRow.isHidden = true
    } else if buttonsHome == .inline {
      sidebarToggle.isHidden = false
      inlineCovered = geometry.sidebarPanelShown || heldUnderPanel
      fadeSidebarButtons(layoutMotion) {
        sidebarToggle.ink = inlineInk
        sidebarRow.ink = inlineInk
        for view in [sidebarToggle, sidebarRow] as [NSView] { Self.look(view, inlineLook) }
      }
      showSidebarDewAgent(s, ink: inlineInk, look: inlineLook)
      sidebarRow.layoutMotion = layoutMotion
      if !heldUnderPanel {
        let toggleX = Self.placeRightSidebarInline(toggle: sidebarToggle, row: sidebarRow, probe: sidebarProbe, maxX: inlineEnd,
                                                   bandRoom: Self.bandRoom(savedWidth: s.savedSidebarWidth, fullScreen: s.fullScreen),
                                                   rowTop: rowTop, put: put)
        end = toggleX - Self.topBarButtonGap
      }
      for view in [sidebarToggle, sidebarRow] as [NSView] {
        LayerMotion.set(view.layer!, "opacity", to: inlineCovered ? 0 : 1, animation: layoutMotion)
      }
    }
    // Split-screen workspace extensions anchor at the rightmost pane (10 pt before `rightCluster`) so the puzzle never
    // jumps to the middle of the window; extreme-narrow guards keep overflow and puzzle reachable on the side band.
    let cardLeft = geometry.mainCard.minX - geometry.topBar.minX
    let plate = Metrics.topBarButtonMaxWidth
    let hasInstalledExt = s.hasInstalledExtensions && focusedAddress == nil
    let splitSideTab = split ? sidePill?.tab : nil
    let splitMainStart = lightsOnly
      ? max(showsLeft ? leftWidth : 0, cardLeft + Self.stripRowLeading)
      : (showsLeft ? leftWidth + (sidebarVisible ? Self.cardInset : 0) : cardLeft + Self.cardInset)
    let splitMainEnd = mainMaxX - Self.cardInset
    let splitMainUsable = max(0, splitMainEnd - splitMainStart)
    let splitSideStart = sideMinX + Self.cardInset
    let splitSideBandWidth = max(0, end - mainMaxX)
    let moveMainOverflowToSide = split && mainPill.tab != nil && splitMainUsable + 0.5 < plate
    // The pinned extensions are the focused page's (a click on one acts on it): the side page's row has them while it has
    // the focus, the main page's otherwise. A right panel showing no page (the Extensions manager, Downloads, Ask Dew)
    // leaves the page's pill the only one: the main row keeps them. A row too narrow for them folds them into its "…"
    // (`TitlePill`). With the address in the sidebar for both pages, the sidebar's address (`focusedAddress`) has them.
    let sideFocused = splitSideTab != nil && s.focusedTab.tab === splitSideTab
    let mainHostsSplitExt = split && mainPill.tab != nil && focusedAddress == nil && !sideFocused
    // Room for the side-band slot of the main page's "…" (an extreme-narrow main page).
    let reservedWidth: CGFloat = moveMainOverflowToSide ? plate + Self.groupGap : 0
    func clusterRoom(reserved: CGFloat) -> CGFloat {
      if split {
        return splitSideBandWidth - ShellGeometry.handleColumn - Self.cardInset - Self.groupGap - reserved - (s.splitShowsSide ? Self.sidePillReserve : 0)
      }
      let start = showsLeft ? leftWidth : 0
      let minimum = mainPill.tab == nil ? 0 : (sidebarVisible ? Self.cardInset : 0) + Self.groupGap + s.mainPillMinimum + (split ? reserved : 0)
      return end - start - minimum
    }
    // A docked strip on screen has them (`stripHoldsTopBarButtons`), or a docked right sidebar holds them beside Ask Dew.
    let noTrailingCluster = inStrip || clusterInSidebar
    var clusterWidth: CGFloat = 0
    var right = end
    // A page's row's "…" holds the buttons only while they fold right after it (below); moved into a sidebar's header, or
    // anywhere else, they're theirs again.
    var barFolded: [ButtonLayout.Item] = []
    var barRow: TitlePill?
    if !clusterInSidebar {
      rightCluster.editable = !inStrip
      rightCluster.layoutMotion = layoutMotion
      let room = max(0, clusterRoom(reserved: reservedWidth))
      // Right after a page's row (the side page's in split screen, the page's with one page): one "…" for both, the row's.
      // The buttons fold into it and draw no "…" of their own; in split screen never the side page's button, which opens
      // and closes the side page. While customizing each keeps its own "…", its own drop area.
      let rowBefore: TitlePill? = split ? (s.splitShowsSide ? sidePill : nil)
        : (s.addressInSidebar || mainPill.inSidebar ? nil : mainPill)
      if !inStrip, !rightCluster.state.editing, let row = rowBefore, row.tab != nil {
        rightCluster.showsOverflow = false
        if split {
          let fold = Self.sideRowFold(rightCluster, room: room)
          clusterWidth = rightCluster.show(fold)
          barFolded = fold.folded
        } else {
          clusterWidth = rightCluster.fit(room: room)
          barFolded = rightCluster.folded
        }
        barFolded = ButtonOverflowList.browserMenu(barFolded, app: app)
        barRow = row
      } else {
        rightCluster.showsOverflow = true
        clusterWidth = inStrip ? 0 : rightCluster.fit(room: room)
      }
      // Given to the strip or taken back from it, as the strip slides in or out with its own set: fades out where it is, or
      // in at its place, on the change's curve. It hid and showed at once.
      // Not while it's covered under the floating panel: hidden once its cover's fade ends, it read as not shown here and
      // came back whole under the panel (and slid across as the panel docked).
      if !rightCluster.covered { stripFade.show(rightCluster, !inStrip, animation: layoutMotion) }
      if !inStrip {
        right = end - clusterWidth
        let nextFrame = CGRect(x: right, y: rowTop, width: clusterWidth, height: rowHeight)
        let sizeChanged = abs(rightCluster.frame.width - nextFrame.width) > 0.5 || abs(rightCluster.frame.height - nextFrame.height) > 0.5
        rightCluster.place(at: nextFrame, put: put)
        if sizeChanged || rightCluster.needsLayout || layoutMotion != nil {
          rightCluster.needsLayout = true
          rightCluster.layoutSubtreeIfNeeded()
        }
      }
    }
    sidePill?.barFolded = barRow != nil && barRow === sidePill ? barFolded : []
    mainPill.barFolded = barRow === mainPill ? barFolded : []
    // The main page's "…" in the side band (an extreme-narrow main page).
    var sideEndBeforeCluster = right
    if moveMainOverflowToSide {
      let btn = sideBandMainOverflow ?? {
        let b = TopBarButton(symbol: "ellipsis", identifier: "topbar.overflow.titleBar.sideBand")
        b.usesPlateStyle = true
        b.setAccessibilityLabel("More main page buttons")
        b.action = { [weak self, weak b] in if let self, let b { self.mainPill.toggleOverflow(from: b) } }
        mainPill.onOverflowOpenChange = { [weak self] open in self?.sideBandMainOverflow?.isOpen = open }
        mainSegment.addSubview(b)
        sideBandMainOverflow = b
        return b
      }()
      btn.isHidden = false
      btn.ink = rightInk
      btn.isOpen = mainPill.isOverflowOpen
      Self.look(btn, rightLook)
      let gapBefore: CGFloat = noTrailingCluster ? 0 : Self.groupGap
      let ox = sideEndBeforeCluster - gapBefore - plate
      put(btn, CGRect(x: ox, y: rowTop + (rowHeight - Metrics.topBarButtonHeight) / 2, width: plate, height: Metrics.topBarButtonHeight))
      sideEndBeforeCluster = ox
    } else {
      sideBandMainOverflow?.isHidden = true
    }
    // The page's row: from the left segment (7 pt off a docked sidebar's column) to 30 pt before the right-hand buttons;
    // in split screen, to the main card's edge.
    // The two chromes split the band where TopBarView's HStack does: the page's row's (`topbar.dragStrip`) up to the
    // right-hand buttons' group, which starts at its first button, or in split screen at the main card's right edge
    // (`sideRowWidth`); the buttons' (`topbar.dragStrip.right`) from there to the window's edge.
    let rightStart = min(bounds.width, max(leftWidth, split ? mainMaxX : right))
    put(mainChrome, CGRect(x: leftWidth, y: 0, width: max(0, rightStart - leftWidth), height: bounds.height))
    // To a docked right column's or revealed floating right panel's edge, else the window's edge.
    let chromeEnd = rightColumnWidth.map { bounds.width - $0 } ?? bounds.width
    put(rightChrome, CGRect(x: rightStart, y: 0, width: max(0, chromeEnd - rightStart), height: bounds.height))
    // The side row: from the handle's column (and 7 pt) past the main card's edge to 30 pt before the right-hand buttons;
    // the side page's pill, or an extension's side panel's title, or nothing over another side view. Their pages and
    // the title are set outside layout (`updateRows`).
    let sideTab = split ? sidePill?.tab : nil
    // The side row's group comes and goes on `.transition(.opacity)` under the change's curve (split screen opening or
    // closing); behind a Peek it stays, under the row's cover. Leaving, it fades where it was, with what it last showed.
    letTitlesGo()
    let sideArriving = sidePill.map { split && sideTab != nil && !$0.rowFade.isShown($0) } ?? false
    // Called back while its card slides out: its cut goes on from where it is.
    let sideReversing = sideArriving && sidePill?.rowFade.leaving == true
    if let sidePill {
      let showSide = split && sideTab != nil
      if sideCardGoes, !showSide {
        wipeSideRowAway(keepRow: false, keepTitle: true)
      } else {
        sidePill.rowFade.show(sidePill, showSide, animation: wipes && showSide ? nil : layoutMotion)
      }
    }
    let titleArriving = extensionTitle.map { split && !$0.fade.isShown($0.view) } ?? false
    if let title = extensionTitle {
      let showTitle = split
      // An extension's side panel's title over its side card goes with the card as the side row does: cut at the card's
      // left edge as it slides, not faded where it rests.
      if sideCardGoes, !showTitle {
        wipeSideRowAway(keepRow: true, keepTitle: false)
      } else {
        title.fade.show(title.view, showTitle, animation: wipes && showTitle ? nil : layoutMotion)
      }
    }
    // Hand off workspace extensions cleanly (`false` before `true` so anchors never overlap).
    // Behind a Peek: not once the row's controls are hidden (`peekHid`), nor from the pill in the sidebar, which hides at
    // once (`pillPeekHidden`, below).
    let mainHostsExt = ((!split && mainPill.tab != nil) || mainHostsSplitExt) && !peekHid && !(s.peek && mainPill.inSidebar)
    let sideHostsExt = split && sideTab != nil && focusedAddress == nil && !mainHostsSplitExt && !peekHid
    // Handed off while the cards move: the old row's cluster stays where it is until its card's edge has wiped it. Focus
    // moving to the other page has no edge: a crossfade on the layout spring both rows re-lay out on.
    let pinsOnSide: Bool? = mainHostsExt || sideHostsExt ? sideHostsExt : nil
    let crossfade = pinsCrossfade ?? layoutMotion
    let fades = !wipes && crossfade != nil && split && laidPinsOnSide != nil && pinsOnSide != nil && laidPinsOnSide != pinsOnSide
    laidPinsOnSide = pinsOnSide
    mainPill.extensionsHandOff = wipes ? edgeMotion : fades ? crossfade : nil
    sidePill?.extensionsHandOff = wipes ? edgeMotion : fades ? crossfade : nil
    mainPill.extensionsHandOffFades = fades
    sidePill?.extensionsHandOffFades = fades
    if !mainHostsExt { mainPill.hostsExtensions = false }
    if !sideHostsExt { sidePill?.hostsExtensions = false }
    if mainHostsExt { mainPill.hostsExtensions = true }
    if sideHostsExt { sidePill?.hostsExtensions = true }
    mainPill.extensionsHandOff = nil
    sidePill?.extensionsHandOff = nil
    mainPill.extensionsHandOffFades = false
    sidePill?.extensionsHandOffFades = false
    // The old row's set, handed off as the cards' edge moves, goes over both rows at its place: cut at the new card's edge
    // instead of its own, so the gap between the cards passes over it (design rule M14). The new row's edge uncovers the
    // new set at that same line, so every part of an icon is drawn by one of them, never by neither.
    let toSide = mainPill.takeHandedOverGap()
    let toMain = sidePill?.takeHandedOverGap()
    func gapEdge(_ x: CGFloat) -> CGFloat { pinsOverGap.convert(NSPoint(x: x, y: 0), from: self).x }
    if let toSide {
      // Left of the side card's left edge, past the gap: the side page's row uncovers its own from there.
      pinsOverGap.lift(toSide.cluster, outOf: mainPill, keeps: .leading)
    } else if let toMain, let sidePill {
      // Right of the main card's right edge: the main page's row uncovers its own up to there.
      pinsOverGap.lift(toMain.cluster, outOf: sidePill, keeps: .trailing)
    }
    // Its cut follows the main card's edge as the cards do, a move called back added to the one under way.
    if wipes {
      pinsOverGap.follow(from: gapEdge(previousMainMaxX), to: gapEdge(mainMaxX), gap: ShellGeometry.handleColumn, motion: edgeMotion)
    }
    // Each goes once the gap's cut has finished the moves it has now: the move the icons are seen to ride, not a wait of
    // their own (one sometimes ended within a frame, taking the icons away for the whole move).
    for handed in [toSide, toMain].compactMap({ $0 }) { pinsOverGap.release(after: edgeMotion, handed.gone) }

    let mainStart = splitMainStart
    let mainEnd: CGFloat = {
      if split {
        return mainMaxX - Self.cardInset
      }
      if lightsOnly && stripHoldsButtons {
        return mainMaxX - Self.stripRowTrailing
      }
      return right - (noTrailingCluster ? 0 : Self.groupGap)
    }()
    let sideTrailingGap: CGFloat = (noTrailingCluster && sideEndBeforeCluster == right) ? 0 : Self.groupGap
    let sideFrameWidth = max(0, sideEndBeforeCluster - sideTrailingGap - splitSideStart)

    mainPill.externalHostsOverflow = moveMainOverflowToSide
    sidePill?.externalHostsOverflow = false

    // Keep split panes in the same LocalProjectChip form: both full hash/branch if both fit, else both icon-only.
    if split, let sidePill, sideTab != nil, mainPill.hasProject && sidePill.hasProject {
      let bothFitWhole = mainPill.fitsWholeProject(in: max(0, mainEnd - mainStart)) && sidePill.fitsWholeProject(in: sideFrameWidth)
      let cap: ProjectFold = bothFitWhole ? .whole : .icon
      mainPill.maxProjectFold = cap
      sidePill.maxProjectFold = cap
    } else {
      mainPill.maxProjectFold = .whole
      sidePill?.maxProjectFold = .whole
    }

    if split {
      let start = splitSideStart
      let frame = CGRect(x: start, y: rowTop, width: sideFrameWidth, height: rowHeight)
      // Coming in, at its place at once (only its fade runs).
      if sideTab == nil, let view = extensionTitle?.view {
        Self.look(view, sideLook)
        if titleArriving { LayerMotion.set(view, frame: frame, animation: nil) } else { put(view, frame) }
      }
      if let sidePill {
        // Clamp side pill to its available clipped width so trailing controls are never clipped off-screen.
        let pillFrame = CGRect(x: start, y: rowTop, width: max(0, frame.width), height: rowHeight)
        // From its card's left edge (the side card's, past the handle) to its end.
        let cardEdge = sideMinX - start
        let clip = CGRect(x: cardEdge, y: -clipVertical, width: max(0, frame.width - cardEdge), height: rowHeight + 2 * clipVertical)
        if !(sideArriving && wipes) { sidePill.rowClip = clip }
        sidePill.ink = sideInk
        Self.look(sidePill, sideLook)
        if sideArriving {
          LayerMotion.set(sidePill, frame: pillFrame, animation: nil)
          sidePill.needsLayout = true
          if wipes {
            // Laid out at its places at once; its card's left edge, sliding in from the main card's old edge, reveals it.
            // The cut first: the pill's own layout would set it to its end at once (called back mid-slide, it jumped).
            let startEdge = previousMainMaxX + ShellGeometry.handleColumn - start
            let from = CGRect(x: startEdge, y: clip.minY, width: max(0, clip.maxX - startEdge), height: clip.height)
            sidePill.wipeRowClip(from: sideReversing ? nil : from, to: clip, motion: edgeMotion)
            sidePill.layoutSubtreeIfNeeded()
          }
        } else {
          put(sidePill, pillFrame)
        }
      }
    }
    // In the sidebar it isn't under the row's cover: hidden behind a Peek, as before.
    let pillPeekHidden = s.peek && mainPill.inSidebar
    mainPill.isHidden = pillPeekHidden || mainPill.tab == nil
    if !pillPeekHidden {
      let start = mainStart
      let end = mainEnd
      mainPill.externalHostsOverflow = moveMainOverflowToSide
      mainPill.ink = mainInk
      Self.look(mainPill, mainLook)
      let rowStart = showsLeft ? leftWidth : cardLeft
      // To its card's right edge: the edge that wipes a handed-off cluster as a side card opens, and reveals the one coming
      // back as it closes. Nothing of the row is laid out past the right-hand buttons' start.
      let rowEnd = split ? mainMaxX
        : (lightsOnly && stripHoldsButtons ? mainMaxX : max(right, mainMaxX))
      let vertical = clipVertical
      mainPill.rowClip = CGRect(x: rowStart - start, y: -vertical, width: max(0, rowEnd - rowStart), height: rowHeight + 2 * vertical)
      // Clamp mainPill width to available clipped band room so the trailing puzzle is never right-clipped via rowClip.
      put(mainPill, CGRect(x: start, y: rowTop, width: max(0, end - start), height: rowHeight))
    }
  }
}

/// Whether the modal layer shows a Peek.
@MainActor
enum ModalLayerPeek {
  /// A Peek on top, or under an extension's window over it (`ModalCards.windowPeek`): the shell lays out for it either way.
  static func peekShown(_ app: AppState) -> Bool { app.cards.windowPeek != nil }
}

/// One of the top bar's segments as a whole (TopBarView's left segment, or its page row with the right-hand buttons): it
/// fills the bar, lets the pointer through where it has no control, and comes and goes as one layer, in the way its change
/// brings or takes it (`TopBarLeftSegmentMotion`, `TopBarWipe`), on the change's own curve; at once with animations off.
@MainActor
final class TopBarSegment: NSView {
  /// TopBarLeftSegmentMotion.Way.
  enum Way: Equatable {
    /// With a docked sidebar's slide, this far.
    case slide(CGFloat)
    /// Clipped from the top, shown down to the range's start when gone and its end when there (`TopBarWipe`).
    case wipe(ClosedRange<CGFloat>)
    /// Out past the leading edge, by its width.
    case moveLeading
    /// Taking over from the floating panel's header: fades in from `shift`; leaves with the docked sidebar's slide.
    case handoff(shift: CGFloat, slide: CGFloat)
    /// Fades in and out where it is: Reduce Motion's way (design rule M7).
    case fade
  }

  /// `TopBarWipe.range`: gone, where the band's edge rests without the bar (the card's margin and its 1 pt outline; 0 in
  /// full screen); there, the whole bar (and the outline, but edge to edge).
  static func wipeRange(fullScreen: Bool, edgeToEdge: Bool) -> ClosedRange<CGFloat> {
    (fullScreen ? 0 : ShellGeometry.margin + 1)...(Metrics.topBarHeight + (edgeToEdge ? 0 : 1))
  }

  /// What moves: the segment's controls (the segment itself only fades, under the floating panel).
  let content = Passthrough()
  /// The wipe's clip: everything above `below` points from the top, reaching well past the other edges.
  private let cut = StillLayer()
  /// The last wipe's whole bar (where a cut opens to when the segment comes back another way).
  private var wipeWhole: CGFloat = Metrics.topBarHeight + 1
  private(set) var isShown = false
  /// Shown and not under the floating panel: its controls take the pointer, their tooltips and accessibility.
  var isLive: Bool { isShown && !covered }
  /// Each change of `isShown`: a departure ends (hides) only if nothing came after it.
  private var generation = 0
  /// A departure on a motion has ended: the segment is hidden.
  var onGone: (() -> Void)?
  private var covered = false

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    content.wantsLayer = true
    content.autoresizingMask = [.width, .height]
    super.addSubview(content)
    cut.backgroundColor = NSColor.black.cgColor
    cut.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }

  /// Controls go into the moving content.
  override func addSubview(_ view: NSView) { content.addSubview(view) }

  /// Inserts a control into the moving content, positioned relative to a sibling already in `content` (2026-12-07).
  func insertControl(_ view: NSView, positioned place: NSWindow.OrderingMode, relativeTo other: NSView? = nil) {
    let sibling = other?.superview === content ? other : nil
    content.addSubview(view, positioned: place, relativeTo: sibling)
  }

  override func layout() {
    super.layout()
    content.frame = bounds
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    // Leaving (wiped, moved or faded away) or under the floating panel: nothing in it takes the pointer, wherever its
    // controls still are in AppKit's frames.
    guard !isHidden, !covered, isShown else { return nil }
    let hit = super.hitTest(point)
    return hit === self || hit === content ? nil : hit
  }

  override func accessibilityChildren() -> [Any]? { isLive ? super.accessibilityChildren() : [] }

  /// Shown, with a cut that no longer moves (an arrival's end left it to a wipe still running): the cut goes.
  func settle() {
    guard isShown, let layer = content.layer, layer.mask != nil, (cut.animationKeys() ?? []).isEmpty else { return }
    layer.mask = nil
  }

  /// Faded out by `fadeAway` while still shown (Reduce Motion's held hide).
  private var fadedAway = false

  /// Reduce Motion's held hide (`TopBar.fadeOutLeaving`): fades out where it shows, still shown; the next `show(false, …)`
  /// hides it, whole again (`rest`).
  func fadeAway(_ fade: Animation) {
    guard isShown, let layer = content.layer else { return }
    fadedAway = true
    LayerMotion.set(layer, "opacity", to: 0, animation: fade)
  }

  /// A held hide turned back (still shown): whole again on `motion`; at once if it went meanwhile.
  func comeBack(_ motion: Animation?) {
    guard fadedAway, let layer = content.layer else { return }
    fadedAway = false
    LayerMotion.set(layer, "opacity", to: 1, animation: isShown ? motion : nil)
  }

  /// Its controls hidden by a cover that hides (`setCovered(_:motion:hidesContent:)`) once its fade out ended.
  private(set) var contentHiddenByCover = false
  /// That hiding happened: its host lays out again (what only a shown control should do, it stops doing).
  var onContentHiddenByCover: (() -> Void)?
  private var coverGeneration = 0

  /// Under the floating panel, or behind a Peek: faded out on the change's curve, and nothing in it takes the pointer.
  /// `hidesContent` (a Peek): once the fade out ends its controls are hidden too, so nothing that looks for a shown
  /// control finds them (`UIAnchors`: Help's pointer, Tips); uncovered, they show at once and fade in.
  func setCovered(_ covered: Bool, motion: Animation?, hidesContent: Bool = false) {
    let changed = covered != self.covered
    self.covered = covered
    if changed { coverGeneration += 1 }
    let generation = coverGeneration
    if !covered, contentHiddenByCover {
      contentHiddenByCover = false
      content.isHidden = false
    }
    guard let layer else { return }
    CATransaction.begin()
    if covered, hidesContent, changed {
      CATransaction.setCompletionBlock { [weak self] in
        guard let self, self.covered, self.coverGeneration == generation, !self.contentHiddenByCover else { return }
        self.contentHiddenByCover = true
        self.content.isHidden = true
        self.onContentHiddenByCover?()
      }
    }
    LayerMotion.set(layer, "opacity", to: covered ? 0 : 1, animation: motion)
    CATransaction.commit()
  }

  /// Shows or hides it in `way` (`width`: its laid-out width, for `.moveLeading`), on `motion`.
  func show(_ shown: Bool, way: Way, width: CGFloat, motion: Animation?) {
    guard shown != isShown else { return }
    isShown = shown
    generation += 1
    let current = generation
    // The shell's motion already plays at the app's length (`withAppAnimation`, `AnimationPolicy.app`): as given, as the
    // sidebar it comes with takes it (design rule M1: the factor applies once).
    let motion = AnimationPolicy.app.enabled ? motion : nil
    if shown {
      // Turned back while leaving: from where it shows now (the additive motions sum), not from the away state at once.
      let leaving = !isHidden
      isHidden = false
      guard let motion else { return rest() }
      if !leaving { apply(way, progress: 0, arriving: true, width: width, animation: nil) }
      CATransaction.begin()
      CATransaction.setCompletionBlock { [weak self] in
        MainActor.assumeIsolated {
          // The cut goes once nothing moves it (a departure's wipe still running under a shorter arrival keeps it).
          guard let self, self.generation == current, self.isShown, (self.cut.animationKeys() ?? []).isEmpty else { return }
          self.content.layer?.mask = nil
        }
      }
      apply(way, progress: 1, arriving: true, width: width, animation: motion)
      CATransaction.commit()
    } else {
      guard let motion else {
        isHidden = true
        return rest()
      }
      // Hidden when its motions end; if nothing moves (already away), at once.
      CATransaction.begin()
      CATransaction.setCompletionBlock { [weak self] in
        MainActor.assumeIsolated {
          guard let self, self.generation == current, !self.isShown else { return }
          self.isHidden = true
          self.rest()
          self.onGone?()
        }
      }
      apply(way, progress: 0, arriving: false, width: width, animation: motion)
      CATransaction.commit()
    }
  }

  /// `TopBarLeftSegmentMotion.apply`: one chain for every way, `progress` 0 (away) → 1 (in place).
  private func apply(_ way: Way, progress: CGFloat, arriving: Bool, width: CGFloat, animation: Animation?) {
    guard let layer = content.layer else { return }
    let away = 1 - progress
    var shift: CGFloat = 0, widths: CGFloat = 0, alpha: CGFloat = 1, below: CGFloat?, whole: CGFloat = 0
    switch way {
    case .slide(let distance):
      shift = away * distance
    case .wipe(let range):
      below = range.lowerBound + progress * (range.upperBound - range.lowerBound)
      whole = range.upperBound
      wipeWhole = range.upperBound
    case .moveLeading:
      widths = away
    case .handoff(let from, let slide):
      if arriving {
        alpha = progress
        shift = away * from
      } else {
        shift = away * slide
      }
    case .fade:
      alpha = progress
    }
    LayerMotion.set(layer, "sublayerTransform.translation.x", to: shift - widths * width, animation: animation)
    LayerMotion.set(layer, "opacity", to: alpha, animation: animation)
    if below == nil, layer.mask != nil {
      // Another way after a wipe (left by the wipe, back with a docked sidebar's slide): the cut opens to the whole bar on
      // the same curve (at once without one), so what was wiped away doesn't pop back on the first frame.
      if animation == nil {
        LayerMotion.stop(cut, "bounds.size")
        LayerMotion.stop(cut, "position")
        layer.mask = nil
      } else {
        LayerMotion.set(cut, frame: cutRect(below: wipeWhole, in: layer), animation: animation)
      }
    }
    if let below {
      if layer.mask == nil {
        // From where it shows now: the whole bar, the wipe's end (TopBarWipe's identity), so a departure cuts from its first frame.
        cut.frame = cutRect(below: whole, in: layer)
        layer.mask = cut
      }
      LayerMotion.set(cut, frame: cutRect(below: max(0, below), in: layer), animation: animation)
    }
  }

  /// Everything above `below` points from the top, in the content layer's own coordinates.
  private func cutRect(below: CGFloat, in layer: CALayer) -> CGRect {
    let reach: CGFloat = 4000
    let height = reach + below
    let y = layer.contentsAreFlipped() ? -reach : bounds.height - below
    return CGRect(x: -reach, y: y, width: bounds.width + 2 * reach, height: height)
  }

  /// In place, whole, unclipped.
  private func rest() {
    guard let layer = content.layer else { return }
    // Any motion still running ends here (setting a value already at its end leaves a motion of it going).
    LayerMotion.stop(layer, "sublayerTransform.translation.x")
    LayerMotion.stop(layer, "opacity")
    LayerMotion.stop(cut, "bounds.size")
    LayerMotion.stop(cut, "position")
    LayerMotion.set(layer, "sublayerTransform.translation.x", to: 0, animation: nil)
    LayerMotion.set(layer, "opacity", to: 1, animation: nil)
    layer.mask = nil
  }

  /// The segment's moving content: the pointer passes through where there's no control.
  final class Passthrough: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
      let hit = super.hitTest(point)
      return hit === self ? nil : hit
    }
  }
}

/// The floating sidebar shows over it: no tooltip of its buttons through the panel (RootView's `dewToolTipUnderPanel`).
extension TopBar: ToolTipUnderPanel {}

/// The pinned extensions a page's row hands to the other's as the cards' edge moves, lifted over both rows at their place
/// until the move is over (their pill takes them out then, as it always did): cut at the new card's edge on the shell's
/// curve, where the new row's cut uncovers its own set, so the gap between the cards passes over them (design rule M14).
/// Inert, as handed off: nothing in it takes the pointer or reads out.
@MainActor
final class PinsOverGap: NSView {
  /// Which side of the new card's edge it draws: the main card's left of the side card's left edge (`leading`), or the side
  /// card's right of the main card's right edge (`trailing`).
  enum Keeps { case leading, trailing }
  /// The cut, reaching well past the bar from the new card's edge: moved as the cards move the main card's right edge,
  /// each move added to the one under way on the shell's curve, so a close called back mid-open turns it around with them.
  private let cut = CALayer()
  private var keeps = Keeps.leading
  private var gap: CGFloat = 0
  /// The main card's right edge where the last move ends (view points).
  private var cardEdge: CGFloat = 0
  private static let reach: CGFloat = 20_000

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    cut.backgroundColor = NSColor.black.cgColor
    cut.actions = ["bounds": NSNull(), "position": NSNull()]
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { [] }

  /// `cluster`, out of `pill` (its row's cut) and kept at the same place, drawn on its side of the new card's edge.
  func lift(_ cluster: ExtensionPillCluster, outOf pill: NSView, keeps: Keeps) {
    let frame = convert(cluster.frame, from: pill)
    let look = pill.effectiveAppearance
    cluster.removeFromSuperview()
    cluster.appearance = look
    addSubview(cluster)
    LayerMotion.set(cluster, frame: frame, animation: nil)
    if keeps != self.keeps {
      // The other side of the same edge: the cut's place shifts by its width, and a move under way goes on.
      self.keeps = keeps
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      cut.frame = rect(cardEdge)
      CATransaction.commit()
    }
    layer?.mask = cut
  }

  /// The main card's right edge going `from` `to` (view points) on `motion`, `gap` before the side card's left edge: from
  /// where it is when it already moves (a move called back), else from `from` at once.
  func follow(from start: CGFloat, to end: CGFloat, gap: CGFloat, motion: Animation?) {
    let moving = (cut.animationKeys() ?? []).contains { $0.hasPrefix("dew.") }
    if gap != self.gap || !moving {
      self.gap = gap
      cardEdge = moving ? cardEdge : start
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      cut.frame = rect(cardEdge)
      CATransaction.commit()
    }
    cardEdge = end
    LayerMotion.set(cut, frame: rect(end), animation: motion)
  }

  /// Runs `gone` once the cut's moves under way now are over (a move added later doesn't hold it): checked first when
  /// `motion` should end on the window's clock, then every frame until they have. The cut's motion has no end of its own
  /// to hook. With no move under way, at the next frame.
  func release(after motion: Animation?, _ gone: @escaping @MainActor () -> Void) {
    let moves = Set((cut.animationKeys() ?? []).filter { $0.hasPrefix("dew.") })
    guard !moves.isEmpty else { return check(moves, startedAt: CACurrentMediaTime(), in: Self.frame, gone) }
    // The window's clock: a layer above the bar played slower (or held) stretches the move by as much.
    var speed: Float = 1
    var layer: CALayer? = cut
    while let l = layer { speed *= l.speed; layer = l.superlayer }
    let wait = speed > 0 ? (motion?.duration ?? 0) / Double(speed) : Self.frame
    check(moves, startedAt: CACurrentMediaTime() + max(wait, 0), in: max(wait, Self.frame), gone)
  }
  private static let frame = 1.0 / 60
  private static let log = Logger(subsystem: "com.dewbrowser.macos", category: "topbar")

  private func check(_ moves: Set<String>, startedAt end: CFTimeInterval, in delay: Double,
                     _ gone: @escaping @MainActor () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        if !moves.isDisjoint(with: self.cut.animationKeys() ?? []) {
          return self.check(moves, startedAt: end, in: Self.frame, gone)
        }
        // When a set over the gap left, after the move's expected end (ms).
        Self.log.notice("pins over gap: let go \(Int((CACurrentMediaTime() - end) * 1000), privacy: .public) ms after the move")
        gone()
      }
    }
  }

  private func rect(_ edge: CGFloat) -> CGRect {
    let height = bounds.height + 80
    return keeps == .leading ? CGRect(x: edge + gap - Self.reach, y: -40, width: Self.reach, height: height)
      : CGRect(x: edge, y: -40, width: Self.reach, height: height)
  }
}

/// `.transition(.opacity)` for a view shown and hidden in a layout: coming in, it fades from clear where it's laid out;
/// going, it fades out where it is, taking no clicks (its asks `leaving`), and is then hidden. At once without an
/// animation (or with animations off).
@MainActor
final class OpacityTransition {
  /// Fading out: the view takes no clicks and is out of the accessibility tree.
  private(set) var leaving = false
  /// Each show / hide: a departure hides the view only if nothing came after it.
  private var generation = 0

  /// Shown, or on its way in (not gone, not leaving).
  func isShown(_ view: NSView) -> Bool { !view.isHidden && !leaving }

  /// Shows or hides `view` under `animation`; `gone` runs once it's hidden. `fades` false: leaving, it keeps its opacity
  /// (something else hides it as it goes, its card's edge for a page's pill) and is hidden once `animation` is over.
  func show(_ view: NSView, _ on: Bool, animation: Animation?, fades: Bool = true, gone: (() -> Void)? = nil) {
    guard on != isShown(view) else { return }
    generation += 1
    guard let layer = view.layer else {
      leaving = false
      view.isHidden = !on
      if !on { gone?() }
      return
    }
    if on {
      let wasHidden = view.isHidden
      leaving = false
      view.isHidden = false
      // From clear when it comes in; from where it shows when it's turned back while leaving (the motions add).
      if wasHidden, animation != nil { LayerMotion.set(layer, "opacity", to: 0, animation: nil) }
      LayerMotion.set(layer, "opacity", to: 1, animation: animation)
      return
    }
    guard animation != nil, view.window != nil else {
      leaving = false
      view.isHidden = true
      LayerMotion.set(layer, "opacity", to: 1, animation: nil)
      gone?()
      return
    }
    leaving = true
    let current = generation
    let done: @MainActor () -> Void = { [weak self, weak view] in
      guard let self, let view, self.generation == current, self.leaving else { return }
      self.leaving = false
      view.isHidden = true
      // Whole again for its next arrival (which fades it from clear itself).
      if let layer = view.layer { LayerMotion.set(layer, "opacity", to: 1, animation: nil) }
      gone?()
    }
    guard fades else { return LayerMotion.after(animation, on: layer, done) }
    CATransaction.begin()
    CATransaction.setCompletionBlock { MainActor.assumeIsolated { done() } }
    LayerMotion.set(layer, "opacity", to: 0, animation: animation)
    CATransaction.commit()
  }
}

extension ShellGeometry.Input {
  /// The main window's shell input at `size` (RootView's `input(size:)`, the root's `RootView.input(size:)`, line for
  /// line): what both the root's geometry and the top bar's split screen are made from, so the two never disagree.
  @MainActor
  static func rootShell(_ app: AppState, size: CGSize) -> ShellGeometry.Input {
    .shell(of: app, windowSize: size)
  }
}

/// Ask Dew (TopBarView.swift's `TopBarDewAgentButton`), in the sidebar's row by default ("Ask Dew" on a raised key,
/// `make(raised:)`) or in the top bar. Compact keys use the Dew mark, in color while chat is open.
/// VoiceOver always names the available action. It stays with Ask Dew off in Settings › AI: pressed, it opens Settings there
/// (`AppState.dewAgentChatAction`).
@MainActor
enum DewAgentButton {
  static let ask = "Ask Dew"
  static let close = "Close Chat"
  static let askSymbol = DewMark.monochrome
  static let closeSymbol = DewMark.symbol

  /// `raised`: in the sidebar's row, "Ask Dew" on its raised key (`TopBarDewAgentButton(raised: true)`).
  static func make(app: AppState, raised: Bool = false) -> TopBarButton {
    let button = TopBarButton(symbol: askSymbol, identifier: "topbar.dewAgent")
    if raised { button.makeKey(title: ask, alternate: close, app: app) }
    button.setAccessibilityLabel("Ask Dew")
    button.action = { [weak app] in
      guard let app else { return }
      if app.rightPanel.isShowingOrOpening && app.rightPanel.sideViewType == .assistant {
        app.toggleSideView(.assistant)
      } else {
        app.commandSystem?.env.run(.toggleAssistant)
      }
    }
    return button
  }

  static func toolTip(on button: TopBarButton, app: AppState) -> ToolTip {
    ToolTip(on: button, app: app) { [weak app, weak button] in
      guard let app else { return [] }
      if app.rightPanel.isShowingOrOpening && app.rightPanel.sideViewType == .assistant {
        return [DewToolTip("Close Chat")]
      }
      // On its key the words already say "Ask Dew": the tooltip invites a question instead (`TopBarDewAgentButton`).
      if let button, button.keyTitle != nil, !button.keyCompact { return [DewToolTip("Questions? Just ask Dew", shortcut: app.keycaps(.toggleAssistant))] }
      // Its click opens the chat and nothing else, so it names only that (no "Reword page/selection" line).
      return [DewToolTip("Ask Dew", shortcut: app.keycaps(.toggleAssistant))]
    }
  }

  /// Its look on its band (`ink`, in `appearance`): lit while the chat shows or a reword runs; `pulse` false leaves the
  /// pulse to the caller (the top bar sets it after its layout).
  static func show(_ button: TopBarButton, active: Bool, rewording: Bool, ink: ToolbarInk?, appearance: NSAppearance, pulse: Bool = true) {
    let title = active ? close : ask
    button.symbol = active ? closeSymbol : askSymbol
    button.updateKeyTitle(title)
    button.setAccessibilityLabel(title)
    let lit = active || rewording
    button.tint = lit ? Ink.accent(BrandColor.fig.nsColor, on: ink, appearance: appearance) : nil
    button.ink = ink
    if pulse { button.pulsing = rewording }
  }
}

/// The right sidebar's buttons' segment in the top bar: framed to the whole bar, it takes no click of its own (only its
/// chrome and buttons do, as `TopBarSegment`), and none, nor accessibility, while it fades out (`isLive`).
final class FlippedSegment: NSView {
  override var isFlipped: Bool { true }
  /// Shown and not on its way out.
  var isLive: () -> Bool = { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard isLive() else { return nil }
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  override func accessibilityChildren() -> [Any]? { isLive() ? super.accessibilityChildren() : [] }
}
