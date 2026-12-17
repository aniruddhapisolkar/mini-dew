import Foundation

/// Settings › Passwords & AutoFill "Ask for your Mac password": how long one answer in the system's sheet keeps Dew
/// Keychain open (the saved passwords and cards lists, fills of logins, one-time codes and cards, copies of passwords
/// and card numbers), on a Mac where Touch ID can't answer (no sensor, or a closed lid) while Dew Keychain is the
/// password manager. Idle time on the whole Mac counts down; sleep, a locked screen, another user and quitting Dew end
/// it whatever the choice. Every time: the lists keep their own 5 idle minutes and fills and copies ask each time. This
/// Mac's only (not synced: it is about this Mac's hardware).
public enum PasswordsUnlockLimit: String, Sendable, CaseIterable {
  case everyTime, fiveMinutes, fifteenMinutes, oneHour, untilLock

  public static let `default` = PasswordsUnlockLimit.fifteenMinutes

  /// What the picker names it.
  public var title: String {
    switch self {
    case .everyTime: return "Every time"
    case .fiveMinutes: return "After 5 minutes"
    case .fifteenMinutes: return "After 15 minutes"
    case .oneHour: return "After 1 hour"
    case .untilLock: return "When the Mac locks"
    }
  }

  /// The idle limit (`ManagerUnlock.limit`) while it's shared: nil, only a system lock ends it (Every time doesn't share).
  public var limit: TimeInterval? {
    switch self {
    case .everyTime: return 0
    case .fiveMinutes: return 5 * 60
    case .fifteenMinutes: return 15 * 60
    case .oneHour: return 60 * 60
    case .untilLock: return nil
    }
  }
}
