import Foundation

/// Dew's own pages besides New Page, drawn natively (`PaneCards`): never loaded in the engine, never sent to the network.
/// `dew://extensions` is something else: Chromium's own page under Dew's name (`EnginePages`).
public enum DewPage: String, CaseIterable, Sendable {
  /// The other browser's extensions from folders (developer mode's "Load unpacked"), to add one by one.
  case unpackedExtensions = "unpacked-extensions"
  /// The licenses of what ships with Dew, and the currency rates' sources (`Acknowledgements`).
  case acknowledgements
  /// The coding agents' past threads (`NativePages`): drawn by its own view, hidden from agents.
  case agents
  /// An agent's thread in the Agents workspace (`dew://agent-thread/<id>`): its chat, drawn in
  /// the pane where a page would be. The id in its path is the thread's (`AgentThread`): how the tab finds its chat again
  /// after a relaunch.
  case agentThread = "agent-thread"
  /// Catch the Raccoon (`RaccoonGame`), the offline game the "No internet!" card opens: the whole page area in Main.
  /// Its address from before the game's rename, `dew://find-the-raccoon`, still opens it (`page(_:)`), so saved and
  /// restored pages keep working.
  case catchTheRaccoon = "catch-the-raccoon"
  /// The recovery code page: making, checking and typing the account's code.
  /// Hidden from agents, and no window screenshot while it shows (`DewCommands.showsRecoveryCode`): the code is a
  /// credential.
  case recoveryCode = "recovery-code"

  public var url: URL { URL(string: "\(BrowserTab.internalScheme)://\(rawValue)")! }

  /// Drawn over New Page's frosted glass, not the picture's dots: words to read (an agent's chat, the recovery code).
  public var isFrosted: Bool { self == .agentThread || self == .recoveryCode }

  public var title: String {
    switch self {
    case .unpackedExtensions: return "From folders on your Mac"
    case .acknowledgements: return "Acknowledgements"
    case .agents: return "Agent threads"
    case .agentThread: return "Dew Agent"
    case .catchTheRaccoon: return "Catch the Raccoon"
    case .recoveryCode: return "Recovery code"
    }
  }

  /// A thread's tab address (`dew://agent-thread/<id>`).
  public static func agentThreadURL(_ id: UUID) -> URL {
    URL(string: "\(BrowserTab.internalScheme)://\(DewPage.agentThread.rawValue)/\(id.uuidString)")!
  }

  /// The thread a tab's address names, nil for any other address (or one with no readable id).
  public static func agentThreadID(_ url: URL?) -> UUID? {
    guard page(url) == .agentThread, let url else { return nil }
    return UUID(uuidString: url.lastPathComponent)
  }

  /// The page `url` is (`dew://unpacked-extensions`); nil for any other address.
  public static func page(_ url: URL?) -> DewPage? {
    guard let url, BrowserTab.isInternal(url), let host = url.host()?.lowercased() else { return nil }
    return DewPage(rawValue: host) ?? formerNames[host]
  }

  /// Addresses a page had before it was renamed, which still open it.
  private static let formerNames: [String: DewPage] = ["find-the-raccoon": .catchTheRaccoon]

  /// Whether the page at `url` may go into a mini-window. Not an agent thread's chat: a mini-window holds a web page, and
  /// the chat stays in the Agents hub. ⌥O, ⇧⌥O, the row's Open in mini-window, a drag out of the window and Dew Agent's
  /// / `dew run`'s pop-out leave it where it is. Only the way out is shut: should one be in a mini-window anyway, ⌥O
  /// still brings it back (`TabSummary.canToggleMiniWindow`, a defensive check; `miniWindowID` isn't saved, so none
  /// comes back from before).
  public static func canPopOut(_ url: URL?) -> Bool { page(url) != .agentThread }
}
