import AppKit
import DewCore
import os

/// Brings SigmaOS's saved passwords into Dew: Touch ID, then the helper (`SigmaOSPasswordImporter`), then Dew's store
/// (`PasswordStore.importLogins(keepingSaved: true)`), then a summary. Two ways in: the passwords import sheet's SigmaOS
/// source, on demand every time, its summary a modal like the CSV import's; and the browser import's passwords step
/// (`bringOverForImport`), whose page says the result.
@MainActor
enum SigmaOSPasswordImportFlow {
  /// The Touch ID / device-password reason shown before passwords come over: macOS reads ""Dew" is trying to <this>."
  /// An imperative verb phrase with no redundant "into Dew", matching the app's other password prompts ("export your
  /// saved passwords", "copy your credentials…"). Shared with the harness scenario that captures the prompt.
  static let passwordAuthReason = "bring over your SigmaOS passwords"

  /// The import sheet's SigmaOS source: always runs, and shows its result in the sheet's modal layer.
  static func bringOverFromImportSheet(app: AppState, env: CommandEnvironment) async {
    await run(app: app, env: env)
  }

  /// Opens the password import sheet, having first refreshed the SigmaOS login count so the sheet shows the SigmaOS
  /// source only when there are some. The one place the command and Settings open the sheet, so the count is always
  /// fresh when it renders.
  static func presentImportSheet(env: CommandEnvironment) async {
    await refreshPasswordCount(env.backend)
    env.modals.present(.importView(.passwords), keyboardShortcut: false)
  }

  /// Counts this Mac's SigmaOS logins (off the main actor, no Touch ID — metadata only) and caches it on the backend,
  /// for the import sheet to gate on. Production only: a dev copy or test run
  /// (`isDevOrTestLaunch`) keeps whatever count its scenario set, and never reads the real keychain. Capped at a few
  /// seconds so a stuck helper can't hold the sheet from opening — a timeout leaves the count unknown.
  static func refreshPasswordCount(_ backend: DewBackend?) async {
    guard let backend, backend.offersSigmaOSData,
          (NSApp.delegate as? AppDelegate)?.options.isDevOrTestLaunch == false else { return }
    backend.sigmaOSPasswordCount = await SigmaOSPasswordImport.countWithinCap { await SigmaOSPasswordImporter.count() }
  }

  /// What bringing them over as part of an import came to (`ImportSystem.importSigmaOS`, setup's and the import sheet's
  /// SigmaOS source): the page says it, not a toast or modal of its own.
  enum ImportOutcome: Equatable {
    /// Now in Dew's passwords: the ones saved, and the ones already there (kept as they were).
    case brought(Int)
    /// Touch ID was canceled: nothing was read.
    case declined
    /// The helper couldn't read them.
    case failed
  }

  /// The import's passwords step: one Touch ID sheet, then the helper, then Dew's passwords (`keepingSaved`). Never in a
  /// dev copy or test run (`isDevOrTestLaunch`): they don't read this Mac's real SigmaOS keychain.
  static func bringOverForImport(app: AppState) async -> ImportOutcome {
    guard let passwords = app.passwords, (NSApp.delegate as? AppDelegate)?.options.isDevOrTestLaunch == false else { return .failed }
    guard await passwords.authenticate(reason: passwordAuthReason) else { return .declined }
    let outcome = await SigmaOSPasswordImporter.bringOver()
    guard !outcome.failed else { return .failed }
    var result = PasswordImportResult()
    if !outcome.rows.isEmpty { result = await passwords.importLogins(outcome.rows, keepingSaved: true) }
    if result.failed > 0 { importLog.error("SigmaOS import: \(result.failed, privacy: .public) passwords not saved") }
    // None of them saved: the row says they weren't brought over (Try again), not a count of 0. Some saved: the count
    // says how many came, as every browser's import does.
    guard result.saved + result.kept > 0 || result.failed == 0 else { return .failed }
    return .brought(result.saved + result.kept)
  }

  private static func run(app: AppState, env: CommandEnvironment) async {
    guard let passwords = app.passwords else { return }
    // Dev copies and automated runs must never read the Mac's real SigmaOS keychain (`LaunchOptions.offersSigmaOSData`,
    // i.e. `!isDevOrTestLaunch`), so even an E2E, engine or mock-backend run of a production-signed build won't read it.
    guard (NSApp.delegate as? AppDelegate)?.options.isDevOrTestLaunch == false else { return }
    // Count fresh here, never a cached value: an earlier sheet may have saved 0 while iCloud Keychain was still
    // syncing on a new Mac, and a later import in the same session must not silently
    // skip passwords off that stale 0. Still off the main actor, still no Touch ID, still bounded (`countWithinCap`) so a
    // stuck helper can't hold the Touch ID prompt from appearing. nil means unknown — treat it like none, never prompt
    // on a guess.
    let count = await SigmaOSPasswordImport.countWithinCap { await SigmaOSPasswordImporter.count() }
    guard let count, count > 0 else {
      // None, or unknown: no Touch ID. The import sheet's own tap only appears when there were some, but should the
      // count have fallen to 0 since it opened, answer with the calm "nothing here" summary rather than a silent no-op.
      present(SigmaOSPasswordImport.summary(found: 0, saved: 0, kept: 0, failed: 0), app: app, env: env)
      return
    }
    // One Touch ID sheet before the helper runs, the same gate Dew uses to reveal or export a password. Canceling backs
    // out: nothing is read.
    guard await passwords.authenticate(reason: passwordAuthReason) else { return }

    app.toasts.post(Toast(id: progressToastID, title: "Bringing over your SigmaOS passwords…", text: "", icon: "key.fill",
                          iconColorRole: .accent, sticky: true))
    let outcome = await SigmaOSPasswordImporter.bringOver()
    app.toasts.dismiss(id: progressToastID)

    if outcome.failed {
      // One plain line, no "helper" jargon; the one step that fixes it (design rule K27) is the summary's "Try again"
      // button, not a recital of the internal reason (`Outcome.failed` still distinguishes a failure from "ran and
      // found none").
      present(SigmaOSPasswordImport.readFailure, app: app, env: env)
      return
    }

    var result = PasswordImportResult()
    if !outcome.rows.isEmpty { result = await passwords.importLogins(outcome.rows, keepingSaved: true) }
    present(SigmaOSPasswordImport.summary(found: outcome.rows.count, saved: result.saved, kept: result.kept, failed: result.failed,
                                          reason: result.firstFailure), app: app, env: env)
  }

  private static func present(_ summary: SigmaOSPasswordImport.Summary, app: AppState, env: CommandEnvironment) {
    let icon = switch summary.kind {
    case .success: "checkmark.circle.fill"
    case .neutral: "key"
    case .failure: "exclamationmark.triangle.fill"
    }
    // A failure carries the one step that fixes it (design rule K27): "Try again" re-runs the whole action.
    let buttons: [ModalButton] = summary.kind == .failure
      ? [ModalButton(title: "Try again", style: .mainAction) { Task { @MainActor in await run(app: app, env: env) } },
         ModalButton(title: "Done", style: .cancelAction) {}]
      : [ModalButton(title: "Done", style: .mainAction) {}]
    env.modals.present(.sensitiveOperation(SensitiveOperation(
      title: summary.title, message: summary.text, icon: .symbol(icon), buttons: buttons)))
  }

  // MARK: Progress

  private static let progressToastID = "sigmaos.passwords"
}
