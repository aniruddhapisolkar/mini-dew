import Foundation

/// Live sync's routes.
extension DewAPIClient {
  /// A page of records: the account's `epoch` and `seq`, the rows after the cursor sent, where the next pull starts, and
  /// the WebSocket doorbell when the deployment has one. `reset`: the cursor sent is older than a delete the server no
  /// longer keeps, so everything is downloaded again from 0.
  public struct LivePage: Decodable, Sendable, Equatable {
    public struct Doorbell: Decodable, Sendable, Equatable {
      public var url: URL
      public var query: String
    }
    public var epoch: Int
    public var seq: Int
    public var records: [LiveRow]
    public var more: Bool
    public var cursor: Int
    public var doorbell: Doorbell?
    public var reset: Bool?
    /// The account is switched on for encrypted sync (the server's `users.encryptedSync`): a Mac makes its key if it
    /// has none.
    public var seal: Bool?
    /// A push's changes the server didn't take: "stale" (a cookie set older than the server's), "too_large", "invalid".
    public var rejected: [Rejected]?
    /// The account is sealed (encrypted sync), its epoch's key there or not yet (after Reset account).
    public var sealed: Bool?
    /// The account's sync format (`LiveSyncFormat`); nil from a server from before it said so.
    public var format: Int?
    /// The highest sync format the server knows (it seals and scrubs that format's names); nil: 0, a server from before
    /// format 1. A Mac writes format 1's names only once a server says it knows them (`LiveSyncFormat.wire`).
    public var formats: Int?
    /// When the server deleted the account's cookie sets (ms; nil: it didn't, or not every Mac sends them back yet): a
    /// time this Mac hasn't seen means its sets are gone from the server (`LiveSyncEngine.noteCookiesCleared`).
    public var cookiesCleared: Double?

    public struct Rejected: Decodable, Sendable, Equatable {
      public var collection: String?
      public var id: String?
      public var reason: String

      public init(collection: String?, id: String?, reason: String) {
        self.collection = collection
        self.id = id
        self.reason = reason
      }
    }

    public init(epoch: Int, seq: Int, records: [LiveRow], more: Bool, cursor: Int, doorbell: Doorbell? = nil, reset: Bool? = nil,
                rejected: [Rejected]? = nil, sealed: Bool? = nil, format: Int? = nil, formats: Int? = nil, cookiesCleared: Double? = nil) {
      self.cookiesCleared = cookiesCleared
      self.sealed = sealed
      self.format = format
      self.formats = formats
      self.epoch = epoch
      self.seq = seq
      self.records = records
      self.more = more
      self.cursor = cursor
      self.doorbell = doorbell
      self.reset = reset
      self.rejected = rejected
    }
  }

  /// `POST /v1/sync/records {deviceId, epoch, after, changes, format, build, keyId}` → the rows since `after`, after the
  /// merge. `format`: the names the changes are under (`LiveSyncFormat.wire`), which the account is raised to. A reset account (`409 epoch_changed`) throws `LiveEpochChanged`; an account on a newer sync format, or a
  /// sealed account to a caller that doesn't seal (`426 update_required`), throws `LiveUpdateRequired`. A build below the
  /// server's minimum (`426 app_update_required`) throws `.appUpdateRequired`: that's the build, not the account's format.
  /// `keyID`: the account key the push's sealed records are sealed with; in a
  /// sealed epoch the server takes them only under the account's. `sealing`: the caller seals and opens records (the
  /// Mac's `LiveSyncService`, the iOS app's records source), so it sends `sealingHeader`. `restores`: the caller sends
  /// its cookie sets back once the server says it deleted them, and doesn't apply again a set it has (the Mac's
  /// `LiveSyncService`), so it sends `restoresHeader`: the server says so only once every Mac does.
  public func pushRecords(_ changes: [LiveChange], deviceID: String, epoch: Int?, after: Int, format: Int, keyID: String? = nil,
                          sealing: Bool = false, restores: Bool = false, token: String) async throws -> LivePage {
    struct Body: Encodable {
      let deviceId: String; let epoch: Int?; let after: Int; let changes: [LiveChange]; let format: Int; let build: Int?; let keyId: String?
    }
    var r = try json("POST", "/v1/sync/records", token: token, body: Body(deviceId: deviceID, epoch: epoch, after: after, changes: changes,
                                                                             format: format, build: LiveSyncFormat.build,
                                                                             keyId: keyID))
    if sealing { r.setValue("1", forHTTPHeaderField: Self.sealingHeader) }
    if restores { r.setValue("1", forHTTPHeaderField: Self.restoresHeader) }
    r.timeoutInterval = 60
    do {
      return try Self.decode(LivePage.self, try await send(r))
    } catch DewAPIError.http(status: 409, _) {
      throw LiveEpochChanged()
    } catch DewAPIError.http(status: 426, _) {
      throw LiveUpdateRequired()
    }
  }

