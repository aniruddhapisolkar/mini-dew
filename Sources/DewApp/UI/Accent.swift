import AppKit
import DewCore

/// A tint color on AppKit's controls: the property SwiftUI's `.tint(color)` sets.
@MainActor
enum Accent {
  /// A switch's "on" track in `color`: SwiftUI's `Toggle(...).toggleStyle(.switch).tint(color)` is an NSSwitch
  /// underneath (its `PlatformSwitch`), and its tint is that switch's track color, `trackColor`, which AppKit's header
  /// doesn't list (measured on macOS 27: a tinted SwiftUI switch's NSSwitch reads the tint back). Setting that property
  /// tints AppKit's own switch, its look and motion its own. Where a macOS has no such property (macOS 15), the switch
  /// keeps the Mac's accent in a key window, as a tinted SwiftUI switch did there; nothing is redrawn by hand.
  ///
  /// AppKit clips the tint to sRGB as it fills the track (`SwitchTrackP3`), so a tint past sRGB (the brand's Display P3
  /// mandarin) gets its own color back on those fills.
  static func apply(_ color: NSColor?, to toggle: NSSwitch) {
    guard toggle.responds(to: NSSelectorFromString("setTrackColor:")) else { return }
    SwitchTrackP3.follow(toggle, tint: color)
    if let current = toggle.value(forKey: "trackColor") as? NSColor, let color, current == color { return }
    toggle.setValue(color, forKey: "trackColor")
  }
}
