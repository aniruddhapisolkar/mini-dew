import CoreGraphics
import Foundation
import Observation

/// Right panel (split screen / side views) state.
///
/// - Width: min 200, initial 400, max = window width × `sideViewType.maxFraction`; anything below 200
///   becomes 0 (closed). `showing` is `width ≥ 200`. An open panel is re-fitted to the window at launch, on
///   resize and when the side view changes (`fitToWindow()`).
/// - Two-step open (`showing = true`): `contentWidth` (the side content's frame) is set first, then
///   `width` (the hole/card) one `openStepDelay` (10 ms) later, so the main web view is resized once. With
///   `openStepRunner` set (the app), the second step runs right after the frame carrying the first is committed instead.
///   Closing sets `width = 0` at once and keeps `contentWidth` until the UI reports the close animation
///   finished (`closeAnimationDidComplete()`).
/// - `showHover`: drag-to-split hover mode (dragging a main tab while the panel is closed overlays it).
///
/// Persisted keys (native plist values, in the window's own layout: `ShellLayoutStore`): `rightPanelWidth` (Double), `showRightPanel` (Bool),
/// `sideViewType` (String raw value; an extension popup persists as "extensions", other modals restore
/// as `.home`).
///
/// Left to the UI/app layer: clearing the extension
/// popup web view, and moving keyboard focus from the side page to the main page on close. The
/// translator/Dew Agent popover flags are not here: `LayoutState.showingTranslatorPopover` owns the one
/// that affects layout.
@MainActor
@Observable
public final class RightPanelState {
  /// The split screen's divider is being dragged: its width follows the pointer, not an animation (the window keeps its
  /// cursor rects for that, `RootView`). Not observed: nothing redraws for it.
  @ObservationIgnored public var dividerDragging = false {
    didSet { if !dividerDragging { savePendingWidth() } }
  }
  /// What a divider drag would save (showing, and the width when requested open), saved once when it ends: each save
  /// rewrites the windows' layouts (`ShellLayoutStore`), too much for every drag event.
  @ObservationIgnored private var pendingWidthSave: (showing: Bool, width: Double?)?
  /// The panel's last width change was a divider drag crossing the minimum (`dragDivider`): under it, the panel shut;
  /// back over it (or a drag from the shut panel reaching it), it opened at the pointer's width. The shell moves that
  /// change on the interactive spring (`Animation.interactiveSpring()`, the root's width animation), not its usual
  /// slide or the drag's no motion. Set with the width by that change, cleared by any other width change, so it holds
  /// whenever the root draws the change and never reaches a later open or close. Not observed: it changes only with the
  /// width.
  @ObservationIgnored public private(set) var dividerCrossed = false
  /// `dragDivider`'s write is under way (`applyWidth` marks the width it sets when it crosses the minimum).
  @ObservationIgnored private var draggingDivider = false
  /// The width chosen before the divider drag began (`savedWidth`): a drag that ends shut keeps it, not the last one
  /// the drag passed over the minimum.
  @ObservationIgnored private var widthBeforeDrag: CGFloat?
  public static let minWidth: CGFloat = 200
  public static let initialWidth: CGFloat = 400
  /// Delay between setting `contentWidth` and `width` when opening.
  public static let openStepDelay: Duration = .milliseconds(10)

  enum DefaultsKey {
    static let width = "rightPanelWidth"
    static let showing = "showRightPanel"
    static let sideViewType = "sideViewType"
    static let all = [width, showing, sideViewType]
  }

  /// This window's saved layout: each window saves its own, as it changes.
  @ObservationIgnored private let store: ShellLayoutStore
  @ObservationIgnored private let scheduler: any ShellScheduler
  /// Current main-window width, or `nil` when unknown (then only the minimum applies).
  @ObservationIgnored public var windowWidthProvider: @MainActor () -> CGFloat?
  @ObservationIgnored private var pendingOpen: ScheduledWork?
  /// Observable counterpart of `pendingOpen != nil` so `isShowingOrOpening` wakes observers as soon as an open begins.
  private var opening = false
  /// Called when `(isShowingOrOpening, sideViewType, showHover)` changes.
  @ObservationIgnored public var onPanelStateChange: (@MainActor () -> Void)?
  private struct PanelSnapshot: Equatable {
    var open: Bool
    var view: SideViewType
    var hover: Bool
  }
  @ObservationIgnored private var lastNotifiedPanelState: PanelSnapshot?
  /// Runs the open's second step (`width`) instead of `scheduler`'s `openStepDelay`: the app's runs it right after the
  /// main run loop's next Core Animation commit (`ScheduledWork.afterCommit`), so the commit carrying the first step
  /// goes out first, as with the delay, but the step doesn't wait for a timer that fires behind the main thread's other
  /// work. Returning nil (or no runner: tests, `DEW_RIGHT_PANEL_OPEN_OLD=1`) uses `scheduler`. The step itself is the
  /// same, so the card's slide is too (the same width change, from 0 to the saved width, on the same animation).
  @ObservationIgnored public var openStepRunner: (@MainActor (@escaping @MainActor () -> Void) -> ScheduledWork?)?
  /// When the open's second step last ran (`ProcessInfo.systemUptime`): for timing tests.
  @ObservationIgnored public private(set) var openStepRanAt: TimeInterval?
  /// Called right after an open's width step (the card opens in this pass): what the card shows can be put in place
  /// before it's drawn (`AppState.showSidePageAtOpenStep`).
  @ObservationIgnored public var didOpenStep: (@MainActor () -> Void)?
  @ObservationIgnored private var contentCollapsePending = false

