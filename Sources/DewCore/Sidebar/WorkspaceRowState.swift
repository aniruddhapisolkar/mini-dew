import Foundation

/// The workspace row's open / closed logic (Settings › Advanced › Experimental › "Classic sidebar" off): pure, so its
/// races can be tested without AppKit, timers or windows.
/// `WorkspaceRowController` (DewApp) feeds it and runs the animations it asks for.
///
/// The row stays open while at least one *reason* holds it and nothing *suppresses* it. Reasons overlap (the pointer on
/// the row while ⌘ is held and a page is being dragged over it): one going away never closes the row for another. A
/// suppression (the workspace's settings being edited, a modal) wins over every reason. Each open or close gets a new
/// `generation`, so an animation that finishes after it was overtaken changes nothing.
public struct WorkspaceRowState: Equatable, Sendable {
  public enum Phase: Equatable, Sendable { case hidden, opening, open, closing }

  public enum Reason: Hashable, Sendable {
    /// The pointer rested on the title's name and icon (or on the icon), then stayed on the title, the gap or the row.
    case hover
    /// The title's icon was clicked: open until a click elsewhere, Esc, a workspace picked, or the icon again.
    case pinned
    /// ⌘ held alone (`CommandHoldMonitor`'s 0.8 s).
    case command
    /// A page dragged over the title (to drop it on a workspace), or over the open row.
    case pageDrag
    /// A workspace tile being dragged to another place in the row.
    case workspaceDrag
    /// A menu (a tile's context menu) is open: it keeps an open row open, never opens a closed one.
    case menu
    /// A workspace switch the person should see (a swipe on the sidebar, or a switch with the sidebar hidden).
    case switchFeedback
  }

  public enum Suppression: Hashable, Sendable {
    /// The workspace's settings popover (its name or icon being edited).
    case editor
    /// A page's or folder's name being edited in the sidebar.
    case rename
    /// A modal over the window (Lazy Search, Settings, an alert).
    case modal
    /// The window isn't the active one.
    case inactive
    /// No sidebar to show it in (a page's HTML full screen, the sidebar hidden with nothing revealing it).
    case unavailable
  }

  /// What the controller should animate after a change.
  public enum Transition: Equatable, Sendable {
    case open(generation: UInt64)
    case close(generation: UInt64)
  }

  public private(set) var phase: Phase = .hidden
  public private(set) var reasons: Set<Reason> = []
  public private(set) var suppressions: Set<Suppression> = []
  /// Dismissed (Esc, a click elsewhere, a workspace picked, the icon clicked again) with the pointer on the title: the
  /// hover doesn't open it again until the pointer has left the title.
  public private(set) var hoverBlockedUntilExit = false
  /// Dismissed while ⌘ was held: that hold doesn't open it again; the next one does.
  public private(set) var commandBlockedUntilRelease = false
  public private(set) var generation: UInt64 = 0

  public init() {}

  /// Something holds it open and nothing suppresses it.
  public var wantsOpen: Bool { !reasons.isEmpty && suppressions.isEmpty }
  /// Its tiles take clicks, drops and tooltips, and its numbers can show: fully open, nothing suppressing it.
  public var isInteractive: Bool { phase == .open && suppressions.isEmpty }
  /// On screen, opening, open or closing.
  public var isVisible: Bool { phase != .hidden }

  // MARK: Reasons

  /// Adds `reason`; false when it isn't taken (a blocked hover or hold, a menu over a closed row).
  @discardableResult
  public mutating func add(_ reason: Reason) -> Bool {
    switch reason {
    case .hover where hoverBlockedUntilExit: return false
    case .command where commandBlockedUntilRelease: return false
    case .menu where phase == .hidden || phase == .closing: return false
    default: break
    }
    reasons.insert(reason)
    return true
  }

  public mutating func remove(_ reason: Reason) {
    reasons.remove(reason)
  }

  public func has(_ reason: Reason) -> Bool { reasons.contains(reason) }

  /// The pointer left the title, the gap and the row: the hover ends, and a later one can open the row again.
  public mutating func pointerLeft() {
    reasons.remove(.hover)
    hoverBlockedUntilExit = false
  }

  /// ⌘ let go (or another modifier joined it): the hold ends, and the next hold can open the row again.
  public mutating func commandReleased() {
    reasons.remove(.command)
    commandBlockedUntilRelease = false
  }

  /// Closed on purpose (Esc, a click elsewhere, a workspace picked, the icon clicked again): the transient reasons go,
  /// and the pointer still on the title or ⌘ still held don't open it again at once. Drags keep it (they end by
  /// themselves); so does a held ⌘ when `keepCommand` (a workspace picked while ⌘ is held: ⌘2, ⌘3… go on switching).
  public mutating func dismiss(keepCommand: Bool = false) {
    if reasons.contains(.hover) || reasons.contains(.pinned) { hoverBlockedUntilExit = true }
    reasons.remove(.hover)
    reasons.remove(.pinned)
    reasons.remove(.switchFeedback)
    if !keepCommand, reasons.contains(.command) {
      reasons.remove(.command)
      commandBlockedUntilRelease = true
    }
  }

  // MARK: Suppressions

  public mutating func suppress(_ suppression: Suppression) {
    guard !suppressions.contains(suppression) else { return }
    suppressions.insert(suppression)
    // What held it open while it was suppressed doesn't bring it back afterwards: the pointer left on the title after
    // editing, or the ⌘ held through a modal, must be fresh (no reopening from a stale hover or hold).
    if suppression == .editor || suppression == .modal || suppression == .rename {
      dismiss()
    }
  }

  public mutating func unsuppress(_ suppression: Suppression) {
    suppressions.remove(suppression)
  }

  // MARK: Phase

  /// After any change: the animation to start, if the row should now move the other way.
  public mutating func reconcile() -> Transition? {
    if wantsOpen, phase == .hidden || phase == .closing {
      phase = .opening
      generation &+= 1
      return .open(generation: generation)
    }
    if !wantsOpen, phase == .opening || phase == .open {
      phase = .closing
      generation &+= 1
      return .close(generation: generation)
    }
    return nil
  }

  /// The animation of `generation` ended; an older one (overtaken by a newer open or close) changes nothing.
  public mutating func animationFinished(generation finished: UInt64) {
    guard finished == generation else { return }
    switch phase {
    case .opening: phase = .open
    case .closing: phase = .hidden
    case .open, .hidden: break
    }
  }

  /// Everything goes at once (the window closed or stopped being active, the setting turned off).
  public mutating func reset() {
    reasons = []
    // The controller samples the live editor / modal / rename state again before taking any input.
    suppressions = []
    hoverBlockedUntilExit = false
    commandBlockedUntilRelease = false
    if phase != .hidden { generation &+= 1 }
    phase = .hidden
  }
}
