import AppKit

/// A mini-window showing a playing video or lying over a video playing in another of Dew's windows lies on the desktop
/// picture while the video plays (`MaxGlassWallpaperView` under its glass, the window opaque, its glass clear), as the
/// main window always does: its live backdrop would otherwise be sampled and blurred again by WindowServer at every
/// video frame (measured on M4 Pro at 120 Hz: a 600×600 mini-window over a 1080p video burned 101.6 ms/s of
/// WindowServer GPU / 0.207 W, and a 1080p video inside a 600×600 mini-window burned 98.8 ms/s / 0.255 W, against
/// Chrome's 23.5 ms/s). Live glass again once the video stops or the windows stop overlapping, after `exitDelay` (a
/// seek or a stall reports a stop for a moment); at once for full screen and the switch off.
///
/// What it can't show meanwhile, as the main window: what lies behind the mini-window (the video window, other apps);
/// the picture is the desktop's. `DEW_NO_MINI_VIDEO_WALLPAPER_GLASS=1` keeps live glass (the A/B), and so do every
/// backdrop but the desktop picture's, Reduce Transparency (our flat color, nothing live to save) and the lab's
/// `liveframe`.
@MainActor
public enum MiniWindowVideoGlass {
  /// How long a stopped video keeps the picture under a mini-window before live glass comes back.
  public static let exitDelay: TimeInterval = 0.4
  /// The A/B switch: `1` keeps every mini-window's glass live over a video.
  public static let optOutVariable = "DEW_NO_MINI_VIDEO_WALLPAPER_GLASS"

  /// A window, by what the rule reads of it: where it is on the global screen, which display it's on, and where it is in
  /// the front-to-back order of Dew's windows (0 in front).
  public struct Surface: Equatable, Sendable {
    public var frame: CGRect
    public var screen: UInt32?
    public var number: Int
    public var order: Int
    public init(frame: CGRect, screen: UInt32?, number: Int, order: Int) {
      self.frame = frame
      self.screen = screen
      self.number = number
      self.order = order
    }
  }

  /// What the rule reads of whether a window is up.
  public struct Shown: Equatable, Sendable {
    public var visible: Bool
    public var miniaturized: Bool
    public var onActiveSpace: Bool
    /// macOS's occlusion (`NSWindow.occlusionState.contains(.visible)`).
    public var occlusionVisible: Bool
    public init(visible: Bool, miniaturized: Bool, onActiveSpace: Bool, occlusionVisible: Bool) {
      self.visible = visible
      self.miniaturized = miniaturized
      self.onActiveSpace = onActiveSpace
      self.occlusionVisible = occlusionVisible
    }
  }

  /// Front-to-back positions (0 in front) from one snapshot of window numbers, front first; a number listed twice keeps
  /// its first place.
  public static func frontToBack(_ numbers: [Int]) -> [Int: Int] {
    var order: [Int: Int] = [:]
    for number in numbers where order[number] == nil { order[number] = order.count }
    return order
  }

  /// Whether mini-windows switch at all: our glass on the desktop-picture backdrop, drawn (not our flat color), not the
  /// lab's `liveframe`, and not switched off.
  public static func isEnabled(environment: [String: String], ownGlass: Bool, backdrop: MaxGlass.Backdrop,
                               drawsFlat: Bool, tests: Set<String>) -> Bool {
    environment[optOutVariable] != "1" && ownGlass && backdrop == .wallpaper && !drawsFlat && !tests.contains("liveframe")
  }

  /// A window showing a playing video counts while it's up in this Space, whatever macOS's occlusion says: a mini-window
  /// turned opaque over it occludes it, and reading that would turn the mini-window live again, which uncovers it, and so
  /// on (a background test run's windows are on a desktop of their own: up there counts, `keepsOwnDesktop`).
  public static func isVideoSource(_ shown: Shown, keepsOwnDesktop: Bool) -> Bool {
    shown.visible && !shown.miniaturized && (keepsOwnDesktop || shown.onActiveSpace)
  }

  /// A mini-window is looked at only while it can be seen: up in this Space and not wholly covered.
  public static func isSeen(_ shown: Shown, keepsOwnDesktop: Bool) -> Bool {
    shown.visible && !shown.miniaturized && (keepsOwnDesktop || (shown.onActiveSpace && shown.occlusionVisible))
  }

  /// Whether the mini-window `mini` should lie on the picture: not in full screen, no other glass of ours showing in it
  /// (`holdsLive`: a question, a toast, the find bar keep their own live glass, so the window stays as it is), and
  /// either the mini-window itself has a video playing in view or another window with a video playing in view lies
  /// behind it and overlaps it on its display, with no intervening opaque Dew window (`opaques`) wholly covering that
  /// overlap. A video window in front of it is nothing under its glass.
  public static func wantsPicture(mini: Surface, fullScreen: Bool, holdsLive: Bool = false, videos: [Surface],
                                  opaques: [Surface] = []) -> Bool {
    guard !fullScreen, !holdsLive else { return false }
    return videos.contains { video in
      if video.number == mini.number { return true }
      guard video.screen == mini.screen, video.order > mini.order else { return false }
      let overlap = video.frame.intersection(mini.frame)
      guard !overlap.isNull && overlap.width > 0 && overlap.height > 0 else { return false }
      let covered = opaques.contains { blocker in
        blocker.number != mini.number && blocker.number != video.number && blocker.screen == mini.screen
          && blocker.order > mini.order && blocker.order < video.order && blocker.frame.contains(overlap)
      }
      return !covered
    }
  }