  /// - Parameters:
  ///   - defaults: store for the plain keys (inject a named suite in tests).
  ///   - scheduler: runs the 10 ms second step of the two-step open.
  ///   - windowWidth: provider of the main window's width (`NSWindow.frame.width`).
  public convenience init(
    defaults: UserDefaults,
    scheduler: any ShellScheduler,
    windowWidth: @escaping @MainActor () -> CGFloat? = { nil }
  ) {
    self.init(store: ShellLayoutStore(defaults: defaults), scheduler: scheduler, windowWidth: windowWidth)
  }

  /// - Parameter store: the window's own saved layout (`AppState.windowID`).
  public init(
    store: ShellLayoutStore,
    scheduler: any ShellScheduler,
    windowWidth: @escaping @MainActor () -> CGFloat? = { nil }
  ) {
    self.store = store
    self.scheduler = scheduler
    self.windowWidthProvider = windowWidth

    let savedWidth = store.double(DefaultsKey.width).map { CGFloat($0) } ?? Self.initialWidth
    let savedShowing = store.bool(DefaultsKey.showing) ?? false
    let initialWidth = savedShowing ? savedWidth : 0

    self.savedWidth = savedWidth
    self.storedWidth = initialWidth
    self.contentWidth = initialWidth
    let restoredType = store.string(DefaultsKey.sideViewType) ?? SideViewType.home.rawValue
    let restoredView = SideViewType(rawValue: restoredType) ?? .home
    self.sideViewType = restoredView
    self.lastNotifiedPanelState = PanelSnapshot(open: initialWidth >= Self.minWidth, view: restoredView, hover: false)
  }

  // MARK: - Side view type

  /// What the panel shows. Persisted; an extension popup is persisted as `.extensions`. An open panel takes the new
  /// side view's share of the window (`fitToWindow()`).
  public var sideViewType: SideViewType {
    didSet {
      // Anything chosen while a close's way home waits (Downloads straight from the toolbar, say) is what opens instead.
      homeOnNextOpen = false
      if !changingExtensionSidePanel, case .modal(.extensionSidePanel(let id)) = oldValue, sideViewType != oldValue {
        extensionSidePanelLeft(id)
      }
      // Switched to Ask Dew with the panel open: an entry of quick access.
      if sideViewType == .assistant, oldValue != .assistant, isShowingOrOpening { noteAssistantEntry() }
      if sideViewType != oldValue {
        let left = oldValue
        leftSideView = (left, Date())
        Task { @MainActor [weak self] in
          if let self, self.leftSideView?.type == left { self.leftSideView = (left, Date()) }
        }
      }
      store.set(persistedSideViewType.rawValue, DefaultsKey.sideViewType)
      fitToWindow()
      notifyPanelStateIfChanged()
    }
  }

  /// What's saved for `sideViewType` (an extension popup as `.extensions`, an extension's side panel as what it took
  /// the panel from).
  private var persistedSideViewType: SideViewType {
    if homeOnNextOpen { return .home }
    if case .modal(.extensionPopup) = sideViewType { return .extensions }
    if let saved = extensionSidePanelReturn { return saved.sideViewType }
    return sideViewType
  }

  // MARK: Ask Dew's quick access

