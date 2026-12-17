import AppKit

/// Secrets on the clipboard (nspasteboard.org's markers): what Dew copies as one, and what the command bar's "Paste and
/// go" leaves alone. Password managers (Dew's own copies, 1Password's, the Passwords app's) mark a copied secret
/// concealed; Paste and go doesn't offer it, since ⏎ on the empty bar would send it to the search engine.
public enum SecretClipboard {
  static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
  static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

  /// A password or card number: this Mac only (not Universal Clipboard), concealed and transient, so clipboard managers
  /// that follow nspasteboard.org don't keep it. Dew's own copies also go after a while (`SecretClipboardClear`).
  public static func copy(_ string: String, to pasteboard: NSPasteboard) {
    _ = pasteboard.prepareForNewContents(with: .currentHostOnly)
    pasteboard.setString(string, forType: .string)
    pasteboard.setString("", forType: concealed)
    pasteboard.setString("", forType: transient)
  }

  /// How long a secret Dew copied stays on the clipboard (`SecretClipboardClear`).
  public static let clearAfter: TimeInterval = 90

  /// Every secret Dew copies goes here: `copy(_:to:)` onto the clipboard, cleared `clearAfter` later if still there.
  @MainActor public static func copy(_ string: String) {
    copy(string, to: .general)
    SecretClipboardClear.shared.wrote(.general)
  }

  /// The pasteboard's change count while it holds text or a link Paste and go may offer: not one marked concealed.
  /// Reads only the kinds of thing there, never the thing (no paste prompt from macOS).
  public static func offerableTextChangeCount(_ pasteboard: NSPasteboard) -> Int? {
    guard pasteboard.availableType(from: [.string, .URL]) != nil, pasteboard.availableType(from: [concealed]) == nil else { return nil }
    return pasteboard.changeCount
  }
}

/// Clears a secret Dew copied (`SecretClipboard.copy(_:)`) `SecretClipboard.clearAfter` later, and at quit,
/// only while the clipboard's change count is still the one right after Dew's write: anything copied since, by the
/// person or another app, stays. A new secret copy replaces the pending clear. Never reads what's on the clipboard.
@MainActor
public final class SecretClipboardClear {
  public static let shared = SecretClipboardClear()

  private let schedule: ManagerUnlock.Schedule
  /// The pasteboard Dew wrote to and its change count right after.
  private var written: (pasteboard: NSPasteboard, count: Int)?
  private var cancelTimer: (() -> Void)?

  public init(schedule: @escaping ManagerUnlock.Schedule = ManagerUnlock.timer) {
    self.schedule = schedule
  }

  /// Dew just put a secret on `pasteboard`: it goes in `SecretClipboard.clearAfter`, unless something replaces it first.
  public func wrote(_ pasteboard: NSPasteboard) {
    cancelTimer?()
    written = (pasteboard, pasteboard.changeCount)
    cancelTimer = schedule(SecretClipboard.clearAfter) { [weak self] in self?.clearIfUnchanged() }
  }

  /// Clears Dew's secret now if it's still what the clipboard holds (the timer, or quitting).
  public func clearIfUnchanged() {
    cancelTimer?()
    cancelTimer = nil
    guard let written else { return }
    self.written = nil
    if written.pasteboard.changeCount == written.count { written.pasteboard.clearContents() }
  }
}
