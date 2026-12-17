import Foundation

public enum DewSignInMethod: String, Codable, Sendable {
  case email, apple, google
  /// "last signed in with Email / Apple / Google".
  public var displayName: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// The Dew account (`user` in sign-in answers and `GET /v1/me`).
public struct DewUser: Decodable, Sendable, Equatable {
  public var id: String
  public var email: String
  public var name: String
  public var pictureURL: URL?
  public var createdAt: Date?
  public var providers: [DewSignInMethod]
  /// The account's other yes/no facts the server states, by their key in `user` (`AccountMarks`).
  public var accountMarks: [String: Bool]
  /// Dew's setup was finished on some Mac. Nil: a server from before the flag.
  public var setupFinished: Bool?
  /// The account's live sync has a workspace: a library a new Mac gets by syncing. Nil: a server from before.
  public var hasSyncedLibrary: Bool?
  /// The server's test-cohort flags for this account (`DewFlag`). Nil: an answer without them (a server from before: none).
  public var flags: [String]?
  /// The update feed the server moves this account's Macs to ("nightly" or "stable"; `NightlyUpdates.applyServerChannel`).
  /// Nil: none, or a server from before.
  public var updateChannel: String?

  enum CodingKeys: String, CodingKey, CaseIterable {
    case id, email, name, pictureUrl, createdAt, providers, setupFinished, hasSyncedLibrary, flags, updateChannel
  }

  public init(id: String, email: String, name: String = "", pictureURL: URL? = nil, createdAt: Date? = nil, providers: [DewSignInMethod] = [],
              accountMarks: [String: Bool] = [:], setupFinished: Bool? = nil, hasSyncedLibrary: Bool? = nil,
              flags: [String]? = nil) {
    self.flags = flags
    self.setupFinished = setupFinished
    self.hasSyncedLibrary = hasSyncedLibrary
    self.id = id
    self.email = email
    self.name = name
    self.pictureURL = pictureURL
    self.createdAt = createdAt
    self.providers = providers
    self.accountMarks = accountMarks
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    email = (try? c.decode(String.self, forKey: .email)) ?? ""
    name = (try? c.decode(String.self, forKey: .name)) ?? ""
    pictureURL = (try? c.decodeIfPresent(String.self, forKey: .pictureUrl)).flatMap { $0.flatMap { $0.isEmpty ? nil : URL(string: $0) } }
    createdAt = (try? c.decodeIfPresent(Double.self, forKey: .createdAt)).flatMap { $0.map { Date(timeIntervalSince1970: $0 / 1000) } }
    providers = ((try? c.decodeIfPresent([String].self, forKey: .providers)) ?? nil)?.compactMap(DewSignInMethod.init(rawValue:)) ?? []
    accountMarks = AccountMarks.decode(decoder, besides: CodingKeys.self)
    setupFinished = (try? c.decodeIfPresent(Bool.self, forKey: .setupFinished)) ?? nil
    hasSyncedLibrary = (try? c.decodeIfPresent(Bool.self, forKey: .hasSyncedLibrary)) ?? nil
    flags = (try? c.decodeIfPresent([String].self, forKey: .flags)) ?? nil
    updateChannel = (try? c.decodeIfPresent(String.self, forKey: .updateChannel)) ?? nil
  }
}

/// The account's yes/no facts the server states that this build keeps no field of its own for: every other top-level
/// `true` or `false` in `user`, by its key, kept with the profile as they came (`DewUser.accountMarks`,
/// `DewAccount.Profile.accountMarks`). Dew's own build reads the ones it knows (Private/).
public enum AccountMarks {
  struct Key: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }

  /// The top-level booleans of the object `decoder` reads, but the keys `known` names.
  static func decode<K: CodingKey & CaseIterable>(_ decoder: any Decoder, besides known: K.Type) -> [String: Bool] {
    guard let c = try? decoder.container(keyedBy: Key.self) else { return [:] }
    let names = Set(K.allCases.map(\.stringValue))
    var out: [String: Bool] = [:]
    for key in c.allKeys where !names.contains(key.stringValue) {
      if let value = try? c.decode(Bool.self, forKey: key) { out[key.stringValue] = value }
    }
    return out
  }

