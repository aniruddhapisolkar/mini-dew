import CoreGraphics
import Foundation
import Observation

/// Left sidebar + top bar layout state.
///
/// Includes the `toggleLeftPanel` command rules and the
/// "keep the floating sidebar open while dragging" rule.
///
/// Sidebar states:
/// - **A. Docked**: `leftPanelFloatingEnabled == false`, `leftPanelWidth ∈ [180, 350]` (content is inset).
/// - **B. Floating, hidden**: `leftPanelFloatingEnabled == true`, `leftPanelWidth == 0` (edge-hover reveals it).
/// - **C. Floating, shown**: `leftPanelFloatingEnabled == true`, `leftPanelWidth == savedLeftPanelWidth`
///   (sidebar overlays the page; the page is not resized).
///
/// There is no onboarding walkthrough gate: widths below the minimum always collapse the sidebar.
///
/// Persisted keys (native plist values, in the window's own layout: `ShellLayoutStore`): `leftPanelWidth` (Double),
/// `showLeftPanel` (Bool), `leftPanelFloatingEnabled` (Bool), `isSmallWindow` (Bool), `showLeftPanelCached` (Bool, only
/// while small). In focus mode the sidebar's shown and docked aren't saved: focus mode isn't restored at launch, so the
/// window comes back with its sidebar as it was before focus mode.
@MainActor
@Observable
public final class LayoutState {
  // MARK: - Metrics

  /// Narrowest visible sidebar. Anything below collapses to 0 (hidden, floating).
  public static let minLeftPanelWidth: CGFloat = 180
  /// Widest sidebar; larger widths are clamped (drags rubber-band past it, see `rubberBandedWidth`).
  public static let maxLeftPanelWidth: CGFloat = 350
  /// Width used before the user ever resized the sidebar (0.9 × max = 315).
  public static let defaultLeftPanelWidth: CGFloat = maxLeftPanelWidth * 0.9
  /// Frame margin around the content cards.
  public static let appMargin: CGFloat = 8
  /// Content card corner radius (equals the margin).
  public static let appCornerRadius: CGFloat = appMargin
  /// Windows narrower than this are "small": the sidebar is forced floating.
  public static let smallWindowWidthThreshold: CGFloat = 1000
  /// Full-screen menu-bar reveal shift of a floating top bar, on notched / non-notched screens.
  public static let topBarShiftWithNotch: CGFloat = 30
  public static let topBarShiftWithoutNotch: CGFloat = 52

  enum DefaultsKey {
    static let leftPanelWidth = "leftPanelWidth"
    static let showLeftPanel = "showLeftPanel"
    static let leftPanelFloatingEnabled = "leftPanelFloatingEnabled"
    static let isSmallWindow = "isSmallWindow"
    static let showLeftPanelCached = "showLeftPanelCached"
    static let all = [leftPanelWidth, showLeftPanel, leftPanelFloatingEnabled, isSmallWindow, showLeftPanelCached]
  }

  /// This window's saved layout (each window saves its own, as it changes).
  @ObservationIgnored private let store: ShellLayoutStore

  /// Whether a small window's sidebar was docked goes with the small-window mode, so the same window widened after a
  /// relaunch (or a new window opened wide from it) docks it again as it would have. Not in focus mode, whose own
  /// memory of it (`AppFocusState`) isn't saved: the saved layout is the one outside focus mode
  /// (`persistSmallWindowInFocusMode`).
  private func persistShowLeftPanelCached() {
    guard !focusModeActive else { return }
    if let showLeftPanelCached {
      store.set(showLeftPanelCached, DefaultsKey.showLeftPanelCached)
    } else {
      store.remove(DefaultsKey.showLeftPanelCached)
    }
  }

  /// The window got small or wide in focus mode: the saved layout, the one outside focus mode (focus mode isn't
  /// restored at launch), changes as it would have outside it. Small: a docked sidebar hides and floats, remembering it
  /// was docked; wide: one that was docked docks again. It's what ending focus mode then gives (`AppFocusState`, which
  /// hands "was docked" between the two memories), so a window quit in focus mode comes back as ending it would have
  /// left it.
  private func persistSmallWindowInFocusMode() {
    let savedShown = store.bool(DefaultsKey.showLeftPanel) ?? true
    let savedFloating = store.bool(DefaultsKey.leftPanelFloatingEnabled) ?? !savedShown
    if isSmallWindow {
      store.set(savedShown && !savedFloating, DefaultsKey.showLeftPanelCached)
      store.set(false, DefaultsKey.showLeftPanel)
      store.set(true, DefaultsKey.leftPanelFloatingEnabled)
    } else {
      if store.bool(DefaultsKey.showLeftPanelCached) == true {
        store.set(true, DefaultsKey.showLeftPanel)
        store.set(false, DefaultsKey.leftPanelFloatingEnabled)
      }
      store.remove(DefaultsKey.showLeftPanelCached)
    }
  }

