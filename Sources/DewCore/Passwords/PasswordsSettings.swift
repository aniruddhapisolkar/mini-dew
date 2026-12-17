import Foundation

/// The password manager's own settings file (`passwords.json` in the account's data): whether passwords were imported,
/// and the logins the person keeps from Dew Agent (Settings › Passwords, "Let Dew Agent use this login").
public struct PasswordsSettings: Codable, Equatable, Sendable {
  /// Until true, suggestions offer "From Safari, Chrome…".
  public var importedPasswords = false
  /// Logins Dew Agent may never use, by `SavedCredential.id`: not listed to it, never filled for it. Every other login is
  /// "Ask": Dew Agent may sign in with it once the person allows it in the chat.
  public var dewAgentNever: Set<String> = []
  /// Logins Dew Agent may always use on their own site ("Always allow on github.com"), with no card:
  /// given on the card with Touch ID, or here. Only on the person's own pages.
  public var dewAgentAlways: Set<String> = []
  /// Logins kept in Dew Keychain for Dew Agent while another password manager is the default (the person signed in with
  /// one after Dew Agent handed the sign-in over, and said Keep): with that manager, Dew Agent uses these and no other.
  public var dewAgentKept: Set<String> = []

  public init(importedPasswords: Bool = false, dewAgentNever: Set<String> = [], dewAgentAlways: Set<String> = [], dewAgentKept: Set<String> = []) {
    self.importedPasswords = importedPasswords
    self.dewAgentNever = dewAgentNever
    self.dewAgentAlways = dewAgentAlways
    self.dewAgentKept = dewAgentKept
  }

  enum CodingKeys: String, CodingKey, CaseIterable { case importedPasswords, dewAgentNever, dewAgentAlways, dewAgentKept }

  /// A file from before a key existed reads with that key's default (a missing key isn't a broken file).
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    importedPasswords = try container.decodeIfPresent(Bool.self, forKey: .importedPasswords) ?? false
    dewAgentNever = try container.decodeIfPresent(Set<String>.self, forKey: .dewAgentNever) ?? []
    dewAgentAlways = try container.decodeIfPresent(Set<String>.self, forKey: .dewAgentAlways) ?? []
    dewAgentKept = try container.decodeIfPresent(Set<String>.self, forKey: .dewAgentKept) ?? []
  }

  public func dewAgentMayUse(_ credential: SavedCredential) -> Bool { !dewAgentNever.contains(credential.id) }

  /// Settings › Passwords on a login: Ask (the card each sign-in), Always (no card on the person's own pages), Never.
  public func dewAgentAccess(_ credential: SavedCredential) -> DewAgentLoginAccess {
    dewAgentNever.contains(credential.id) ? .never : dewAgentAlways.contains(credential.id) ? .always : .ask
  }

  public mutating func setDewAgentAccess(_ credential: SavedCredential, _ access: DewAgentLoginAccess) {
    dewAgentNever.remove(credential.id)
    dewAgentAlways.remove(credential.id)
    switch access {
    case .ask: break
    case .always: dewAgentAlways.insert(credential.id)
    case .never: dewAgentNever.insert(credential.id)
    }
  }

  /// A login edited to another website or username keeps its answer; a deleted one (`new` nil) takes it with it.
  public mutating func loginChanged(from original: SavedCredential, to new: SavedCredential?) {
    guard original.id != new?.id else { return }
    let access = dewAgentAccess(original)
    setDewAgentAccess(original, .ask)
    if let new, access != .ask { setDewAgentAccess(new, access) }
    if dewAgentKept.remove(original.id) != nil, let new { dewAgentKept.insert(new.id) }
  }

  public static func load(_ url: URL) -> PasswordsSettings {
    (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(PasswordsSettings.self, from: $0) } ?? PasswordsSettings()
  }

  /// Keeps what the file holds that this build can't read (a newer Dew's settings, `KeptJSONFile`).
  public func save(to url: URL) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try? KeptJSONFile.save(self, to: url, knownKeys: Set(CodingKeys.allCases.map(\.rawValue)), encoder: encoder)
  }
}

/// What Dew Agent may do with a login (Settings › Passwords, on the login).
public enum DewAgentLoginAccess: String, Sendable, Equatable, CaseIterable {
  /// A card for each sign-in (the default).
  case ask
  /// No card on the person's own pages.
  case always
  /// Kept from Dew Agent entirely.
  case never
}

