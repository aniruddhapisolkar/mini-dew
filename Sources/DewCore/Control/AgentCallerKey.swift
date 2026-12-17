import Foundation

/// Who a command is from, for Stop: its session when it has one, else the agent the app
/// recognized, else every `dew` command with neither.
public enum AgentCallerKey: Hashable, Sendable, CustomStringConvertible {
  case session(UUID)
  case agent(String)
  case anonymous

  public init(session: UUID?, identity: String?) {
    if let session { self = .session(session) } else if let identity, !identity.isEmpty { self = .agent(identity) } else { self = .anonymous }
  }

  public var description: String {
    switch self {
    case .session(let id): return "session \(id.uuidString.prefix(8).lowercased())"
    case .agent(let name): return "agent \(name)"
    case .anonymous: return "dew"
    }
  }
}
