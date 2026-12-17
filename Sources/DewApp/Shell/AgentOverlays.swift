import AppKit
import DewCore

extension AgentCursorOverlay: PageOverlay { var overlayTab: BrowserTab { tab } }
extension AgentPointOverlay: PageOverlay { var overlayTab: BrowserTab { tab } }
extension AgentPageOverlay: PageOverlay { var overlayTab: BrowserTab { tab } }

/// What agents driving Dew through `dew` show on a page (`AgentPresence`): their pointer, what they point out, and the
/// marker with a question's banner.
@MainActor
enum AgentOverlays {
  /// The agent overlays `tab` wants now (read, and so observed, with the card's page).
  static func kinds(_ tab: BrowserTab) -> PageOverlayKinds {
    var kinds: PageOverlayKinds = []
    let presence = AgentPresence.shared
    if presence.cursors[tab.id] != nil { kinds.insert(.agentCursor) }
    if !presence.pointings(on: tab.id).isEmpty { kinds.insert(.agentPoint) }
    if presence.marks[tab.id] != nil || presence.questions[tab.id] != nil || presence.pauses[tab.id] != nil {
      kinds.insert(.agentPage)
    }
    return kinds
  }
}

/// Agents' glows round the page cards and their labels on the cards' edges, each over the whole window.
@MainActor
final class AgentEdges {
  private let glowsView: AgentEdgeGlows
  private let labelsView: AgentEdgeLabels
  var glows: NSView { glowsView }
  var labels: NSView { labelsView }

  init(app: AppState) {
    glowsView = AgentEdgeGlows(app: app)
    labelsView = AgentEdgeLabels(app: app)
  }

  func placeGlows(main: CGRect, side: CGRect?, cornerRadius: CGFloat, motion: Animation?) {
    glowsView.place(main: main, side: side, cornerRadius: cornerRadius, motion: motion)
  }

  func placeLabels(main: CGRect, side: CGRect?, band: CGFloat, motion: Animation?) {
    labelsView.place(main: main, side: side, band: band, motion: motion)
  }
}
