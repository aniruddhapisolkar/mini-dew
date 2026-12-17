import AppKit
import os

/// The stage for the sign-in card's first-launch intro. It doesn't wait for macOS's own prompts (the first open of a
/// downloaded app comes with "“Dew” is an app downloaded from the Internet…", and a password prompt can come too): a
/// prompt up at its start is held under it, as one that comes while it plays (`SignInIntro`, `heldOwners`). And it
/// clears the desk: the other windows slide aside as it starts, it plays on an empty desktop, and once the card is in
/// they slide back.
@MainActor
enum IntroStage {
  nonisolated private static let log = Logger(subsystem: "com.dewbrowser.macos", category: "intro")

  /// macOS's processes whose windows are such prompts: Gatekeeper's check of a downloaded app, and password asks.
  /// `--intro-prompt-owner=<process name>` adds one, to check the hold with a stand-in prompt (a developer switch).
  static let promptOwners: Set<String> = {
    let extra = ProcessInfo.processInfo.arguments.compactMap { arg -> String? in
      arg.hasPrefix("--intro-prompt-owner=") ? String(arg.dropFirst("--intro-prompt-owner=".count)) : nil
    }
    return Set(["CoreServicesUIAgent", "SecurityAgent"] + extra)
  }()

  /// The prompts the sign-in card's intro holds under it when they're up as it starts: those, and macOS's alerts
  /// (permission asks).
  static let heldOwners = promptOwners.union(["UserNotificationCenter"])
  /// Those with a field to type into (a password or Keychain ask): what gets the keyboard once the intro is done. The
  /// others (Gatekeeper's check, a permission alert) have only buttons, which a Return meant for Dew would press.
  static let passwordOwners: Set<String> = ["SecurityAgent"]

  /// One of those prompts is on screen (owner names need no screen-recording permission).
  static var promptShowing: Bool { promptShowing(owners: promptOwners) }

  /// A window of one of `owners` is on screen.
  static func promptShowing(owners: Set<String>) -> Bool { !prompts(owners: owners).isEmpty }

  /// The front one of `owners`' windows on screen: its process, and its owner's name.
  static func frontPrompt(owners: Set<String>) -> (pid: pid_t, owner: String)? { prompts(owners: owners).first }

