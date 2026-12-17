import AppKit
import DewCore

/// The same rectangles draw the choices on the pill and decide the release (2026-12-07).
@MainActor
struct StripPageDropOffer: Equatable {
  let pageID: UUID
  let anchor: CGRect
  let bounds: CGRect
  private let visibleAnchor: CGRect
  private let choiceArea: CGRect
  let choices: [StripPageDropChoice]
  private(set) var selected: StripPageDropChoice?
  let compact: Bool

  init?(pageID: UUID, choices: [StripPageDropChoice], anchor: CGRect, viewport: CGRect,
        strip: CGRect, window: CGRect, atBottom: Bool, sticky: CGRect?, pointer: CGPoint) {
    let leading = max(viewport.minX, sticky?.maxX ?? viewport.minX)
    let visible = anchor.intersection(CGRect(x: leading, y: viewport.minY, width: max(0, viewport.maxX - leading),
                                             height: viewport.height))
    guard !visible.isEmpty, !choices.isEmpty else { return nil }
    let spacing = CGFloat(choices.count - 1) * Self.gap
    let wide = CGFloat(choices.count) * (Self.labelWidth + Self.iconSize + 4 + 16) + spacing
    let compact = wide > viewport.maxX - leading
    let width = compact ? CGFloat(choices.count) * (Self.labelWidth + 8) + spacing : wide
    // A compact offer can borrow room from the bar past the pills' viewport (2026-12-07).
    let spills = width > viewport.maxX - leading
    let start = max(window.minX, spills ? strip.minX : leading)
    let end = min(window.maxX, spills ? strip.maxX : viewport.maxX)
    guard width <= end - start, anchor.height <= window.height else { return nil }
    self.pageID = pageID
    self.anchor = anchor
    self.visibleAnchor = visible
    self.choices = choices
    self.compact = compact
    let x = min(max(visible.midX - width / 2, start), end - width)
    // Keep the choices on the page side of the held pill, inside the window (2026-12-07).
    let y = atBottom ? anchor.minY - anchor.height - Self.anchorGap : anchor.maxY + Self.anchorGap
    let bounds = CGRect(x: x, y: min(max(y, window.minY), window.maxY - anchor.height), width: width, height: anchor.height)
    self.bounds = bounds
    let button = Self.frame(at: 0, width: width, in: bounds, compact: compact)
    let edge = atBottom ? anchor.minY : anchor.maxY
    let top = atBottom ? button.minY : min(edge, button.minY)
    let bottom = atBottom ? max(edge, button.maxY) : button.maxY
    choiceArea = CGRect(x: bounds.minX, y: top, width: bounds.width, height: bottom - top)
    selected = choice(at: pointer)
  }

  /// Both buttons, their seam, and the straight crossing from the pill form one continuous target (2026-12-08).
  func tracksChoices(_ point: CGPoint) -> Bool {
    choiceArea.contains(point)
  }

  func contains(_ point: CGPoint) -> Bool {
    visibleAnchor.contains(point) || tracksChoices(point)
  }

  mutating func select(at point: CGPoint) {
    selected = choice(at: point)
  }

  private func choice(at point: CGPoint) -> StripPageDropChoice? {
    guard tracksChoices(point) else { return nil }
    // The buttons have equal widths. Split the seam and crossing at the same midpoint (2026-12-08).
    return point.x < bounds.midX ? choices.first : choices.last
  }

  private static let gap: CGFloat = 4
  private static let anchorGap: CGFloat = 6
  fileprivate static var iconSize: CGFloat { DewType.icon(12) }
  private static var labelWidth: CGFloat {
    ceil(("Subpage" as NSString).size(withAttributes: [.font: DewType.font(12, weight: .semibold)]).width)
  }

  private static func frame(at index: Int, width: CGFloat, in bounds: CGRect, compact: Bool) -> CGRect {
    let height = compact ? bounds.height : min(bounds.height, DewType.height(bounds.height - 4))
    return CGRect(x: bounds.minX + CGFloat(index) * (width + gap), y: bounds.midY - height / 2, width: width, height: height)
  }

  func frame(for choice: StripPageDropChoice) -> CGRect? {
    guard let index = choices.firstIndex(of: choice) else { return nil }
    let width = (bounds.width - CGFloat(choices.count - 1) * Self.gap) / CGFloat(choices.count)
    return Self.frame(at: index, width: width, in: bounds, compact: compact)
  }
}

