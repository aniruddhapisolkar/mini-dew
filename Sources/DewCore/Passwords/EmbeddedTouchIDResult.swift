import LocalAuthentication

/// How a Touch ID wait in Settings › Passwords & AutoFill's lock ended (the app's `EmbeddedTouchID`).
public enum EmbeddedTouchIDResult: Equatable, Sendable {
  /// A finger the Mac knows.
  case unlocked
  /// Touch ID gave up (too many unknown fingers, locked out, or the sensor went away): the account password is the way in.
  case usePassword
  /// Ended without an answer (Dew went to the background, the lock was hidden): the lock waits again when it shows.
  case stopped

  /// What an `evaluatePolicy` error means for the lock. Touch ID's own failures send the person to the password; the
  /// rest (Dew went to the background, the context was invalidated, a cancel) only end this wait.
  public static func outcome(of code: LAError.Code?) -> EmbeddedTouchIDResult {
    switch code {
    case .authenticationFailed?, .biometryLockout?, .biometryNotAvailable?, .biometryNotEnrolled?, .passcodeNotSet?,
         .biometryDisconnected?, .biometryNotPaired?, .userFallback?:
      return .usePassword
    default:
      return .stopped
    }
  }
}
