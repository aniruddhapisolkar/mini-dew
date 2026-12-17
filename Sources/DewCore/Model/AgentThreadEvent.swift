import Foundation

/// One thing that happened in an outside agent's thread in the hub: an update the agent posted (`dew say`), a page
/// step, a question it asked the person (`dew ask-human`) and its answer, a prompt it waits on, and the person's
/// replies with how each was delivered. What the thread's middle draws, what `dew replies` hands
/// the agent (each reply once: `claimedAt`), and one synced record each. Kept in the library
/// (`BrowserLibrary.agentThreadEvents`), one `agentThreadEvent` row each.
public struct AgentThreadEvent: Identifiable, Equatable, Sendable {
  public enum Kind: String, Sendable, CaseIterable {
    /// `dew say`.
    case say
    /// A page the agent opened or acted on, in one line.
    case step
    /// `dew ask-human`'s question, and the person's answer to it (`answer`, same `requestID`).
    case ask, answer
    /// The person's words to the agent from the thread's field.
    case reply
    /// A prompt the agent's own app waits on (approve a command…), and how the person answered it.
    case prompt
  }

  public enum Author: String, Sendable {
    case agent, person
  }

  /// How a reply reaches the agent: one path each. `sending` while Dew pushes it into the agent's own
  /// chat, then what the route said; `pull` when there's nowhere to push it (or a push was refused before it arrived):
  /// the agent takes it with `dew replies` (`claimedAt`). Held, queued and maybe-arrived replies never go twice.
  public enum Delivery: String, Sendable {
    case sending, pull, delivered, queued, held, refused, inDoubt
  }

  /// Longest text kept for an agent's event (`dew say`, a step, a question), in UTF-8 bytes: cut with "…". The person's
  /// words (replies, answers) are kept as they are; sync checks their size on the wire.
  public static let maxTextBytes = 4 * 1024

  public let id: UUID
  public let threadID: UUID
  public let kind: Kind
  public let author: Author
  public let text: String
  /// The question or prompt it belongs to (`ask`, `answer`, `prompt`).
  public let requestID: UUID?
  public let createdAt: Date
  /// A reply the agent took with `dew replies` (each is handed over once).
  public var claimedAt: Date?
  public var delivery: Delivery?
  /// What the route said about a reply's delivery ("Claude Code holds it for your OK"), shown under it.
  public var deliveryNote: String?
  /// The Mac it was typed or posted on (nil: this one).
  public var fromMac: String?
  /// Another Mac's reply or answer this Mac took to deliver (claimed, written, then delivered). One still
  /// `sending` with this set was cut off half-way (a quit, a crash): it may have arrived, so it's `inDoubt`, never sent
  /// again. This Mac's own, never synced.
  public var dispatchedAt: Date?
  /// The pictures and files the person sent with a reply (`AgentAttachment`), in the order they were added: kept on
  /// this Mac only (`v29-agent-thread-attachments`), never in the synced record, so another Mac sees the words.
  public var attachments: [AgentAttachment] = []

  /// A reply `dew replies` may hand the agent: the person's, in `pull`, not handed over yet.
  public var isPullable: Bool {
    kind == .reply && author == .person && claimedAt == nil && delivery == .pull
  }

  /// Events in order: by time, then id, so two Macs' events made offline never collide.
  public static func inOrder(_ a: AgentThreadEvent, _ b: AgentThreadEvent) -> Bool {
    (a.createdAt, a.id.uuidString) < (b.createdAt, b.id.uuidString)
  }

  public init(id: UUID = UUID(), threadID: UUID, kind: Kind, author: Author, text: String, requestID: UUID? = nil,
              createdAt: Date = Date(), claimedAt: Date? = nil, delivery: Delivery? = nil, deliveryNote: String? = nil,
              fromMac: String? = nil, dispatchedAt: Date? = nil, attachments: [AgentAttachment] = []) {
    self.id = id
    self.threadID = threadID
    self.kind = kind
    self.author = author
    self.text = text
    self.requestID = requestID
    self.createdAt = createdAt
    self.claimedAt = claimedAt
    self.delivery = delivery
    self.deliveryNote = deliveryNote
    self.fromMac = fromMac
    self.dispatchedAt = dispatchedAt
    self.attachments = attachments
  }

  /// `text` cut to `maxTextBytes` at a character's edge, with "…" when cut.
  public static func clipped(_ text: String) -> String {
    guard text.utf8.count > maxTextBytes else { return text }
    var out = ""
    var bytes = 0
    let limit = maxTextBytes - "…".utf8.count
    for ch in text {
      let n = String(ch).utf8.count
      if bytes + n > limit { break }
      out.append(ch)
      bytes += n
    }
    return out + "…"
  }
}