  /// Times the panel was entered on Ask Dew: opened on it, or switched to it while open. What the panel opens on is
  /// checked on entry only; a chat already on screen never times out. Each entry is decided again
  /// by Dew Agent's chat; one window's never moves another's.
  public private(set) var assistantEntry = 0
  /// What quick access shows in this window now (`AgentPanelView`): transient, never saved. One chosen
  /// while the panel is closed (`entry` nil) is what its next entry opens on.
  public var agentPanel: AgentPanelShown?
  /// Who made the latest entry: the person's counts as their use of the chat it opens on (once that's decided), however
  /// they opened it (Ask Dew, the split handle, a side view given back); another agent's input, a card's automatic
  /// opening (`openingAutomatically`) and a relaunch's restored panel don't.
  @ObservationIgnored public private(set) var assistantEntryOrigin: AssistantEntryOrigin = .restore
  /// The entry whose decision and use were handled: each is handled once.
  @ObservationIgnored public var assistantEntryHandled = 0
  @ObservationIgnored private var automaticEntry = false
  /// Each entry, as it's made (`noteAssistantEntry`): Ask Dew decides it and counts it as the person's use when theirs
  /// without waiting for the panel to draw.
  @ObservationIgnored public var onAssistantEntry: (@MainActor () -> Void)?

  /// Opens or switches the panel for Dew itself (a card's fallback): its entry isn't the person's.
  public func openingAutomatically(_ body: () -> Void) {
    automaticEntry = true
    defer { automaticEntry = false }
    body()
  }

  /// The thread this window's list field starts (a chat nothing was asked in yet):
  /// its first question makes it a thread and the panel shows it.
  @ObservationIgnored public var agentPanelDraft: UUID?

  /// A new entry on Ask Dew: the panel opened on it or switched to it (here), or its window's workspace switched while
  /// it's open. A view chosen while the panel was closed is this entry's.
  public func noteAssistantEntry() {
    assistantEntryOrigin = automaticEntry ? .automatic : AgentInput.isActive ? .agent : .person
    assistantEntry += 1
    if agentPanel != nil, agentPanel?.entry == nil { agentPanel?.entry = assistantEntry }
    onAssistantEntry?()
  }

  // MARK: Extension side panels

  /// What the panel showed before an extension's side panel took it (and whether it was open), given back when the
  /// extension's panel goes (`hideExtensionSidePanel()`). Nil while no extension's side panel shows.
  public private(set) var extensionSidePanelReturn: (sideViewType: SideViewType, showing: Bool)?
  /// The user closed the panel, or put another side view in it, while `extensionID`'s side panel showed: the extension's
  /// panel is closed (not kept for the page). Not called for `showExtensionSidePanel` / `hideExtensionSidePanel`.
  @ObservationIgnored public var extensionSidePanelDidLeave: ((_ extensionID: String) -> Void)?
  @ObservationIgnored private var changingExtensionSidePanel = false

  /// The extension whose side panel the panel shows, if any.
  public var extensionSidePanelID: String? {
    if case .modal(.extensionSidePanel(let id)) = sideViewType { return id }
    return nil
  }

  /// An extension's side panel is covering an open Ask Dew panel (`extensionSidePanelReturn`).
  public var extensionReturnsToAssistant: Bool {
    extensionSidePanelReturn.map { $0.sideViewType == .assistant && $0.showing } ?? false
  }

  /// Drops an open Ask Dew return saved behind an extension's side panel so hiding that panel closes instead of
  /// reopening Ask Dew on another page.
  public func collapseAssistantReturn() {
    guard extensionSidePanelReturn?.sideViewType == .assistant else { return }
    extensionSidePanelReturn?.showing = false
    if dividerDragging {
      pendingWidthSave = (false, pendingWidthSave?.width)
    } else {
      store.set(false, DefaultsKey.showing)
    }
  }

  /// Updates a saved split or closed return state behind an extension's side panel when switching workspaces, so hiding
  /// a page-specific extension panel on the new workspace (or relaunching on it) restores that workspace's Side Page
  /// open state instead of the departing workspace's. Open non-split panels (Ask Dew, Downloads, Extensions, Cheat
  /// Sheet) stay untouched.
  public func updateSplitReturn(wantsSideOpen: Bool) {
    guard let saved = extensionSidePanelReturn else { return }
    let isSplitOrClosed = !saved.showing || saved.sideViewType == .sideWebView || saved.sideViewType == .home
    guard isSplitOrClosed else { return }
    let updated: (sideViewType: SideViewType, showing: Bool) = wantsSideOpen
      ? (.sideWebView, true)
      : (saved.sideViewType, false)
    extensionSidePanelReturn = updated
    store.set(persistedSideViewType.rawValue, DefaultsKey.sideViewType)
    if dividerDragging {
      pendingWidthSave = (updated.showing, pendingWidthSave?.width)
    } else {
      store.set(updated.showing, DefaultsKey.showing)
    }
  }

