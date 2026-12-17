import AppKit
import Foundation

/// Alert/confirmation copy used outside dedicated modal views.
/// Copy is kept as is, quirks included.
@MainActor
public enum AlertCatalog {
  /// "Preferences changed" — High refresh rate on an engine without patch 0027 (third-party cookies apply at once).
  public static func preferencesChanged(env: CommandEnvironment, laterReturnsTo category: PreferencesCategory?) -> ModalContent {
    ModalContent(title: "Preferences changed", icon: .symbol("arrow.clockwise"), text: "Restart Dew for your changes to take effect.", buttons: [
      ModalButton(title: "Restart now", style: .mainAction, shortcutEnabled: false) { [weak env] in
        env?.modals.dismiss()
        env?.relaunchApp()
      },
      ModalButton(title: "Later", style: .cancelAction) { [weak env] in
        if let category { env?.modals.present(.accountPreferences(category)) } else { env?.modals.dismiss() }
      },
    ])
  }

  /// "Preferences changed", asked over Settings (`SettingsSheet`): Later just closes the question, Settings stays.
  public static func preferencesChangedQuestion(env: CommandEnvironment) -> SensitiveOperation {
    SensitiveOperation(title: "Preferences changed", message: "Restart Dew for your changes to take effect.", icon: .symbol("arrow.clockwise"),
                       buttons: [
                         ModalButton(title: "Restart now", style: .mainAction, shortcutEnabled: false) { [weak env] in
                           env?.modals.dismiss()
                           env?.relaunchApp()
                         },
                         ModalButton(title: "Later", style: .cancelAction) {},
                       ])
  }

  /// "Pinned at the top" (Advanced › Auto-order pinned pages; with Classic sidebar on).
  public static func pinnedAtTheTop(context: any CommandContext) -> SensitiveOperation {
    SensitiveOperation(
      title: "Pinned at the top",
      message: "Keep your workspaces tidy by letting Dew automatically order pinned pages above other pages. Dragging a page into the pinned area will also pin it for you.",
      icon: .symbol("dew.pin.fill"),
      buttons: [
        ModalButton(title: "Organize my pinned pages", icon: .symbol("dew.pin.fill"), style: .mainAction) {
          context.setBoolPreference(.orderedPinnedTabList, true)
        },
        ModalButton(title: "Keep manual order", style: .cancelAction) {},
      ])
  }

  /// "Log out" confirmation (Preferences › Account; the Log out command while downloads run). Logging out opens no
  /// account's data in place, which stops the downloads in progress (they're the account's), so it says so when there
  /// are any.
  public static func logOut(activeDownloads: Int, logOut: @escaping @MainActor () -> Void,
                            cancel: @escaping @MainActor () -> Void) -> SensitiveOperation {
    SensitiveOperation(
      title: nil,
      message: ["You won't lose your workspaces and pages. Log back in at any time.", downloadsStop(activeDownloads)]
        .compactMap { $0 }.joined(separator: "\n\n"),
      icon: .symbol("hand.wave.fill"),
      buttons: [
        ModalButton(title: "Log out", style: .mainAction) { logOut() },
        ModalButton(title: "Cancel", style: .cancelAction) { cancel() },
      ])
  }

  /// Reset account's key, as its dialog shows it.
  public enum ResetKey: Equatable, Sendable {
    /// The account isn't sealed: no key to keep or make, no switch.
    case readable
    /// This Mac has the account's key: "Also make a new key", off unless asked.
    case here(newKey: Bool)
    /// This Mac doesn't: a new key, on and locked.
    case notHere
  }

  public enum ResetCopy {
    public static let title = "Reset your account?"
    public static let message = "Dew deletes your synced data from its server, and your other Macs join again. What's on each Mac stays."
    public static let newKey = "Also make a new key"
    public static let whenToMakeOne = "Make a new key if you lost a Mac or someone may have seen your recovery code."
    public static let noKeyHere = "This Mac doesn't have your key, so resetting makes a new one."
    public static let newKeyCost = "Your other Macs and your iPhone are let in again, with Allow or your new recovery code. You'll make a new recovery code, and older version history can't be opened."
    public static let confirm = "Reset account"
  }

