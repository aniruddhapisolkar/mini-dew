import AppKit
import DewCore
import Observation

/// The recovery code page's state, words and steps,
/// which the page (`RecoveryCodePage`) only draws. With the account's
/// key here (confirmed by the server): ① make the code (only when asked, so a code is made with someone there to keep
/// it), ② type its third group, ③ done once the server has the wrap. On a Mac that waits for the key: the code typed, or
/// Start over.
@MainActor
@Observable
final class RecoveryCodePageModel {
  /// What the page shows below its header.
  enum Section: Equatable {
    /// Sync is off on this Mac (`syncOn` false), or the account isn't sealed yet.
    case off(syncOn: Bool)
    /// A Mac that waits for the key: type the code, or Reset account.
    case entry
    /// The key isn't confirmed by the server yet.
    case notReady
    /// ① (and ② once a code shows).
    case make
    /// ③, saving: checked, the wrap on its way.
    case saving
    /// ③, done: the server has the wrap.
    case done(Date)
  }

  @ObservationIgnored let app: AppState
  /// The code made on this page, shown until it's checked.
  var code: RecoveryCode?
  var check = ""
  var checkFailed = false
  var saving = false
  var entry = ""
  var entryError: String?
  var using = false

  init(app: AppState) { self.app = app }

  private var live: LiveSyncService? { app.liveSync }

  var section: Section {
    guard let live, live.isActive, live.accountKeyID != nil else { return .off(syncOn: live?.isActive == true) }
    if live.needsHistoryKey { return .entry }
    if code == nil, let made = live.recoveryMade { return .done(made) }
    // Checked, and its wrap on its way (`LiveSyncService.recoverySaving`, so it holds across reopening the page).
    if code == nil, live.recoverySaving { return .saving }
    if !live.canMakeRecoveryCode { return .notReady }
    return .make
  }

  /// This Mac's request to the account's other Macs (`LiveKeyRequests`), shown above the code's entry.
  var ask: LiveKeyRequests.Ask { live?.keyRequests.ask ?? .none }

  /// The digits both screens show, once a Mac answered.
  var joinDigits: String? { if case .waiting(let shown?) = ask { return SyncJoin.display(shown) } else { return nil } }
  var joinWaiting: Bool { if case .waiting = ask { return true } else { return false } }
  /// The digits' place shows while it waits (or before it asked).
  var showsJoinDigits: Bool { joinWaiting || ask == .none }
  var joinLine: String { KeyAskText.pageLine(ask) }

  func askAgain() {
    guard let live else { return }
    Task { await live.askAgainForKey() }
  }

  /// A code was made before (Make my code then says the old one stops working).
  var hadCode: Bool { live?.recoveryMade != nil }
  var canCheck: Bool { check.count >= 4 && !saving }
  var canUse: Bool { RecoveryCode(entry) != nil && !using }

  func makeCode() {
    let made = RecoveryCode.generate()
    code = made
    if AppDelegate.isAutomatedRun { RecoveryCodeActions.shownForTests = made }
    check = ""
    checkFailed = false
  }

  func keep() async {
    guard let code, !saving else { return }
    // Typed as the code reads: case doesn't matter, O and l are 0 and 1.
    guard let typed = RecoveryCode(String(repeating: "0", count: 8) + check + String(repeating: "0", count: 12)),
          typed.groups[2] == code.groups[2] else {
      checkFailed = true
      return
    }
    checkFailed = false
    // Checked: the E2E's copy goes now, before the save is awaited (the server may confirm it first).
    RecoveryCodeActions.shownForTests = nil
    saving = true
    defer { saving = false }
    guard let live, await live.keepRecoveryCode(code) else { return }
    self.code = nil
  }

  func use() async {
    guard let live, !using else { return }
    using = true
    defer { using = false }
    switch await live.useRecoveryCode(entry) {
    case .done: entry = ""; entryError = nil
    case .wrongCode: entryError = Self.wrongCode
    case .noCode: entryError = Self.noCode
    }
  }

  /// Reset account's dialog (one Reset account): on this Mac, which waits for the key, its "Also make a
  /// new key" is on and locked. A failure is a toast, as from Settings.
  func askReset() {
    app.askResetAccount(newKey: true)
  }

  func print() {
    guard let code else { return }
    RecoveryCodeActions.print(code, email: app.backend?.account.profile?.email)
  }

  func copy() {
    guard let code else { return }
    RecoveryCodeActions.copy(code)
  }

  // MARK: Words

