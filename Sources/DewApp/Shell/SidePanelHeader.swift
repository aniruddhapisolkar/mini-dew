import AppKit
import DewCore

/// The right panel's header, as Ask Dew's and Downloads' share it: the title's font, its two rows, and the icon buttons'
/// height beside the title.
@MainActor
enum SidePanelHeader {
  /// The right panel's header title (Ask Dew's list, Downloads): 17 pt bold, at the person's Text size.
  static var titleFont: NSFont { DewType.font(17, weight: .bold) }
  /// A header title label in `titleFont`, again at each Text size.
  static func trackTitle(_ label: NSControl) { DewType.track(label, 17, weight: .bold) }

  /// The header's two rows, a ZStack's two children, the shorter centered on the taller: the title's (`titleTop` down,
  /// then its line and 5 pt) and the buttons' (5 pt over Back, on its baseline; an icon button beside the title sits 3 pt
  /// into the room under it). The header's height, and the buttons' row's and the title's tops, from the header's top.
  /// `icons`: the tallest icon button beside the title (0 with none).
  static func headerRows(titleTop: CGFloat, titleLine: CGFloat, back: CGFloat, icons: CGFloat)
    -> (height: CGFloat, buttonsTop: CGFloat, titleTop: CGFloat) {
    let titleRow = titleTop + titleLine + 5
    let buttonsRow = 5 + max(back, icons - 3) + 3
    let height = max(titleRow, buttonsRow)
    return (height, (height - buttonsRow) / 2 + 5, (height - titleRow) / 2 + titleTop)
  }

  /// The middle of `title`'s capitals (its first line's), down from the same top as `titleTop`: the line a Back, an icon
  /// or words beside it center on (design rule S6: one line through the middle of the words also cuts through the middle
  /// of what sits beside them).
  static func centerLine(of title: NSTextField, titleTop: CGFloat) -> CGFloat {
    titleTop + title.firstBaselineOffsetFromTop - (title.font ?? titleFont).capHeight / 2
  }

  /// The top for a control whose own middle sits `middle` down from its top, so that middle is on `line`, on a pixel.
  static func top(middle: CGFloat, on line: CGFloat, scale: CGFloat) -> CGFloat {
    Pixel.round(line - middle, scale: scale)
  }

  // Design exception K25: Ask Dew keeps Close in the former Back slot on the left, across from the chat actions.
  static func chatCloseFrame(in inner: CGRect, on line: CGFloat, scale: CGFloat) -> CGRect {
    let side = DewCloseButton.side
    return CGRect(x: inner.minX + 15, y: top(middle: side / 2, on: line, scale: scale), width: side, height: side)
  }

  /// Keep the existing icon row height for Downloads and Extensions.
  static func allChatsButton() -> BasicButton { BasicButton(workspaceGlyph: SpecialWorkspaceGlyphChoice.shared.agents, side: 22) }
  static func gearButton() -> BasicButton { BasicButton(symbol: "gearshape", pointSize: 15, weight: .medium) }
  static let listIconsHeight = max(BasicButton(symbol: "bubble.left.and.bubble.right", pointSize: 15, weight: .medium).fittingSize.height, gearButton().fittingSize.height)
}
