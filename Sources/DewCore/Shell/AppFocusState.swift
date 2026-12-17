import Foundation
import Observation

/// Focus mode, override mode and keyboard-focus target.
///
/// Focus mode and its command: entering caches whether the sidebar was
/// docked, hides it and makes it floating; leaving restores the docked state and hides the top bar.
/// The toasts are returned as `Toast` values for the caller to post (nothing is shown from here).
///
/// Override mode: holding the override modifier (default fn) while the effective shortcut mode is
/// `.preferDew` reveals the sidebar after `overrideRevealDelay` (0.08 s); releasing restores the
/// cached visibility. Releasing before the delay elapses cancels the reveal, and a canceled reveal
/// never runs (see `ShellScheduler`).
///
/// Not here: the per-workspace focus target (workspace live state owns it).
@MainActor
@Observable
public final class AppFocusState {
  /// Which surface has keyboard focus.
  public enum FocusTarget: String, CaseIterable, Hashable, Sendable {
    case app, primary, secondary

    /// Focus-cycling rule (⌥BrowserTab-style switch between main and side page):
    /// from primary go to secondary only if `includeSecondary`; from secondary or app go to primary only
    /// if `includePrimary`, otherwise secondary.
    public func nextFocus(includePrimary: Bool, includeSecondary: Bool) -> FocusTarget {
      switch self {
      case .primary: return includeSecondary ? .secondary : .primary
      case .secondary, .app: return includePrimary ? .primary : .secondary
      }
    }
  }

  /// Delay before holding the override modifier reveals the sidebar.
  public static let defaultOverrideRevealDelay: Duration = .milliseconds(80)

  /// The layout this state drives (sidebar reveal/hide, top-bar floating).
  @ObservationIgnored public let layout: LayoutState
  @ObservationIgnored private let scheduler: any ShellScheduler
  /// Current effective shortcut mode (the shortcut pipeline resolves preference + focus + first responder).
  /// `nil` means unknown: override mode then never reveals the sidebar.
  @ObservationIgnored public var shortcutModeProvider: (@MainActor () -> ShortcutMode)?
  /// Whether the override key, just pressed, is what gives Dew the keys (`CommandEnvironment.overrideGivesDewTheKeys`):
  /// only then does it reveal the sidebar. `nil`: when `shortcutModeProvider` says Dew is preferred.
  @ObservationIgnored public var overrideGivesKeysProvider: (@MainActor () -> Bool)?
  @ObservationIgnored public var overrideRevealDelay: Duration
  @ObservationIgnored private var pendingOverrideReveal: ScheduledWork?

  public init(
    layout: LayoutState,
    scheduler: any ShellScheduler,
    shortcutModeProvider: (@MainActor () -> ShortcutMode)? = nil,
    overrideRevealDelay: Duration = AppFocusState.defaultOverrideRevealDelay
  ) {
    self.layout = layout
    self.scheduler = scheduler
    self.shortcutModeProvider = shortcutModeProvider
    self.overrideRevealDelay = overrideRevealDelay
    layout.focusModeActive = false
  }

  // MARK: - Focus mode

  /// Focus mode (key F / top-bar button): sidebar floating + hidden, top bar floating.
  public private(set) var focusMode: Bool = false {
    didSet { layout.focusModeActive = focusMode }
  }

  /// Whether the sidebar was docked and shown when focus mode was entered (`nil` outside focus mode).
  public private(set) var focusModeCache: Bool?
  /// A small window's "docks when widened", taken over while focus mode lasts (`LayoutState.takeDockWhenWidened`):
  /// widening during focus mode docks nothing, and the sidebar docks again when focus mode ends. Apart from
  /// `focusModeCache`, which the top bar reads as "focus mode floated a docked sidebar" (its workspace crumb).
  private var focusModeTookSmallWindowDock = false

  /// Set when focus mode toggles; the UI clears it when the `.slowSmooth` animation completes.
  public var focusModeAnimating: Bool = false
  /// Set when the toggle also animates a visible sidebar out/in (theme without background image).
  public var focusModeLeftPanelAnimating: Bool = false

