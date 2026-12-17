import Foundation

/// Settings › Pages & Links › "When switching workspaces": what opens when you switch to another workspace, either
/// its last visited page (default: `.lastVisited`), or a fresh New Page ready to search (`.newPage`), where Esc stays
/// in that workspace and returns to its last visited page.
public enum WorkspaceSwitchLanding: String, Sendable, CaseIterable, Codable {
  case lastVisited = "last-visited"
  case newPage = "new-page"

  /// As Settings' menu lists it.
  public var title: String {
    switch self {
    case .lastVisited: "Last visited page"
    case .newPage: "New page"
    }
  }
}
