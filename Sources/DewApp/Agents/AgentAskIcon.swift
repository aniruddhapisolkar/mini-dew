import AppKit
import DewCore

/// The icon an outside agent's ask and its thread show (Content/Modals/AgentDialogCard.swift's `AgentAskIcon`, in
/// AppKit): a known agent's own mark (`KnownAgent.logoAsset`), else the plain terminal symbol
/// (filled), in the label's quieter color: an app or program can't borrow an agent's look by its name.
@MainActor
enum AgentAskIcon {
  case image(NSImage)
  case symbol(String)

  static func icon(for agent: AgentIdentity) -> AgentAskIcon {
    // Dew Agent: the Dew mark of the picked app icon, in its own colors.
    if AgentPermissions.isDewAgent(agent), let mark = DewImage.nsImage(named: DewImage.markName(DewImage.logoChoice, points: 18)) {
      return .image(mark)
    }
    if let asset = KnownAgent.logoAsset(for: agent), let image = NSImage(named: asset) { return .image(image) }
    return .symbol("apple.terminal.fill")
  }

  /// The symbol's color (nil: the accent's, for an agent's own mark it's not used).
  static func color(for agent: AgentIdentity) -> NSColor? {
    if AgentPermissions.isDewAgent(agent) { return .dewAgent }
    return KnownAgent.logoAsset(for: agent) == nil ? .secondaryLabelColor : nil
  }
}
