import AppKit
import DewCore

/// The card `PasswordAppCard` decides on, as the needs-you corner shows it: which manager, and what it asks for.
struct PasswordAppCardShown: Equatable {
  let id: String
  let name: String
  let stage: PasswordAppCard.Stage
}

/// A password manager's Mac app on this Mac ("On this Mac" in the lists), and the connect card for one whose app must
/// allow Dew first (`PasswordAppCard`: Enpass). The card is worked out when the default, the installed list or the
/// settings change, and when Dew comes back to the front (the person may have just installed the app).
extension ExtensionsSystem {
  /// The card's words (`NeedsYou`'s `.passwordApp`).
  enum PasswordAppCardText {
    static func title(_ name: String, _ stage: PasswordAppCard.Stage) -> String {
      stage == .connect ? "Connect \(name) to Dew" : "Get the \(name) app"
    }
    static func line(_ name: String, _ stage: PasswordAppCard.Stage) -> String {
      stage == .connect ? "Do this once, and \(name) fills your passwords in Dew." : "\(name) fills your passwords through its Mac app."
    }
    /// Connect's steps, in order (the card draws them as a breadcrumb, `CornerSteps`).
    static func steps(_ name: String) -> [String] { ["Open \(name)", "Click \(name) in Dew", "Click Allow"] }
    static func main(_ name: String, _ stage: PasswordAppCard.Stage) -> String { stage == .connect ? "Open \(name)" : "Get \(name)" }
    static func quiet(_ stage: PasswordAppCard.Stage) -> String { stage == .connect ? "Done" : "Not now" }
  }

  /// Where `known`'s Mac app is on this Mac (the first of its bundle ids LaunchServices finds), nil when it isn't.
  /// Looked up each time: cheap, and an app installed or removed meanwhile shows at once.
  func desktopApp(for known: ExtensionDefaults.KnownExtension) -> URL? {
    known.appBundleIDs.lazy.compactMap { self.appLocator($0) }.first
  }

  func passwordAppCardMayShow() {
    guard controller.isInstalledListCurrent else { return }
    let current = currentPasswordManager
    // Only a manager with a card (`appDownload`): no app lookups for the others.
    let known = ExtensionDefaults.passwordManagers.first { $0.id == current && $0.appDownload != nil }
    // Its extension in and on (a default turned off stays the default, `ExtensionsModel`): steps for one that can't
    // fill would lead nowhere.
    let stage = PasswordAppCard.decide(current: current, extensionInstalled: model.info(current)?.isEnabled == true,
                                       appFound: known.map { desktopApp(for: $0) != nil } ?? false,
                                       dismissed: Set(model.settings.passwordAppCardDismissed))
    let shown = both(known, stage).map { PasswordAppCardShown(id: $0.id, name: $0.name, stage: $1) }
    if passwordAppCard != shown { passwordAppCard = shown }
  }

  func observeActivationForPasswordAppCard() {
    appActivationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                                  queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.passwordAppCardMayShow() }
    }
  }

  /// The card as it is now still the one the person clicked (`card`: its manager and stage as drawn). The app may have
  /// come or gone since it was drawn: then the card updates and the click does nothing.
  private func stillShows(_ card: PasswordAppCardShown) -> Bool {
    guard controller.isInstalledListCurrent else { return false } // the card can't be checked now
    passwordAppCardMayShow()
    return passwordAppCard == card
  }

  /// The card's main action: Open <name> (its app) or Get <name> (its download page in a new page). The card stays, so
  /// its step stays in view; coming back after installing turns Get into Connect.
  func passwordAppCardMain(_ card: PasswordAppCardShown) {
    guard stillShows(card), let known = ExtensionDefaults.passwordManagers.first(where: { $0.id == card.id }) else { return }
    switch card.stage {
    case .connect:
      if let app = desktopApp(for: known) { openApp(app) }
    case .getApp:
      if let page = known.appDownload.flatMap(URL.init(string:)) { context.createTab(url: page, options: TabOpenOptions()) }
    }
  }

  /// Done, Not now or ✕: that card goes on this Mac (Not now on Get still lets Connect show once the app is in).
  func passwordAppCardDismiss(_ card: PasswordAppCardShown) {
    guard stillShows(card) else { return }
    model.notePasswordAppCardDismissed(PasswordAppCard.key(card.id, card.stage))
    passwordAppCardMayShow()
  }
}

private func both<A, B>(_ a: A?, _ b: B?) -> (A, B)? {
  guard let a, let b else { return nil }
  return (a, b)
}
