import CoreGraphics
import Foundation

// A page's preview card. Rest the pointer on a page's row in the sidebar and a card comes out
// beside the sidebar: the page's whole title, its site and when it was last open, a word when something is up with it,
// and the page's last picture. A quiet relative of the tooltips (it replaces the row's cut-off-title one): click-through,
// no buttons, the tooltips' glass in a floating card's corners.
//
// What a card shows comes from what Dew already has: the picture is the one Dew keeps of a page it showed, for when the
// page comes back after being freed (`PagePictures`). A card never takes a picture, wakes a page or loads one.

/// The card's measurements.
public enum PageHoverCardMetrics {
  /// The card's width: deliberately 240 pt, a little narrower than the 284 pt first tried.
  public static let width: CGFloat = 240
  /// Around the text.
  public static let textInset: CGFloat = 10
  /// From the card's edges to its picture.
  public static let pictureInset: CGFloat = 6
  /// The picture's width (the card's, less its inset each side).
  public static var pictureWidth: CGFloat { width - 2 * pictureInset }
  /// Tallest the picture gets: a 16:10 slot. A page taller than that is cut at the bottom (it shows from its top).
  public static let maxPictureHeight: CGFloat = 142
  /// Lines of the title before it's cut off.
  public static let titleLines = 3
  /// From the sidebar's edge to the card (the tooltips' gap).
  public static let gap: CGFloat = DewToolTipMetrics.gap
  /// Closest the card comes to the screen's edge.
  public static let screenMargin: CGFloat = DewToolTipMetrics.screenMargin
  /// Room around the card in its window for the emboss's shadow.
  public static let pad: CGFloat = DewToolTipMetrics.pad

  /// The card's corner: a card floating in the window, so the page cards' (`ShellGeometry.cardCornerRadius`: 11 pt on
  /// macOS 26's 16 pt window).
  public static func cornerRadius(windowCornerRadius: CGFloat) -> CGFloat {
    ShellGeometry.cardCornerRadius(windowCornerRadius: windowCornerRadius)
  }

  /// The picture's corner: at the card's bottom corners, so concentric with them (the card's less the inset). Worked out
  /// here, not with `ShellGeometry.concentricRadius`, whose 8 pt floor would make it rounder than its card.
  public static func pictureCornerRadius(cardCornerRadius: CGFloat) -> CGFloat {
    max(cardCornerRadius - pictureInset, 2)
  }

  /// Between a pair's two pictures, side by side (`splitPictureWidth` each).
  public static let splitGap: CGFloat = 4
  public static var splitPictureWidth: CGFloat { (pictureWidth - splitGap) / 2 }
  /// A pair's tiles' height when neither page has a picture: their icons (`splitIconSize`) still show the two.
  public static let splitIconTileHeight: CGFloat = 84
  public static let splitIconSize: CGFloat = 32

  /// A pair's two pictures' height, side by side: the taller of the two pages' shapes at half the width, up to the
  /// single picture's tallest. Nil with no picture.
  public static func splitPictureHeight(for pointSizes: [CGSize]) -> CGFloat? {
    let heights = pointSizes.compactMap { size -> CGFloat? in
      guard size.width > 0, size.height > 0 else { return nil }
      return (splitPictureWidth * size.height / size.width).rounded()
    }
    return heights.max().map { min(maxPictureHeight, $0) }
  }

  /// The picture's height for a page shown at `pointSize`: the page's shape at the picture's width, up to 16:10. Nil
  /// for a size with nothing in it.
  public static func pictureHeight(for pointSize: CGSize) -> CGFloat? {
    guard pointSize.width > 0, pointSize.height > 0 else { return nil }
    return min(maxPictureHeight, (pictureWidth * pointSize.height / pointSize.width).rounded())
  }
}

/// When the card comes and goes.
public enum PageHoverCardTiming {
  /// Resting on a row this long brings its card: the same rest as on a sidebar row to open a folder's peek
  /// (about half a second, `FolderPeek.openDelay`). With "Tips and shortcut hints" off, the hints' longer wait.
  public static func openDelay(reduceHints: Bool) -> TimeInterval { reduceHints ? 1.5 : 0.5 }
  /// With a card up, the next row's comes after this rest on it (the folder peek's `switchDelay`): the card moves over
  /// to it. Crossing rows quicker than this shows nothing new.
  public static let switchDelay: TimeInterval = 0.15
  /// Off every page row this long, the card goes: the pointer can cross the few points between two rows' pills.
  public static let closeDelay: TimeInterval = 0.12
  /// A card up this long with the pointer resting goes by itself (a text's, `DewToolTipTiming.lifetime(for: .reveal)`),
  /// and that row's comes back only once the pointer has left it.
  public static let lifetime: TimeInterval = DewToolTipTiming.lifetime(for: .reveal)
  /// The page's picture starts decoding this long before its card shows.
  public static let pictureLead: TimeInterval = 0.1
  /// Its fades and glide, at the app's length (`Motion`): 0.12 / 0.1 / 0.18 s designed. Not through `AnimationPolicy`
  /// anywhere (that would scale them twice).
  public static var fadeIn: TimeInterval { Motion.duration(0.12) }
  public static var fadeOut: TimeInterval { Motion.duration(0.1) }
  /// Moving over to the next row.
  public static var glide: TimeInterval { Motion.duration(0.18) }
}