  /// Reset account's dialog (one Reset account, in Settings, the command bar and the recovery code
  /// page). A plain reset keeps a sealed account's key; "Also make a new key" makes one (`LiveSyncService.resettingAccount`).
  /// `reset` gets whether to make a new key; `changed` shows the dialog again with the switch's new value.
  public static func resetAccount(_ key: ResetKey, reset: @escaping @MainActor (_ newKey: Bool) -> Void,
                                  changed: @escaping @MainActor (_ newKey: Bool) -> Void,
                                  cancel: @escaping @MainActor () -> Void) -> SensitiveOperation {
    let newKey: Bool
    let option: SensitiveOperation.Option?
    // Design exception K5: the switch sits under the message, not in Reset account's ⌄ list. It
    // changes what the reset costs, and the line under it says so as it's flipped (and why it's on and locked on a Mac
    // without the key), which a ⌄ item can't show before the click.
    switch key {
    case .readable:
      newKey = false
      option = nil
    case .here(let on):
      newKey = on
      option = .init(title: ResetCopy.newKey, isOn: on, lines: [on ? ResetCopy.newKeyCost : ResetCopy.whenToMakeOne], id: "reset.newKey",
                     changed: changed)
    case .notHere:
      newKey = true
      option = .init(title: ResetCopy.newKey, isOn: true, locked: true, lines: [ResetCopy.noKeyHere, ResetCopy.newKeyCost], id: "reset.newKey",
                     changed: { _ in })
    }
    return SensitiveOperation(
      title: ResetCopy.title,
      message: ResetCopy.message,
      icon: .symbol("arrow.counterclockwise.circle"),
      buttons: [
        ModalButton(title: ResetCopy.confirm, style: .mildDanger, shortcutEnabled: false) { reset(newKey) },
        ModalButton(title: "Cancel", style: .cancelAction) { cancel() },
      ],
      option: option)
  }

  /// Settings › General › Look's Reset buttons and Reset icons, worded as Settings › Shortcuts' reset ("This will reset N
  /// shortcuts…"). `icons`: the number of commands with an icon of their own, for Reset icons; nil, Reset buttons. The
  /// reset itself has Undo on its toast.
  public static func resetButtons(icons: Int?, reset: @escaping @MainActor () -> Void,
                                  cancel: @escaping @MainActor () -> Void) -> SensitiveOperation {
    let noun = icons == 1 ? "icon" : "icons"
    return SensitiveOperation(
      title: "Are you sure?",
      message: icons.map { "This will reset \($0) \(noun) to the default." }
        ?? "This will reset every button to the default: the bars, the sidebar and page rows. Your icons stay.",
      icon: .symbol("arrow.counterclockwise.circle"),
      buttons: [
        ModalButton(title: icons.map { "Reset \($0) \(noun)" } ?? "Reset buttons", style: .mainAction, shortcutEnabled: false) { reset() },
        ModalButton(title: "Cancel", style: .cancelAction) { cancel() },
      ])
  }

  /// Turning on end-to-end encryption (Settings › Account › Sync, or the sidebar's card): one way, and the account's
  /// Macs on an older Dew stop syncing until it updates (`olderMacs`, the line `EncryptionOffer.olderMacsLine` makes).
  public static func turnOnEncryption(olderMacs: String?, turnOn: @escaping @MainActor () -> Void,
                                      cancel: @escaping @MainActor () -> Void) -> SensitiveOperation {
    SensitiveOperation(
      title: EncryptionOffer.dialogTitle,
      message: [EncryptionOffer.dialogMessage, olderMacs].compactMap { $0 }.joined(separator: "\n\n"),
      icon: .symbol("lock.fill"),
      buttons: [
        ModalButton(title: EncryptionOffer.turnOn, style: .mainAction, shortcutEnabled: false) { turnOn() },
        ModalButton(title: "Cancel", style: .cancelAction) { cancel() },
      ])
  }

