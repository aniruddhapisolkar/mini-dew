import Foundation

/// Links in text Dew Agent writes (chat answers, "Dew Agent Explains", reports). A model's answer can be steered by the page it
/// read, so its links never reach the system URL handler: only web links open, and only in a Dew tab of the page's
/// workspace (a private workspace's links stay private). Every other scheme — `file:`, `smb:`,
/// `javascript:`, `mailto:`, other apps' schemes, relative links — is dropped.
public enum DewAgentLinkPolicy {
  public static let openableSchemes: Set<String> = ["http", "https"]

  /// The URL to open in a tab, or nil when the link is dropped.
  public static func webURL(_ url: URL) -> URL? {
    guard let scheme = url.scheme?.lowercased(), openableSchemes.contains(scheme),
          let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
    return url
  }
}
