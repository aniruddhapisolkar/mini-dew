import AppKit
import DewCore
import Observation

// The parts a page marker is made of, an agent's (`AgentMarkerLabel`) or an extension's (`ExtensionMarkerLabel`): its
// glass and its word buttons.

/// A marker on a card's top edge: its size and place.
enum PageMarkerEdge {
  /// The dense label's height: half of it over the frame's margin above the card (less where the margin is narrower).
  /// It holds a line of words, so it grows with Text size.
  static var height: CGFloat { DewType.height(18) }
  /// The least frame above the card for the label to sit on its edge.
  static let leastMargin: CGFloat = 4

  /// The label's top (window y): centered on the card's top edge, or as high as the window lets it, still across the edge.
  static func top(of card: CGRect) -> CGFloat { max(1, card.minY - height / 2) }
}

/// The palette's colors a page marker's parts (an agent's or an extension's) draw with, read in an observation (outside
/// layout).
struct MarkerLook: Equatable {
  var accent: NSColor = .controlAccentColor
  var background: NSColor = .windowBackgroundColor
  var dark = false

  init() {}

  @MainActor init(_ palette: Palette) {
    accent = palette.accent
    background = palette.background
    dark = palette.resolvedColorScheme == .dark
  }

  /// `onAgentGlass`: the parts are drawn in the palette's appearance.
  @MainActor var appearance: NSAppearance? { NSAppearance(named: dark ? .darkAqua : .aqua) }
}

/// The tinted glass under a page marker's parts (an agent's, `AgentPointGlass` in AppKit, or an extension's): Liquid
/// Glass in the page rows' corner, the frame color over it at the glass fill, the marker's color at 25 % over that,
/// embossed. In the palette's appearance (`onAgentGlass`).
@MainActor
final class MarkerGlass: NSView {
  private let palette: Palette
  /// Drawn still (a page's screenshot): solid, no glass.
  private let still: Bool
  var color: NSColor = .clear { didSet { if color != oldValue { needsLayout = true } } }
  var cornerRadius: CGFloat = Metrics.tabRowCornerRadius { didSet { if cornerRadius != oldValue { needsLayout = true } } }
  private var glass: GlassView?
  private let fill = GlassFillView()
  private let tint = StillLayer()
  private let emboss = Emboss()
  /// Its palette's background (a Magic page's colors), read in its observation: `layout()` reads only this.
  private var background: NSColor
  private var observation: StateObservation?

  /// A color equal across appearances (a dynamic one) resolves again in the new one: its setter compares first.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  convenience init(app: AppState) { self.init(palette: app.palette) }

  init(palette: Palette, still: Bool = false) {
    self.palette = palette
    self.still = still
    background = palette.background
    super.init(frame: .zero)
    wantsLayer = true
    fill.wantsLayer = true
    if !still {
      let view = GlassView()
      view.contentView = fill
      addSubview(view)
      glass = view
    } else {
      addSubview(fill)
    }
    tint.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    tint.cornerCurve = .continuous
    layer?.addSublayer(tint)
    // Over the glass subview (a sublayer of the view's own layer is drawn under its subviews').
    tint.zPosition = 4
    layer?.insertSublayer(emboss.shadow, at: 0)
    layer?.addSublayer(emboss.light)
    observation = StateObservation(value: { [weak self] in self?.palette.background }, changed: { [weak self] _ in
      guard let self else { return }
      self.background = self.palette.background
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let background = background.cgColor(in: appearance)
    if let glass {
      glass.frame = bounds
      glass.cornerRadius = cornerRadius
      // The opacity in the color, not on the view.
      fill.layer?.backgroundColor = background.copy(alpha: (background.alpha) * Palette.glassFillOpacity(dark: dark))
      fill.alphaValue = 1
    } else {
      fill.frame = bounds
      fill.layer?.cornerRadius = cornerRadius
      fill.layer?.cornerCurve = .continuous
      fill.layer?.backgroundColor = background
    }
    tint.frame = bounds
    tint.cornerRadius = cornerRadius
    tint.backgroundColor = color.withAlphaComponent(color.alphaComponent * 0.25).cgColor(in: appearance)
    emboss.update(rect: bounds, cornerRadius: cornerRadius, dark: dark, isOn: true)
    emboss.light.zPosition = 5
  }

  /// `ink` for a word on this glass (Resume in its color), its lightness moved the least for text contrast
  /// (design rule C10, 4.5:1) over the glass as it's composed in its appearance: the fill over the window's background
  /// and over a page as light (or dark) as it gets, then the tint. Primary text when no lightness of it does.
  func readableInk(_ ink: NSColor) -> NSColor {
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let fill = background.rgba(for: appearance)
    let fillOpacity = glass != nil ? Palette.glassFillOpacity(dark: dark) : 1
    let page = dark ? RGBA(r: 0, g: 0, b: 0) : RGBA(r: 1, g: 1, b: 1)
    let tint = color.rgba(for: appearance)
    let surfaces = [page, RGBA(r: fill.r, g: fill.g, b: fill.b)].map { backdrop in
      tint.composited(over: fill.composited(over: backdrop, opacity: fillOpacity), opacity: 0.25)
    }
    let wanted = ink.rgba(for: appearance)
    guard let readable = RGBA(r: wanted.r, g: wanted.g, b: wanted.b).adjustedForContrast(over: surfaces, minimum: Contrast.text) else {
      return .labelColor
    }
    return NSColor(red: readable.r, green: readable.g, blue: readable.b, alpha: 1)
  }
}

/// A word that's a button on a marker's glass (Stop, Resume): 11–11.5 pt semibold in its color, the link pointer, Dew's
/// tooltip.
@MainActor
final class MarkerWordButton: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  /// A press, not a drag of the window, wherever its marker sits.
  /// The button takes its own presses (never its label), so the window asks it, not the label, whether one moves it.
  override var mouseDownCanMoveWindow: Bool { false }
  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
  let label = Label(labelWithString: "")
  var action: (() -> Void)?
  private var tip: ToolTip?

  init(app: AppState, title: String, size: CGFloat, color: NSColor, tip: @escaping () -> String) {
    super.init(frame: .zero)
    DewType.track(label, size, weight: .semibold)
    label.stringValue = title
    label.textColor = color
    addSubview(label)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(title)
    self.tip = ToolTip(on: self, app: app, text: tip)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize {
    let s = label.intrinsicContentSize
    return NSSize(width: ceil(s.width - 4), height: ceil(s.height))
  }

  override func layout() {
    super.layout()
    let s = label.intrinsicContentSize
    label.frame = CGRect(x: -2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
  }

  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }
  override func accessibilityPerformPress() -> Bool { action?(); return true }
  /// A button to VoiceOver, named by its words: its label isn't a text of its own.
  override func accessibilityChildren() -> [Any]? { AccessibilityFixes.withoutTexts(super.accessibilityChildren() ?? []) }
}

extension AgentColor {
  /// The light or dark value, as the drawing's appearance is.
  var color: NSColor {
    let light = rgb, dark = darkRGB
    return NSColor(name: nil) { appearance in
      let c = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
      return NSColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: 1)
    }
  }
}

/// Where page markers go, shared by an agent's (`AgentEdgeLabels`, `AgentPageOverlay`) and an extension's
/// (`ExtensionEdgeMarkers`, `ExtensionPageMarkers`): each page's title gap, and where an agent's marker ends, so an
/// extension's goes after it.
@MainActor
@Observable
final class PageMarkerSpace {
  static let shared = PageMarkerSpace()