/// Settings › Passwords › a login › "Used by Dew Agent": Dew Agent's latest sign-ins with each login,
/// when, where on the site, and who said yes. In the account's data (`dew-agent-sign-ins.json`), the latest `kept` a login.
public struct DewAgentSignInLog: Codable, Equatable, Sendable {
  public struct Use: Codable, Equatable, Sendable {
    /// Who said yes: the person on the card, a standing "Always", or auto mode on the person's words.
    public enum How: String, Codable, Sendable { case card, always, auto }
    public var date: Date
    public var site: String
    /// Where on the site, from the page's address (`shownPath`: "/login"; "" for the front page).
    public var path: String
    public var how: How

    public init(date: Date, site: String, path: String, how: How) { self.date = date; self.site = site; self.path = path; self.how = how }

    /// A page address's path as the line shows it: no query or fragment, at most `pathLimit` characters (its start and
    /// end around "…"), "" for the front page. From the address, not the page's words, so the page can't word it.
    public static func shownPath(_ url: URL?) -> String {
      guard let url, let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath, path != "/", !path.isEmpty else { return "" }
      guard path.count > pathLimit, pathLimit > 2 else { return path }
      let tail = (pathLimit - 1) / 2
      return path.prefix(pathLimit - 1 - tail) + "…" + path.suffix(tail)
    }

    static let pathLimit = 48

    /// Its line under "Used by Dew Agent" in Settings › Passwords: "Today 10:02 · github.com/login · you allowed it".
    public var shownLine: String {
      let today = Calendar.current.isDateInToday(date)
      let when = date.formatted(today ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day().hour().minute())
      let who: String
      switch how {
      case .card: who = "you allowed it"
      case .always: who = "always allowed"
      case .auto: who = "auto mode, from your request"
      }
      return [today ? "Today \(when)" : when, path.isEmpty ? site : site + path, who].joined(separator: " · ")
    }
  }

  public var uses: [String: [Use]] = [:]
  public static let kept = 10

  public init() {}

  /// The login's uses, newest first.
  public func uses(of credential: SavedCredential) -> [Use] { uses[credential.id] ?? [] }

  public mutating func record(_ use: Use, for credential: SavedCredential) {
    uses[credential.id] = Array(([use] + (uses[credential.id] ?? [])).prefix(Self.kept))
  }

  /// A login edited to another website or username keeps its list; a deleted one takes it with it.
  public mutating func loginChanged(from original: SavedCredential, to new: SavedCredential?) {
    guard original.id != new?.id else { return }
    let moved = uses.removeValue(forKey: original.id)
    if let new, let moved { uses[new.id] = moved }
  }

  /// The uses this build can read: one it can't (a newer Dew's `How`) is skipped, never the whole log, and stays in the
  /// file (`save`).
  public static func load(_ url: URL) -> DewAgentSignInLog {
    var log = DewAgentSignInLog()
    guard let data = try? Data(contentsOf: url), let uses = JSONValue.decode(data)?["uses"]?.object else { return log }
    for (id, entries) in uses {
      let read = (entries.array ?? []).compactMap { KeptJSONFile.decodeEntry(Use.self, $0, decoder: fileDecoder) }
      if !read.isEmpty { log.uses[id] = read }
    }
    return log
  }

  /// Keeps what the file holds that this build can't read (`KeptJSONFile`): its other keys, and the uses it skipped,
  /// after this build's for that login. A login this build read none of keeps its whole list: this build couldn't have
  /// changed it.
  public func save(to url: URL) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    guard var object = (try? encoder.encode(self)).flatMap(JSONValue.decode)?.object else { return }
    let disk = FileManager.default.fileExists(atPath: url.path) ? (try? Data(contentsOf: url)) : nil
    if let disk {
      guard let stored = JSONValue.decode(disk)?.object else {
        KeptJSONFile.setAside(url)
        try? KeptJSONFile.encoded(.object(object), like: encoder).write(to: url, options: .atomic)
        return
      }
      for (key, value) in stored where key != "uses" { object[key] = value }
      var uses = object["uses"]?.object ?? [:]
      for (id, entries) in stored["uses"]?.object ?? [:] {
        let all = entries.array ?? []
        let unread = all.filter { KeptJSONFile.decodeEntry(Use.self, $0, decoder: Self.fileDecoder) == nil }
        guard !unread.isEmpty else { continue }
        if let mine = uses[id]?.array {
          uses[id] = .array(mine + unread)
        } else if unread.count == all.count {
          uses[id] = .array(unread)
        }
      }
      object["uses"] = .object(uses)
    }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? KeptJSONFile.encoded(.object(object), like: encoder).write(to: url, options: .atomic)
  }

  private static var fileDecoder: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }
}
