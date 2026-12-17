import Foundation

/// Measuring switches for the app's launch (AppKit launch runs): read once from the environment.
enum LaunchMeasure {
  /// `DEW_CORE_IMAGE=0`: no Core Image filters where the first window draws them (the page rows' titles and icons, the
  /// title pill's icon, the agent glows' blur). The app's launch waited ~1.15 s, silent, before its first window, and
  /// these are the Core Image work in that frame; with this off a launch says whether that's the wait.
  static let coreImage = ProcessInfo.processInfo.environment["DEW_CORE_IMAGE"] != "0"

  /// `DEW_SPLIT=<part>`: a split arm for page-speed runs, one of the app's reactions to a page's updates
  /// left out. `band`: the top band keeps the frame's color, so nothing follows the page's top color (its re-measures
  /// while a page like Speedometer keeps changing its top).
  static let split = ProcessInfo.processInfo.environment["DEW_SPLIT"] ?? ""
}
