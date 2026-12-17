import Foundation

/// Problems and ideas sent from Help (the server's `convex/tickets.ts`). The server
/// keeps the status as a word of its own; `DewReport.Status` turns it into what the person reads.
public enum DewReportKind: String, Codable, Sendable, CaseIterable {
  case problem, idea
}

/// One report, as `GET /v1/tickets` and the others answer it.
public struct DewReport: Codable, Equatable, Sendable, Identifiable {
  public enum Status: String, Codable, Sendable {
    case received, investigating, needsInfo = "needs_info", planned, fixing, fixed, closed
  }

  public enum ClosedReason: String, Codable, Sendable {
    case done, duplicate, wontFix = "wont_fix", cantReproduce = "cant_reproduce", worksAsDesigned = "works_as_designed"
  }

  public struct App: Codable, Equatable, Sendable {
    public var version: String
    public var build: Int
    public init(version: String, build: Int) { self.version = version; self.build = build }
  }

  public struct Mac: Codable, Equatable, Sendable {
    public var model: String
    public var macOS: String
    public init(model: String, macOS: String) { self.model = model; self.macOS = macOS }
  }

  public struct Attachment: Codable, Equatable, Sendable {
    public var kind: String
    public var name: String
    public var bytes: Int
    /// Sent with one of the person's replies (`DewReportMessage.files`) rather than with the report.
    public var reply: Bool

    public init(kind: String, name: String, bytes: Int, reply: Bool = false) { self.kind = kind; self.name = name; self.bytes = bytes; self.reply = reply }

    public init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      kind = try c.decode(String.self, forKey: .kind)
      name = try c.decode(String.self, forKey: .name)
      bytes = try c.decode(Int.self, forKey: .bytes)
      reply = try c.decodeIfPresent(Bool.self, forKey: .reply) ?? false
    }

