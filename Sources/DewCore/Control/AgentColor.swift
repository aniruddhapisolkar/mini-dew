import Foundation

/// An agent's color: the marker on the pages it drives, and in Dew's own build its session's workspace icon (a colored
/// dot, since workspaces have no color of their own). The palette, in its order: amaranth, hexflame, persimmon,
/// sunrise, sky and poison, each with a light and a dark value (sunrise: a softer amber, one for both).
public enum AgentColor: Int, Codable, CaseIterable, Sendable {
  case amaranth, hexflame, persimmon, sunrise, sky, poison

  /// The workspace's icon: the nearest colored circle.
  public var icon: String {
    switch self {
    case .amaranth: return "🔴"
    case .hexflame: return "🟣"
    case .persimmon: return "🟠"
    case .sunrise: return "🟡"
    case .sky: return "🔵"
    case .poison: return "🟢"
    }
  }

  /// sRGB in light mode (the palette's light values).
  public var rgb: (red: Double, green: Double, blue: Double) {
    switch self {
    case .amaranth: return Self.hex(0xE81659)
    case .hexflame: return Self.hex(0x7830F7)
    case .persimmon: return Self.hex(0xEF4A2F)
    case .sunrise: return Self.hex(0xFBBC4E)
    case .sky: return Self.hex(0x0CA0EB)
    case .poison: return Self.hex(0xCDF25D)
    }
  }

  /// sRGB in dark mode (the palette's dark values: a step brighter).
  public var darkRGB: (red: Double, green: Double, blue: Double) {
    switch self {
    case .amaranth: return Self.hex(0xFA2A62)
    case .hexflame: return Self.hex(0x9466FF)
    case .persimmon: return Self.hex(0xFF5B3D)
    case .sunrise: return Self.hex(0xFBBC4E)
    case .sky: return Self.hex(0x2EB6FA)
    case .poison: return Self.hex(0xC5EC55)
    }
  }

  private static func hex(_ value: Int) -> (red: Double, green: Double, blue: Double) {
    (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
  }
}