  /// Whether a non-split right panel stays open (or an extension side panel shows) across a workspace switch.
  /// - Parameter extensionSidePanelShowsOnDestination: whether an extension side panel will show on the destination
  ///   page (either following from the departing workspace or re-showing a hidden session on the destination).
  public func nonSplitPanelStaysOnSwitch(
    enteringAgents: Bool,
    autoCollapseAskDew: Bool,
    holdsAskDewOpen: Bool,
    extensionSidePanelShowsOnDestination: Bool = false
  ) -> Bool {
    if extensionSidePanelShowsOnDestination { return true }
    guard isShowingOrOpening, !showHover else { return false }
    if extensionSidePanelID != nil {
      guard let saved = extensionSidePanelReturn, saved.showing else { return false }
      return Self.nonSplitViewStays(saved.sideViewType, enteringAgents: enteringAgents,
                                    autoCollapseAskDew: autoCollapseAskDew, holdsAskDewOpen: holdsAskDewOpen)
    }
    if sideViewType.isModal { return true }
    return Self.nonSplitViewStays(sideViewType, enteringAgents: enteringAgents,
                                  autoCollapseAskDew: autoCollapseAskDew, holdsAskDewOpen: holdsAskDewOpen)
  }

  private static func nonSplitViewStays(
    _ view: SideViewType,
    enteringAgents: Bool,
    autoCollapseAskDew: Bool,
    holdsAskDewOpen: Bool
  ) -> Bool {
    if view == .assistant {
      if enteringAgents { return false }
      return !(autoCollapseAskDew && !holdsAskDewOpen)
    }
    return view != .sideWebView && view != .home
  }

  /// Predicted landed right-panel state for a swipe preview (`PreviewLook`): whether the Side Page shows, which pane
  /// holds keyboard focus, and which page sits in the secondary pane after `followPair` / Agents New Chat settle.
  public struct PreviewPrediction: Equatable, Sendable {
    public var splitShowsSide: Bool
    public var focus: FocusedPane
    public var secondaryTabID: UUID?
    public init(splitShowsSide: Bool, focus: FocusedPane, secondaryTabID: UUID?) {
      self.splitShowsSide = splitShowsSide
      self.focus = focus
      self.secondaryTabID = secondaryTabID
    }
  }

  /// Resolves the destination page that will sit in the secondary pane once `followPair` / Agents New Chat run.
  public static func previewLandedSecondary(in workspace: Workspace, agentsNewChat: Bool) -> BrowserTab? {
    if !workspace.isAgents, let primary = workspace.primaryTab, let attached = workspace.attachedSide(of: primary) {
      return attached
    }
    if agentsNewChat { return nil }
    guard let shown = workspace.secondaryTab else { return nil }
    if let owner = workspace.attachedMain(of: shown), owner !== workspace.primaryTab {
      return workspace.liveState.lastLooseSide.flatMap {
        $0 !== shown && workspace.secondaryTabs.contains($0) && !$0.liveState.pendingDeletion ? $0 : nil
      }
    }
    return shown
  }

  /// Resolves the destination swipe preview state (`splitShowsSide`, `focus`, `secondaryTabID`) for `workspace`.
  public static func previewDestination(
    in workspace: Workspace,
    agentsNewChat: Bool,
    looseSideRememberedOpen: Bool,
    nonSplitPanelStays: Bool,
    extensionSidePanelShowsOnDestination: Bool
  ) -> PreviewPrediction {
    let isPaired = !workspace.isAgents && workspace.primaryTab.flatMap { workspace.attachedSide(of: $0) } != nil
    let landedSecondary = previewLandedSecondary(in: workspace, agentsNewChat: agentsNewChat)
    let splitShowsSide = previewSplitShowsSide(
      isPaired: isPaired,
      wantsLooseSideOpen: !agentsNewChat && landedSecondary != nil && looseSideRememberedOpen,
      nonSplitPanelStays: nonSplitPanelStays,
      extensionSidePanelShowsOnDestination: extensionSidePanelShowsOnDestination
    )
    let rawFocus = workspace.liveState.focusedOn
    let focus: FocusedPane = rawFocus == .secondary && !splitShowsSide ? .primary : rawFocus
    return PreviewPrediction(splitShowsSide: splitShowsSide, focus: focus, secondaryTabID: landedSecondary?.id)
  }

  /// Predicts whether a destination workspace's Side Page will be visible once a workspace switch lands.
  /// A returning/following extension side panel on the destination covers both paired and loose Side Pages.
  public static func previewSplitShowsSide(
    isPaired: Bool,
    wantsLooseSideOpen: Bool,
    nonSplitPanelStays: Bool,
    extensionSidePanelShowsOnDestination: Bool
  ) -> Bool {
    if extensionSidePanelShowsOnDestination { return false }
    if isPaired { return true }
    if nonSplitPanelStays { return false }
    return wantsLooseSideOpen
  }