  /// Toggles focus mode. Returns the toast to post.
  /// - Parameter paletteShowsBackground: `Palette.showBackground` of the active theme; when false and the
  ///   sidebar is visible, `focusModeLeftPanelAnimating` is set.
  @discardableResult
  public func toggleFocusMode(paletteShowsBackground: Bool = false) -> Toast {
    applyFocusMode(!focusMode, paletteShowsBackground: paletteShowsBackground)
  }

  /// Enters or leaves focus mode. Returns the toast to post, or `nil` if already in that state.
  @discardableResult
  public func setFocusMode(_ enabled: Bool, paletteShowsBackground: Bool = false) -> Toast? {
    guard enabled != focusMode else { return nil }
    return applyFocusMode(enabled, paletteShowsBackground: paletteShowsBackground)
  }

  private func applyFocusMode(_ enabled: Bool, paletteShowsBackground: Bool) -> Toast {
    focusMode = enabled
    Analytics.capture(.focusModeChanged(on: enabled))
    focusModeAnimating = true

    if enabled {
      focusModeCache = layout.showLeftPanel && !layout.leftPanelFloatingEnabled
      focusModeTookSmallWindowDock = layout.takeDockWhenWidened()
      if layout.showLeftPanel && !paletteShowsBackground {
        focusModeLeftPanelAnimating = true
      }
      layout.showLeftPanel = false
      layout.leftPanelFloatingEnabled = true
    } else {
      let cache = (focusModeCache ?? false) || focusModeTookSmallWindowDock
      focusModeCache = nil
      focusModeTookSmallWindowDock = false
      if layout.isSmallWindow {
        // A small window keeps the sidebar floating and hidden (`LayoutState.isSmallWindow`); one docked before focus
        // mode docks again once the window widens. Docked here, split screen could leave the page ~20 pt wide.
        layout.leftPanelFloatingEnabled = true
        layout.showLeftPanel = false
        if cache { layout.dockWhenWidened() }
      } else {
        layout.leftPanelFloatingEnabled = !cache
        layout.showLeftPanel = cache
      }
      if layout.showLeftPanel && !paletteShowsBackground {
        focusModeLeftPanelAnimating = true
      }
      layout.showTopBar = false
    }

    return Self.focusModeToast(enabled: enabled, shortcutMode: currentShortcutModeForToast)
  }

  /// "Focus mode activated" / "Left Focus mode" toast.
  public static func focusModeToast(enabled: Bool, shortcutMode: ShortcutMode) -> Toast {
    let text = "\(shortcutMode == .preferDew ? "Dew" : "Website") shortcuts are now preferred."
    if enabled {
      return Toast(title: "Focus mode activated", text: text, icon: "target", iconColorRole: .accent)
    } else {
      return Toast(title: "Left Focus mode", text: text, icon: "circle.slash", iconColorRole: .failure)
    }
  }

  /// Mode used for the toast subtitle, read after the change. Without a provider,
  /// falls back to the default preference (`preferWebsiteInFocusMode`) resolution.
  private var currentShortcutModeForToast: ShortcutMode {
    shortcutModeProvider?() ?? (focusMode ? .preferWebsite : .preferDew)
  }

  // MARK: - Override mode

  /// Sidebar visibility before the override reveal (restored on release). `nil` when nothing to restore.
  public private(set) var overrideModeCache: Bool?

  /// `true` while the override modifier is held.
  public var overrideMode: Bool = false {
    didSet {
      pendingOverrideReveal?.cancel()
      pendingOverrideReveal = nil

      if overrideMode {
        guard overrideGivesKeysProvider?() ?? (shortcutModeProvider?() == .preferDew) else { return }
        pendingOverrideReveal = scheduler.schedule(after: overrideRevealDelay) { [weak self] in
          guard let self else { return }
          pendingOverrideReveal = nil
          overrideModeCache = overrideModeCache ?? layout.showLeftPanel
          layout.showLeftPanel = true
        }
      } else if let cached = overrideModeCache {
        layout.showLeftPanel = cached
        overrideModeCache = nil
      }
    }
  }

  /// A reveal is scheduled and has not run or been canceled yet.
  public var isOverrideRevealPending: Bool {
    pendingOverrideReveal != nil
  }
}
