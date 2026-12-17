import CoreGraphics
import Foundation

/// When Dew's windows show the Mission Control overlay. The watcher feeds
/// it what it reads; it answers show, hide or nothing.
///
/// - The window server says something changed (SkyLight's notification): the watcher checks the window list at
///   `confirmDelays`, since Mission Control's windows can come a little after the notification.
/// - Each check: shown while Mission Control is open (`ExposeState.missionControl`) with grouping off.
/// - While shown, the watcher checks every `openCheckInterval`. A check where one of Dew's windows is growing back to its
///   frame means Mission Control is closing: the overlay goes then, not when the zoom back has ended, and stays away until
///   a check sees Mission Control gone (its windows are still listed while it closes).
/// - A thumbnail can also grow while Mission Control stays open (it lays the windows out again when one opens or closes).
///   So the closing ends by itself: once Mission Control is still open `closingExpiry` after, with Dew's thumbnails no
///   longer changing size, the overlay comes back. A real close takes its windows away well before that (about 0.3 s in
///   the probe on 15, 26 and 27).
/// - Anything that ends Mission Control for sure (a click making a Dew window key, sleep, the screen locking) hides it the
///   same way.
public struct MissionControlOverlayMachine: Equatable, Sendable {
  public enum Change: Equatable, Sendable { case show, hide, none }

  public static let confirmDelays: [TimeInterval] = [0, 0.04, 0.12, 0.3]
  public static let openCheckInterval: TimeInterval = 1.0 / 15
  /// How long after a closing seen while Mission Control stays open the overlay may come back.
  public static let closingExpiry: TimeInterval = 0.5

  public private(set) var isShown = false
  /// Mission Control is closing (or was ended): no overlay until a check sees it gone, or `closingExpiry` passes with it
  /// still open and settled.
  public private(set) var isClosing = false
  private var closingSince: TimeInterval?

  public init() {}

  /// A window-list check's result, with the grouping setting read just before.
  /// - Parameters:
  ///   - now: the check's time (seconds, any monotonic clock).
  ///   - settled: Dew's windows are the same size as at the last check (none growing or shrinking).
  public mutating func observed(_ state: ExposeState, groupingOn: Bool, at now: TimeInterval = 0, settled: Bool = false) -> Change {
    let open = state == .missionControl
    if !open {
      endClosing()
    } else if isClosing, settled, let since = closingSince, now - since >= Self.closingExpiry {
      endClosing()   // still open and still: Mission Control laid its windows out again, it didn't close
    }
    return set(open && !groupingOn && !isClosing)
  }

  /// Mission Control is closing (one of Dew's windows grows back), or something ended it.
  public mutating func ended(at now: TimeInterval = 0) -> Change {
    if isShown {
      isClosing = true
      closingSince = now
    }
    return set(false)
  }

  /// The feature went away (no windows, turned off): back to the start.
  public mutating func reset() -> Change {
    endClosing()
    return set(false)
  }

  private mutating func endClosing() {
    isClosing = false
    closingSince = nil
  }

  /// The watcher keeps checking quickly while this is true.
  public var wantsOpenChecks: Bool { isShown || isClosing }

  private mutating func set(_ shown: Bool) -> Change {
    guard shown != isShown else { return .none }
    isShown = shown
    return shown ? .show : .hide
  }
}

/// While Mission Control is open the window list gives each of Dew's windows at its thumbnail's size; when it closes they
/// grow back to their frames. A window wider than at the last check (by more than a point) is growing.
public enum MissionControlCloseDetector {
  public static func isGrowing(previous: CGSize?, current: CGSize) -> Bool {
    guard let previous else { return false }
    return current.width > previous.width + 1 && current.height > previous.height + 1
  }

  /// Checks closer together than this say nothing about a window having stopped (the notification's follow-up checks and
  /// the open-state timer can land a few milliseconds apart in the middle of an animation).
  public static let settleInterval: TimeInterval = 0.05

  /// Every window is within a point of its size at the last check (and was there then), which was at least
  /// `settleInterval` ago.
  public static func isSettled(previous: [Int: CGSize], current: [Int: CGSize], interval: TimeInterval = .infinity) -> Bool {
    interval >= settleInterval && !current.isEmpty && current.allSatisfy { number, size in
      guard let before = previous[number] else { return false }
      return abs(size.width - before.width) <= 1 && abs(size.height - before.height) <= 1
    }
  }
}

/// What a window's overlay says.
public struct MissionControlOverlayLines: Equatable, Sendable {
  public static let title = "Dew is here"
  /// The second line, the window's workspace, shows when Mission Control shows more than one of Dew's windows.
  public var workspaceTitle: String?

  public init(workspaceTitle: String?) { self.workspaceTitle = workspaceTitle }

  /// - Parameters:
  ///   - windowCount: Dew's windows with the overlay in this Mission Control (on the current Spaces, not minimized, not
  ///     full screen).
  ///   - workspaceTitle: the window's workspace (nil: a mini-window whose page has none).
  public static func lines(windowCount: Int, workspaceTitle: String?) -> MissionControlOverlayLines {
    MissionControlOverlayLines(workspaceTitle: windowCount > 1 ? workspaceTitle : nil)
  }
}

/// Sizes in the window, so the text reads in a thumbnail (a quarter to a third of the window's size), and how see-through
/// it is: the page stays visible around a card just behind the icon and text, and the card is a little see-through.
public struct MissionControlOverlayMetrics: Equatable, Sendable {
  public var iconSide: CGFloat
  public var titleSize: CGFloat
  public var workspaceSize: CGFloat
  public var spacing: CGFloat
  /// The card's padding around its content, and its corner radius.
  public var cardPaddingH: CGFloat
  public var cardPaddingV: CGFloat
  public var cardRadius: CGFloat

  /// The whole window's wash, the window's frame color at this opacity: just enough to set the card off a busy page.
  public static let washOpacity: Double = 0.12
  /// The card's fill, the window's frame color at this opacity.
  public static let cardOpacity: Double = 0.72
  /// How much of the window-wide blur behind the card shows (a light blur over the whole window, a little more than
  /// the lightest): the glass at this opacity over the window's content, so the page stays recognizable.
  public static let blurStrength: CGFloat = 0.65

  public init(windowSize: CGSize) {
    let side = min(windowSize.width, windowSize.height)
    iconSide = min(220, max(96, (side * 0.22).rounded()))
    titleSize = (iconSide * 0.36).rounded()
    workspaceSize = (titleSize * 0.7).rounded()
    spacing = (iconSide * 0.14).rounded()
    cardPaddingH = (iconSide * 0.32).rounded()
    cardPaddingV = (iconSide * 0.22).rounded()
    cardRadius = (iconSide * 0.3).rounded()
  }
}