/// Where a card goes for a page row (all in screen points, y up).
///
/// Beside the sidebar, past its edge (not the row's, so the card moves only up and down between rows), its middle level
/// with the row's middle while that keeps it inside the
/// window and on the screen; else its top level with the row's pill, slid up or down to stay on the screen. With no
/// room past the sidebar, on the window's other side; with no room there either, there is no card. It never covers the
/// row.
public struct PageHoverCardLayout: Equatable, Sendable {
  /// The card.
  public var card: CGRect
  /// Its window: the card and the room for its shadow.
  public var window: CGRect
  /// Out past the sidebar's inner edge, toward the page (else on the window's other side).
  public var trailing: Bool

  /// - Parameters:
  ///   - size: the card's size.
  ///   - pill: the hovered row's pill.
  ///   - sidebar: the sidebar's column (its trailing edge is where the card starts).
  ///   - window: the browser window (its leading edge is the other side).
  ///   - screen: the screen's visible frame.
  ///   - mirrored: the sidebar is on the window's right: the card goes past its leading edge, else past the window's
  ///     right edge.
  public static func place(size: CGSize, pill: CGRect, sidebar: CGRect, window: CGRect, screen: CGRect, mirrored: Bool = false) -> Self? {
    let m = PageHoverCardMetrics.self
    let gap = m.gap, margin = m.screenMargin
    guard size.width > 0, size.height > 0, size.height <= screen.height - 2 * margin else { return nil }
    let x: CGFloat
    let trailing: Bool
    if mirrored {
      if sidebar.minX - gap - size.width >= screen.minX + margin {
        x = sidebar.minX - gap - size.width
        trailing = true
      } else if max(window.maxX, pill.maxX) + gap + size.width <= screen.maxX - margin {
        x = max(window.maxX, pill.maxX) + gap
        trailing = false
      } else {
        return nil
      }
    } else if sidebar.maxX + gap + size.width <= screen.maxX - margin {
      x = sidebar.maxX + gap
      trailing = true
    } else if min(window.minX, pill.minX) - gap - size.width >= screen.minX + margin {
      x = min(window.minX, pill.minX) - gap - size.width
      trailing = false
    } else {
      return nil
    }
    let room = window.intersection(screen).insetBy(dx: 0, dy: margin)
    let centered = pill.midY - size.height / 2
    let y: CGFloat
    if centered >= room.minY, centered + size.height <= room.maxY {
      y = centered
    } else {
      let top = min(pill.maxY, screen.maxY - margin)
      y = max(top - size.height, screen.minY + margin)
    }
    // On whole points, as AppKit puts a window: the text is crisp, and the card is where this says.
    let card = CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    return .init(card: card, window: card.insetBy(dx: -m.pad, dy: -m.pad), trailing: trailing)
  }
}

/// The one word a card says about its page when something is up with it (none otherwise).
public enum PageHoverCardState: Equatable, Sendable {
  /// Crashed, or not answering.
  case stoppedWorking
  case couldNotLoad
  case playing
  case muted
  case inMiniWindow

  public var text: String {
    switch self {
    case .stoppedWorking: "Stopped working"
    case .couldNotLoad: "Couldn't load"
    case .playing: "Playing"
    case .muted: "Muted"
    case .inMiniWindow: "In a mini-window"
    }
  }

  /// The SF Symbol before the word (the row's own for sound and mini-windows).
  public var symbol: String {
    switch self {
    case .stoppedWorking: "exclamationmark.triangle"
    case .couldNotLoad: "exclamationmark.circle"
    case .playing: "speaker.wave.2.fill"
    case .muted: "speaker.slash.fill"
    case .inMiniWindow: "pip"
    }
  }

  /// The one that matters most: a page that doesn't work, then one that didn't load, then its sound, then where it is.
  /// Nothing for a page that is loading, not loaded, or freed to save memory: that is Dew's housekeeping.
  public static func of(troubled: Bool, loadFailed: Bool, audible: Bool, muted: Bool, inMiniWindow: Bool) -> Self? {
    if troubled { return .stoppedWorking }
    if loadFailed { return .couldNotLoad }
    if muted { return .muted }
    if audible { return .playing }
    if inMiniWindow { return .inMiniWindow }
    return nil
  }
}