  /// The empty part of each page's title row, left of its title (window points, x), published by the title pill
  /// (`TitlePill`) only while the page has a marker to place by it.
  private(set) var titleGaps: [UUID: ClosedRange<CGFloat>] = [:]
  /// Where an agent's parts on a card's top edge end (window x), by page and the window drawing it.
  private(set) var agentEdgeEnds: [Drawn: CGFloat] = [:]
  /// Where an agent's parts at the page's top left end (x in the page's overlay), by page and the window drawing it.
  private(set) var agentPageEnds: [Drawn: CGFloat] = [:]

  /// A page as one window draws it. A page can show in two windows at once (a mini-window's and the main window's
  /// views of it), each with its own placement: keyed by page alone, the two windows' layouts kept writing over each
  /// other's end and laid each other out again without end.
  struct Drawn: Hashable {
    var tab: UUID
    var window: ObjectIdentifier
    init?(_ tab: UUID, in window: NSWindow?) {
      guard let window else { return nil }
      self.tab = tab
      self.window = ObjectIdentifier(window)
    }
  }
  /// Where an agent's marker on a Peek or pop-up ends, by its browser (`AgentPopupMarker`): x in the view over the card
  /// that both markers share (they're the same size, over the same card), on the card's edge or at its top left.
  private(set) var popupAgentEnds: [BrowserID: PopupAgentEnd] = [:]

  struct PopupAgentEnd: Equatable {
    var x: CGFloat
    var onEdge: Bool
  }

  func setTitleGap(_ gap: ClosedRange<CGFloat>?, for tabID: UUID) {
    if titleGaps[tabID] != gap { titleGaps[tabID] = gap }
  }

  /// The ends are read before the window is checked, so an observation that calls these before its view has a window
  /// still watches them, and runs again when the agent's parts place themselves.
  func agentEdgeEnd(_ tabID: UUID, in window: NSWindow?) -> CGFloat? {
    let ends = agentEdgeEnds
    return Drawn(tabID, in: window).flatMap { ends[$0] }
  }

  func agentPageEnd(_ tabID: UUID, in window: NSWindow?) -> CGFloat? {
    let ends = agentPageEnds
    return Drawn(tabID, in: window).flatMap { ends[$0] }
  }

  /// `window`: the one drawing the agent's parts; nil (not in a window) writes nothing.
  func setAgentEdgeEnd(_ x: CGFloat?, for tabID: UUID, in window: NSWindow?) {
    guard let key = Drawn(tabID, in: window) else { return }
    if agentEdgeEnds[key] != x { agentEdgeEnds[key] = x }
  }

  func setAgentPageEnd(_ x: CGFloat?, for tabID: UUID, in window: NSWindow?) {
    guard let key = Drawn(tabID, in: window) else { return }
    if agentPageEnds[key] != x { agentPageEnds[key] = x }
  }

  func setPopupAgentEnd(_ end: PopupAgentEnd?, for browser: BrowserID) {
    if popupAgentEnds[browser] != end { popupAgentEnds[browser] = end }
  }
}
