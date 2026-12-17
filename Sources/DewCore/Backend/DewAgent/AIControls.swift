import Foundation
import Observation

/// Every Dew feature that sends anything to an AI model, so all of them are controlled in one place.
/// Settings › AI shows one switch for each, in its group and this order, under the "AI" switch that turns them all off
/// (`AIControls`); every request to a model names its feature and goes only while it's on (`DewAPIClient` checks
/// `AIGate`), so a feature can't forget to ask. A new feature adds a case here (and its commands to `features(of:)`). The
/// person's own agents (the `dew` command, `dew mcp`, `dew cdp`) aren't Dew's AI: Dew sends nothing to a model for them,
/// and their switch stays `allowCommandLineControl`.
public enum AIFeature: String, CaseIterable, Sendable {
  /// Ask Dew: the chat panel and explaining a selection (the question and the page's text).
  case chat
  /// Asking Dew out loud: the recording is sent to be transcribed.
  case voice
  /// Use your files: Dew Agent reads files in folders the person chose. Its requests are a chat's once the chat has read a
  /// file, so turning it off stops such a chat. Off until the person turns it on, this
  /// Mac's own (not synced: the folders are this Mac's) and not in `dew settings`, so no agent can turn it on for
  /// Dew Agent.
  case files
  /// Your agents: Dew Agent sees the person's other agents running on this Mac (Claude Code, Codex, OpenCode, OpenClaw,
  /// Hermes), reads their conversations and messages them, each send on a card. A chat's requests are its once the chat
  /// has read an agent. Off until the person turns it on, this Mac's own and not in `dew
  /// settings`, as Use your files: no agent can turn it on for Dew Agent.
  case agents
  /// Magic Previews: hold ⌘ over a link (the linked page's text).
  case previews
  /// Summarize: a report on the page (its text; on a search engine's results page, its search too).
  case summaries
  /// Reword and translate a page in place (its text).
  case rewrite
  /// Names for pages (when locked, the rename field's suggestion) and workspaces (a new one's name, an emoji).
  case names
  /// Rename downloads with unclear names (the file's name, its title, and the link and page it came from).
  case tidyDownloads
  /// Tidy: a workspace's loose pages put in order (their titles and addresses).
  case tidyTabs

  /// The six that work on the pages you read (Reading's and Organizing's): Settings › AI keeps them in one sheet,
  /// "Page features".
  public static var pageFeatures: [AIFeature] { allCases.filter { $0.group != .dewAgent } }

  public enum Group: String, CaseIterable, Sendable {
    case dewAgent = "Dew Agent"
    case reading = "Reading"
    case organizing = "Organizing"
  }

  public var group: Group {
    switch self {
    case .chat, .voice, .files, .agents: return .dewAgent
    case .previews, .summaries, .rewrite: return .reading
    case .names, .tidyDownloads, .tidyTabs: return .organizing
    }
  }

  /// The row's name in Settings › AI, and the "… is off" toast's.
  public var title: String {
    switch self {
    case .chat: return "Ask Dew"
    case .voice: return "Ask by voice"
    case .files: return "Use your files"
    case .agents: return "Message your agents"
    case .previews: return "Magic Previews"
    case .summaries: return "Summarize pages"
    case .rewrite: return "Reword and translate"
    case .names: return "Name pages and workspaces"
    case .tidyDownloads: return "Rename downloads"
    case .tidyTabs: return "Tidy pages"
    }
  }

  /// The row's subtitle (Ask by voice's names the shortcut, in Settings › AI).
  public var subtitle: String {
    switch self {
    case .chat: return "Chat about a page or a selection."
    case .voice: return "Ask out loud from Lazy Search."
    case .files: return "Read files in folders you choose."
    case .agents: return "Read and message your Claude Code, Codex and other agent sessions."
    case .previews: return "Hold ⌘ over a link for a summary."
    case .summaries: return ""
    case .rewrite: return ""
    case .names: return "When you pin a page or start a workspace."
    case .tidyDownloads: return "“doc_8f3a.pdf” becomes “March electricity bill.pdf”."
    case .tidyTabs: return "Sorts loose pages into folders."
    }
  }

  /// Its switch's key in the account's defaults, and its field in the synced Dew Agent settings record. Page Rename and
  /// Magic Previews keep their original keys, so their choices carry over as they are. Dew Agent's own had earlier keys
  /// until sync format 2 (`EarlierNames.agentSwitches`): a launch moves them in the settings (`EarlierNames.migrate`), and
  /// live sync reads them as these (`LiveSyncNames`).
  public var key: String {
    switch self {
    case .chat: return "dewAgentChat"
    case .voice: return "dewAgentVoice"
    case .files: return "dewAgentFiles"
    case .agents: return "dewAgentAgents"
    case .previews: return "magicPreviews"
    case .summaries: return "dewAgentSummaries"
    case .rewrite: return "dewAgentRewrite"
    case .names: return "magicRename"
    case .tidyDownloads: return "tidyDownloads"
    case .tidyTabs: return "tidyTabs"
    }
  }

  /// The key an earlier build kept this switch under, read while it has none of its own: Summarize pages was one switch
  /// with Look it up (gone since), "Summaries and Look it up" (`dewAgentReports`), so off stays off.
  public var earlierKey: String? {
    switch self {
    case .summaries: return "dewAgentReports"
    default: return nil
    }
  }

  /// The feature it works through, which must be on too: voice questions are asked in the chat, and so are questions
  /// about files.
  public var requires: AIFeature? { self == .voice || self == .files || self == .agents ? .chat : nil }

  /// Its switch before the person sets it: on, as before there were switches; Use your files off.
  public var defaultOn: Bool { self != .files && self != .agents }