  /// The backdrop layers in `window` WindowServer samples now: on, and neither hidden nor faded out, nor under a hidden
  /// or faded-out layer (as the glass census counts them, `MaxGlassCensus`). A mini-window on the picture has none: its glass is clear and AppKit's
  /// titlebar backdrop off.
  public static func liveBackdrops(in window: NSWindow) -> Int {
    guard let top = window.contentView?.superview?.layer ?? window.contentView?.layer else { return 0 }
    return liveBackdrops(in: top)
  }

  static func liveBackdrops(in layer: CALayer) -> Int {
    guard !layer.isHidden, layer.opacity > 0.001 else { return 0 }
    let own = layer.responds(to: NSSelectorFromString("setWindowServerAware:"))
      && (layer.value(forKey: "enabled") as? Bool) != false ? 1 : 0
    return own + (layer.sublayers ?? []).reduce(0) { $0 + liveBackdrops(in: $1) }
  }

  /// One mini-window's state: on at once, off `exitDelay` after the last want (a want meanwhile keeps it on), or at
  /// once when asked. The clock is the caller's (`after`), so tests move it by hand.
  @MainActor
  public final class Hold {
    /// Runs `work` after a delay; returns its cancel.
    public typealias After = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> @MainActor () -> Void

    public private(set) var isOn = false
    /// Told on each change, after it.
    public var onChange: (@MainActor (Bool) -> Void)?
    private let after: After
    private var cancelOff: (@MainActor () -> Void)?

    public init(after: @escaping After = Hold.mainQueue) { self.after = after }

    /// Whether an off is waiting its delay.
    public var isLeaving: Bool { cancelOff != nil }

    public func update(wanted: Bool, immediately: Bool = false) {
      if wanted {
        stopLeaving()
        set(true)
      } else if immediately {
        stopLeaving()
        set(false)
      } else if isOn, cancelOff == nil {
        cancelOff = after(MiniWindowVideoGlass.exitDelay) { [weak self] in
          guard let self else { return }
          self.cancelOff = nil
          self.set(false)
        }
      }
    }

    private func stopLeaving() {
      cancelOff?()
      cancelOff = nil
    }

    private func set(_ on: Bool) {
      guard on != isOn else { return }
      isOn = on
      onChange?(on)
    }

    public static let mainQueue: After = { delay, work in
      let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
      return { item.cancel() }
    }
  }
}

/// Our glass views up in windows (`MaxGlassView`, `MaxGlassMaterialView`), weakly: a mini-window lies on the desktop
/// picture only while its frame's glass is its only glass (`MiniWindowVideoGlass.wantsPicture`'s `holdsLive`). Told
/// as one comes into or leaves a window, or is hidden or shown (`didChange`, object: its window), never per frame.
@MainActor
public enum MaxGlassPresence {
  public static let didChange = Notification.Name("MaxGlassPresence.didChange")
  private static let views = NSHashTable<NSView>.weakObjects()

  static func note(_ view: NSView, window: NSWindow?) {
    views.add(view)
    NotificationCenter.default.post(name: didChange, object: window)
  }

  /// Glass in `window` was faded in or out without being hidden (the toasts' stack, by its layer's opacity).
  public static func noteFade(in window: NSWindow?) {
    NotificationCenter.default.post(name: didChange, object: window)
  }

  /// Faded out, itself or an ancestor (its alpha or its layer's opacity at none): nothing of it shows.
  static func isFadedOut(_ view: NSView) -> Bool {
    var at: NSView? = view
    while let v = at {
      if v.alphaValue <= 0.001 || (v.layer?.opacity ?? 1) <= 0.001 { return true }
      at = v.superview
    }
    return false
  }

  /// The glass views shown in `window` outside `outside` with a backdrop live (none hidden or faded out, nor under a
  /// hidden or faded-out view;
  /// not one turned off, as a parked sidebar's) that `counts` (the app's: not glass that goes clear on the picture).
  public static func shown(in window: NSWindow, outside: NSView? = nil, where counts: (NSView) -> Bool = { _ in true }) -> Int {
    shownViews(in: window, outside: outside, where: counts).count
  }

  /// Those views themselves.
  public static func shownViews(in window: NSWindow, outside: NSView? = nil,
                                where counts: (NSView) -> Bool = { _ in true }) -> [NSView] {
    views.allObjects.filter { view in
      view.window === window && !view.isHiddenOrHasHiddenAncestor && !isFadedOut(view)
        && outside.map { !view.isDescendant(of: $0) } ?? true
        && view.layer.map { MiniWindowVideoGlass.liveBackdrops(in: $0) > 0 } ?? false && counts(view)
    }
  }
}
