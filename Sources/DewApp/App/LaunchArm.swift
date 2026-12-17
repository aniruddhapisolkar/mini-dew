import Foundation

/// Which arm this build runs (docs/app-ui.md).
enum LaunchArm {
  /// Printed once at launch, so a measuring run can prove which arm it ran (the launch line): the app,
  /// whether the frame's glass is on (`DEW_BARE=1` turns it off), and which route draws the New Page
  /// gradient and the card shadow's slices (`DEW_RENDER`, `RenderPath`).
  static let launchLine: String = {
    let bare = ProcessInfo.processInfo.environment["DEW_BARE"] == "1"
    return "DEW_ARM glass=\(bare ? "bare" : "on") render=\(RenderPath.chosen.rawValue)"
  }()

  @MainActor static func announce() {
    // The New Page backdrop's path, for every E2E run's first line until a backdrop is drawn.
#if DEW_E2E
    E2EBackdropPath.current = SwiftUIGradient.pathName
#endif
    print(launchLine)
    fflush(stdout)
    FileHandle.standardError.write((launchLine + "\n").data(using: .utf8)!)
    // The public gradient route's shader compiles in the background from launch, before the first New Page.
    if GradientPath.chosen == .public { GradientMetal.warmUp() }
  }
}
