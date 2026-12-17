import AppKit
import DewCore

/// An agent's marker on a Peek's or pop-up's card while it acts there (`--tab popup-<id>`, `AgentPresence.popupMarks`):
/// the page card's label (`AgentMarkerLabel`, dense), "● fix login · Claude Code | Stop", centered on the card's top edge
/// from its left end, as an extension's marker there (`ExtensionPageMarkers`' edge place), which goes after it
/// (`PageMarkerSpace.popupAgentEnds`). Over a pop-up it stays left of the card's action bar (`freeAbove`); with no room
/// above the card, at the page's top left, as an extension's does. On a Peek whose card comes up into the window's
/// title-bar strip it's still on the edge: the window passes a press on its Stop through (`MainWindow`). No glow: the pop-up is small and floats, and a ring round it would read as
/// focus.
@MainActor
final class AgentPopupMarker: NSView {
  private let app: AppState
  /// The pop-up's browser: its marks are keyed by it, as an extension's are (`ExtensionDebuggers.marks(onBrowser:)`).
  let handle: any BrowserHandle
  private var label: AgentMarkerLabel?
  private var observation: StateObservation?
  /// The pop-up's card in this view, and the free stretch over it (x) where it ends before the card does.
  var pageRect: CGRect = .zero { didSet { if pageRect != oldValue { needsLayout = true } } }
  var freeAbove: ClosedRange<CGFloat>? { didSet { if freeAbove != oldValue { needsLayout = true } } }

  struct Shown: Equatable {
    var mark: AgentPresence.PageMark?
    /// The person has its page (typing in the pop-up counts): the agent's next command here waits, and Resume agent
    /// hands it back (`AgentPresence.resumePage`, by the page).
    var paused = false
    var hidden = false
    var look = MarkerLook()
  }

  private var shown = Shown()

  /// Its anchor in tests (`agent.marker.popup-<id>`): the same browser id the pop-up's ref and the extension markers use.
  var anchor: String { "popup-\(handle.id.rawValue)" }

  init(app: AppState, handle: any BrowserHandle) {
    self.app = app
    self.handle = handle
    super.init(frame: .zero)
    wantsLayer = true
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] motion in
      guard let self else { return }
      self.shown = self.read()
      self.refresh(motion: motion ?? AnimationPolicy.app(.easeOut(duration: 0.2)))
    })
    shown = read()
    refresh(motion: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Only the label's Stop takes clicks; the pop-up under it gets the rest.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  override func removeFromSuperview() {
    observation?.cancel()
    PageMarkerSpace.shared.setPopupAgentEnd(nil, for: handle.id)
    super.removeFromSuperview()
  }

  private func read() -> Shown {
    var s = Shown()
    let presence = AgentPresence.shared
    s.mark = presence.popupMarks[handle.id]
    s.paused = app.runtime.popupSource(of: handle).map { presence.pauses[$0.id] != nil } ?? false
    s.hidden = presence.markersHidden > 0
    s.look = MarkerLook(app.palette)
    return s
  }

  private var opener: UUID { app.runtime.popupSource(of: handle)?.id ?? UUID() }

  private func refresh(motion: Animation?) {
    guard let mark = shown.mark, !shown.hidden else {
      if let label {
        MarkerFade.out(label, motion: motion)
        self.label = nil
      }
      PageMarkerSpace.shared.setPopupAgentEnd(nil, for: handle.id)
      return
    }
    let color = AgentPageColor.of(mark.key, mark.color, else: shown.look.accent)
    if let label {
      label.update(mark: mark, color: color, paused: shown.paused, look: shown.look)
    } else {
      let made = AgentMarkerLabel(app: app, tabID: opener, mark: mark, color: color, paused: shown.paused, look: shown.look, dense: true,
                                  anchor: anchor)
      made.setAccessibilityLabel("\(mark.label) controls this \(app.runtime.isPeek(handle) ? "Peek" : "pop-up")")
      addSubview(made)
      MarkerFade.in(made, motion: motion)
      label = made
    }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    guard let label, pageRect.width > 0 else { return }
    let free = freeAbove ?? (pageRect.minX...pageRect.maxX)
    let room = (lower: max(free.lowerBound, pageRect.minX) + 12, upper: min(free.upperBound, pageRect.maxX) - 12)
    label.showsName = true
    if label.fittingSize.width > room.upper - room.lower { label.showsName = false }
    let size = label.fittingSize
    // On the edge where there's room above the card, the window's title-bar strip included (a Peek's card comes up into
    // it): the window lets a press on a marker's word button through to it there (`MainWindow`).
    let onEdge = pageRect.minY >= PageMarkerEdge.leastMargin && size.width <= room.upper - room.lower
    if onEdge {
      // Centered on the card's top edge, from its left end, as on a page card.
      label.frame = CGRect(x: room.lower, y: PageMarkerEdge.top(of: pageRect), width: size.width, height: PageMarkerEdge.height)
    } else {
      // At the page's top left, 10 in.
      label.frame = CGRect(x: pageRect.minX + 10, y: pageRect.minY + 10, width: min(size.width, max(0, pageRect.width - 20)),
                           height: size.height)
    }
    // Where it ends, for an extension's marker over the same card to go after it (`ExtensionPageMarkers`).
    PageMarkerSpace.shared.setPopupAgentEnd(.init(x: label.frame.maxX, onEdge: onEdge), for: handle.id)
  }
}
