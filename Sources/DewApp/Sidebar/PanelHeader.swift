import AppKit
import DewCore

/// The floating sidebar panel's header (TopBar/TopBarView.swift's `TopBarLeftSegment(floating: true)`, in AppKit): the
/// stoplights and the sidebar toggle exactly where the top bar has them on the band under the panel (23 pt from the
/// window's edge, 15 in full screen without the stoplights), 10 pt apart (the stoplights 5 more), and the sidebar's row
/// ("Your buttons": Ask Dew by default) at the panel's end, 8 pt in, folding into its "…" when short of
/// room; on the window's drag surface, whose hover keeps the panel open. Customized here while the panel shows.
@MainActor
final class PanelHeader: NSView, WindowMoveHolding {
  private let app: AppState
  private let lights: TrafficLights
  private let sidebarToggle = TopBarButton(symbol: "sidebar.left", identifier: "topbar.sidebarToggle")
  /// Ask Dew at home in the row (`TopBarDewAgentButton`, its default place).
  private let dewAgent: TopBarButton
  private let chrome = TopBarChromeNSView()
  private let row: ButtonCluster
  private let rowProbe = AnchorHost()
  /// With the sidebar on the right and the page's bar showing (the address on top), the page's buttons where the docked
  /// header has them: its own copies, as its own sidebar button and row are, while the bar's fade under the panel, as
  /// the left segment does under a floating left panel (`showsOwnActions`).
  private let ownFocusMode = TopBarButton(symbol: "circle.circle", identifier: "topbar.focusMode")
  private let ownSplitScreen = TopBarButton(symbol: BarButtons.sidePageSymbol, identifier: "topbar.splitScreen")
  private let ownDownloads = TopBarButton(symbol: "arrow.down.circle", identifier: "topbar.downloads")
  private let ownDewAgent: TopBarButton
  private let ownActions: ButtonCluster
  var showsOwnActions = false {
    didSet { if showsOwnActions != oldValue { configureOwnActions(); tagDewAgent(); needsLayout = true } }
  }
  // With the page bar gone, its actions ride in this header and Ask Dew stays beside navigation.
  weak var pageActions: ButtonCluster? {
    didSet {
      guard pageActions !== oldValue else { return }
      if let pageActions { addSubview(pageActions) } else { agentBesideNavigation = false }
      tagDewAgent()
      needsLayout = true
    }
  }
  var agentBesideNavigation = false {
    didSet {
      guard agentBesideNavigation != oldValue else { return }
      row.leavesOut = agentBesideNavigation ? [.builtIn(.dewAgent)] : []
      tagDewAgent()
      needsLayout = true
    }
  }
  private var toolTips: [ToolTip] = []
  private var observation: StateObservation?
  /// Redraws the person's icons on its own buttons when they may draw differently (`CommandIcons.changed`).
  private var iconsWatch: CommandIconsWatch?
  /// Its row's top inside it, and the panel's left edge in the window.
  private var rowTop: CGFloat = 0
  private var minX: CGFloat = 0
  /// A right panel hosts the stoplights when the page band is hidden.
  /// `outset` is the gap to the window edge.
  private var mirrored = false
  private var outset: CGFloat = 0
  /// Laid out over the docked column's place (`place(docking:)`).
  private var docking = false
  var layoutMotion: Animation?
  /// Fading out (the panel locked into the docked column): no clicks, no hover, no tooltips, not in the accessibility
  /// tree.
  ///
  /// No tooltips: out, its sidebar toggle stays laid out and its tracking area still hears the pointer at opacity 0. A
  /// sidebar that has never floated has it out from launch with no frame (nothing clips the toggle), its row at the
  /// docked column's top: over the first favorite tile, which showed "Hide left panel" beside the tile's card.
  ///
  /// Out, its sidebar toggle and Ask Dew report no E2E frames either, so the ids find the top bar's own buttons
  /// over the docked sidebar. It stays drawn at opacity 0, laid out for the panel's width when it last showed, and with
  /// its frames reported E2E found its Lazy Search instead (`ui/sidebar bottom`: 307 pt at every sidebar width).
  var isHiddenWhenOut = false {
    didSet {
      lights.zoomActive = !isHiddenWhenOut
      guard isHiddenWhenOut != oldValue else { return }
      // Out, nothing of it takes a press: it holds the window no more. What arrives under a still pointer (the docked
      // sidebar's toggle, laid out in this same pass) holds it instead, once laid out: with animations off there's no
      // shell motion whose end would ask (`MainWindow.endShellMotion`).
      if isHiddenWhenOut, let held = heldWindow {
        releaseWindow()
        DispatchQueue.main.async { [weak held] in held.map(WindowMoveHold.recheck) }
      }
      row.editable = panelShown && !isHiddenWhenOut
      needsLayout = true
      for (button, id) in [(sidebarToggle, "topbar.sidebarToggle"), (dewAgent, "topbar.dewAgent")] {
        if isHiddenWhenOut { ViewAnchors.untag(button) } else { ViewAnchors.tag(button, id) }
      }
      // (Its Ask Dew and sidebar button are ones Tips can point at only while it shows, as their E2E frames.)
      tagDewAgent()
      HintAnchors.tag(sidebarToggle, .sidebarToggle, when: !isHiddenWhenOut)
      // Its tooltips' gate reads this plain property: going out takes a shown one away.
      for tip in toolTips { tip.showWhenChanged() }
    }
  }

