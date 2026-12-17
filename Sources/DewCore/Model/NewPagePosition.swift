import Foundation

/// Settings › Pages & Links › "Open new pages at": where a newly opened page appears in its list, either at the top
/// (first under the hairline in Main / first in Side) or at the bottom (last in Main / last in Side). Default: `.top`.
public enum NewPagePosition: String, Sendable, CaseIterable, Codable {
  case top
  case bottom

  /// As Settings' menu lists it.
  public var title: String {
    switch self {
    case .top: "Top"
    case .bottom: "Bottom"
    }
  }
}
