import CoreGraphics
import DewCore

// The maths of the box round what an agent acts on or points out, with no view in it: the Core Graphics paths
// (`AgentShapes.brackets`, AgentCursorOverlay) and the E2E suites that check the drawn page (UIAgentCursorTests,
// UIAgentPointTests) all read it from here, so the paths and their tests can't drift apart.

/// The box round what the agent acts on: the pointing box's outset and corner.
enum AgentCursorBox {
  static func frame(_ box: CGRect) -> CGRect { AgentPointingLayout.box(box) }
  static func radius(_ frame: CGRect) -> CGFloat { min(8, frame.height / 2, frame.width / 2) }
}

// The corner brackets' arms are `AgentBrackets` (DewCore/DesignSystem/AgentBrackets.swift): Settings' search marks the
// row it jumps to with the same brackets.