  /// Synced with the account's Dew Agent settings record, and settable with `dew settings`. Use your files is neither: the
  /// folders are this Mac's, and an agent mustn't be able to give Dew Agent the person's files.
  public var syncs: Bool { self != .files && self != .agents }

  /// The features whose switches sync and `dew settings` sets.
  public static var synced: [AIFeature] { allCases.filter(\.syncs) }

  /// Its `dew settings` key: "ai-chat", "ai-tidy-tabs".
  public var settingKey: String {
    "ai-" + rawValue.reduce(into: "") { $0 += $1.isUppercase ? "-" + $1.lowercased() : String($1) }
  }
}

/// Which Settings › AI feature a request to a model is for, from the build that has the AI features
/// (`@objc(DewAIModelRequests)`, found by name as `DewExtras.core` is). A build without them has none, and no request
/// of its own reaches a model.
public protocol AIModelRequestRecognizer: AnyObject, Sendable {
  init()
  /// The feature `request` names when it reaches a model; nil when it reaches none. Throws for one that reaches a model
  /// without naming its feature.
  func feature(of request: URLRequest) throws -> AIFeature?
}

enum AIModelRequests {
  static let recognizer: (any AIModelRequestRecognizer)? =
    (NSClassFromString("DewAIModelRequests") as? any AIModelRequestRecognizer.Type)?.init()
}

/// What `AIControls` allows right now, readable from any thread: `DewAPIClient` asks it before each request to a model.
public final class AIGate: @unchecked Sendable {
  private let lock = NSLock()
  private var allowed: Set<AIFeature>
  /// The "AI" switch: off, a refusal says AI is off rather than naming the feature.
  private var enabled: Bool

  /// Everything allowed (a client without controls: tests, tools).
  public init(allowed: Set<AIFeature> = Set(AIFeature.allCases), enabled: Bool = true) {
    self.allowed = allowed
    self.enabled = enabled
  }

  public func allows(_ feature: AIFeature) -> Bool { lock.withLock { allowed.contains(feature) } }

  /// Why a request for `feature` isn't sent, or nil when it may be: "AI" is off (`.aiOff(nil)`), or the feature is.
  public func refusal(_ feature: AIFeature) -> DewAPIError? {
    lock.withLock { allowed.contains(feature) ? nil : .aiOff(enabled ? feature : nil) }
  }

  func update(_ allowed: Set<AIFeature>, enabled: Bool = true) {
    lock.withLock {
      self.allowed = allowed
      self.enabled = enabled
    }
  }
}

/// Settings › AI: the "AI" switch and one switch per feature, in the account's defaults, synced with the Dew Agent settings
/// record. A feature is on when both are (`isOn`); turning "AI" off keeps each feature's own choice for when it's back.
/// Every feature defaults on, as before there were switches, but Use your files (`AIFeature.defaultOn`).
@MainActor
@Observable
public final class AIControls {
  @ObservationIgnored private let defaults: UserDefaults
  /// What requests check (`DewAPIClient.aiGate`), kept equal to `isOn` for every feature.
  @ObservationIgnored public let gate: AIGate

  /// The "AI" switch: off, nothing is sent to a model.
  public var enabled: Bool {
    didSet {
      guard enabled != oldValue else { return }
      defaults.set(enabled, forKey: Self.enabledKey)
      publish()
    }
  }
  private var switches: [AIFeature: Bool]

  public static let enabledKey = "aiEnabled"

  public init(defaults: UserDefaults, gate: AIGate = AIGate()) {
    self.defaults = defaults
    self.gate = gate
    enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
    switches = Dictionary(uniqueKeysWithValues: AIFeature.allCases.map { feature in
      let stored = defaults.object(forKey: feature.key) ?? feature.earlierKey.flatMap(defaults.object(forKey:))
      return (feature, stored as? Bool ?? feature.defaultOn)
    })
    publish()
  }

  /// The feature may send to a model: "AI", its own switch and the one it works through (`requires`) are on.
  public func isOn(_ feature: AIFeature) -> Bool {
    enabled && isSwitchedOn(feature) && feature.requires.map(isSwitchedOn) != false
  }

  /// The feature's own switch, whatever "AI" is.
  public func isSwitchedOn(_ feature: AIFeature) -> Bool { switches[feature] ?? feature.defaultOn }

  /// Its own switch is off and is all that keeps it off: turning that on makes it on ("AI" and the feature it works
  /// through are on). What Dew Agent's turn-on card offers.
  public func canTurnOn(_ feature: AIFeature) -> Bool {
    enabled && !isSwitchedOn(feature) && feature.requires.map(isSwitchedOn) != false
  }

  public func set(_ feature: AIFeature, on: Bool) {
    guard switches[feature] != on else { return }
    switches[feature] = on
    defaults.set(on, forKey: feature.key)
    publish()
  }

  /// Why `feature` can't be used now, or nil when it can: "AI" is off (`.aiOff(nil)`), or the switch that is: its own, or
  /// the one it works through.
  public func refusal(_ feature: AIFeature) -> DewAPIError? {
    guard enabled else { return .aiOff(nil) }
    if let required = feature.requires, !isSwitchedOn(required) { return .aiOff(required) }
    return isSwitchedOn(feature) ? nil : .aiOff(feature)
  }

  /// "AI is off", "Ask Dew is off": the toast a feature asked for while off shows.
  public func offTitle(_ feature: AIFeature) -> String {
    guard case .aiOff(let off)? = refusal(feature) else { return "\(feature.title) is off" }
    return "\(off?.title ?? "AI") is off"
  }

  private func publish() {
    gate.update(Set(AIFeature.allCases.filter(isOn)), enabled: enabled)
  }
}
