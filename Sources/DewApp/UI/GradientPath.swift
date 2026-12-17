import Foundation
import os

/// Which route draws the New Page gradient: the app's one render flag (`DEW_RENDER`, `RenderPath`): `public`
/// (the default: the app's own Metal shader doing RenderBox's arithmetic with public API only, `GradientMetal`),
/// `renderbox` (RenderBox itself; a test arm) or `cg` (Core Graphics, 1-2 levels off). The first draw prints which one
/// drew, and how.
enum GradientPath: String {
  case renderbox, `public`, cg

  static let chosen = GradientPath(rawValue: RenderPath.chosen.rawValue) ?? .public

  /// `DEW_GRADIENT_TIMING=1`: every redraw's time on stderr (`dew.gradient draw …`), plus a signpost interval
  /// ("Gradient draw", subsystem com.dewbrowser.macos) either way.
  static let timesDraws = ProcessInfo.processInfo.environment["DEW_GRADIENT_TIMING"] == "1"
  private static let signposter = OSSignposter(subsystem: "com.dewbrowser.macos", category: "gradient")
  nonisolated(unsafe) private static var announced = false
  nonisolated(unsafe) private static var count = 0
  nonisolated(unsafe) private static var total = 0.0
  nonisolated(unsafe) private static var longest = 0.0

  /// Runs one redraw (`body` returns how it drew), timed.
  @MainActor
  static func draw(_ pixels: (width: Int, height: Int), _ body: () -> String) {
    let state = signposter.beginInterval("Gradient draw", "\(pixels.width)x\(pixels.height)")
    let start = DispatchTime.now().uptimeNanoseconds
    let how = body()
    let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    signposter.endInterval("Gradient draw", state)
    count += 1
    total += ms
    longest = max(longest, ms)
    if !announced {
      announced = true
      log("dew.gradient path=\(chosen.rawValue) drew=\(how) first \(pixels.width)x\(pixels.height) \(String(format: "%.2f", ms)) ms")
    } else if timesDraws {
      log("dew.gradient draw \(pixels.width)x\(pixels.height) \(how) \(String(format: "%.2f", ms)) ms (n \(count), mean \(String(format: "%.2f", total / Double(count))), max \(String(format: "%.2f", longest)))")
    }
  }

  private static func log(_ line: String) {
    FileHandle.standardError.write(Data((line + "\n").utf8))
  }
}