  static let title = "Your recovery code"
  static let intro = "Your synced browser data is encrypted, so only your Macs can read it. If you lose every Mac, this code is the only way back in. Dew can't recover it for you."
  static let notReady = "Dew is still setting up encryption for your synced data. Once you're online it takes a moment; then you can make your code."
  static let notSealed = "Your synced data isn't encrypted yet."
  static let syncOff = "Sync is off on this Mac. Turn on Workspaces & Pages in Settings › Account to keep your browser data on your Macs."
  static let makeStep = "Make your code"
  static let checkStep = "Check you kept it"
  static let replaces = "A new code replaces the one you made before: that one stops working."
  static let make = "Make my code"
  static let printTitle = "Print"
  static let copyTitle = "Copy"
  static let keepIt = "Keep it somewhere safe, apart from your Macs: printed, or in a password manager."
  static let typeGroup = "Type its third group:"
  static let groupPlaceholder = "XXXX"
  static let doneTitle = "Done"
  static let notThatGroup = "That's not its third group. Look at the code above again."
  static let savingStep = "Saving…"
  static let savingLine = "Your code is saved once Dew's server has it. If you're offline, it goes as soon as you're back online."
  static let doneStep = "Done"
  static func saved(_ made: Date) -> String {
    "Saved \(made.formatted(date: .abbreviated, time: .omitted)). Make a new one any time; the old one stops working."
  }
  static let makeNew = "Make a new one"
  static let entryTitle = "No other Mac? Enter your recovery code"
  static let entryLine = "Type the code you made on another Mac to read your synced data here."
  static let entryPlaceholder = "XXXX-XXXX-XXXX-XXXX-XXXX-XXXX"
  static let useCode = "Use code"
  static let lostIt = "Lost it?"
  /// Under "Lost it?", shown only on a Mac waiting for the key, where Reset account always makes a new key (its dialog's
  /// switch is on and locked there, with the same words).
  static let resetLine = "Reset your account: Dew deletes your synced data from its server, and your other Macs join again. What's on each Mac stays. This Mac doesn't have your key, so resetting makes a new one."
  /// The button that asks (design rule W2: no "…" on a label; the dialog's own button says the same).
  static let resetTitle = AlertCatalog.ResetCopy.confirm
  static let wrongCode = "That code doesn't open this account's data. Check it and try again."
  static let noCode = "This account has no recovery code yet. Make one on a Mac that has your synced data."
}

/// What the recovery code page does that isn't drawing: Print and Copy, the copied code's clearing, and the code shown
/// for the E2E.
@MainActor
enum RecoveryCodeActions {
  /// The code the page shows, for the E2E to type its third group (`recovery-code`); set only in automated runs.
  static var shownForTests: RecoveryCode?

  /// Copied for this Mac only (not Universal Clipboard), marked concealed and transient so clipboard managers don't keep
  /// it (nspasteboard.org), and gone after a minute, or when Dew quits first, unless something else was copied since.
  static func copy(_ code: RecoveryCode) {
    let board = NSPasteboard.general
    // One item with all three types, written after the prepare (`declareTypes` would clear it, options included).
    board.prepareForNewContents(with: .currentHostOnly)
    let item = NSPasteboardItem()
    item.setString(code.display, forType: .string)
    item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    board.writeObjects([item])
    RecoveryClipboard.clearLater(board)
  }

  /// One sheet: the code, the account, the date, and how to use it.
  static func print(_ code: RecoveryCode, email: String?) {
    let text = """
      Dew recovery code

      \(code.display)

      Account: \(email ?? "the Dew account signed in")
      Made: \(Date().formatted(date: .long, time: .omitted))

      If you lose every Mac, open Dew on a new Mac, sign in, and type this code on the Recovery code page to read your
      synced data again. Keep it somewhere safe, apart from your Macs. Dew can't recover it for you.
      """
    let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 468, height: 400))
    view.string = text
    DewType.track(view, 13, design: .monospaced)
    NSPrintOperation(view: view).run()
  }
}

/// Clears the copied recovery code after a minute, or at quit if that comes first, unless something else was copied
/// since (the pasteboard's change count moved on).
@MainActor
enum RecoveryClipboard {
  static let after: TimeInterval = 60
  private static var copied: Int?
  private static var observer: NSObjectProtocol?

  static func clearLater(_ board: NSPasteboard) {
    let count = board.changeCount
    copied = count
    if observer == nil {
      observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { clearIfStill(.general) }
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + after) {
      MainActor.assumeIsolated { if copied == count { clearIfStill(.general) } }
    }
  }

  static func clearIfStill(_ board: NSPasteboard) {
    guard let count = copied else { return }
    copied = nil
    if board.changeCount == count { board.clearContents() }
  }
}
