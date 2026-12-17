import AppKit
import DewCore

/// Which mini-windows lie on the desktop picture because a video plays inside or under them (`MiniWindowVideoGlass`): asked
/// again only when something it reads changed, on the next turn of the main loop, never per frame. A shown page's video
/// starting or stopping, or a page with one shown or hidden (`TabRuntime.shownVideoDidChange`); a page attached to or
/// taken from a window (`BrowserContainerView.attachmentDidChange`); one of Dew's windows moved, resized, moved display,
/// covered or uncovered, closed, put in the Dock, in or out of full screen, brought forward or sent back; our glass
/// coming into or leaving a window (`MaxGlassPresence`); the Space; the backdrop; Reduce Transparency. Started by the
/// first mini-window's background, with the runtime of its window's app, so a video already playing counts at once.
@MainActor
final class MiniWindowVideoGlassWatch {
  static let shared = MiniWindowVideoGlassWatch()

  /// The A/B switch, read once (`MiniWindowVideoGlass.optOutVariable`).
  private let environment = ProcessInfo.processInfo.environment.filter { $0.key == MiniWindowVideoGlass.optOutVariable }
  /// The runtimes of the mini-windows' apps and the ones that told of a shown video (weakly): the pages they show with
  /// one playing.
  private let runtimes = NSHashTable<TabRuntime>.weakObjects()
  /// Each mini-window's background, weakly, with its hold.
  private let backgrounds = NSMapTable<MiniWindowBackground, MiniWindowVideoGlass.Hold>.weakToStrongObjects()
  private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
  private var asked = false

  /// A mini-window's background in its window: watched from now on, with its app's runtime, and it lies on the picture
  /// at once if a video already plays under it (a first mini-window opened over one, a new root for a window over one).
  func attach(_ background: MiniWindowBackground, runtime: TabRuntime) {
    start()
    runtimes.add(runtime)
    if backgrounds.object(forKey: background) == nil {
      let hold = MiniWindowVideoGlass.Hold()
      hold.onChange = { [weak background] on in background?.showsDesktopPicture = on }
      backgrounds.setObject(hold, forKey: background)
    }
    askSoon()
  }

  /// `window` closes or goes full screen: live glass in it now, not after the hold.
  func leave(_ window: NSWindow) {
    for (background, hold) in holds() where background.window === window { hold.update(wanted: false, immediately: true) }
    askSoon()
  }

  /// Asks again on the next turn (a full screen given up, a window ordered in, out or reordered without a key change:
  /// `StaysClosedWindow.order`). Nothing before the first mini-window.
  func recheck() {
    guard !tokens.isEmpty else { return }
    askSoon()
  }

  private var isEnabled: Bool {
    MiniWindowVideoGlass.isEnabled(environment: environment, ownGlass: MaxGlass.mode == .own,
                                   backdrop: MaxGlassBackdrop.shared.backdrop, drawsFlat: MaxGlass.drawsFlat, tests: MaxGlass.tests)
  }

  private func holds() -> [(MiniWindowBackground, MiniWindowVideoGlass.Hold)] {
    backgrounds.keyEnumerator().allObjects.compactMap { key in
      guard let background = key as? MiniWindowBackground, let hold = backgrounds.object(forKey: background) else { return nil }
      return (background, hold)
    }
  }