    /// The person's own picture or recording (not one of Dew's files).
    public var isMedia: Bool { kind == DewReportMediaKind.picture.rawValue || kind == DewReportMediaKind.recording.rawValue }
  }

  /// Its name, DEW-7K2M: `DEW-` and 4 random characters. A report from before codes that the server hasn't given one
  /// yet shows its number, DEW-12.
  public var code: String
  /// What stays the same when that report gets its code: the server's id for it (the code, from a server before
  /// codes). What was noticed is kept by it, so the migration raises no notices.
  public var key: String
  /// The report in the server's routes (`/v1/tickets/<ref>`): its code, or its number until it has one.
  public var ref: String
  public var kind: DewReportKind
  public var title: String
  public var text: String
  /// Unknown statuses (a newer server's) read as `received`, so an older app still shows the report.
  public var status: Status
  public var closedReason: ClosedReason?
  public var fixedInBuild: Int?
  /// The version of `fixedInBuild` ("0.0.41"), when the server knows it.
  public var fixedInVersion: String?
  /// What the fix is, in users' words, as the Dew team wrote it (What's new's "Fixed what you reported").
  public var fixedNote: String?
  /// Milliseconds since 1970, as the server sends them.
  public var createdAt: Double
  /// When something the person should see last changed (a status, the team's reply).
  public var updatedAt: Double
  public var unread: Bool
  public var app: App
  public var mac: Mac
  public var attachments: [Attachment]

  public var id: String { key }

  enum CodingKeys: String, CodingKey {
    case key = "id", code, kind, title, text, status, closedReason, fixedInBuild, fixedInVersion, fixedNote, createdAt, updatedAt, unread, app, mac, attachments
  }

  public init(code: String, key: String? = nil, kind: DewReportKind, title: String, text: String, status: Status, closedReason: ClosedReason? = nil,
              fixedInBuild: Int? = nil, fixedInVersion: String? = nil, fixedNote: String? = nil, createdAt: Double, updatedAt: Double,
              unread: Bool = false, app: App, mac: Mac, attachments: [Attachment] = []) {
    self.code = code; self.key = key ?? code; ref = code; self.kind = kind; self.title = title; self.text = text; self.status = status
    self.closedReason = closedReason; self.fixedInBuild = fixedInBuild; self.fixedInVersion = fixedInVersion; self.fixedNote = fixedNote; self.createdAt = createdAt; self.updatedAt = updatedAt
    self.unread = unread; self.app = app; self.mac = mac; self.attachments = attachments
  }

  /// A server from before codes sent `number` instead.
  private enum LegacyKeys: String, CodingKey { case number }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let code = try c.decodeIfPresent(String.self, forKey: .code) {
      self.code = code
      ref = code
    } else {
      // A server from before codes, or a report the migration hasn't reached.
      let number = try decoder.container(keyedBy: LegacyKeys.self).decode(Int.self, forKey: .number)
      code = "DEW-\(number)"
      ref = String(number)
    }
    key = try c.decodeIfPresent(String.self, forKey: .key) ?? code
    kind = (try? c.decode(DewReportKind.self, forKey: .kind)) ?? .problem
    title = try c.decode(String.self, forKey: .title)
    text = try c.decode(String.self, forKey: .text)
    status = (try? c.decode(Status.self, forKey: .status)) ?? .received
    closedReason = try? c.decodeIfPresent(ClosedReason.self, forKey: .closedReason)
    fixedInBuild = try c.decodeIfPresent(Int.self, forKey: .fixedInBuild)
    fixedInVersion = try? c.decodeIfPresent(String.self, forKey: .fixedInVersion)
    fixedNote = try? c.decodeIfPresent(String.self, forKey: .fixedNote)
    createdAt = try c.decode(Double.self, forKey: .createdAt)
    updatedAt = try c.decode(Double.self, forKey: .updatedAt)
    unread = try c.decodeIfPresent(Bool.self, forKey: .unread) ?? false
    app = try c.decode(App.self, forKey: .app)
    mac = try c.decode(Mac.self, forKey: .mac)
    attachments = try c.decodeIfPresent([Attachment].self, forKey: .attachments) ?? []
  }

  public var created: Date { Date(timeIntervalSince1970: createdAt / 1000) }
  public var updated: Date { Date(timeIntervalSince1970: updatedAt / 1000) }

  /// Fixed in a build this app doesn't have yet. Unknown for a development build (no build number) and for a fix with
  /// no build.
  public func fixArrivesLater(currentBuild: Int?) -> Bool {
    guard status == .fixed, let fixedInBuild, let currentBuild else { return false }
    return currentBuild < fixedInBuild
  }

  /// The status in the person's words ("Looking into it").
  public func statusTitle(currentBuild: Int?) -> String {
    switch status {
    case .received: return "Received"
    case .investigating: return "Looking into it"
    case .needsInfo: return "Needs your help"
    case .planned: return "Planned"
    case .fixing: return "Being fixed"
    case .fixed:
      let word = kind == .idea ? "Added" : "Fixed"
      return fixedInVersion.map { "\(word) in \($0)" } ?? word
    case .closed: return closedReason == .duplicate ? "Reported already" : "Closed"
    }
  }

  /// What the status means for them, and what to do.
  public func statusDetail(currentBuild: Int?) -> String {
    switch status {
    case .received: return kind == .idea ? "The Dew team reads every idea." : "The Dew team reads every report."
    case .investigating: return "The Dew team is on it. You'll see here when that changes."
    case .needsInfo: return "The Dew team has a question. Answer it below."
    case .planned: return "It's on the Dew team's list."
    case .fixing: return "A fix is on its way."
    case .fixed:
      if fixArrivesLater(currentBuild: currentBuild) { return "It arrives with your next update." }
      // Whether this app has it is known only with both builds (a development build has none).
      guard fixedInBuild != nil, currentBuild != nil else { return kind == .idea ? "The Dew team added it." : "The Dew team fixed it." }
      return kind == .idea ? "You have it." : "You have the fix."
    case .closed:
      switch closedReason {
      case .duplicate: return "Someone reported this too. The team follows it there."
      case .wontFix: return "Dew won't change this."
      case .cantReproduce: return "The Dew team couldn't make it happen. Report it again if it's back."
      case .worksAsDesigned: return "This is how Dew works."
      case .done, nil: return "Done."
      }
    }
  }
}

/// What's new's first section: the person's reports fixed (problems) or added (ideas) in the builds it shows.
public struct DewFixedReports: Equatable, Sendable {
  public var problems: [DewReport]
  public var ideas: [DewReport]
  public var isEmpty: Bool { problems.isEmpty && ideas.isEmpty }

