import Foundation

/// A row of a field's list that a touch can pick (Touch ID in the list): which login, one-time code, passkey or card,
/// by its identity, never its place in the list.
public enum ListTouchRow: Equatable, Sendable {
  case login(String)
  case code(String)
  case passkey(Data)
  case card(UUID)
}

/// A Touch ID wait the list armed for its highlighted row: the tab's list as it showed then (its page's field and focus)
/// and the row. Each arm is new (`id`), so a touch answers only the arm it was made for (`ListTouchPicking.touched`).
public struct ListTouchArm: Equatable, Sendable {
  public let tabID: UUID
  public let token: String
  public let frameOrigin: String
  public let focus: Int
  public let row: ListTouchRow
  public let id: Int
}

/// A recognized touch on the row it was armed for, good for one fill of that row: the fill takes it (`take`) in place of
/// asking. Only the lists' controllers make one, when a touch passes their check (`ListTouchPicking.touched`).
@MainActor
public final class TouchProof {
  private var used = false

  init() {}

  /// True once: the fill that takes it skips the sheet. A second take is false, so a fill that runs again asks.
  public func take() -> Bool {
    guard !used else { return false }
    used = true
    return true
  }
}

/// A field's list that a touch can pick from (`PasswordsController`, `AutofillController`). The app arms a Touch ID wait
/// for the highlighted row (`armTouch`) and hands back a recognized touch (`touched`); the controller picks only the row
/// that was armed, only while it is still the highlighted row of the same list on the same page and field.
@MainActor
public protocol ListTouchPicking: AnyObject {
  /// The highlighted row a touch could pick now; nil when nothing is highlighted, or the row isn't one a touch picks.
  func touchRow(tabID: UUID) -> ListTouchRow?
  /// Which field the list is on now (a number that changes when focus moves to another field): the same row on another
  /// field is armed anew.
  func touchFocus(tabID: UUID) -> Int
  /// When the list may first arm: a touch isn't taken in its first moments (a finger already resting on the sensor).
  func touchArmableAt(tabID: UUID) -> Date?
  /// Arms the highlighted row, replacing the tab's earlier arm; nil when it can't be armed now.
  func armTouch(tabID: UUID) -> ListTouchArm?
  /// A recognized touch for `arm`: picks its row and fills with the touch's proof, if `arm` is the tab's arm still, the
  /// list still shows on the same field and focus, and the row is still the highlighted one. False when anything
  /// differs: nothing is picked.
  func touched(_ arm: ListTouchArm) -> Bool
  /// The tab's arm ends: a touch for it picks nothing.
  func disarmTouch(tabID: UUID)
}