  /// The destination page that will hold focus after `followPair` settles `landedSecondary` on landing, used when
  /// checking whether a page-specific extension side panel belongs to the landed page rather than a replaced Side Page.
  public static func previewFocusedTab(
    primary: BrowserTab?,
    landedSecondary: BrowserTab?,
    focusedOn: FocusedPane
  ) -> BrowserTab? {
    focusedOn == .secondary ? (landedSecondary ?? primary) : primary
  }

  /// Shows `extensionID`'s side panel: it takes the panel (a side page, a side view or nothing), which comes back with
  /// `hideExtensionSidePanel()`. Another extension's panel showing is replaced; what it had taken the panel from stays the
  /// one to give back.
  public func showExtensionSidePanel(_ extensionID: String) {
    changingExtensionSidePanel = true
    defer { changingExtensionSidePanel = false }
    if extensionSidePanelReturn == nil {
      extensionSidePanelReturn = (viewOnNextOpen, isShowingOrOpening)
    }
    sideViewType = .modal(.extensionSidePanel(extensionID: extensionID))
    if !isShowingOrOpening { setShowing(true) }
  }

  /// The extension's side panel goes: the panel shows what it showed before (closed if it was closed).
  public func hideExtensionSidePanel() {
    guard let saved = extensionSidePanelReturn else { return }
    changingExtensionSidePanel = true
    defer { changingExtensionSidePanel = false }
    extensionSidePanelReturn = nil
    if saved.showing {
      sideViewType = saved.sideViewType
    } else {
      setShowing(false)
      sideViewType = saved.sideViewType
    }
  }

  /// The user took the panel from an extension's side panel (another side view, or closed it).
  private func extensionSidePanelLeft(_ extensionID: String) {
    extensionSidePanelReturn = nil
    extensionSidePanelDidLeave?(extensionID)
  }

  // MARK: - Width

  /// Last requested visible width (restored on open). This is the requested value
  /// before the window clamp, so a narrow side view (0.22) does not shrink the width restored later for
  /// a wide one (0.40).
  public private(set) var savedWidth: CGFloat

  private var storedWidth: CGFloat

  /// A width the open panel takes for now, over the person's (`savedWidth`): its side page's card is wider than its pane,
  /// or it's an agent's page beside its chat in the Agents hub (`AppState.fitSideCard`; `.infinity` there: the window's
  /// whole share, `maxWidth`, as the window resizes). Never saved: the person's width comes back when it's cleared, and
  /// stays what a later open restores and what's saved. Set while the panel opens, the open goes straight to it. Only
  /// ever wider than theirs; capped, as theirs is, at `maxWidth`. nil: none.
  public private(set) var temporaryWidth: CGFloat?
  /// The person set the width (the divider dragged) while it was grown: their width stands, and the grow is dropped.
  @ObservationIgnored public var temporaryWidthDropped: (@MainActor () -> Void)?

  /// Grows the open panel to `proposed` for now (`temporaryWidth`), or gives the person's width back (nil, or a width no
  /// wider than theirs). Animated as any width change (`RootView`). Nothing is saved.
  public func setTemporaryWidth(_ proposed: CGFloat?) {
    let grown = proposed.flatMap { $0 > min(savedWidth, maxWidth) ? $0 : nil }
    guard grown != temporaryWidth else { return }
    temporaryWidth = grown
    // Opening: its content is laid out at the width the open's step goes to (`setShowing`), so the page is sized once.
    if pendingOpen != nil {
      contentWidth = openingWidth
      return
    }
    guard storedWidth > 0, !contentCollapsePending else { return }
    let width = fittedWidth
    guard width != storedWidth else { return }
    storedWidth = width
    dividerCrossed = false
    contentWidth = width
  }

  /// The open panel's width: the person's (`savedWidth`), or `temporaryWidth` while that's wider, within the window's
  /// share for the side view (`maxWidth`) and never below `minWidth`.
  private var fittedWidth: CGFloat { max(Self.minWidth, min(max(savedWidth, temporaryWidth ?? 0), maxWidth)) }

  /// The width an open goes to: the person's (`openWidth`), or `fittedWidth` while a temporary width is set; 0 when theirs
  /// wouldn't open.
  private var openingWidth: CGFloat {
    let width = clampedWidth(savedWidth)
    return width > 0 && temporaryWidth != nil ? fittedWidth : width
  }

