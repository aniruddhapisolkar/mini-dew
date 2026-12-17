import AppKit
import DewCore

/// The number a tile's shortcut takes, shown while its modifier is held (Rows/WorkspaceViews.swift's
/// `ShortcutNumberBadge`: ⌘ for workspaces, ⌥ for favorites): the numbered circle (14 pt, primary) on a light disc (a
/// 15 pt circle in the background color a step lighter), 1 pt in from its tile's bottom-right corner. It comes and goes
/// at once (its transition runs with no animation around it).
@MainActor
final class NumberBadge: NSView {
  private let disc = StillLayer()
  private let digit = StillLayer()
  private(set) var number = 0
  private var size: CGSize = .zero

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    for l in [disc, digit] {
      l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(l)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// Shows `number` in the bottom-right corner of `corner` (its superview's coordinates), 1 pt in.
  func show(_ number: Int, inCornerOf corner: CGRect) {
    self.number = number
    let appearance = superview?.effectiveAppearance ?? effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let back = SymbolImages.image("circle.fill", pointSize: 15, color: NSColor.staticBackground.highlighted(.low), appearance: appearance, scale: scale)
    let front = SymbolImages.image("\(number).circle.fill", pointSize: 14, color: .labelColor, appearance: appearance, scale: scale)
    let size = CGSize(width: max(back?.size.width ?? 0, front?.size.width ?? 0), height: max(back?.size.height ?? 0, front?.size.height ?? 0))
    frame = CGRect(x: corner.maxX - 1 - size.width, y: corner.maxY - 1 - size.height, width: size.width, height: size.height)
    for (l, image) in [(disc, back), (digit, front)] {
      guard let image else { l.contents = nil; continue }
      l.contents = image.image
      l.contentsScale = image.scale
      l.bounds = CGRect(origin: .zero, size: image.size)
      l.position = CGPoint(x: size.width / 2, y: size.height / 2)
    }
  }
}