/// Shows the held pill's destinations on the page side. Drop events still go to StripDrag.
@MainActor
final class StripPillDropChoices: NSView {
  private let folder = Choice(.folder, title: "Folder", symbol: "folder")
  private let subpage = Choice(.subpage, title: "Subpage", symbol: "arrow.turn.down.right")
  private(set) var offer: StripPageDropOffer?
  private var background: NSColor = .clear
  private var accent: NSColor = .clear

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    isHidden = true
    addSubview(folder)
    addSubview(subpage)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  func show(_ offer: StripPageDropOffer?, background: NSColor, accent: NSColor) {
    self.offer = offer
    self.background = background
    self.accent = accent
    isHidden = offer == nil
    guard let offer else { return }
    frame = offer.bounds
    needsLayout = true
  }

  override func layout() {
    super.layout()
    guard let offer else { return }
    // Each drop choice has its own key face (2026-12-07).
    let quiet = background.blended(withFraction: 0.08, of: NSColor.labelColor) ?? background
    for view in [folder, subpage] {
      let box = offer.frame(for: view.choice)
      view.isHidden = box == nil
      guard let box else { continue }
      view.frame = box.offsetBy(dx: -frame.minX, dy: -frame.minY)
      view.update(fill: offer.selected == view.choice ? accent : quiet, lit: offer.selected == view.choice, compact: offer.compact)
    }
  }

  @MainActor
  private final class Choice: NSView {
    let choice: StripPageDropChoice
    private let face = ModalKeyFace()
    private let label: Label
    private let symbol = StillLayer()
    private let symbolName: String
    private var compact = false

    init(_ choice: StripPageDropChoice, title: String, symbol: String) {
      self.choice = choice
      self.symbolName = symbol
      label = Label(labelWithString: title)
      super.init(frame: .zero)
      wantsLayer = true
      addSubview(face)
      addSubview(label)
      layer?.addSublayer(self.symbol)
      DewType.track(label, 12, weight: .semibold)
      ViewAnchors.tag(self, "strip.dropChoice.\(choice.rawValue)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func update(fill: NSColor, lit: Bool, compact: Bool) {
      self.compact = compact
      face.fill = fill
      face.neutral = !lit
      label.textColor = NSColor.labelColor.readable(on: fill)
      needsLayout = true
    }

    override func layout() {
      super.layout()
      face.frame = bounds
      let spacing: CGFloat = 4
      let text = label.fittingSize
      var iconSize = StripPageDropOffer.iconSize
      let iconBox: CGRect
      if compact {
        iconSize = min(iconSize, max(1, bounds.height - text.height - 2))
        let top = ((bounds.height - iconSize - text.height - 2) / 2).rounded()
        let left = ((bounds.width - text.width) / 2).rounded()
        label.frame = CGRect(x: left, y: top + iconSize + 2, width: text.width, height: text.height)
        iconBox = CGRect(x: bounds.midX - iconSize / 2, y: top, width: iconSize, height: iconSize)
      } else {
        let left = ((bounds.width - iconSize - spacing - text.width) / 2).rounded()
        label.frame = CGRect(x: left + iconSize + spacing, y: ((bounds.height - text.height) / 2).rounded(),
                             width: text.width, height: text.height)
        // The symbol's ink on the middle of the label's capitals (design rule S6: "Folder", "Subpage"): its box goes as far
        // off that line as its ink sits off the box's middle.
        let capitals = label.frame.minY + label.firstBaselineOffsetFromTop - (label.font?.capHeight ?? 0) / 2
        let ink = SymbolImages.image(symbolName, pointSize: iconSize, weight: .medium, color: .labelColor, appearance: effectiveAppearance,
                                     scale: window?.backingScaleFactor ?? 2).map { WorkspaceRowTitle.inkMiddle($0) - $0.size.height / 2 } ?? 0
        iconBox = CGRect(x: left, y: capitals - ink - iconSize / 2, width: iconSize, height: iconSize)
      }
      StripPillSymbols.show(symbolName, size: iconSize, weight: .medium, color: label.textColor ?? .labelColor,
                            in: iconBox, layer: symbol, appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2)
    }
  }
}