  /// Writes `marks` as top-level keys of the object `encoder` writes, so they read back as they came.
  static func encode(_ marks: [String: Bool], to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: Key.self)
    for (key, value) in marks { try c.encode(value, forKey: Key(stringValue: key)) }
  }
}

/// `GET /v1/me`: the account and today's Dew Agent use. Anything else it carries (an old server's `sync`) is left unread.
public struct DewCheckIn: Decodable, Sendable, Equatable {
  public var user: DewUser
  public var ai: DewAgentUsage?
  /// The account's plan and credits, only when billing is on for it. Nil (absent, or a shape this
  /// version can't read): the app shows nothing of billing.
  public var billing: DewBilling?

  enum CodingKeys: String, CodingKey { case user, ai, billing }

  public init(user: DewUser, ai: DewAgentUsage? = nil, billing: DewBilling? = nil) {
    self.user = user
    self.ai = ai
    self.billing = billing
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    user = try c.decode(DewUser.self, forKey: .user)
    ai = try? c.decodeIfPresent(DewAgentUsage.self, forKey: .ai)
    billing = (try? c.decodeIfPresent(DewBilling.self, forKey: .billing)) ?? nil
  }
}

/// `properties` of a session dump: what the dump says about itself, and what the sync
/// decisions read from the account's head.
public struct DewDumpProperties: Codable, Sendable, Equatable {
  public var appBuild: String
  /// Seconds since 1970 (fractional). A downloaded dump is loaded only if its `properties.time` equals this exactly.
  public var time: Double
  public var deviceName: String?
  public var options: Options?

  public struct Options: Codable, Sendable, Equatable {
    public var includeCookies: Bool
    public var includePrivate: Bool
    public init(includeCookies: Bool, includePrivate: Bool) {
      self.includeCookies = includeCookies
      self.includePrivate = includePrivate
    }
  }

  public init(appBuild: String, time: Double, deviceName: String?, options: Options?) {
    self.appBuild = appBuild
    self.time = time
    self.deviceName = deviceName
    self.options = options
  }

  public var date: Date { Date(timeIntervalSince1970: time) }
}

/// Today's Dew Agent use (`ai` in `GET /v1/me`): `used` is the share of the day's budget spent, 0–1.
public struct DewAgentUsage: Codable, Sendable, Equatable {
  public var requests: Int
  public var used: Double
  /// How many pages Set Up with Dew can still place today; nil from a server that doesn't say.
  public var setupPages: Int?
  /// How many it could place with a whole day's budget: past this a library is too big for any day.
  public var setupPagesDay: Int?
  /// The account's first Set Up is free (billing on): pinned to that Set Up's chat (`chat`, its
  /// cache key: the chat's id), with what's left of it in pages. Nil: none, or it's used.
  public var freeSetup: FreeSetup?

  public struct FreeSetup: Codable, Sendable, Equatable {
    public var chat: String
    public var pages: Int

    public init(chat: String, pages: Int) {
      self.chat = chat
      self.pages = pages
    }
  }

  public init(requests: Int = 0, used: Double = 0, setupPages: Int? = nil, setupPagesDay: Int? = nil, freeSetup: FreeSetup? = nil) {
    self.requests = requests
    self.used = used
    self.setupPages = setupPages
    self.setupPagesDay = setupPagesDay
    self.freeSetup = freeSetup
  }

  /// What a Change… round in Set Up chat `chat` may use, in pages: what's left today, or in the free first Set Up's own
  /// chat, its free remainder when that's more. Nil when the server doesn't say.
  public func changePagesLeft(chat: UUID) -> Int? {
    guard let free = freeSetup, free.chat == chat.uuidString else { return setupPages }
    return max(setupPages ?? 0, free.pages)
  }
}