  /// Focus mode's hidden floating sidebar isn't saved (focus mode isn't restored at launch).
  private func persistSidebarShown(_ shown: Bool) {
    if !focusModeActive { store.set(shown, DefaultsKey.showLeftPanel) }
  }

  // MARK: - Init

  /// - Parameters:
  ///   - defaults: store for the plain keys (inject a named suite in tests).
  ///   - autoHideTopBar: initial value of the "always show top bar" preference, inverted
  ///     (`AppPreference.enableAutoHideTopbar`). Keep `autoHideTopBar` in sync afterwards.
  public convenience init(defaults: UserDefaults, autoHideTopBar: Bool = false) {
    self.init(store: ShellLayoutStore(defaults: defaults), autoHideTopBar: autoHideTopBar)
  }

  /// - Parameter store: the window's own saved layout (`AppState.windowID`).
  public init(store: ShellLayoutStore, autoHideTopBar: Bool = false) {
    self.store = store

    let saved = store.double(DefaultsKey.leftPanelWidth).map { CGFloat($0) }
    let savedWidth = Self.clampSavedWidth(saved ?? Self.defaultLeftPanelWidth)
    var showLeftPanel = store.bool(DefaultsKey.showLeftPanel) ?? true
    var floating = store.bool(DefaultsKey.leftPanelFloatingEnabled) ?? !showLeftPanel
    let small = store.bool(DefaultsKey.isSmallWindow) ?? false
    var cached: Bool?
    if small {
      // A small window's sidebar is floating and hidden; one saved docked remembers it was, to dock it again once wide.
      cached = store.bool(DefaultsKey.showLeftPanelCached) ?? (showLeftPanel && !floating)
      showLeftPanel = false
      floating = true
    }

    self.savedLeftPanelWidth = savedWidth
    self.leftPanelFloatingEnabled = floating
    self.storedLeftPanelWidth = (!floating && showLeftPanel) ? savedWidth : 0
    self.isSmallWindow = small
    self.showLeftPanelCached = cached
    self.autoHideTopBar = autoHideTopBar
    self.currentShowTopBar = !autoHideTopBar
  }

  // MARK: - Left panel

  /// Last persisted visible width, clamped to `[minLeftPanelWidth, maxLeftPanelWidth]`.
  /// Restored when the sidebar is shown again.
  public private(set) var savedLeftPanelWidth: CGFloat

  private var storedLeftPanelWidth: CGFloat

  /// Current sidebar width. 0 = hidden; ≥ 180 = shown.
  ///
  /// Setting it clamps to 350; anything below 180 snaps to 0 **and forces
  /// `leftPanelFloatingEnabled = true`** (hiding a docked sidebar turns it into the hover-reveal one).
  public var leftPanelWidth: CGFloat {
    get { storedLeftPanelWidth }
    set { applyLeftPanelWidth(newValue) }
  }

  /// `leftPanelWidth ≥ 180`. Setting `true` restores `savedLeftPanelWidth`, `false` sets the width to 0.
  /// Setting the current value is a no-op.
  public var showLeftPanel: Bool {
    get { storedLeftPanelWidth >= Self.minLeftPanelWidth }
    set {
      guard showLeftPanel != newValue else { return }
      leftPanelWidth = newValue ? savedLeftPanelWidth : 0
      // Hidden (on purpose: the toggle, the command, the tour; the edge's hover hide holds off while a sidebar popover
      // is open): an icon picker's or the "…" list's hold doesn't keep it out, they close with it.
      if !newValue {
        sidebarIconPickerHold = nil
        sidebarButtonOverflowID = nil
      }
    }
  }

  /// `true` = overlay sidebar revealed on edge hover; `false` = docked (pushes content).
  public var leftPanelFloatingEnabled: Bool {
    didSet {
      if !focusModeActive { store.set(leftPanelFloatingEnabled, DefaultsKey.leftPanelFloatingEnabled) }
      guard oldValue != leftPanelFloatingEnabled, sidebarPlacement.topBarHidesWithSidebar else { return }
      // The bar goes with the sidebar: a reveal that brought it (or a hover on it while docked) doesn't keep it.
      if leftPanelFloatingEnabled { showTopBar = false }
      recalculateCurrentShowTopBar()
    }
  }