  /// Reports marked fixed in a build after `after` (the build the person updated from) up to `currentBuild` (this app
  /// has the fix), oldest first. A build with no What's new notes of its own counts too.
  public static func shown(_ reports: [DewReport], after: Int?, currentBuild: Int?) -> DewFixedReports {
    guard let current = currentBuild, let after else { return DewFixedReports(problems: [], ideas: []) }
    let fixed = reports.filter { report in
      guard report.status == .fixed, let build = report.fixedInBuild else { return false }
      return build > after && build <= current
    }.sorted { $0.createdAt < $1.createdAt }
    return DewFixedReports(problems: fixed.filter { $0.kind == .problem }, ideas: fixed.filter { $0.kind == .idea })
  }
}

extension DewReport {
  /// A line of What's new's section: "Pages stay fast after waking from sleep (DEW-7K2M)", the person's own title when
  /// the team wrote no note.
  public var fixedLine: String { "\(fixedNote ?? title) (\(code))" }
}

/// A message in a report's thread: the person's, or the Dew team's.
public struct DewReportMessage: Codable, Equatable, Sendable, Identifiable {
  public enum Author: String, Codable, Sendable { case person, dew }
  public var author: Author
  public var text: String
  public var at: Double
  /// A Dew team reply's Show me buttons (`ReportShow`), as sent: `knownShow` has those this version can do.
  public var show: [DewReportShow]
  /// The pictures and recordings a reply of the person's carried.
  public var files: [DewReport.Attachment]
  public var id: String { "\(author.rawValue)-\(at)-\(text.hashValue)" }
  public init(author: Author, text: String, at: Double, show: [DewReportShow] = [], files: [DewReport.Attachment] = []) {
    self.author = author; self.text = text; self.at = at; self.show = show; self.files = files
  }
  public var date: Date { Date(timeIntervalSince1970: at / 1000) }

  private enum CodingKeys: String, CodingKey { case author, text, at, show, files }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    author = try c.decode(Author.self, forKey: .author)
    text = try c.decode(String.self, forKey: .text)
    at = try c.decode(Double.self, forKey: .at)
    // A kind of button this version doesn't know is dropped, and anything malformed drops only the buttons.
    show = author == .person ? [] : ((try? c.decodeIfPresent(ReportShowList.self, forKey: .show))??.items ?? [])
    files = try c.decodeIfPresent([DewReport.Attachment].self, forKey: .files) ?? []
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(author, forKey: .author)
    try c.encode(text, forKey: .text)
    try c.encode(at, forKey: .at)
    if !show.isEmpty { try c.encode(ReportShowList(show), forKey: .show) }
    if !files.isEmpty { try c.encode(files, forKey: .files) }
  }
}

/// What a report sends, exactly as the send sheet shows it.
public struct DewReportSubmission: Encodable, Equatable, Sendable {
  public var kind: DewReportKind
  public var text: String
  public var app: DewReport.App
  public var mac: DewReport.Mac
  /// What the person left ticked on the sheet, redacted.
  public var attachments: [DewReportAttachment]
  /// The person's pictures and recordings, uploaded already (`ReportsStore.send` fills it from what the sheet holds).
  public var media: [DewReportMediaRef]

  public init(kind: DewReportKind, text: String, app: DewReport.App, mac: DewReport.Mac, attachments: [DewReportAttachment] = [],
              media: [DewReportMediaRef] = []) {
    self.kind = kind; self.text = text; self.app = app; self.mac = mac; self.attachments = attachments; self.media = media
  }

  enum CodingKeys: String, CodingKey { case kind, text, app, mac, attachments, media }

  /// `media` only when there are some, so a report without goes as before.
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(kind, forKey: .kind)
    try c.encode(text, forKey: .text)
    try c.encode(app, forKey: .app)
    try c.encode(mac, forKey: .mac)
    try c.encode(attachments, forKey: .attachments)
    if !media.isEmpty { try c.encode(media, forKey: .media) }
  }
}

/// A picture or recording on the server: the upload `POST /v1/tickets/uploads` gave, and the storage id its upload URL
/// answered.
public struct DewReportMediaRef: Codable, Equatable, Sendable {
  public var upload: String
  public var storageId: String
  public init(upload: String, storageId: String) { self.upload = upload; self.storageId = storageId }
}

