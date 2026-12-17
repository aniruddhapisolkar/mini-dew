import CoreGraphics
import Foundation

/// The display a link from another app opens its mini-window on: the one the person was working on when they opened it,
/// not the one Dew's main window is on. Pure: `LinkSourceDisplay.screen` reads the inputs.
public enum LinkDisplay {
  /// A window of another app's, front to back as the window server lists them (layer 0, on screen, in AppKit's
  /// coordinates: origin at the bottom left of the main display).
  public struct Window: Equatable, Sendable {
    public var pid: Int32
    public var frame: CGRect

    public init(pid: Int32, frame: CGRect) {
      self.pid = pid
      self.frame = frame
    }
  }

  /// How the person opened the link, from their last press anywhere on the Mac (`lastInput`).
  public enum Input: Equatable, Sendable {
    /// A click: on a link in a window, a menu, a menu bar item's menu, a notification.
    case click
    /// The keyboard: a shortcut, Return on a link, `open` typed in a terminal.
    case keys
    /// No press lately (a script, a scheduled job).
    case unknown
  }

  /// How long after Dew came to the front a link still counts as the reason it did: macOS makes Dew the active app for a
  /// link (its key window the main window) before the link's Apple Event reaches it.
  public static let broughtForwardFor: TimeInterval = 2
  /// A press longer ago than this didn't open the link.
  public static let recentInput: TimeInterval = 10

  /// - Parameters: seconds since the last mouse button press and the last key press, anywhere on the Mac.
  public static func lastInput(sinceClick: TimeInterval, sinceKey: TimeInterval) -> Input {
    guard min(sinceClick, sinceKey) < recentInput else { return .unknown }
    return sinceKey < sinceClick ? .keys : .click
  }

  /// - Parameters:
  ///   - screens: the displays' frames.
  ///   - keyScreen: the display of Dew's key window, while Dew is the active app.
  ///   - activeFor: how long Dew has been the active app; nil: it isn't.
  ///   - input: how the link was opened (`lastInput`).
  ///   - source: the app the link came from (the one in front, or in front just before Dew), when known.
  ///   - windows: other apps' windows, front to back; read only for a link opened with the keyboard.
  ///   - pointer: the mouse.
  /// - Returns: an index into `screens`; nil when none fits (the caller takes the main display).
  ///
  /// Dew in use (active for a while): its key window's display, as for anything else asked of Dew (no key window: the
  /// pointer's). Else a clicked link opens where it was clicked, the pointer's display, whatever was clicked (a menu bar
  /// item's menu or a notification isn't the front app's window). A link opened with the keyboard opens on the display
  /// most of the front window of the app it came from is on (any other app's when that isn't known); an app with no
  /// window, the pointer's. No press lately (a script): the pointer's.
  public static func display(screens: [CGRect], keyScreen: Int?, activeFor: TimeInterval?, input: Input, source: Int32?,
                             windows: @autoclosure () -> [Window], pointer: CGPoint) -> Int? {
    let pointerScreen = screens.firstIndex { contains($0, pointer) }
    if let activeFor, activeFor >= broughtForwardFor {
      return keyScreen.flatMap { screens.indices.contains($0) ? $0 : nil } ?? pointerScreen
    }
    guard input == .keys, let window = windows().first(where: { source == nil || $0.pid == source }) else {
      return pointerScreen
    }
    let areas = screens.map { $0.intersection(window.frame) }.map { $0.isNull ? 0 : $0.width * $0.height }
    guard let best = areas.indices.max(by: { areas[$0] < areas[$1] }), areas[best] > 0 else { return pointerScreen }
    return best
  }

  /// `NSMouseInRect`'s rule (not flipped): the left and top edges in, the right and bottom ones out.
  private static func contains(_ rect: CGRect, _ point: CGPoint) -> Bool {
    point.x >= rect.minX && point.x < rect.maxX && point.y > rect.minY && point.y <= rect.maxY
  }
}