  /// Small-window mode (window narrower than `smallWindowWidthThreshold`): hides the sidebar and forces
  /// floating, caching whether it was docked; leaving it re-docks the sidebar only if it was docked.
  public var isSmallWindow: Bool {
    didSet {
      guard oldValue != isSmallWindow else { return }
      store.set(isSmallWindow, DefaultsKey.isSmallWindow)
      if focusModeActive { persistSmallWindowInFocusMode() }

      if isSmallWindow {
        showLeftPanelCached = showLeftPanel && !leftPanelFloatingEnabled
        showLeftPanel = false
        leftPanelFloatingEnabled = true
      } else if let cached = showLeftPanelCached {
        if cached {
          showLeftPanel = true
          leftPanelFloatingEnabled = false
        }
        showLeftPanelCached = nil
      }
      persistShowLeftPanelCached()
    }
  }

  /// Whether the sidebar was docked when the window became small (`nil` when not in small-window mode).
  public private(set) var showLeftPanelCached: Bool?

  /// While small: the sidebar docks again when the window widens. Focus mode ending in a small window hands its
  /// "was docked" back here (`AppFocusState`).
  public func dockWhenWidened() {
    guard isSmallWindow else { return }
    showLeftPanelCached = true
    persistShowLeftPanelCached()
  }

  /// While small: whether widening would dock the sidebar again, which it then won't. Focus mode starting in a small
  /// window takes it over, so widening during focus mode docks nothing (`AppFocusState`).
  public func takeDockWhenWidened() -> Bool {
    guard isSmallWindow, let docked = showLeftPanelCached else { return false }
    showLeftPanelCached = false
    persistShowLeftPanelCached()
    return docked
  }

  /// Where the sidebar is (`SidebarPlacement`, an app-wide preference the app hands every window's layout; not saved
  /// here). The left panel's state above is the sidebar's wherever it is. A strip across the window takes no width, so a
  /// small window doesn't force it floating: going horizontal leaves small-window mode (docking it again if it was
  /// docked), and the app feeds the window's width back in when it goes vertical again.
  public var sidebarPlacement: SidebarPlacement = .left {
    didSet {
      guard oldValue != sidebarPlacement else { return }
      // Whether the bar floats can change (`topBarFloating`): a hover's or a reveal's hold from before doesn't carry over.
      showTopBar = false
      recalculateCurrentShowTopBar()
      guard sidebarPlacement.isHorizontal, isSmallWindow else { return }
      isSmallWindow = false
    }
  }

  /// The sidebar is on the window's right edge.
  public var sidebarOnRight: Bool { sidebarPlacement.isRight }
  /// The placement as this window shows it.
  public var sidebarPlacementShown: SidebarPlacement { sidebarPlacement }

  /// Pointer is over the (floating) sidebar.
  public var hoveringLeftPanel: Bool = false
  /// The main window's corner radius (read from the window at launch; the page cards are concentric with it).
  public var windowCornerRadius: CGFloat = ShellGeometry.defaultWindowCornerRadius

  /// A popover anchored in the sidebar is open (keeps a floating sidebar open): a workspace's settings, the create
  /// menu, a folder's or divider's icon picker, or the button row's "…" list. Setting it is the settings popovers' own flag: one closing late never
  /// clears another's hold (or the other way).
  public var showingLeftPanelPopover: Bool {
    get {
      showingSidebarSettingsPopover || showingSidebarCreateMenu || sidebarIconPickerHold != nil || sidebarButtonOverflowID != nil
        || showingStripDropDown || showingStripWorkspaceRow
    }
    set { showingSidebarSettingsPopover = newValue }
  }
  /// A workspace's settings popover hangs from the sidebar's title (`showingLeftPanelPopover`'s setter).
  public var showingSidebarSettingsPopover: Bool = false
  /// The shared workspace row is open from the top or bottom strip's chip.
  public var showingStripWorkspaceRow: Bool = false
  /// The create menu hangs from the sidebar's bottom-right "+" (`SidebarCreateButton`).
  public var showingSidebarCreateMenu: Bool = false
  /// A folder's or divider's icon picker (Change Icon) hangs beside its row (`IconPickerPresenter`): its showing's own
  /// token. Without the hold, a floating sidebar revealed by the edge could hide from under the open picker. A token,
  /// not a flag: an older showing closing late (its row replaced while it faded out) never lets go of a newer one's.
  public var sidebarIconPickerHold: UUID?
  /// The sidebar's button row's "…" list is open (`ButtonCluster`, its place the sidebar): it hangs below the "…" and
  /// reaches past a narrow panel. By the row's own id: the floating panel's row and the strip's are two.
  public var sidebarButtonOverflowID: UUID?
  /// A drop-down hangs from the sidebar's strip (a pill's drawer, ☰; `SidebarStrip`).
  public var showingStripDropDown: Bool = false

