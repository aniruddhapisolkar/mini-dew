import AppKit
import Foundation

/// One unlock for Settings › Passwords & AutoFill's lists (saved passwords and cards), as Apple's Passwords app keeps
/// one: a Touch ID / password check in either tab opens both, and Settings closed and opened again, until
/// `idleLimit` passes with no activity in those lists, or until the Mac sleeps or its screen locks (`lock()`, called
/// from `observeSystemLocks`). Activity is the unlock itself and every click, key or scroll in the Settings window
/// while one of the two lists shows (`touch()`).
///
/// Where Touch ID can't answer and Dew Keychain is the password manager, Settings' "Ask for your Mac password" makes it
/// Dew Keychain's one unlock (`PasswordsUnlockLimit`): fills and copies share it with the lists, it lasts the chosen
/// `limit`, and idle time on the whole Mac counts (`countsMacIdle`). Elsewhere only viewing the lists shares it, for
/// `idleLimit`: fills, copies, export and Dew Agent's sign-ins ask every time.
@MainActor
public final class ManagerUnlock {
  public static let idleLimit: TimeInterval = 5 * 60

  /// How long with no activity before it locks; nil, only a system lock ends it (`set(limit:countsMacIdle:)`).
  public private(set) var limit: TimeInterval?
  /// The Mac's idle time counts as activity (`macIdle`), else only the unlock and `touch()` do.
  public private(set) var countsMacIdle: Bool

  /// Runs `fire` once after a delay; the returned closure cancels it.
  public typealias Schedule = @MainActor (_ after: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> () -> Void

  /// Unlocked and not yet expired by its timer (`isLive` also reads the clock).
  public private(set) var isUnlocked = false {
    didSet { if isUnlocked != oldValue { onChange(isUnlocked) } }
  }
  /// The lists show their lock again (or open) when this flips.
  public var onChange: (Bool) -> Void = { _ in }

  private let now: () -> Date
  /// Seconds since the last input anywhere on the Mac (`ManagerUnlock.macIdle`), read while `countsMacIdle`.
  private let macIdle: () -> TimeInterval
  private let schedule: Schedule
  private var lastActivity = Date.distantPast
  private var cancelTimer: (() -> Void)?
  /// The prompt in flight: a second tab asking meanwhile waits for it rather than prompting again.
  private var pending: Task<Bool, Never>?
  private let observers = Observers()

  public init(limit: TimeInterval? = ManagerUnlock.idleLimit, countsMacIdle: Bool = false,
              macIdle: @escaping () -> TimeInterval = ManagerUnlock.macIdle,
              now: @escaping () -> Date = Date.init, schedule: @escaping Schedule = ManagerUnlock.timer) {
    self.limit = limit
    self.countsMacIdle = countsMacIdle
    self.macIdle = macIdle
    self.now = now
    self.schedule = schedule
  }

  /// A new length or idle source (Settings' choice, Touch ID coming or going, another password manager): a change
  /// locks it, so nothing opened under the old one carries over.
  public func set(limit: TimeInterval?, countsMacIdle: Bool) {
    guard limit != self.limit || countsMacIdle != self.countsMacIdle else { return }
    self.limit = limit
    self.countsMacIdle = countsMacIdle
    lock()
  }

  /// Unlocked and still inside `limit` of the last activity.
  public var isLive: Bool { isUnlocked && left() > 0 }

  /// The latest activity: its own, or the Mac's when it counts that.
  private var activity: Date {
    guard countsMacIdle else { return lastActivity }
    return max(lastActivity, now().addingTimeInterval(-macIdle()))
  }

  /// Seconds until it locks with no more activity (infinite with no limit).
  private func left() -> TimeInterval {
    guard let limit else { return .infinity }
    return activity.addingTimeInterval(limit).timeIntervalSince(now())
  }

  /// Opens the lists: at once while the unlock is live (counted as activity), else after `authenticate`; a prompt
  /// already in flight is shared. False when the check failed or was canceled.
  public func unlock(authenticate: @escaping @MainActor () async -> Bool) async -> Bool {
    if isLive {
      lastActivity = now()
      return true
    }
    if isUnlocked { lock() }  // past its limit before the timer fired
    if let pending { return await pending.value }
    let task = Task { @MainActor in await authenticate() }
    pending = task
    let ok = await task.value
    if pending == task { pending = nil }
    if ok, !isUnlocked {
      lastActivity = now()
      isUnlocked = true
      arm(after: left())
    }
    return ok
  }

  /// Activity in an open list: the idle limit counts from now.
  public func touch() {
    guard isUnlocked else { return }
    guard isLive else { return lock() }
    lastActivity = now()
  }

  /// Locks at once (the Mac sleeps, its screen locks).
  public func lock() {
    cancelTimer?()
    cancelTimer = nil
    isUnlocked = false
  }

  /// Locks when the Mac or its displays go to sleep, the screen locks, or another user takes the session.
  /// `workspace` is `NSWorkspace.shared.notificationCenter`, `distributed` `DistributedNotificationCenter.default()`.
  public func observeSystemLocks(workspace: NotificationCenter, distributed: NotificationCenter) {
    for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                 NSWorkspace.sessionDidResignActiveNotification] {
      observers.list.append((workspace, workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.lock() }
      }))
    }
    observers.list.append((distributed, distributed.addObserver(forName: Self.screenLocked, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.lock() }
    }))
  }

  public static let screenLocked = Notification.Name("com.apple.screenIsLocked")

  /// The timer checks at the limit and, after activity, again at the new one: one timer however busy the list is.
  private func arm(after delay: TimeInterval) {
    cancelTimer?()
    cancelTimer = nil
    guard delay.isFinite else { return }  // no limit: only a system lock ends it
    cancelTimer = schedule(max(delay, 0)) { [weak self] in
      guard let self, self.isUnlocked else { return }
      self.cancelTimer = nil
      let left = self.left()
      if left <= 0 { self.lock() } else { self.arm(after: left) }
    }
  }

  /// Seconds since the last input of any kind on the Mac, in any app (the login session's: keys, clicks, drags, scrolls,
  /// pointer moves). Should the any-input kind ever be missing, only the unlock's own activity counts.
  nonisolated public static func macIdle() -> TimeInterval {
    guard let anyInput = CGEventType(rawValue: ~0) else { return .infinity }  // kCGAnyInputEventType
    return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
  }

  /// The notification tokens, removed when the unlock goes.
  private final class Observers {
    var list: [(NotificationCenter, NSObjectProtocol)] = []
    deinit { for (center, token) in list { center.removeObserver(token) } }
  }

  /// A main-run-loop timer (common modes: it fires while a menu is open too).
  public static func timer(after: TimeInterval, fire: @escaping @MainActor () -> Void) -> () -> Void {
    let timer = Timer(timeInterval: after, repeats: false) { _ in MainActor.assumeIsolated { fire() } }
    timer.tolerance = 1
    RunLoop.main.add(timer, forMode: .common)
    return { timer.invalidate() }
  }
}