  /// `GET /v1/sync/records?after=&limit=&format=`, with the format this Dew reads (a pull never raises the account's).
  /// An account on a newer sync format throws `LiveUpdateRequired`.
  /// `sealing` as for `pushRecords`.
  public func pullRecords(after: Int, limit: Int = 500, sealing: Bool = false, token: String) async throws -> LivePage {
    var components = URLComponents(url: config.api("/v1/sync/records"), resolvingAgainstBaseURL: false)!
    components.queryItems = [URLQueryItem(name: "after", value: String(after)), URLQueryItem(name: "limit", value: String(limit)),
                             URLQueryItem(name: "format", value: String(LiveSyncFormat.current))]
    var r = request("GET", "/v1/sync/records", token: token)
    r.url = components.url
    r.cachePolicy = .reloadIgnoringLocalCacheData
    if sealing { r.setValue("1", forHTTPHeaderField: Self.sealingHeader) }
    do {
      return try Self.decode(LivePage.self, try await send(r))
    } catch DewAPIError.http(status: 426, _) {
      throw LiveUpdateRequired()
    }
  }

  /// The caller seals: the server answers a sealed account's records to a caller without it (an older Dew, the iOS app
  /// until it seals too) with `426 update_required` ("Update Dew to keep syncing.").
  nonisolated static let sealingHeader = "X-Dew-Sealing"
  nonisolated static let restoresHeader = "X-Dew-Cookie-Restores"
}

/// The format of the records this Dew reads and writes, sent with every
/// push and pull. The account keeps the highest format pushed to it, and refuses a Mac below it (`LiveUpdateRequired`),
/// so a Mac on an older Dew stops syncing instead of writing names a newer one no longer reads. Raise it only with a
/// change of stored names or meanings that an older Dew would get wrong, in the same PR, never for a build alone: Macs on
/// one format sync whatever their builds, nightly and stable alike. A raise locks out every Mac on the account still on
/// an older Dew until it updates.
public enum LiveSyncFormat {
  /// 2: Dew Agent's names: its settings record's id and its AI switches' fields, Set Up with Dew's command id, and Dew
  /// Agent's id as a thread's kind and title source, a drawn symbol's maker and its button's token (`LiveSyncNames`,
  /// `EarlierNames`). A Mac sends its own changes only once it writes this format (`LiveSyncService`): format 2's names
  /// before are never written. 1: favorites and pinned pages under their names: the `favorite` collection, `pinned` and
  /// `pinnedUrl` fields, the settings and command ids that said locked or applet. 0: before.
  /// The highest format this Dew reads; what it writes is `wire`'s.
  public static var current: Int { forTests ?? 2 }

  /// The format a Mac on this Dew sends its own changes from (`LiveSyncService`): format 2's names before are known only
  /// by their digests, so they're never written, and below it nothing of the model goes up. A Dew on an earlier format
  /// (`forTests`) writes its names before as one did.
  public static var sendsFrom: Int { current >= 2 ? 2 : 0 }

  /// The format a Mac writes once it saw `page`, from the one it wrote before (`LiveSyncState.wireFormat`): never above
  /// `current`, never below what it had (a format is never taken back), and raised only by a server that knows the
  /// format (`formats`) or an account already on it. Until then it keeps writing the names before (format 0), so a
  /// server that doesn't seal or scrub the names now never gets them, whichever of the app and the server ships first.
  public static func wire(after page: DewAPIClient.LivePage, had: Int) -> Int {
    min(current, max(had, page.formats ?? 0, page.format ?? 0))
  }
  /// E2E only: this Mac as one on an earlier format (`DewSyncTests`), without a second build.
  nonisolated(unsafe) public static var forTests: Int?

  /// This Dew's build (`CFBundleVersion`), sent so the server knows which builds sync; nil for a build without one.
  public static let build: Int? = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap { Int($0) }
}

/// The account syncs with a newer format than this Dew's (`426 update_required`): live sync stops until Dew is updated.
public struct LiveUpdateRequired: LocalizedError, Sendable, Equatable {
  public init() {}
  public var errorDescription: String? { "Your other Macs sync with a newer Dew. Update Dew to keep syncing." }
}

/// The account's live records were reset (`409 epoch_changed`): live sync joins again.
public struct LiveEpochChanged: Error, Sendable, Equatable {
  public init() {}
}
