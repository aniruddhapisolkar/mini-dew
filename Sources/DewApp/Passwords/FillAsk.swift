import AppKit
import DewCore

/// A fill picked in the list under a field (⏎ or a click on a login, one-time code or card) or in Search credentials or
/// the cards list, or a copy of a password or card number from those lists, asking for Touch ID in Dew's card over the
/// page, not macOS's prompt, where Touch ID can answer in Dew's view (`FillAskCard`). One question, one answer:
/// the card's touch, or macOS's prompt's yes from its Use Password (or once Touch ID gives up), is yes; Cancel, Esc, the
/// card going with its page, or the prompt's no is no. The fill it answers was fixed before it asked and is checked
/// again when it fills (`PasswordsController.FillTarget`, `AutofillController.FillTarget`), as for macOS's prompt. A copy
/// names its one secret, fixed at the pick, and reads it only after the yes.
@MainActor
final class FillAsk {
  let title: String
  let icon: String
  let line: String
  /// macOS's words for the touch, and for its prompt ("fill your credentials from keychain on github.com").
  let reason: String
  /// A copy to the clipboard, not a fill: the strip says "Copy with Touch ID".
  let copies: Bool
  /// The card went (answered, or taken down): the presenter removes it.
  var onClose: (() -> Void)?
  /// Answered, from anywhere (the card going with its page, too): the card's strip stops asking.
  var onFinished: (() -> Void)?
  private var answered: Bool?
  private var waiting: CheckedContinuation<Bool, Never>?

  init(title: String, icon: String, line: String, reason: String, copies: Bool = false) {
    self.title = title
    self.icon = icon
    self.line = line
    self.reason = reason
    self.copies = copies
  }

  /// A login: "Fill your login on github.com", "As octocat."
  static func login(_ credential: SavedCredential, reason: String) -> FillAsk {
    FillAsk(title: "Fill your login on \(credential.prettyHost)", icon: "key.fill",
            line: credential.username.isEmpty ? "With its saved password." : "As \(credential.username).", reason: reason)
  }

  /// A one-time code: "Fill your code on github.com", "From octocat's login."
  static func code(_ credential: SavedCredential, reason: String) -> FillAsk {
    FillAsk(title: "Fill your code on \(credential.prettyHost)", icon: "lock.rotation",
            line: credential.username.isEmpty ? "From its saved login." : "From \(credential.username)'s login.", reason: reason)
  }

  /// A card: "Fill your card", "Visa •••• 4242 · Personal."
  static func card(_ card: SavedCard, reason: String) -> FillAsk {
    FillAsk(title: "Fill your card", icon: "creditcard.fill", line: line(card), reason: reason)
  }

  /// A login's password to the clipboard: "Copy your password for github.com", "As octocat."
  static func copyPassword(_ credential: SavedCredential, reason: String) -> FillAsk {
    FillAsk(title: "Copy your password for \(credential.prettyHost)", icon: "key.fill",
            line: credential.username.isEmpty ? "Its saved password." : "As \(credential.username).", reason: reason, copies: true)
  }

  /// A card's number to the clipboard: "Copy your card number", "Visa •••• 4242 · Personal."
  static func copyNumber(_ card: SavedCard, reason: String) -> FillAsk {
    FillAsk(title: "Copy your card number", icon: "creditcard.fill", line: line(card), reason: reason, copies: true)
  }

  private static func line(_ card: SavedCard) -> String {
    card.displayName + (card.nickname.isEmpty ? "" : " · \(card.nickname)") + "."
  }

  var isClosed: Bool { answered != nil }

  /// The person's answer (no once the card goes unanswered).
  func answer() async -> Bool {
    if let answered { return answered }
    return await withCheckedContinuation { waiting = $0 }
  }

  /// Answers once; later answers change nothing. The card goes.
  func finish(_ ok: Bool) {
    guard answered == nil else { return }
    answered = ok
    waiting?.resume(returning: ok)
    waiting = nil
    onFinished?()
    onClose?()
  }
}

/// `FillAsk`'s card: the shared card (`ModalCardHost`, `PromptCard`, as "Save card?" and the passkey card) with the cards'
/// Touch ID strip (`TouchIDCardPart`: "Fill with Touch ID" or "Copy with Touch ID", Use Password) as its content and Cancel
/// (esc) its only button.
@MainActor
enum FillAskCard {
  static func card(app: AppState, ask: FillAsk, onDismiss: @escaping () -> Void) -> NSView {
    let strip = TouchIDCardPart(app: app, id: "modal.fill", title: ask.copies ? "Copy with Touch ID" : "Fill with Touch ID")
    let host = ModalCardHost(app: app, identifier: "modal.fill", content: strip) {
      ModalCardHost.Spec(title: ask.title, icon: .symbol(ask.icon), text: ask.line,
                         buttons: [PromptCard.Button(title: "Cancel", role: .cancelAction) {
                           strip.cancel()
                           ask.finish(false)
                           onDismiss()
                         }], keyRowAlways: false)
    }
    guard let passwords = app.passwords else {
      ask.finish(false)
      return host
    }
    let authenticator = passwords.authenticator
    // Answered elsewhere (the card went with its page, `dew dialog dismiss`): the strip's ask ends, so nothing holds it.
    ask.onFinished = { [weak strip] in strip?.cancel() }
    Task { @MainActor [weak strip] in
      guard let strip else { return }
      // The touch, or macOS's prompt from Use Password or once Touch ID gives up; nil: released unanswered (the card
      // went), which is no.
      let answer = await strip.ask(reason: ask.reason, authenticator: authenticator) { reason in
        await authenticator.authenticate(reason: reason)
      }
      ask.finish(answer ?? false)
    }
    return host
  }
}