  /// Width of the side card / hole. Setting it (live resize) also moves `contentWidth`, clamps to
  /// `maxWidth`, and treats anything below 200 as closed (0). A width set while the panel is grown for a card
  /// (`temporaryWidth`) is the person's: the grow is dropped (`temporaryWidthDropped`).
  public var width: CGFloat {
    get { storedWidth }
    set {
      if temporaryWidth != nil {
        temporaryWidth = nil
        temporaryWidthDropped?()
      }
      // Opened by its width (the split handle dragged open) on Ask Dew: an entry, once.
      // Not the scheduled second step of `showing = true` (that one counted already), nor a resize of an open panel.
      let opens = !showing && pendingOpen == nil
      if opens, clampedWidth(newValue) > 0 { takeHomeOnOpen() }
      applyWidth(newValue, updatesContent: true)
      if opens, showing, sideViewType == .assistant { noteAssistantEntry() }
    }
  }

  /// The width an open goes to now: `savedWidth`, capped at the window's share for the side view (`maxWidth`); 0 when the
  /// saved width is under `minWidth` (it wouldn't open). Where a closed side view kept in the window waits (`SidePaneCard.parked`).
  public var openWidth: CGFloat { clampedWidth(savedWidth) }

  /// Frame width of the side content. Leads `width` when opening and trails it when closing.
  public private(set) var contentWidth: CGFloat

  /// Drag-to-split hover mode: the panel overlays the main card while a main tab is dragged over it.
  public var showHover: Bool = false {
    didSet {
      if showHover != oldValue { notifyPanelStateIfChanged() }
    }
  }

  /// `windowWidth × sideViewType.maxFraction`, or `.infinity` when the window width is unknown; never under `minWidth`.
  /// Downloads takes 22% of the window, under the minimum below 909 pt: it opens at the minimum there, as
  /// `fitToWindow` keeps an open one, rather than not opening at all.
  public var maxWidth: CGFloat {
    max(Self.minWidth, (windowWidthProvider() ?? .infinity) * sideViewType.maxFraction)
  }

  /// Handle-drag rubber band: past `maxWidth` the width grows as `max + sqrt(overshoot)`.
  public func rubberBandedWidth(_ proposed: CGFloat) -> CGFloat {
    LayoutState.rubberBandedWidth(proposed, limit: maxWidth)
  }

  /// A drag of the split handle, the panel's width now `proposed` (rubber-banded past its maximum), as a live resize sets
  /// it: under the minimum it shuts, at once, mid-drag; back over it (or a shut panel dragged out to it), it opens at the
  /// pointer's width. Those two changes are marked (`dividerCrossed`): the shell springs them. The drag's width is saved
  /// once, when it ends (`endDividerDrag`). A plain write, never in an animated transaction (rule 12).
  public func dragDivider(to proposed: CGFloat) {
    if !dividerDragging { widthBeforeDrag = savedWidth }
    dividerDragging = true
    draggingDivider = true
    width = rubberBandedWidth(proposed)
    draggingDivider = false
    // Shut by the drag: the width it opens at again (⌘→ mid-drag too) is the one from before the drag.
    if !showing { keepWidthBeforeDrag() }
  }

  /// The split handle let go (or its drag cut off): the panel stays as the drag left it, open or shut, and the drag's
  /// width is saved, once. Ended shut (under the minimum, or closed meanwhile), the width it opens at again is the one
  /// from before the drag, and the close is the person's: an extension's side panel in it closes, as any close of it
  /// does (`setShowing(false)` on the panel the drag already shut; its width doesn't change, so nothing moves).
  public func endDividerDrag() {
    if !showing {
      keepWidthBeforeDrag()
      setShowing(false)
    }
    widthBeforeDrag = nil
    dividerDragging = false
  }

  /// The width from before the divider drag as the one to open at (and to save when the drag ends).
  private func keepWidthBeforeDrag() {
    guard let before = widthBeforeDrag, before != savedWidth else { return }
    savedWidth = before
    pendingWidthSave = (pendingWidthSave?.showing ?? false, Double(before))
  }

  /// `width ≥ 200`. Setting `true` runs the two-step open to `savedWidth`; `false` closes (an extension
  /// popup side view falls back to `.extensions`).
  public var showing: Bool {
    get { storedWidth >= Self.minWidth }
    set { setShowing(newValue) }
  }

  /// Showing, or opening (its delayed width step has not run yet): what a toggle reads. `showing` follows the width, which
  /// trails an open by `openStepDelay`, so a toggle pressed in between read the panel as closed and opened it again.
  public var isShowingOrOpening: Bool { showing || opening }

  /// When the panel last closed (or an open was called off): its content still draws while the card shrinks, so what
  /// it showed is held a moment longer. Stamped again once the main thread is
  /// free: after a stall, the card only starts shrinking then, so the hold counts from when it's drawn.
  @ObservationIgnored public private(set) var closedAt: Date?