  /// An extension popup hangs from its icon in the top bar's title pill: keeps a floating top bar shown (opened with a
  /// shortcut while it's hidden) until the popup closes.
  public var showingExtensionPopover: Bool = false {
    didSet { recalculateCurrentShowTopBar() }
  }

  /// A just-installed extension's "New extension!" popover is coming or open, under its grayed icon in the title pill:
  /// keeps a floating top bar shown until it's answered.
  public var showingExtensionPrompt: Bool = false {
    didSet { recalculateCurrentShowTopBar() }
  }

  /// A tab or workspace drag is in progress (keeps a floating sidebar open).
  public var isDraggingSidebarItem: Bool = false

  /// A Help guide points into a hidden sidebar (`GuidePlayer`): it's shown, as a hover shows it, until the step moves on.
  public var guideHoldsSidebar: Bool = false

  /// An agent points into a hidden sidebar (`UIPointPlayer`, `dew point --ui`): shown, as a hover shows it, while the
  /// point is up.
  public var pointHoldsSidebar: Bool = false

  /// Check for updates answers in the Update ready card, in a hidden sidebar (`UpdateCardReveal`): shown, as a hover
  /// shows it, for a few seconds.
  public var updateHoldsSidebar: Bool = false

  /// `true` while a tab/workspace drag or a sidebar popover is active: a hidden floating sidebar is laid
  /// out at `savedLeftPanelWidth` instead of collapsing under the drag/popover.
  public var keepsFloatingSidebarOpen: Bool {
    isDraggingSidebarItem || showingLeftPanelPopover || guideHoldsSidebar || pointHoldsSidebar || updateHoldsSidebar
  }

  /// The sidebar is on screen: shown, or a hidden floating one held open by a drag or a popover.
  public var sidebarVisible: Bool {
    showLeftPanel || keepsFloatingSidebarOpen
  }

  /// Width the sidebar should be laid out at right now (no live drag).
  public var effectiveLeftPanelWidth: CGFloat {
    effectiveLeftPanelWidth(dragOffset: 0)
  }

  /// Width the sidebar should be laid out at during a live resize drag of `dragOffset` points:
  /// `leftPanelWidth + dragOffset`, rubber-banded past the maximum, and `savedLeftPanelWidth` when it
  /// would be 0 while `keepsFloatingSidebarOpen`.
  public func effectiveLeftPanelWidth(dragOffset: CGFloat) -> CGFloat {
    let proposed = storedLeftPanelWidth + dragOffset
    if keepsFloatingSidebarOpen && proposed == 0 { return savedLeftPanelWidth }
    return Self.rubberBandedWidth(proposed)
  }

  /// While dragging the sidebar, stop at zero and rubber-band past `maxLeftPanelWidth`.
  public static func rubberBandedWidth(_ proposed: CGFloat) -> CGFloat {
    max(0, rubberBandedWidth(proposed, limit: maxLeftPanelWidth))
  }

  /// Rubber band against an arbitrary `limit` (also used by the right panel): `limit + sqrt(overshoot)`.
  public static func rubberBandedWidth(_ proposed: CGFloat, limit: CGFloat) -> CGFloat {
    let overshoot = proposed - limit
    guard overshoot > 0 else { return proposed }
    return limit + overshoot.squareRoot()
  }

  /// ⌘← "Toggle left panel":
  /// - small window, or focus mode: toggle B ↔ C (stays floating);
  /// - floating (B or C): dock it, shown (→ A, the "Lock left panel" branch);
  /// - docked A: hide (→ B; hiding forces floating).
  public func toggleLeftPanel(focusMode: Bool) {
    if isSmallWindow {
      showLeftPanel.toggle()
    } else if leftPanelFloatingEnabled && !focusMode {
      leftPanelFloatingEnabled = false
      showLeftPanel = true
    } else {
      showLeftPanel.toggle()
    }
  }

  /// Out and docked (A), as ⌘← leaves a floating one: the tour's end, and setup's end with no tour to open it. A small
  /// window or focus mode keeps its floating sidebar as it is.
  public func showDocked() {
    guard !isSmallWindow, !focusModeActive else { return }
    leftPanelFloatingEnabled = false
    showLeftPanel = true
  }

  /// Feeds the window width (on resize) into small-window mode.
  public func updateWindowWidth(_ width: CGFloat) {
    let small = width < Self.smallWindowWidthThreshold && !sidebarPlacement.isHorizontal
    if small != isSmallWindow {
      isSmallWindow = small
    }
  }

