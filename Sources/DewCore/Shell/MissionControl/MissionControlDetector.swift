import CoreGraphics
import Foundation

/// One window as the window server lists it (`CGWindowListCopyWindowInfo`): only what is readable without Screen
/// Recording permission (owner, layer, bounds, on screen). Bounds are in the window server's global coordinates, origin at
/// the top left of the main display.
public struct WindowServerWindow: Equatable, Sendable {
  public var number: Int
  public var owner: String
  public var layer: Int
  public var bounds: CGRect
  public var isOnScreen: Bool

  public init(number: Int = 0, owner: String, layer: Int, bounds: CGRect, isOnScreen: Bool = true) {
    self.number = number
    self.owner = owner
    self.layer = layer
    self.bounds = bounds
    self.isOnScreen = isOnScreen
  }

  /// From one entry of `CGWindowListCopyWindowInfo`; nil without an owner or bounds.
  public init?(info: [String: Any]) {
    guard let owner = info[kCGWindowOwnerName as String] as? String,
          let dict = info[kCGWindowBounds as String] as? NSDictionary,
          let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary) else { return nil }
    self.init(number: (info[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0, owner: owner,
              layer: (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0, bounds: bounds,
              isOnScreen: (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false)
  }
}

/// What the system's window overview shows, read from its windows in the window list. No API says Mission Control is
/// open; its windows do. Probed on macOS 15.7.7, 26.6.2 and 27.2.1 (2026-11-17):
///
/// - macOS 27: WindowManager draws it. Mission Control is a layer-19 window over the whole screen ("ExposeShieldWindow")
///   plus the Spaces bar, a layer-14 strip across the screen's top (96 pt; 202 pt with the pointer on it). App Exposé
///   has the layer-19 window without the bar;
///   Show Desktop is a layer-18 window.
/// - macOS 15 and 26: the Dock draws it. Mission Control is a layer-18 window over the whole screen plus a second layer-20
///   one (the Dock's own bar window is the first) on screen, which moves to layer 0 once the pointer has been on the
///   Spaces bar; App Exposé's layer-20 window is off screen; Show Desktop is the layer-18 window alone.
///
/// Launchpad, full screen, a Space switch, app switches and other apps' windows match none of them.
public enum ExposeState: Equatable, Sendable {
  case none, missionControl, appExpose, showDesktop
}

public enum MissionControlDetector {
  static let windowManager = "WindowManager"
  static let dock = "Dock"
  /// The Spaces bar is about 96 pt tall, and 202 pt with the pointer on it (its Spaces' thumbnails show; 27.2.1 on a
  /// 1000 pt screen): anything up to 40% of the screen's height counts.
  static let spacesBarMaxFraction: CGFloat = 0.4

  /// - Parameter screens: the displays' frames in the window server's coordinates (`MissionControlDetector.screenFrames`).
  public static func state(of windows: [WindowServerWindow], screens: [CGRect]) -> ExposeState {
    var found = ExposeState.none
    for screen in screens {
      let state = state(of: windows, screen: screen)
      if state == .missionControl { return .missionControl }
      if found == .none { found = state }
    }
    return found
  }

  static func state(of windows: [WindowServerWindow], screen: CGRect) -> ExposeState {
    func covering(_ owner: String, _ layer: Int, onScreen: Bool = true) -> [WindowServerWindow] {
      windows.filter { $0.owner == owner && $0.layer == layer && $0.isOnScreen == onScreen && covers($0.bounds, screen) }
    }
    // macOS 27 and later: WindowManager.
    if !covering(windowManager, 19).isEmpty {
      let bar = windows.contains {
        $0.owner == windowManager && $0.layer == 14 && $0.isOnScreen && near($0.bounds.minX, screen.minX)
          && near($0.bounds.minY, screen.minY) && near($0.bounds.width, screen.width) && $0.bounds.height <= screen.height * spacesBarMaxFraction
      }
      return bar ? .missionControl : .appExpose
    }
    if !covering(windowManager, 18).isEmpty { return .showDesktop }
    // macOS 15 and 26: the Dock.
    if !covering(dock, 18).isEmpty {
      // Its own window is at layer 20, or at layer 0 once the pointer has been on the Spaces bar.
      if covering(dock, 20).count + covering(dock, 0).count >= 2 { return .missionControl }
      if !covering(dock, 20, onScreen: false).isEmpty { return .appExpose }
      return .showDesktop
    }
    return .none
  }

  static func covers(_ bounds: CGRect, _ screen: CGRect) -> Bool {
    near(bounds.minX, screen.minX) && near(bounds.minY, screen.minY) && near(bounds.width, screen.width) && near(bounds.height, screen.height)
  }

  static func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 1 }

  /// AppKit screen frames (origin bottom left of the main display, y up) in the window server's coordinates (origin top
  /// left of the main display, y down). The main display is the first.
  public static func screenFrames(_ frames: [CGRect]) -> [CGRect] {
    guard let main = frames.first else { return [] }
    return frames.map { CGRect(x: $0.minX, y: main.maxY - $0.maxY, width: $0.width, height: $0.height) }
  }
}

/// "Group windows by application" (System Settings › Desktop & Dock › Mission Control): `com.apple.dock`
/// `expose-group-apps`. Missing means off, the Dock's default. With it on, Mission Control groups each app's windows
/// under its icon, so it needs no overlay.
public enum MissionControlGrouping {
  public static let domain = "com.apple.dock"
  public static let key = "expose-group-apps"

  /// The stored value: a boolean or a number (`defaults write … -bool` / `-int`); anything else is off.
  public static func isOn(_ value: Any?) -> Bool {
    if let number = value as? NSNumber { return number.boolValue }
    if let string = value as? String { return ["1", "true", "yes"].contains(string.lowercased()) }
    return false
  }

  /// Reads it now, past this process's preferences cache: a change in System Settings shows at the next read.
  public static func read() -> Bool {
    CFPreferencesAppSynchronize(domain as CFString)
    return isOn(CFPreferencesCopyAppValue(key as CFString, domain as CFString))
  }
}