  /// "Delete account" confirmation (Settings › Account): what goes from Dew's servers, what stays on this Mac.
  /// `removeHere`: its switch, "Also remove its data from this Mac" (Remove from this Mac on the sign-in card, once Delete
  /// account has signed out); `delete` gets it. `changed` shows the dialog again with the new value.
  public static func deleteAccount(email: String, activeDownloads: Int, removeHere: Bool = false,
                                   delete: @escaping @MainActor (_ removeHere: Bool) -> Void,
                                   changed: @escaping @MainActor (_ removeHere: Bool) -> Void = { _ in },
                                   cancel: @escaping @MainActor () -> Void) -> SensitiveOperation {
    let gone = "**\(email)** and everything synced with it — workspaces, pages, history, settings and your reports — will be deleted from Dew's servers, and you'll be signed out on every Mac."
    // Design exception K5: as Reset account's "Also make a new key", the switch sits under the message: it changes what
    // the deletion takes from this Mac, and the line under it says so as it's flipped.
    return SensitiveOperation(
      title: "Delete your Dew account?",
      message: [gone,
                downloadsStop(activeDownloads),
                "⚠️ **This cannot be undone** ⚠️"]
        .compactMap { $0 }.joined(separator: "\n\n"),
      icon: .symbol("person.crop.circle.badge.xmark"),
      buttons: [
        ModalButton(title: "Delete account", style: .mildDanger, shortcutEnabled: false) { delete(removeHere) },
        ModalButton(title: "Cancel", style: .cancelAction) { cancel() },
      ],
      option: .init(title: DeleteAccountCopy.removeHere, isOn: removeHere,
                    lines: [removeHere ? DeleteAccountCopy.removesHere : DeleteAccountCopy.keepsHere], id: "account.delete.removeHere",
                    changed: changed))
  }

  public enum DeleteAccountCopy {
    public static let removeHere = "Also remove its data from this Mac"
    public static let removesHere = "Your workspaces, pages, history, website logins, cards and addresses, and the passwords saved only on this Mac are deleted too, once you're signed out."
    public static let keepsHere = "Your workspaces and pages on this Mac stay."
  }

  /// "Quitting Dew?"'s words beside its ⌘ Q keys (⌘Q's first press): the two ways to quit.
  public static let quittingKeysLabel = "Hold, or press again"

  /// "Quitting Dew?"'s text under its keys: that the downloads in progress stop (quitting cancels them, and they aren't
  /// resumed at the next launch). `dewAgentChats`: Dew Agent's chats with a run going (`BrowserLibrary.dewAgentRunningThreadCount`):
  /// they stop, and offer Continue at the next launch. With "Continue agents after restarts" on, `agents` says instead
  /// what becomes of every agent working (`agentsAfter`). Nil when quitting stops nothing.
  public static func quittingStops(activeDownloads: Int, dewAgentChats: Int = 0, agents: AgentsAtRestart? = nil) -> String? {
    let agentWords = agents.map { agentsAfter($0, restart: false) } ?? dewAgentStops(dewAgentChats)
    let stops = [downloadsStop(activeDownloads), agentWords].compactMap { $0 }
    return stops.isEmpty ? nil : stops.joined(separator: "\n\n")
  }

  /// What a restart (Update ready's Restart) or a quit does to the agents working now, as far as known before it:
  /// "2 agents can carry on after the restart. 1 will stay paused. 1 will stop." Empty buckets are left out; it never
  /// promises more than "can". Nil when no agent is working.
  public static func agentsAfter(_ agents: AgentsAtRestart, restart: Bool) -> String? {
    var parts: [String] = []
    func lead(_ count: Int) -> String { parts.isEmpty ? "\(count) \(count == 1 ? "agent" : "agents")" : "\(count)" }
    if agents.carryOn > 0 {
      parts.append("\(lead(agents.carryOn)) can carry on \(restart ? "after the restart" : "when you open Dew again").")
    }
    if agents.paused > 0 { parts.append("\(lead(agents.paused)) will stay paused.") }
    if agents.stop > 0 { parts.append("\(lead(agents.stop)) will stop.") }
    return parts.isEmpty ? nil : parts.joined(separator: " ")
  }

