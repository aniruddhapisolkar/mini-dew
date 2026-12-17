#if DEW_E2E
import AppKit

extension MaxGlassDesktop {
  /// E2E only (`DEW_E2E` builds): the desktop every window reads instead of its own (`read`), nil for the real one.
  @MainActor static var readingForTests: Reading?

  /// E2E only: every main window's wallpaper glass draws `reading` as its desktop now (nil: the Mac's own again), through
  /// the same glaze as a real desktop, for captures over a chosen desktop (the Agents hub's glass over a warm orange
  /// one, say) without changing a test Mac's desktop. Its own file, as `showForTests`.
  @MainActor public static func showForTests(_ reading: Reading?) {
    guard reading != readingForTests else { return }
    readingForTests = reading
    MaxGlass.log("desktop shown for a test: \(reading.map { $0.source.kind } ?? "the Mac's own")")
    NotificationCenter.default.post(name: MaxGlassBackdrop.didChange, object: nil)
  }

  /// E2E only: a solid desktop of this sRGB color (0–255), as the desktop's own setting names a custom color.
  public static func solidForTests(red: Double, green: Double, blue: Double) -> Reading {
    let srgb = NSColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
    let generic = srgb.usingColorSpace(.genericRGB) ?? srgb
    return Reading(source: .color(red: Double(generic.redComponent), green: Double(generic.greenComponent),
                                   blue: Double(generic.blueComponent)),
                   placement: nil, setting: "a test's solid color")
  }
}

extension MaxGlass {
  /// E2E only: Increase Contrast and Reduce Transparency as our glass reads them, whatever the Mac's (nil: the Mac's).
  nonisolated(unsafe) static var displayOptionsForTests: (increaseContrast: Bool, reduceTransparency: Bool)?

  /// E2E only: our glass draws with these display options now (nil: the Mac's own again), for captures of a surface with
  /// Increase Contrast or Reduce Transparency on, without changing a test Mac's settings.
  @MainActor public static func showDisplayOptionsForTests(increaseContrast: Bool, reduceTransparency: Bool) {
    displayOptionsForTests = (increaseContrast, reduceTransparency)
    displayOptionsChanged()
  }

  @MainActor public static func showMacDisplayOptionsForTests() {
    guard displayOptionsForTests != nil else { return }
    displayOptionsForTests = nil
    displayOptionsChanged()
  }

  @MainActor private static func displayOptionsChanged() {
    log("display options shown for a test: increase contrast \(increasesContrast), reduce transparency \(reducesTransparency)")
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    NotificationCenter.default.post(name: MaxGlassBackdrop.didChange, object: nil)
  }
}
#endif
