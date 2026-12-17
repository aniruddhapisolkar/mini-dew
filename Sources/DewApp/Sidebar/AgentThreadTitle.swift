import AppKit
import DewCore

/// A thread's name as its rows and its tab's title draw it (`AgentThreadTitle`, in AppKit): the
/// agent's "Dew Agent · " quiet, its words in the row's own color, so the words read first. Only the drawing: the stored
/// name doesn't change, and a name that doesn't start with the agent's (a folder the person renamed) is drawn as it is.
/// One string, so a cut-off name loses the end of its words, never the prefix.
enum AgentThreadTitle {
  static func parts(_ name: String, agentName: String) -> (prefix: String, words: String)? {
    let prefix = "\(agentName) · "
    guard name.hasPrefix(prefix), name.count > prefix.count else { return nil }
    return (prefix, String(name.dropFirst(prefix.count)))
  }

  /// What the row says: a Dew Agent thread not asked anything yet (its name Dew Agent's alone) is "New chat", as quick access's
  /// list says; an outside agent's session named after its agent ("Claude Code") keeps that name.
  static func shown(_ name: String, agentName: String?) -> String {
    if let agentName, name == agentName, agentName == "Dew Agent" { return "New chat" }
    return name
  }

  /// `name` with its prefix in `prefixColor` (nil: the secondary label color) and its words in `color`, at `font`; the
  /// paragraph cut at its tail.
  static func attributed(_ name: String, agentName: String?, font: NSFont, color: NSColor, prefixColor: NSColor? = nil) -> NSAttributedString {
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
    guard let agentName, let parts = parts(shown(name, agentName: agentName), agentName: agentName) else {
      return NSAttributedString(string: shown(name, agentName: agentName), attributes: base)
    }
    let out = NSMutableAttributedString(string: parts.prefix, attributes: base.merging([.foregroundColor: prefixColor ?? NSColor.secondaryLabelColor]) { $1 })
    out.append(NSAttributedString(string: parts.words, attributes: base))
    return out
  }
}
