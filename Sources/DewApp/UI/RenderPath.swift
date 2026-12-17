import Foundation

/// Which route draws what SwiftUI draws with RenderBox (its private renderer): the New Page gradient (`GradientPath`)
/// and the card shadow's slices (`RenderBoxShadow`). One flag, `DEW_RENDER`, read once: - `public` (the default):
/// public API only. The gradient is the app's own Metal shader doing RenderBox's arithmetic; the cards' shadow slice is
/// the app's own Metal port of RenderBox's GPU blur (`BlurMetal`). The app never touches RenderBox: nothing opens its
/// framework, looks up its classes or makes its objects. (macOS 26.6.2 itself loads RenderBox into every AppKit process
/// at startup, a 10-line AppKit app included, so whether it's loaded proves nothing; `markTouched` is what the pixel
/// suite checks.) - `renderbox`: RenderBox itself, a named test arm only. - `cg`: Core Graphics for the gradient (1-2
/// levels off), the app's Accelerate Gaussian for the shadow (1-3 levels off).
///
/// Older names still work when `DEW_RENDER` isn't set: `DEW_GRADIENT=renderbox|public|cg` and
/// `DEW_GRADIENT_PUBLIC=1` (now `public`). The launch line names the route (`render=…`, `LaunchArm.launchLine`);
/// the pixel suite's "no RenderBox by default" test checks it isn't loaded.
enum RenderPath: String {
  case renderbox, `public`, cg

  static let chosen: RenderPath = {
    let env = ProcessInfo.processInfo.environment
    if let value = env["DEW_RENDER"], let path = RenderPath(rawValue: value) { return path }
    if let value = env["DEW_GRADIENT"], let path = RenderPath(rawValue: value) { return path }
    if env["DEW_GRADIENT_PUBLIC"] == "1" { return .public }
    return .public
  }()

  /// Called by each of the app's two ways into RenderBox (the gradient's and the shadow's class lookups) as it runs: the
  /// process environment then carries `DEW_RENDERBOX_TOUCHED=<who>`, which the pixel suite's "no RenderBox by
  /// default" test reads. Under the default it's never set.
  static func markTouched(_ who: String) {
    setenv("DEW_RENDERBOX_TOUCHED", who, 1)
  }
}