  /// The floating panel is on screen (`SidebarContainer`'s `shown`): its row is customizable only then; hidden, it stays
  /// mounted off screen, and the strip's row is the one in sight.
  var panelShown = false {
    didSet {
      guard panelShown != oldValue else { return }
      row.editable = panelShown && !isHiddenWhenOut
      needsLayout = true
    }
  }

  /// No element of its own (its controls sit straight in the window's tree); while it's out, none of them either, the
  /// zoom light's system button included.
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { isHiddenWhenOut ? [] : super.accessibilityChildren() }

  init(app: AppState) {
    self.app = app
    lights = TrafficLights(app: app)
    dewAgent = DewAgentButton.make(app: app, raised: true)
    row = ButtonCluster(place: .sidebar, app: app, home: [.dewAgent: dewAgent])
    row.editable = false
    ownDewAgent = DewAgentButton.make(app: app)
    ownActions = ButtonCluster(place: .topBar, app: app, home: [.focusMode: ownFocusMode, .dewAgent: ownDewAgent,
                                                                  .downloads: ownDownloads, .splitScreen: ownSplitScreen])
    ownActions.editable = false
    ownActions.sidePageLeads = true
    ownActions.isHidden = true
    super.init(frame: .zero)
    WindowMoveHold.watch(self)
    wantsLayer = true
    sidebarToggle.usesPlateStyle = true
    for button in [ownFocusMode, ownSplitScreen, ownDownloads, ownDewAgent] { button.usesPlateStyle = true }
    ownFocusMode.action = { [weak app] in app.map { TopBar.toggleFocusMode($0) } }
    ownSplitScreen.action = { [weak app] in app?.toggleSidePage() }
    ownDownloads.action = { [weak app] in app?.toggleSideView(.downloadManager) }
    for view in [chrome, lights, rowProbe, sidebarToggle, row, ownActions] as [NSView] { addSubview(view) }
    ownActions.tipsShowWhen = { [weak self] in self.map { $0.showsOwnActions && !$0.isHiddenWhenOut } ?? false }
    row.barProbe = rowProbe
    row.tipsShowWhen = { [weak self] in !(self?.isHiddenWhenOut ?? true) }
    HintAnchors.tag(sidebarToggle, .sidebarToggle)
    // The row's buttons glide to a new layout (a drop changes it outside `withAnimation`, `ButtonEditing.dragEnded`).
    for cluster in [row, ownActions] {
      cluster.onChange = { [weak self] motion in
        guard let self else { return }
        self.layoutMotion = motion
        self.needsLayout = true
        self.layoutSubtreeIfNeeded()
        self.layoutMotion = nil
      }
    }
    chrome.customizeButtons = { [weak app] in app?.customizeButtons() }
    // The floating header is the same left segment as the top bar's, its strip `topbar.dragStrip.left`; while the panel
    // is out, `accessibilityChildren` above leaves it out of the tree.
    chrome.setAccessibilityIdentifier("topbar.dragStrip.left")
    chrome.onHover = { [weak app] inside in
      guard let app else { return }
      app.layout.hoveringLeftPanel = inside && app.layout.showLeftPanel
    }
    chrome.setAlwaysShowTopBar = { [weak app] on in
      guard let app else { return }
      // Every window follows (`preferenceDidChange`), not just this one.
      app.setBoolPreference(.enableAutoHideTopbar, !on)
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
    // Pointer action: sidebar-toggle-menu
    sidebarToggle.contextMenu = { [weak app] in app.map { TopBar.sidebarPositionMenu($0) } }
    toolTips = [
      ToolTip(on: sidebarToggle, app: app) { [weak app] in
        guard let app else { return [] }
        return [DewToolTip(TopBar.sidebarToggleTitle(app), shortcut: app.keycaps(.toggleLeftPanel))]
      },
      DewAgentButton.toolTip(on: dewAgent, app: app),
    ]
    // Out, none of them (its row's are gated the same way, `tipsShowWhen`).
    for tip in toolTips { tip.showWhen = { [weak self] in !(self?.isHiddenWhenOut ?? true) } }
    let ownTips = [
      ToolTip(on: ownFocusMode, app: app) { [weak app] in app.map { [BarButtons.toolTip(.focusMode, app: $0)] } ?? [] },
      ToolTip(on: ownDownloads, app: app) { [weak app] in app.map { [BarButtons.toolTip(.downloads, app: $0)] } ?? [] },
      ToolTip(on: ownSplitScreen, app: app) { [weak app] in app.map { [BarButtons.toolTip(.splitScreen, app: $0)] } ?? [] },
      DewAgentButton.toolTip(on: ownDewAgent, app: app),
    ]
    for tip in ownTips { tip.showWhen = { [weak self] in self.map { $0.showsOwnActions && !$0.isHiddenWhenOut } ?? false } }
    toolTips += ownTips
    shown = readShown()
    sidebarToggle.symbol = shown.toggleSymbol
    chrome.offersAlwaysShowTopBar = shown.offersAlwaysShowTopBar
    chrome.alwaysShowTopBar = shown.alwaysShowTopBar
    sidebarToggle.chosen = shown.toggleIcon
    tagDewAgent()
    iconsWatch = CommandIconsWatch { [weak self] in self?.sidebarToggle.redrawIcon() }
    observation = StateObservation(value: { [weak self] in self?.readShown() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      let wasFullScreen = self.shown.fullScreen
      let hadStoplights = self.shown.rightSidebarHoldsStoplights
      let wasDewAgent = (self.shown.dewAgentActive, self.shown.rewording)
      self.shown = self.readShown()
      self.sidebarToggle.symbol = self.shown.toggleSymbol
      self.chrome.offersAlwaysShowTopBar = self.shown.offersAlwaysShowTopBar
      self.chrome.alwaysShowTopBar = self.shown.alwaysShowTopBar
      self.sidebarToggle.chosen = self.shown.toggleIcon
      self.tagDewAgent()
      self.configureOwnActions()
      if wasDewAgent != (self.shown.dewAgentActive, self.shown.rewording) { self.needsLayout = true }
      guard self.shown.fullScreen != wasFullScreen || self.shown.rightSidebarHoldsStoplights != hadStoplights else { return }
      // The buttons glide when the stoplights leave or return.
      self.layoutMotion = AnimationPolicy.app(.fastSnap)
      self.needsLayout = true
      self.layoutSubtreeIfNeeded()
      self.layoutMotion = nil
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Full screen, "Always show top bar" and Ask Dew's (its chat showing, a reword running, its place), read in the
  /// observation and kept (`layout()` reads only these).
  private struct Shown: Equatable {
    var fullScreen = false
    var alwaysShowTopBar = true
    var rightSidebarHoldsStoplights = false
    var offersAlwaysShowTopBar = true
    var dewAgentActive = false
    var rewording = false
    var dewAgentInSidebar = true
    /// The person's icon for the sidebar button (`BarButtons.chosen`).
    var toggleIcon = ChosenGlyph()
    /// The toggle's symbol: the side the sidebar is on (`SidebarPlacement.toggleSymbol`).
    var toggleSymbol = "sidebar.left"
    /// Its own page buttons' states, as the top bar reads them (`TopBar.readShown`).
    var focusMode = false
    var panelOpen = false
    var hasWorkspace = false
    var hasDownloads = false
    var downloadsProgress: Double?
    var downloadsGlobe = false
    var accent: NSColor = .accentMain
  }

  private var shown = Shown()

  private func readShown() -> Shown {
    var s = Shown(fullScreen: app.isFullScreen, alwaysShowTopBar: !app.preferences.enableAutoHideTopBar,
                  rightSidebarHoldsStoplights: app.stoplightPlacement == .rightSidebar, offersAlwaysShowTopBar: !app.sidebarAddressSelected,
                  dewAgentActive: app.rightPanel.isShowingOrOpening && app.rightPanel.sideViewType == .assistant,
                  rewording: app.mainPaneTab?.liveState.isDewAgentRewording == true,
                  dewAgentInSidebar: app.preferences.buttonLayout.place(of: .dewAgent) == .sidebar,
                  toggleIcon: BarButtons.chosen(.sidebarToggle, app: app),
                  toggleSymbol: BarButtons.sidebarSymbol(app))
    s.focusMode = app.focus.focusMode
    s.panelOpen = BarButtons.sidePageOpen(app)
    s.hasWorkspace = app.currentWorkspace != nil
    s.hasDownloads = app.downloads.hasDownloads
    if s.hasDownloads {
      // As the top bar reads them: at most 4 times a second, not each download's bytes.
      s.downloadsProgress = DownloadsModel.glyphEveryTick ? app.downloads.aggregateProgress : app.downloads.glyphProgress
      s.downloadsGlobe = app.rightPanel.showing && app.rightPanel.sideViewType == .downloadManager
        && app.currentWorkspace?.secondaryTabs.isEmpty == false
    }
    s.accent = app.palette.accent
    return s
  }

  /// Its own page buttons as the top bar draws its (`TopBar.configureRightButtons`): focus mode's target while on, the
  /// side page's only with a workspace, downloads' progress in the accent.
  private func configureOwnActions() {
    guard showsOwnActions else { return }
    let s = shown
    ownFocusMode.symbol = s.focusMode ? "target" : "circle.circle"
    ownFocusMode.setAccessibilityLabel(s.focusMode ? "Leave focus mode" : "Enter focus mode")
    ownSplitScreen.symbol = BarButtons.panelSymbol(s.panelOpen)
    ownSplitScreen.setAccessibilityLabel(BarButtons.panelTitle(app))
    ownSplitScreen.isEnabled = s.hasWorkspace
    if s.hasDownloads {
      ownDownloads.symbol = s.downloadsGlobe ? "globe" : "arrow.down.circle"
      ownDownloads.progress = s.downloadsProgress
      ownDownloads.progressTint = Ink.accent(s.accent, on: nil, appearance: effectiveAppearance)
    }
    DewAgentButton.show(ownDewAgent, active: s.dewAgentActive, rewording: s.rewording, ink: nil, appearance: effectiveAppearance,
                        pulse: false)
    ownDewAgent.pulsing = s.rewording
  }


  /// Tips point at its Ask Dew while it shows and the row has it; and at its own page buttons' focus mode, and their Ask
  /// Dew when the top bar has it, while it shows them (the bar's are faded out under it then), as the strip's copies do.
  private func tagDewAgent() {
    HintAnchors.tag(dewAgent.hintTarget, .dewAgentButton, when: !isHiddenWhenOut && shown.dewAgentInSidebar && !agentBesideNavigation)
    let ownShown = mirrored && showsOwnActions && pageActions == nil && !isHiddenWhenOut
    HintAnchors.tag(ownFocusMode, .focusModeButton, when: ownShown)
    HintAnchors.tag(ownDewAgent.hintTarget, .dewAgentButton, when: ownShown && !shown.dewAgentInSidebar)
  }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { isHiddenWhenOut ? nil : super.hitTest(point) }

  /// The header over a panel at `minX` in the window, its row `rowTop` down; `mirrored` with the sidebar on the right,
  /// `outset` from the panel's right edge to the window's. `docking`: the panel docking in place (`Sidebar.startDocking`),
  /// its stoplights where the top bar's left segment has them over a docked sidebar (`TopBar.stoplightsInset`, not the card's 23), so it
  /// hands over to that segment where it ends.
  func place(rowTop: CGFloat, minX: CGFloat, mirrored: Bool = false, outset: CGFloat = 0, docking: Bool = false) {
    self.rowTop = rowTop
    self.minX = minX
    self.docking = docking
    if self.mirrored != mirrored {
      self.mirrored = mirrored
      chrome.setAccessibilityIdentifier(mirrored ? "topbar.dragStrip.sidebar" : "topbar.dragStrip.left")
      row.editable = panelShown && !isHiddenWhenOut
      tagDewAgent()
    }
    self.outset = outset
    needsLayout = true
  }

  private func put(_ view: NSView, _ frame: CGRect) {
    LayerMotion.set(view, frame: frame, animation: layoutMotion)
  }

  override func layout() {
    super.layout()
    let rowHeight = Metrics.topBarRowHeight
    let fullScreen = shown.fullScreen
    let reserve = pageActions == nil ? 0 : Metrics.topBarButtonMaxWidth + TopBar.topBarButtonGap
    // Its own page buttons only where the page's aren't handed to it (the address on top, on the right).
    let ownShown = mirrored && showsOwnActions && pageActions == nil
    ownActions.isHidden = !ownShown || isHiddenWhenOut
    if mirrored {
      // Holding the page's buttons (handed over, or its own copies), it's the docked column's header at this width: the
      // same margins eased down as it narrows, the same gaps and the same room kept for them before Ask Dew compacts
      // (one layout, so nothing moves as it docks or floats).
      let actions = pageActions ?? (ownShown ? ownActions : nil)
      let crowded = actions == nil ? 0 : TopBar.headerCrowding(width: bounds.width)
      let rightLights = TopBar.headerRightLights(crowded: crowded)
      let hasLights = shown.rightSidebarHoldsStoplights && !fullScreen
      // Coming in (the column taking the window's stoplights from the top bar), at their place at once: from the frame
      // they were last laid out at, they slid across the header over its sidebar button.
      let lightsArriving = lights.isHidden
      lights.isHidden = !hasLights || isHiddenWhenOut
      var trailing: CGFloat?
      if hasLights {
        let size = lights.intrinsicContentSize
        let lightsX = bounds.width - rightLights.inset - size.width
        let frame = CGRect(x: lightsX, y: rowTop + (rowHeight - size.height) / 2, width: size.width, height: size.height)
        if lightsArriving { LayerMotion.set(lights, frame: frame, animation: nil) } else { put(lights, frame) }
        trailing = lightsX - rightLights.gap
      }
      let rightEdge = trailing ?? (bounds.width - Metrics.appMargin)
      let actionsReserve = actions.map {
        TopBar.actionReserve(width: bounds.width, room: rightEdge - TopBar.rightToggleInset - TopBar.buttonSize(sidebarToggle).width
          - TopBar.leftRowGap, actions: $0, row: row)
      } ?? 0
      DewAgentButton.show(dewAgent, active: shown.dewAgentActive, rewording: shown.rewording, ink: nil, appearance: effectiveAppearance)
      row.layoutMotion = layoutMotion
      TopBar.placeRightSidebarHeader(toggle: sidebarToggle, row: row, probe: rowProbe, minX: 0, width: bounds.width,
                                     rowTop: rowTop, trailingEdge: trailing, reserveBeforeRow: actionsReserve,
                                     actionGap: actions == nil ? nil : TopBar.headerActionGap(width: bounds.width, crowded: crowded),
                                     put: put)
      if let actions {
        if actions === ownActions { ownActions.layoutMotion = layoutMotion }
        TopBar.placePageActions(actions, start: TopBar.rightToggleInset, end: sidebarToggle.frame.minX - TopBar.topBarButtonGap,
                                width: bounds.width, rowTop: rowTop, visible: !isHiddenWhenOut, put: put)
      }
      if isHiddenWhenOut { row.isHidden = true }
      chrome.frame = bounds
      return
    }
    var x = (fullScreen ? TopBar.edgeInset : docking ? TopBar.stoplightsInset : TopBar.cardStoplightsInset) - minX
    lights.isHidden = fullScreen
    if !fullScreen {
      let size = lights.intrinsicContentSize
      put(lights, CGRect(x: x, y: rowTop + (rowHeight - size.height) / 2, width: size.width, height: size.height))
      x += size.width + TopBar.lightsGap
    }
    DewAgentButton.show(dewAgent, active: shown.dewAgentActive, rewording: shown.rewording, ink: nil, appearance: effectiveAppearance)
    row.layoutMotion = layoutMotion
    _ = TopBar.placeSidebarRow(toggle: sidebarToggle, row: row, probe: rowProbe, x: x, rowTop: rowTop, width: bounds.width,
                                   bandRoom: 0, reserveBeforeRow: reserve, put: put)
    if let pageActions {
      let end = row.isHidden ? bounds.width - Metrics.appMargin : row.frame.minX - TopBar.topBarButtonGap
      TopBar.placePageActions(pageActions, start: sidebarToggle.frame.maxX + TopBar.topBarButtonGap, end: end,
                              width: bounds.width, rowTop: rowTop, visible: !isHiddenWhenOut, put: put)
    }
    // Out, its row isn't found (its buttons' ids are the top bar's own over the docked sidebar).
    if isHiddenWhenOut { row.isHidden = true }
    chrome.frame = bounds
  }

  // MARK: The title-bar strip's drag

  // It lies in the window's title-bar strip over the top bar, whose own hold lets go under it (the bar's segments there
  // are covered): while the pointer is over the header's buttons or its chrome the window isn't movable, so a click's
  // small wobble on its sidebar toggle runs it instead of moving the window; its chrome drags and zooms the window
  // (`TopBar.holdWindow`, shared through `WindowMoveHold`).
  private var stripTracking: NSTrackingArea?
  /// The window this header made unmovable, to give back.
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

  /// Not movable while `point` (window coordinates) is over something of the header that takes a press; out, nothing is.
  /// Over the stoplights' system zoom button it stays movable, as on the top bar (macOS's window menu needs it).
  private func holdWindow(at point: NSPoint) {
    guard let window, (window as? MainWindow)?.movesByBackground != true, let superview,
          let hit = hitTest(superview.convert(point, from: nil)), !hit.isInNativeZoomButton else {
      releaseWindow()
      return
    }
    WindowMoveHold.hold(window, by: self)
    heldWindow = window
  }

  private func releaseWindow() {
    guard let held = heldWindow else { return }
    heldWindow = nil
    WindowMoveHold.release(held, by: self)
  }

  func recheckWindowHold(at point: NSPoint) { holdWindow(at: point) }
}