  private func start() {
    guard tokens.isEmpty else { return }
    let center = NotificationCenter.default
    tokens.append((center, center.addObserver(forName: TabRuntime.shownVideoDidChange, object: nil, queue: .main) { [weak self] note in
      let runtime = note.object as? TabRuntime
      MainActor.assumeIsolated {
        if let runtime { self?.runtimes.add(runtime) }
        self?.askSoon()
      }
    }))
    let changes: [Notification.Name] = [
      NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
      NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification,
      NSWindow.didDeminiaturizeNotification, NSWindow.didEnterFullScreenNotification, NSWindow.willEnterFullScreenNotification,
      NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
      NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification, MaxGlassBackdrop.didChange,
      MaxGlassWallpaper.backingDidChange, MaxGlassPresence.didChange, BrowserContainerView.attachmentDidChange,
    ]
    for name in changes {
      tokens.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.askSoon() }
      }))
    }
    let workspace = NSWorkspace.shared.notificationCenter
    for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification] {
      tokens.append((workspace, workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.askSoon() }
      }))
    }
  }

  /// Once per turn of the main loop, however many windows moved in it: the window server has the new order by then.
  private func askSoon() {
    guard !asked else { return }
    asked = true
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.asked = false
        self.ask()
      }
    }
  }

  private func ask() {
    let enabled = isEnabled
    let sources = enabled ? videoWindows() : []
    let holds = holds()
    // Nothing playing and nothing to turn off: no window is read (a drag of any of Dew's windows asks every turn).
    guard !sources.isEmpty || holds.contains(where: { $0.1.isOn || $0.1.isLeaving }) else { return }
    let order = sources.isEmpty ? [:] : Self.frontToBack()
    let videos = sources.map { Self.surface($0, order: order, missing: -1) }   // unlisted: never behind
    let opaques: [MiniWindowVideoGlass.Surface] = sources.isEmpty ? [] : NSApp.windows.compactMap { w in
      guard w.isOpaque, MiniWindowVideoGlass.isVideoSource(Self.shown(w), keepsOwnDesktop: TestLaunch.keepsOwnDesktop) else { return nil }
      return Self.surface(w, order: order, missing: -1)
    }
    for (background, hold) in holds {
      guard let window = background.window as? MiniWindow,
            MiniWindowVideoGlass.isSeen(Self.shown(window), keepsOwnDesktop: TestLaunch.keepsOwnDesktop) else {
        hold.update(wanted: false, immediately: true)
        continue
      }
      let fullScreen = window.styleMask.contains(.fullScreen)
        || (window.windowController as? MiniWindowController)?.state.isFullScreen == true
      // Our other glass in it that stays live on the picture (a question, a toast, the find bar): the window stays live.
      let holdsLive = Self.otherLiveGlass(in: window, outside: background) > 0
      let wanted = enabled && MiniWindowVideoGlass.wantsPicture(mini: Self.surface(window, order: order, missing: .max), fullScreen: fullScreen,
                                                                holdsLive: holdsLive, videos: videos, opaques: opaques)
      hold.update(wanted: wanted, immediately: !enabled || fullScreen || holdsLive)
    }
  }

  /// Our glass in `window` outside its frame's that would stay live on the picture: not glass on the frame's glass (the
  /// header's, `overDesktop`), which goes clear there too.
  private static func otherLiveGlass(in window: NSWindow, outside background: NSView) -> Int {
    MaxGlassPresence.shown(in: window, outside: background) { view in (view.superview as? GlassView)?.overDesktop != true }
  }

  /// What the rule reads for `window` now, in one line (E2E checks log it).
  func explain(_ window: NSWindow) -> String {
    let sources = videoWindows(), order = Self.frontToBack()
    let background = holds().first { $0.0.window === window }
    let videos = sources.map { "#\($0.windowNumber)@\(order[$0.windowNumber].map(String.init) ?? "?") \(Self.shown($0))" }
    return "enabled \(isEnabled), runtimes \(runtimes.allObjects.count), videos [\(videos.joined(separator: ", "))], "
      + "mini #\(window.windowNumber)@\(order[window.windowNumber].map(String.init) ?? "?") \(Self.shown(window)), "
      + "other live glass \(background.map { Self.otherLiveGlass(in: window, outside: $0.0) } ?? -1), "
      + "hold \(background.map { "\($0.1.isOn)" } ?? "none"), ordered \(NSApp.orderedWindows.map(\.windowNumber)), "
      + "glass in it: \(MaxGlassPresence.shownViews(in: window).map(Self.lineage).joined(separator: "; "))"
  }

  /// A view's class and its ancestors' up to the window's content (for `explain`).
  private static func lineage(_ view: NSView) -> String {
    var names: [String] = [], at: NSView? = view
    while let v = at, names.count < 7 { names.append(String(describing: type(of: v))); at = v.superview }
    return names.joined(separator: "<")
  }

  /// The windows showing a page with a video playing now, up in this Space: Dew's browser windows and mini-windows.
  /// Not whether macOS says they're covered: a mini-window turned opaque over one covers it (`isVideoSource`).
  private func videoWindows() -> [NSWindow] {
    var seen = Set<Int>()
    var windows: [NSWindow] = []
    for runtime in runtimes.allObjects {
      for view in runtime.shownPlayingVideoViews {
        guard let window = view.window, !view.isHiddenOrHasHiddenAncestor,
              MiniWindowVideoGlass.isVideoSource(Self.shown(window), keepsOwnDesktop: TestLaunch.keepsOwnDesktop),
              seen.insert(window.windowNumber).inserted else { continue }
        windows.append(window)
      }
    }
    return windows
  }

  /// Dew's windows front to back, by number, from one window-server snapshot per ask with a video playing (on every
  /// Space: a background test run's windows are on a desktop of their own). Every window compared comes from it.
  private static func frontToBack() -> [Int: Int] {
    let pid = ProcessInfo.processInfo.processIdentifier
    guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return [:] }
    return MiniWindowVideoGlass.frontToBack(list.compactMap { info in
      (info[kCGWindowOwnerPID as String] as? Int32) == pid ? info[kCGWindowNumber as String] as? Int : nil
    })
  }

  private static func shown(_ window: NSWindow) -> MiniWindowVideoGlass.Shown {
    .init(visible: window.isVisible, miniaturized: window.isMiniaturized, onActiveSpace: window.isOnActiveSpace,
          occlusionVisible: window.occlusionState.contains(.visible))
  }

  /// `missing`: the order of a window the snapshot didn't list (never mixed with another source of order).
  private static func surface(_ window: NSWindow, order: [Int: Int], missing: Int) -> MiniWindowVideoGlass.Surface {
    let screen = (window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    return MiniWindowVideoGlass.Surface(frame: window.frame, screen: screen, number: window.windowNumber,
                                        order: order[window.windowNumber] ?? missing)
  }
}
