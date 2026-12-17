import AppKit

/// The window's corners, so the page cards can be concentric with them (Apple: a nested rounded shape uses the outer
/// radius minus the inset, and the same curve). macOS 26+ windows have larger, continuous corners (16 pt for the main
/// window's style); earlier ones are 10 pt and circular.
enum WindowCorners {
  /// The window's corner radius: AppKit's `_cornerRadius` when the window answers it, else the OS default.
  @MainActor static func radius(of window: NSWindow) -> CGFloat {
    let selector = NSSelectorFromString("_cornerRadius")
    if window.responds(to: selector) {
      typealias Getter = @convention(c) (AnyObject, Selector) -> CGFloat
      let value = unsafeBitCast(window.method(for: selector), to: Getter.self)(window, selector)
      if value > 0, value < 64 { return value }
    }
    if #available(macOS 26, *) { return 16 }
    return 10
  }

  static var layerCurve: CALayerCornerCurve {
    if #available(macOS 26, *) { return .continuous }
    return .circular
  }
}