  /// The side view the panel last switched away from, and when: the old one fades out under the new one, so what it
  /// showed is held a moment longer too. Stamped again once the main thread is free, as `closedAt`.
  @ObservationIgnored public private(set) var leftSideView: (type: SideViewType, at: Date)?

  /// The panel closed: now, and again once the main thread is free (when the close starts drawing).
  private func noteClosed() {
    closedAt = Date()
    Task { @MainActor [weak self] in self?.closedAt = Date() }
  }

  /// Toggles the requested state, including an open whose delayed width step has not run yet.
  /// Two inputs delivered in one run-loop pass cancel rather than scheduling another open.
  public func toggleShowing() {
    setShowing(!isShowingOrOpening)
  }

  /// A side view's toggle (cheat sheet, extensions, downloads, …): closes the panel when it shows `type` or is opening on it,
  /// else shows `type`. Same rule as `toggleShowing()`.
  public func toggleSideView(_ type: SideViewType) {
    if isShowingOrOpening && sideViewType == type {
      setShowing(false)
    } else {
      sideViewType = type
      setShowing(true)
    }
  }

  /// A side view's ✕ (Downloads, Extensions): the panel closes as any close does, still showing that view while it
  /// slides out, and opens next on the side home, a relaunch's too. The home is saved at once; the view changes to it
  /// as the panel next opens, however it opens (a toggle, a shortcut, the split handle), so nothing swaps while it
  /// slides. Choosing a view meanwhile (a toolbar button, a command) opens on that view instead. Already shut (a second
  /// click as it slides out): the same, so the home still doesn't swap in mid-slide.
  public func closeToHome() {
    setShowing(false)
    homeOnNextOpen = true
    store.set(persistedSideViewType.rawValue, DefaultsKey.sideViewType)
  }

  /// A close by its ✕ waits to show the side home on the next open (`closeToHome`). Cleared by any change of view.
  @ObservationIgnored private var homeOnNextOpen = false

  /// The view to keep or give back for the panel: what it shows while open; while shut, what it opens on next (the side
  /// home after a ✕, though `sideViewType` keeps the view it slid out with). Read this, not `sideViewType`, to save the
  /// panel and put it back later (an extension's side panel's return, a move's undo).
  public var viewOnNextOpen: SideViewType { homeOnNextOpen ? .home : sideViewType }

  /// Opening: a close by a ✕ goes home first (`closeToHome`), before anything reads the view to open on.
  private func takeHomeOnOpen() {
    guard homeOnNextOpen else { return }
    sideViewType = .home
  }

  /// Re-fits an open panel to the window: the width the user chose (`savedWidth`), capped at the window's share for the
  /// side view (`maxWidth`) and never below `minWidth`, so resizing never closes it. Call once the window's width is known
  /// at launch (the saved width is restored as is) and on every resize: a panel opened in a wide window would otherwise
  /// keep its width after the window shrinks and cover the sidebar. Widening the window gives the chosen width back.
  /// Nothing is persisted (the preference stays).
  public func fitToWindow() {
    guard storedWidth > 0, pendingOpen == nil else { return }
    let width = fittedWidth
    guard width != storedWidth else { return }
    storedWidth = width
    dividerCrossed = false
    if !contentCollapsePending {
      contentWidth = width
    }
  }

  /// Opens the panel in one step, at its width now, with no width step a commit later (`showing = true`'s two steps size
  /// a page on screen once; here no page is on screen yet). For a window about to be drawn as it ends up: setup's hand-off,
  /// where the window grows into its frame. `windowWidth`: the width the window is going to, for its share (`maxWidth`)
  /// before it's there; nil: as it is now.
  public func openAtOnce(windowWidth: CGFloat? = nil) {
    pendingOpen?.cancel()
    pendingOpen = nil
    opening = false
    defer { notifyPanelStateIfChanged() }
    guard !showing else { return }
    let cap = windowWidth.map { max(Self.minWidth, $0 * sideViewType.maxFraction) } ?? maxWidth
    let width = min(savedWidth, cap)
    guard width >= Self.minWidth else { return }
    if sideViewType == .assistant { noteAssistantEntry() }
    contentCollapsePending = false
    pendingWidthSave = (extensionSidePanelReturn?.showing ?? true, Double(savedWidth))
    savePendingWidth()
    storedWidth = width
    contentWidth = width
    openStepRanAt = ProcessInfo.processInfo.systemUptime
    didOpenStep?()
  }

  /// Completes a close: collapses `contentWidth` to 0 once the UI's close animation has finished.
  /// No-op if the panel was reopened in the meantime.
  public func closeAnimationDidComplete() {
    guard contentCollapsePending else { return }
    contentCollapsePending = false
    contentWidth = 0
  }