  /// `owners`' windows on screen, front to back.
  static func prompts(owners: Set<String>) -> [(pid: pid_t, owner: String)] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return [] }
    return list.compactMap { info in
      guard let owner = info[kCGWindowOwnerName as String] as? String, owners.contains(owner),
            let pid = info[kCGWindowOwnerPID as String] as? pid_t,
            (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
            bounds.width > 40, bounds.height > 40
      else { return nil }
      return (pid, owner)
    }
  }

  // MARK: The empty desktop

  /// Papers pushed aside on a desk: as the screen starts to darken, every other window slides off to the screen's
  /// edges, and once the card is in they slide back. macOS's own Show Desktop does the sliding (no permission needed);
  /// Dew's windows in the intro are stationary, so it leaves them where they are. It's a switch anyone can flip (a click
  /// on the desktop, a key), so Dew reads whether it's on (the system's catcher for clicks over the desktop while it is):
  /// once it has seen it go off by someone else's hand, it's theirs, and Dew doesn't touch it again. Each flip Dew asks
  /// for is followed to its outcome (Mission Control opening with it can take seconds on a busy Mac), so a late one is
  /// never left behind, and there's never a second one on its way. Once per launch.
  private enum Desk { case untouched, aside, theirs, returning, done }
  private static var desk = Desk.untouched
  /// Dew's flip that slid them aside, and the one sliding them back.
  private static var asideFlip: ShowDesktopFlip?
  private static var backFlip: ShowDesktopFlip?
  /// Show Desktop has been seen on since Dew asked for it.
  private static var seenOn = false
  /// Dew's windows kept in place, with their own behavior to put back.
  private static var kept: [(window: NSWindow, behavior: NSWindow.CollectionBehavior)] = []
  private static var terminating: NSObjectProtocol?
  private static var spaceChange: NSObjectProtocol?
  private static var returned: [@MainActor () -> Void] = []

  /// The person switched Space while the desk was cleared: Dew doesn't know any more whose Show Desktop it reads (the
  /// catcher has no Space, and a switch can end Show Desktop, carry it or leave it behind), so it lets go for good. It
  /// sends no flip of any kind from then on and takes no focus; windows left aside come back with a click on the desktop.
  /// A flip already sent can't be called back: one landing late is that same click away.
  private(set) static var relinquished = false
  /// Dew is quitting (`restoreForQuit`): the intro's endings put nothing in front and take no focus.
  static var quitting = false
  /// Quitting: how long the flips may still take (`restoreForQuit`'s deadline), in place of their usual give-up times.
  private static var quitDeadline: CFTimeInterval?
  /// Dew's flip back went out but Show Desktop was still on when the desk settled: a quit then waits for it too.
  private static var backUnconfirmed = false
  private static var pastQuitDeadline: Bool { quitDeadline.map { CACurrentMediaTime() >= $0 } ?? false }
  /// The intro's endings may bring Dew forward (activate, key, order front, pop-ups): not once it let go, nor quitting.
  static var mayActivate: Bool { !quitting && !relinquished }

  /// Developer mode's Replay intro (`IntroReplay`) starting: the desk may be cleared again, once more, as a first launch
  /// clears it. Not while an intro's desk is still aside or coming back, and never once Dew let go of Show Desktop
  /// (`relinquished`): the windows then stay where they are.
  // Design exception P4: for the replay only; a first launch's desk is untouched by it.
  static func clearAgainForReplay() {
    guard desk == .done, !relinquished, !quitting else { return }
    desk = .untouched
    asideFlip = nil
    backFlip = nil
    seenOn = false
    backUnconfirmed = false
  }

  /// Slides the other windows aside, `keeping` Dew's: once, not under `--no-activate`, nor if Show Desktop is on
  /// already (then it's the user's, left as it is).
  static func slideAside(keeping windows: [NSWindow]) {
    guard desk == .untouched else { return }
    guard !AppActivation.suppressed, mayActivate, !showDesktopOn else {
      desk = .done
      return
    }
    for window in windows where !window.collectionBehavior.contains(.stationary) {
      kept.append((window, window.collectionBehavior))
      window.collectionBehavior.insert(.stationary)
    }
    desk = .aside
    seenOn = false
    // Watched from before the flip is sent until the desk settles, whichever intro asked for it.
    spaceChange = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                                   object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { spaceChanged() }
    }
    log.notice("sliding the other windows aside")
    asideFlip = flipShowDesktop()
    terminating = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                         queue: .main) { _ in MainActor.assumeIsolated { slideBackNow() } }
    // Watches for the user bringing them back (a click on the desktop, say) until Dew flips it back itself. The slide
    // itself takes a few tenths of a second, so an exit and a re-entry by hand can't both fall between two looks.
    Task { @MainActor in
      while desk == .aside || (desk == .returning && backFlip == nil) {
        if showDesktopOn {
          seenOn = true
        } else if seenOn {
          log.notice("the other windows came back by the user's hand: left to them")
          desk = desk == .aside ? .theirs : .done
          if desk == .done { settle() }
        }
        try? await Task.sleep(for: .milliseconds(100))
      }
    }
  }

  /// Slides them back, if they're still aside: once Dew's flip has done its work (the desktop catcher shows it on),
  /// or come to nothing (it failed; Mission Control opened and 2 s on it still isn't on; 15 s); if it was on and is off again,
  /// someone else switched it off. Its own flip back is followed too, and tried once more if it fails while still on.
  /// `completion` runs after restoring the stationary windows and letting the desktop return animation settle.
  static func slideBack(completion: @escaping @MainActor () -> Void = {}) {
    guard desk != .done else { return completion() }
    returned.append(completion)
    switch desk {
    case .aside:
      desk = .returning
      Task { @MainActor in
        // Quitting, a flip aside not answered yet is waited for until the quit's deadline (not the usual 15 s).
        while desk == .returning, !showDesktopOn, !seenOn, let flip = asideFlip,
              quitting && flip.opened == nil ? !pastQuitDeadline : !flip.cameToNothing && !pastQuitDeadline {
          try? await Task.sleep(for: .milliseconds(100))
        }
        guard desk == .returning else { return }
        // Between reading it on and Mission Control flipping it, a click could switch it off first, and this would then
        // switch it on again: macOS has no "off only". The gap is a fraction of a second.
        if showDesktopOn {
          log.notice("sliding the other windows back")
          for attempt in 1...2 {
            guard desk == .returning, !relinquished else { return }
            let flip = flipShowDesktop()
            backFlip = flip
            while flip.opened == nil, !flip.cameToNothing, !pastQuitDeadline { try? await Task.sleep(for: .milliseconds(100)) }
            // Again only if it failed (not if it's just slow: two on their way would flip it twice) and it's still on
            // (the user may have brought them back meanwhile).
            guard attempt == 1, flip.opened == false, showDesktopOn else { break }
            log.error("Show Desktop didn't switch off: trying again")
          }
          // Dew's windows stay put until the others are back.
          let deadline = quitDeadline ?? CACurrentMediaTime() + 2
          while showDesktopOn, CACurrentMediaTime() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
          guard desk == .returning else { return }
          if showDesktopOn {
            backUnconfirmed = true
            log.error("Show Desktop is still on after Dew's flip back")
            // Followed on after the desk settles, until it's seen off (or Dew lets go): then a quit has nothing to wait for.
            Task { @MainActor in
              let until = CACurrentMediaTime() + 15
              while backUnconfirmed, showDesktopOn, !relinquished, CACurrentMediaTime() < until {
                try? await Task.sleep(for: .milliseconds(200))
              }
              if backUnconfirmed, !showDesktopOn { log.notice("the other windows are back, late") }
              backUnconfirmed = false
            }
          } else {
            log.notice("the other windows are back")
          }
        }
        // The desktop catcher goes away before the returning windows finish moving and activating their apps.
        // Keep the intro stationary and above them until that animation has settled, then hand focus back once
        // (not quitting: nothing gets the focus then).
        if !quitting { try? await Task.sleep(for: .milliseconds(600)) }
        guard desk == .returning else { return }
        settle()
      }
    case .untouched, .theirs:
      settle()
    case .returning, .done:
      break
    }
  }

  private static func settle() {
    desk = .done
    if let terminating { NotificationCenter.default.removeObserver(terminating) }
    terminating = nil
    if let spaceChange { NSWorkspace.shared.notificationCenter.removeObserver(spaceChange) }
    spaceChange = nil
    for (window, behavior) in kept { window.collectionBehavior = behavior }
    kept = []
    let completions = returned
    returned = []
    for completion in completions { completion() }
  }

  /// A Space switch during the intro (see `relinquished`), from the intro's own watch or the desk's, whichever hears it
  /// first: a desk cleared settles as it is, at once, and one not cleared yet won't be.
  static func spaceChanged() {
    guard !relinquished else { return }
    relinquished = true
    log.notice("Space changed during the intro: Show Desktop is left as it is")
    if desk == .aside || desk == .returning || desk == .theirs { settle() }
  }

  /// Quitting (Dew's quit, alongside the engine's shutdown): the other windows back before Dew goes, by the same flip
  /// back as the intro's end, and their return seen (the catcher gone), until `deadline` (`CACurrentMediaTime`). A flip
  /// still on its way at the deadline can't be called back, and may switch Show Desktop on once Dew is gone: a click on
  /// the desktop brings them back.
  static func restoreForQuit(until deadline: CFTimeInterval) async {
    quitting = true
    quitDeadline = deadline
    guard !relinquished, desk == .aside || desk == .returning || (backUnconfirmed && showDesktopOn) else { return }
    log.notice("quit: the other windows come back first")
    slideBack()
    // Until their return is seen, not only the desk settled: Dew's flip back can still be taking effect.
    while CACurrentMediaTime() < deadline, !relinquished, desk != .done || (backFlip != nil && showDesktopOn) {
      try? await Task.sleep(for: .milliseconds(100))
    }
    if relinquished { return }
    if desk != .done || showDesktopOn {
      log.error("quit: Show Desktop's flips haven't come through: the other windows may stay aside")
    } else if backFlip == nil {
      log.notice("quit: Show Desktop never came on: nothing to bring back")
    } else {
      log.notice("quit: the other windows are back")
    }
  }

  /// The quit's last moment, without waiting (`restoreForQuit` waited): Dew's windows get their own behavior back. No
  /// flip now: whether Show Desktop is Dew's is only known by following its flips, and there's no time left for that.
  private static func slideBackNow() {
    guard desk == .aside || desk == .returning else { return }
    log.notice("quit: the desk is left as it is")
    returned = []
    settle()
  }

  /// Show Desktop is on: Dock or WindowManager covers a screen with its desktop click catcher (under the Dock).
  static var showDesktopOn: Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
    let screens = NSScreen.screens.map(\.frame.size)
    let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
    return list.contains { info in
      // macOS 27 can put the catcher in WindowManager instead of Dock (seen on one Mac). The geometry and level
      // distinguish it from that process's ordinary wallpaper windows, which are below the desktop.
      guard let owner = info[kCGWindowOwnerName as String] as? String, ["Dock", "WindowManager"].contains(owner),
            let layer = info[kCGWindowLayer as String] as? Int, layer > 0, layer < dockLevel,
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) })
      else { return false }
      return screens.contains { abs($0.width - bounds.width) < 2 && abs($0.height - bounds.height) < 2 }
    }
  }

  /// Show Desktop on or off: Mission Control opened with "1", as the Show Desktop key does. The flip follows its outcome.
  @discardableResult
  private static func flipShowDesktop() -> ShowDesktopFlip {
    let flip = ShowDesktopFlip()
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = ["1"]
    configuration.activates = false
    configuration.createsNewApplicationInstance = true
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Mission Control.app"),
                                       configuration: configuration) { _, error in
      if let error { log.error("Show Desktop: \(error.localizedDescription, privacy: .public)") }
      flip.finish(opened: error == nil)
    }
    return flip
  }
}

/// One Show Desktop flip on its way: Mission Control opening with it. Its outcome comes on a background queue.
private final class ShowDesktopFlip: @unchecked Sendable {
  private let lock = NSLock()
  private var outcome: Bool?
  private var openedAt: CFTimeInterval?
  private let sentAt = CACurrentMediaTime()

  /// Whether Mission Control opened with it (nil: not known yet).
  var opened: Bool? { lock.withLock { outcome } }

  /// It came to nothing: it failed, or Mission Control opened and 2 s on Show Desktop still isn't on, or 15 s went by.
  var cameToNothing: Bool {
    let (result, resultAt) = lock.withLock { (self.outcome, self.openedAt) }
    let now = CACurrentMediaTime()
    return result == false || resultAt.map { now > $0 + 2 } == true || now > sentAt + 15
  }

  func finish(opened: Bool) {
    lock.withLock {
      outcome = opened
      openedAt = CACurrentMediaTime()
    }
  }
}
