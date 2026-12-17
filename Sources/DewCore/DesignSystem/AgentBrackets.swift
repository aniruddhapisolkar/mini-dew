import CoreGraphics

/// The corner brackets' arms: each arm (with its curve) is a quarter of its side, at least the curve and 4 pt and at most
/// the curve and 12 pt, and never over 32 % of the side, so on a small button the brackets don't nearly meet and read as
/// a broken box. One home for the maths: the agent's box (AgentCursorOverlay, AgentPointOverlay's `AgentCornerBrackets`),
/// the AppKit app's paths (`AgentShapes.brackets`), Settings' search mark (`SettingsJump`) and the E2E suites that
/// check what's drawn read it from here.
public enum AgentBrackets {
  public static func arm(side: CGFloat, radius: CGFloat) -> CGFloat {
    min(max(side * 0.25, radius + 4), radius + 12, side * 0.32)
  }
}