/// Where one picture or recording goes (`POST /v1/tickets/uploads`).
public struct DewReportUpload: Decodable, Equatable, Sendable {
  public var id: String
  public var url: String
  /// Milliseconds since 1970: a report or reply must name it before then.
  public var expiresAt: Double
}

/// Limits the server holds reports to (its `LIMITS`), checked here first.
public enum DewReportLimits {
  /// The person's words, in UTF-16 code units (`length`), as the server counts them.
  public static let text = 4000
  public static let reply = 4000
  /// Each attached file, in bytes as stored.
  public static let attachment = 2 * 1024 * 1024
  /// All of a report's files together.
  public static let attachments = 8 * 1024 * 1024
  public static let attachmentCount = 12
  /// A crash report's text, in UTF-8 bytes.
  public static let crashReport = attachment

  /// A text's length as the server counts it (JavaScript's `length`: UTF-16 code units, so an emoji is 2).
  public static func length(_ text: String) -> Int { text.utf16.count }
}

extension DewAPIClient {
  public struct ReportList: Decodable, Sendable, Equatable {
    public var tickets: [DewReport]
    public var unread: Int
  }

  public struct ReportThread: Decodable, Sendable, Equatable {
    public var ticket: DewReport
    public var messages: [DewReportMessage]
  }

  private struct ReportAnswer: Decodable { let ticket: DewReport }

  /// `POST /v1/tickets`: sends a problem or an idea.
  public func sendReport(_ submission: DewReportSubmission, token: String) async throws -> DewReport {
    try Self.decode(ReportAnswer.self, try await send(json("POST", "/v1/tickets", token: token, body: submission))).ticket
  }

  /// `GET /v1/tickets`: the account's reports, most recently changed first.
  public func reports(token: String) async throws -> ReportList {
    try Self.decode(ReportList.self, try await send(request("GET", "/v1/tickets", token: token)))
  }

  /// `GET /v1/tickets/<n>`: one report and its thread.
  public func report(_ code: String, token: String) async throws -> ReportThread {
    try Self.decode(ReportThread.self, try await send(request("GET", "/v1/tickets/\(code)", token: token)))
  }

  /// `POST /v1/tickets/<n>/messages {text, media?}` (`text` may be empty with `media`).
  public func replyToReport(_ code: String, text: String, media: [DewReportMediaRef] = [], token: String) async throws -> ReportThread {
    struct Body: Encodable {
      let text: String
      let media: [DewReportMediaRef]?
    }
    let body = Body(text: text, media: media.isEmpty ? nil : media)
    return try Self.decode(ReportThread.self, try await send(json("POST", "/v1/tickets/\(code)/messages", token: token, body: body)))
  }

  private struct UploadAnswer: Decodable { let upload: DewReportUpload }

  /// `POST /v1/tickets/uploads {name, contentType, bytes, sha256}`: where to send one picture or recording.
  public func reportUpload(_ media: DewReportMedia, token: String) async throws -> DewReportUpload {
    struct Body: Encodable { let name: String, contentType: String, bytes: Int, sha256: String }
    let body = Body(name: media.name, contentType: media.contentType, bytes: media.bytes, sha256: media.sha256)
    return try Self.decode(UploadAnswer.self, try await send(json("POST", "/v1/tickets/uploads", token: token, body: body))).upload
  }

  /// The upload URL the server gave, if it's one Dew sends a file to: https, or the API's own origin (the mock's).
  public func reportUploadURL(_ text: String) -> URL? {
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), url.host != nil else { return nil }
    if scheme == "https" { return url }
    let api = config.api("/")
    return scheme == api.scheme?.lowercased() && url.host == api.host && url.port == api.port ? url : nil
  }

  /// `POST /v1/tickets/<n>/seen`: the person has seen what changed.
  public func markReportSeen(_ code: String, token: String) async throws -> DewReport {
    try Self.decode(ReportAnswer.self, try await send(json("POST", "/v1/tickets/\(code)/seen", token: token, body: [String: String]()))).ticket
  }

  /// `DELETE /v1/tickets/<n>/attachments`: the crash report sent with it is deleted.
  public func deleteReportAttachments(_ code: String, token: String) async throws -> DewReport {
    try Self.decode(ReportAnswer.self, try await send(request("DELETE", "/v1/tickets/\(code)/attachments", token: token))).ticket
  }
}