  private func setShowing(_ newValue: Bool) {
    if newValue, !isShowingOrOpening { takeHomeOnOpen() }
    if !newValue, case .modal(.extensionPopup) = sideViewType, showing {
      sideViewType = .extensions
    }
    // Closed by the user while an extension's side panel showed (a drag below the minimum has already made it 0 wide):
    // the extension's panel closes and the panel keeps what it showed before for next time.
    if !newValue, !changingExtensionSidePanel, case .modal(.extensionSidePanel(let id)) = sideViewType {
      let previous = extensionSidePanelReturn?.sideViewType ?? .home
      changingExtensionSidePanel = true
      sideViewType = previous
      changingExtensionSidePanel = false
      extensionSidePanelLeft(id)
    }

    // A pending open step is canceled: closing within those 10 ms (the panel still "not showing") keeps it shut.
    let wasOpening = pendingOpen != nil
    // Opened on Ask Dew (not one already open or opening): an entry of quick access.
    if newValue, !showing, !wasOpening, sideViewType == .assistant { noteAssistantEntry() }
    pendingOpen?.cancel()
    pendingOpen = nil
    opening = false
    contentCollapsePending = false

    guard showing != newValue else {
      if wasOpening && !newValue {
        // Called off before its step: a temporary width set as it opened goes with it, as with any close.
        temporaryWidth = nil
        contentWidth = storedWidth
        noteClosed()
        notifyPanelStateIfChanged()
      }
      return
    }

    if newValue {
      contentWidth = openingWidth
      opening = true
      let step: @MainActor () -> Void = { [weak self] in
        guard let self else { return }
        openStepRanAt = ProcessInfo.processInfo.systemUptime
        applyWidth(savedWidth, updatesContent: false)
        pendingOpen = nil
        opening = false
        // A temporary width set as it opened: the open goes to it, the person's width still the one saved.
        if temporaryWidth != nil, storedWidth > 0 { storedWidth = fittedWidth }
        if contentWidth != storedWidth { contentWidth = storedWidth }
        didOpenStep?()
        notifyPanelStateIfChanged()
      }
      pendingOpen = openStepRunner?(step) ?? scheduler.schedule(after: Self.openStepDelay, step)
      if pendingOpen == nil { opening = false }
      notifyPanelStateIfChanged()
    } else {
      // A grow for a card ends with the panel: it opens next at the person's width.
      temporaryWidth = nil
      applyWidth(0, updatesContent: false)
      contentCollapsePending = true
      noteClosed()
      notifyPanelStateIfChanged()
    }
  }

  private func savePendingWidth() {
    guard let pending = pendingWidthSave else { return }
    pendingWidthSave = nil
    store.set(pending.showing, DefaultsKey.showing)
    if let width = pending.width { store.set(width, DefaultsKey.width) }
  }

  private func clampedWidth(_ proposed: CGFloat) -> CGFloat {
    let width = min(proposed, maxWidth)
    return width >= Self.minWidth ? width : 0
  }

  private func applyWidth(_ proposed: CGFloat, updatesContent: Bool) {
    let width = clampedWidth(proposed)

    // Persisted from the requested value (see `savedWidth`).
    let requestedShowing = proposed >= Self.minWidth && proposed.isFinite
    // An extension's side panel isn't restored at launch: what it took the panel from is.
    let widthToSave = requestedShowing ? Double(proposed) : pendingWidthSave?.width
    pendingWidthSave = (extensionSidePanelReturn?.showing ?? requestedShowing, widthToSave)
    if !dividerDragging { savePendingWidth() }
    if requestedShowing { savedWidth = proposed }

    // A drag crossing the minimum, either way: the shell springs it (`dividerCrossed`). A width that doesn't change
    // (the drag on under the minimum, shut) leaves the mark for the root to read.
    if width != storedWidth { dividerCrossed = draggingDivider && (width >= Self.minWidth) != (storedWidth >= Self.minWidth) }
    storedWidth = width
    if updatesContent {
      // The clamped value, never the requested one.
      contentWidth = width
    }
    notifyPanelStateIfChanged()
  }

  private func notifyPanelStateIfChanged() {
    let snapshot = PanelSnapshot(open: isShowingOrOpening, view: sideViewType, hover: showHover)
    guard snapshot != lastNotifiedPanelState else { return }
    lastNotifiedPanelState = snapshot
    onPanelStateChange?()
  }
}

/// Who opened the panel on Ask Dew (`RightPanelState.assistantEntryOrigin`).
public enum AssistantEntryOrigin: Sendable {
  /// As the last launch left it.
  case restore
  case person
  /// Input another agent delivered (`AgentInput`).
  case agent
  /// Dew, for a card with nowhere else to go.
  case automatic
}