  /// What quitting or restarting does to Dew Agent's runs going; nil when none is.
  public static func dewAgentStops(_ chats: Int) -> String? {
    switch chats {
    case ...0: nil
    case 1: "Dew Agent is working in a chat. It will stop, and you can continue it after."
    default: "Dew Agent is working in \(chats) chats. They will stop, and you can continue them after."
    }
  }

  /// What switching to another account's data (or to none) does to the downloads in progress; nil when none run.
  public static func downloadsStop(_ count: Int) -> String? {
    switch count {
    case ...0: nil
    case 1: "The download in progress will stop."
    default: "The \(count) downloads in progress will stop."
    }
  }

  /// Delete-workspace confirmation (archived workspaces).
  public static func deleteWorkspace(_ selection: DeleteWorkspaceSelection, context: any CommandContext) -> (text: String, mainTitle: String) {
    switch selection {
    case .single(let id):
      let workspace = (context.archivedWorkspaces + context.workspaces).first { $0.id == id }
      let name = workspace.map { IconText.titleWithIcon($0) } ?? "this workspace"
      return ("You're about to permanently delete **\(name)**.\n\n⚠️ **This cannot be undone** ⚠️", "Delete")
    case .multiple(let count):
      let workspaces = "workspace".pluralize(count: count)
      return ("You're about to permanently delete **\(count)** \(workspaces).\n\n⚠️ **This cannot be undone** ⚠️", "Delete \(count) \(workspaces)")
    }
  }
}

public extension CommandEnvironment {
  /// Relaunch the app ("Restart now").
  func relaunchApp() {
    Self.reopenAfterThisProcessExits()
    (terminate ?? { [context] in context.terminateApp() })()
  }

  /// Opens the app again once this process has exited: a helper waits (up to 30 s) for it to go, so the new one can take
  /// the profile, and passes the launch arguments along (a profile opened with `--user-data-dir` / `--use-mock-keychain`
  /// reopens as itself). Also for a reopen asked while quitting (`AppDelegate.applicationShouldHandleReopen`).
  static func reopenAfterThisProcessExits() {
    let path = Bundle.main.bundleURL.path
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/sh")
    let script = "for i in $(seq 150); do kill -0 \"$1\" 2>/dev/null || break; sleep 0.2; done; shift; open -n \"$0\" --args \"$@\""
    task.arguments = ["-c", script, path, String(ProcessInfo.processInfo.processIdentifier)] + ProcessInfo.processInfo.arguments.dropFirst()
    try? task.run()
  }
}

/// First-responder helpers for the Edit-menu style global commands.
@MainActor
enum NSAppKeyWindowResponder {
  static var current: NSResponder? { NSApp.keyWindow?.firstResponder }

  static func orderFrontCharacterPalette(_ responder: NSResponder) {
    NSApp.orderFrontCharacterPalette(responder)
  }

  /// ⇧⌘V / ⌥⇧⌘V: Chromium's content view implements `pasteAndMatchStyle:`; native text views `pasteAsPlainText:`.
  static func pasteAndMatchStyle() {
    if !NSApp.sendAction(Selector(("pasteAndMatchStyle:")), to: nil, from: nil) {
      NSApp.sendAction(#selector(NSTextView.pasteAsPlainText(_:)), to: nil, from: nil)
    }
  }
}

public extension SensitiveOperation {
  /// Every button dismisses after acting, empty titles become "Yes, continue", and a "Cancel"
  /// button is appended when there is none. Title defaults to "Are you sure?", icon to `key.fill`.
  func presentedButtons(dismiss: @escaping @MainActor () -> Void) -> [ModalButton] {
    var result = buttons.map { button -> ModalButton in
      var copy = button.injecting(dismiss)
      if copy.title.isEmpty { copy.title = "Yes, continue" }
      return copy
    }
    if !result.contains(where: { $0.style == .cancelAction }) {
      result.append(ModalButton(title: "Cancel", style: .cancelAction, action: dismiss))
    }
    return result
  }

  var presentedTitle: String { title ?? "Are you sure?" }
  var presentedIcon: IconSpec { icon ?? .symbol("key.fill") }
}
