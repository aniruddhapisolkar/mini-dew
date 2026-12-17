import Foundation

/// Bringing SigmaOS's saved passwords into Dew.
///
/// SigmaOS kept each saved login in its own keychain access group (`com.sigmaos.shared`), which only code signed by
/// SigmaOS may read. Dew can't reach it, and neither can the Passwords app, so SigmaOS's logins never appear in any CSV
/// export (`PasswordCSV`). SigmaOS lets Dew ship its helper for this: a tiny app signed by SigmaOS, shipped inside Dew
/// at `Contents/Library/PasswordsExport.app`, reads that group and hands the logins to Dew over a private socket,
/// after checking Dew's own code signature so no one else receives them (`SigmaOSPasswordImporter`, in the app).
///
/// This type holds the parts of that flow that touch neither AppKit nor the socket, so they can be unit-tested: where
/// the helper lives, how Dew pins the helper's signature before launching it, turning the helper's reply into import
/// rows, and the summary wording.
public enum SigmaOSPasswordImport {
  /// The helper's bundle id and where it sits inside Dew (`Bundle.main.bundleURL` + this).
  public static let helperBundleID = "com.sigmaos.passwords-export"
  public static let helperRelativePath = "Contents/Library/PasswordsExport.app"

  /// Dew pins the helper to SigmaOS's bundle id and Developer ID before launching it (and again on the live socket
  /// peer), so a binary swapped in at that path can't stand in for it. The two Developer ID markers (intermediate +
  /// leaf) require a Developer ID cert, not just the developer's team id — a SigmaOS Apple Development or Distribution
  /// cert would satisfy `subject.OU` alone. The build and release also verify the signed helper against its
  /// source; this is the runtime belt-and-braces.
  public static let helperRequirement =
    "identifier \"\(helperBundleID)\" and anchor apple generic "
    + "and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
    + "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists "
    + "and certificate leaf[subject.OU] = \"R4ZAXU7N3C\""

  /// One login as the helper sends it. The password is a secret, held only in memory on its way into `PasswordStore`.
  public struct HelperLogin: Decodable, Sendable {
    public let host: String
    public let username: String
    public let password: String
  }

  private struct Payload: Decodable { let logins: [HelperLogin] }
  private struct CountPayload: Decodable { let count: Int }

  /// The helper's count reply (`{"count": N}`) as a number. Used to decide whether to offer the SigmaOS import at all,
  /// without reading any password. Throws on a malformed reply; a negative count (never sent) is clamped to 0.
  public static func count(fromHelperPayload data: Data) throws -> Int {
    max(0, try JSONDecoder().decode(CountPayload.self, from: data).count)
  }

  /// The SigmaOS login count used to gate the import UI, bounded so a stuck helper can never hold the password import
  /// sheet (which serves every source) from opening. `fetch` — the helper
  /// count — runs in a task that is NOT awaited past `seconds` (`withDeadline`), so a count stuck in a blocking socket
  /// read can't hold the caller; past the deadline the answer is nil (unknown). The abandoned fetch tears itself down
  /// on its own: the helper read has its own short socket timeouts and its launcher kills the helper. A nil straight
  /// from `fetch` (the helper couldn't run, be trusted or reply) is unknown too, so both collapse to nil here.
  ///
  /// `seconds` is a backstop above the helper read's own ~5 s bound (~3 s to connect, then a 2 s receive timeout), so in
  /// normal use the real count wins and this cap fires only if the OS ignores the socket timeouts. `sleep` is injectable
  /// so tests drive the deadline with a controlled completion and no real wait.
  public static func countWithinCap(seconds: TimeInterval = 7,
                                    sleep: @escaping @Sendable (TimeInterval) async -> Void = Deadline.realSleep,
                                    fetch: @escaping @Sendable () async -> Int?) async -> Int? {
    await Deadline.run(seconds, sleep: sleep) { await fetch() } ?? nil
  }

  /// The helper's JSON reply (`{"logins": [...]}`) as import rows. A login with no host or no password is dropped (the
  /// same shape the CSV path keeps).
  public static func rows(fromHelperPayload data: Data) throws -> [PasswordCSV.Row] {
    let payload = try JSONDecoder().decode(Payload.self, from: data)
    return payload.logins.compactMap { login in
      let host = login.host.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !host.isEmpty, !login.password.isEmpty else { return nil }
      return PasswordCSV.Row(host: host, username: login.username, password: login.password)
    }
  }

  /// How a summary reads: success (something came over), neutral (nothing on this Mac — not a failure), or failure.
  public enum Kind: Equatable, Sendable { case success, neutral, failure }

  /// The summary toast after an import. Its icon follows `kind` (success / neutral / failure); its count is neutral
  /// text.
  public struct Summary: Equatable, Sendable {
    public var title: String
    public var text: String
    public var kind: Kind

    public init(title: String, text: String, kind: Kind) {
      self.title = title
      self.text = text
      self.kind = kind
    }
  }

  /// The read-failure summary: Dew's helper couldn't run, be trusted or reply, so nothing came over — distinct from the
  /// save-failure `summary(saved: 0, failed:)` returns. Shown by the flow (`SigmaOSPasswordImportFlow`) and mirrored in
  /// its scenarios, from one place so the title and line can't drift between them.
  public static let readFailure = Summary(title: "Couldn't bring over SigmaOS passwords",
                                          text: "Dew couldn't read them from this Mac just now.", kind: .failure)

  /// `found`: how many logins the helper read on this Mac, before de-duplicating against Dew; `saved`/`kept`/`failed`:
  /// the import result. `reason`: why the first save failed, for the all-failed case.
  public static func summary(found: Int, saved: Int, kept: Int, failed: Int, reason: String? = nil) -> Summary {
    // Titles stay on one line in the 350 pt toast (no truncation or ellipsis, design rule W1): at 13 pt semibold the
    // title column holds ~268 pt, so each reads "SigmaOS passwords" without the longer "bring over your … from
    // SigmaOS". Nothing on this Mac: SigmaOS logins sync through iCloud Keychain, so a Mac they never reached simply
    // has none. A calm note, never an error.
    if found == 0 {
      return Summary(title: "No SigmaOS passwords on this Mac",
                     text: "They may be on the Mac where you used SigmaOS.", kind: .neutral)
    }
    // Every one was already here.
    if saved == 0, failed == 0 {
      return Summary(title: "SigmaOS passwords are already in Dew", text: "", kind: .success)
    }
    // None saved and some failed: a real failure.
    if saved == 0 {
      return Summary(title: "Couldn't bring over SigmaOS passwords", text: reason ?? "Dew couldn't save them.", kind: .failure)
    }
    var lines: [String] = []
    if kept > 0 { lines.append("\(kept) " + (kept == 1 ? "was" : "were") + " already in Dew") }
    if failed > 0 { lines.append("\(failed) couldn't come over") }
    return Summary(title: "Brought over \(saved) SigmaOS password\(saved == 1 ? "" : "s")",
                   text: lines.joined(separator: " · "), kind: .success)
  }
}
