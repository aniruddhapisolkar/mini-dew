import AppKit
import DewCore

/// Developer mode's Slow motion on Dew's windows (`DeveloperSpeed`): each window's root layer runs its clock at `rate`,
/// so every Core Animation move in it (AppKit's, the AppKit app's views, implicit layer actions) plays that much slower.
/// A window shown while it's set gets it too (watched only then); at Normal every window's clock is put back and nothing
/// is watched. SwiftUI's own animations run on SwiftUI's clock, not the layers', and don't follow it.
@MainActor
final class DeveloperWindowClock {
  private(set) var rate: Double = 1
  private var shown: NSObjectProtocol?
  /// The windows whose clock this changed (by their root layer), to put back.
  private var changed: [ObjectIdentifier: CALayer] = [:]
  /// Windows left at their clock (the first-launch intro's).
  private var skipped: Set<ObjectIdentifier> = []

  /// `windows` (every Dew window but the intro's) at `rate`; 1 puts every one back and stops watching.
  func setRate(_ rate: Double, windows: [NSWindow]) {
    self.rate = rate
    if rate == 1 {
      if let shown { NotificationCenter.default.removeObserver(shown) }
      shown = nil
      for layer in changed.values { Self.set(layer, speed: 1) }
      changed.removeAll()
      skipped.removeAll()
      return
    }
    let all = Set(NSApp.windows.map(ObjectIdentifier.init))
    skipped = all.subtracting(windows.map(ObjectIdentifier.init))
    for window in windows { apply(window) }
    if shown == nil {
      // A window that shows while it's set (a new window, a mini-window, a panel, a popover's window).
      shown = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
        guard let window = note.object as? NSWindow else { return }
        MainActor.assumeIsolated { self?.apply(window) }
      }
    }
  }

  private func apply(_ window: NSWindow) {
    guard rate != 1, !skipped.contains(ObjectIdentifier(window)), let layer = Self.rootLayer(of: window), layer.speed != Float(rate)
    else { return }
    changed[ObjectIdentifier(window)] = layer
    Self.set(layer, speed: rate)
  }

  /// The window's top layer: its frame view's when layer-backed, else its content view's.
  static func rootLayer(of window: NSWindow) -> CALayer? { window.contentView?.superview?.layer ?? window.contentView?.layer }

  /// The layer's clock at `speed` from now, without a jump in what's playing. Back at 1 its clock is put back as it was
  /// made (in step with the media clock again): a move in flight then snaps to where it would be at full speed, and a
  /// loop jumps to its phase there.
  static func set(_ layer: CALayer, speed: Double) {
    if speed == 1 {
      layer.speed = 1
      layer.timeOffset = 0
      layer.beginTime = 0
      return
    }
    let now = CACurrentMediaTime()
    let local = layer.convertTime(now, from: nil)
    // motion: not an animation's length: the layer's clock restarts from now at its own time (no jump), then runs at `speed`
    layer.beginTime = now
    layer.timeOffset = local
    layer.speed = Float(speed)
  }
}