  private func applyLeftPanelWidth(_ proposed: CGFloat) {
    var width = min(Self.maxLeftPanelWidth, proposed)
    if !(width >= Self.minLeftPanelWidth) {
      // No walkthrough gate, so there is no "stay at min width" branch.
      width = 0
    }

    let shown = width >= Self.minLeftPanelWidth
    persistSidebarShown(shown)
    if shown {
      // The clamped value: a drag released past 350 must not save e.g. 450 and later restore or keep open a sidebar
      // wider than the maximum.
      store.set(Double(width), DefaultsKey.leftPanelWidth)
      savedLeftPanelWidth = width
    }

    storedLeftPanelWidth = width
    if width == 0 && !leftPanelFloatingEnabled {
      leftPanelFloatingEnabled = true
    }
  }

  private static func clampSavedWidth(_ width: CGFloat) -> CGFloat {
    min(max(width, minLeftPanelWidth), maxLeftPanelWidth)
  }

  // MARK: - Top bar

  /// Hover-driven request to show a floating top bar (top-edge hover / hovering the bar).
  public var showTopBar: Bool = false {
    didSet { recalculateCurrentShowTopBar() }
  }

  /// "Always show top bar" unchecked (`AppPreference.enableAutoHideTopbar`).
  public var autoHideTopBar: Bool {
    didSet { recalculateCurrentShowTopBar() }
  }

  /// Mirror of `AppFocusState.focusMode`, maintained by `AppFocusState`. Feeds `topBarFloating`.
  public internal(set) var focusModeActive: Bool = false {
    didSet { recalculateCurrentShowTopBar() }
  }

  /// The page translator popover (anchored on the top bar) is open; forces the top bar visible.
  public var showingTranslatorPopover: Bool = false {
    didSet { recalculateCurrentShowTopBar() }
  }

  /// A Help guide points at a hidden top bar (`GuidePlayer`): it shows, as a hover at the top edge shows it, until the
  /// step moves on.
  public var guideHoldsTopBar: Bool = false {
    didSet { recalculateCurrentShowTopBar() }
  }

  /// The bars' buttons are being customized ("Customize Buttons"): forces the top bar visible, so a floating one
  /// (focus mode, "Always show the top bar" off) doesn't hide mid-edit.
  public var customizingButtons: Bool = false {
    didSet { recalculateCurrentShowTopBar() }
  }

  /// An agent points at a hidden top bar (`UIPointPlayer`): it shows while the point is up.
  public var pointHoldsTopBar: Bool = false {
    didSet { recalculateCurrentShowTopBar() }
  }

  /// Top bar overlays the page and is hidden until hovered: `focusMode || autoHideTopBar`. With the sidebar at the top it
  /// goes with the sidebar instead (`SidebarPlacement.topBarHidesWithSidebar`): floating while the sidebar is (hidden,
  /// or out from the top edge), whatever "Always show top bar" says.
  public var topBarFloating: Bool {
    focusModeActive || (sidebarPlacement.topBarHidesWithSidebar ? leftPanelFloatingEnabled : autoHideTopBar)
  }

  /// Whether the top bar is visible: `!topBarFloating || showTopBar || showingTranslatorPopover ||
  /// showingExtensionPopover || showingExtensionPrompt || guideHoldsTopBar || customizingButtons || pointHoldsTopBar`.
  /// Recomputed whenever an input changes. (Never written directly to force-hide the bar; set `showTopBar = false`
  /// instead.)
  public private(set) var currentShowTopBar: Bool

  /// Re-derives `currentShowTopBar`. Only writes (and so only notifies observers) when the value changes.
  public func recalculateCurrentShowTopBar() {
    let newValue = !topBarFloating || showTopBar || showingTranslatorPopover || showingExtensionPopover || showingExtensionPrompt
      || guideHoldsTopBar || customizingButtons || pointHoldsTopBar
    if currentShowTopBar != newValue {
      currentShowTopBar = newValue
    }
  }

  /// Full-screen menu bar is revealed: the top bar shifts down by `shiftTopBarAmount(hasNotch:)` (a docked one with
  /// everything under it, `ShellGeometry`).
  public var shiftTopBar: Bool = false

  /// 30 pt on notched screens, 52 pt otherwise, 0 when not shifted.
  /// `hasNotch` is `NSScreen.safeAreaInsets.top != 0`, read by the UI layer.
  public func shiftTopBarAmount(hasNotch: Bool) -> CGFloat {
    guard shiftTopBar else { return 0 }
    return hasNotch ? Self.topBarShiftWithNotch : Self.topBarShiftWithoutNotch
  }
}
