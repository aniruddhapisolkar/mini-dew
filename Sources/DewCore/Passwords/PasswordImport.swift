import Foundation

/// What an import of logins saved, and why the first one that didn't save failed.
public struct PasswordImportResult: Equatable, Sendable {
  /// Logins added or (a file's) replaced.
  public var saved = 0
  /// Logins already saved here, left as they are (a browser's import).
  public var kept = 0
  public var failed = 0
  public var firstFailure: String?
  /// One-time codes saved beside the logins.
  public var codes = 0

  public init(saved: Int = 0, kept: Int = 0, failed: Int = 0, firstFailure: String? = nil, codes: Int = 0) {
    self.saved = saved
    self.kept = kept
    self.failed = failed
    self.firstFailure = firstFailure
    self.codes = codes
  }
}

public extension PasswordStore {
  /// Saves imported logins; a login saved before keeps its label (imports carry none). A row's one-time code is saved
  /// beside its login; a row without one leaves a code the login already has.
  ///
  /// `keepingSaved`: another browser's logins: one already saved here (same site and username) stays
  /// as it is, so importing again never puts back a password changed in Dew since, nor rewrites every item (with iCloud
  /// Keychain on, each rewrite syncs). Within one import the first copy of a login wins (two profiles with the same
  /// one). Only what was added counts. Otherwise (a file the person chose) every row is saved, replacing what's there.
  func importLogins(_ rows: [PasswordCSV.Row], keepingSaved: Bool) -> PasswordImportResult {
    let saved = (try? credentials()) ?? []
    let labels = Dictionary(saved.map { ($0.id, $0.label) }) { first, _ in first }
    var present = Set(saved.map(\.id))
    var result = PasswordImportResult()
    for row in rows {
      let id = SavedCredential(host: SiteMatching.normalizedHost(row.host) ?? row.host, username: row.username).id
      if keepingSaved, present.contains(id) {
        result.kept += 1
        continue
      }
      do {
        try upsert(host: row.host, username: row.username, password: row.password, label: labels[id] ?? "")
        result.saved += 1
        present.insert(id)
        // The login is in either way; a code the Keychain refuses is only not counted.
        if let code = row.oneTimeCode, let host = SiteMatching.normalizedHost(row.host),
           (try? saveOneTimeCode(code, host: host, username: row.username)) != nil {
          result.codes += 1
        }
      } catch {
        result.failed += 1
        if result.firstFailure == nil { result.firstFailure = String(describing: error) }
      }
    }
    return result
  }
}
