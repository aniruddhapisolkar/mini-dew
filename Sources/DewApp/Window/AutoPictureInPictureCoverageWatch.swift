import CoreGraphics
import Darwin
import DewCore
import Foundation

/// Automatic Picture in Picture's once-a-second coverage read, entirely off the main thread
/// (`AutoPictureInPictureController.updateCoverageCheck`). macOS tells nothing when another app's window moves over
/// Dew's, so while it could matter this reads the windows in front of each watched page's window, on a utility queue
/// with a coalesced timer, and works out there whether they cover the page's video. It tells the main thread only when
/// that changes, or when a window first overlaps a page whose video's place isn't known yet: a tick where nothing changed
/// costs the main thread nothing.
final class AutoPictureInPictureCoverageWatch: @unchecked Sendable {
  /// A page to watch: its window, its view and its video's place on screen (window-server coordinates).
  struct Target: Equatable, Sendable {
    var id: UUID
    var window: CGWindowID
    var view: CGRect
    /// The video's place; the view while it isn't known (`hasPlace` false).
    var area: CGRect
    var hasPlace: Bool
  }

  /// What a tick found for a page, kept between ticks (on the queue only).
  private struct Seen: Equatable {
    var covered = false
    var overlapped = false
    /// Other apps' windows over the page.
    var over: [CGRect] = []
  }

  private let queue = DispatchQueue(label: "dew.autoPictureInPicture.coverage", qos: .utility)
  private let onChange: @Sendable () -> Void
  // On `queue` only.
  private var targets: [Target] = []
  private var seen: [UUID: Seen] = [:]
  private var timer: DispatchSourceTimer?

  /// `onChange` runs on the main queue.
  init(onChange: @escaping @Sendable () -> Void) {
    self.onChange = onChange
  }

  /// The pages to watch now; none stops the timer.
  func watch(_ targets: [Target]) {
    queue.async { [self] in
      guard targets != self.targets else { return }
      let ids = Set(targets.map(\.id))
      seen = seen.filter { ids.contains($0.key) }
      self.targets = targets
      if targets.isEmpty {
        timer?.cancel()
        timer = nil
      } else if timer == nil {
        let source = DispatchSource.makeTimerSource(queue: queue)
        // A whole second apart, with room to fall on a wakeup the system has anyway.
        source.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(300))
        source.setEventHandler { [weak self] in self?.tick() }
        timer = source
        source.resume()
      }
    }
  }

  private func tick() {
    var changed = false
    var lists: [CGWindowID: [CGRect]] = [:]
    for target in targets {
      let covers = lists[target.window] ?? Self.ordinaryWindowsInFront(of: target.window)
      lists[target.window] = covers
      let over = covers.filter { $0.intersects(target.view) }
      let now = Seen(covered: AutoPictureInPicture.coveredFraction(of: target.area, by: over) >= AutoPictureInPicture.coveredShare,
                     overlapped: !over.isEmpty, over: over)
      let before = seen[target.id] ?? Seen()
      seen[target.id] = now
      // The covered state flipped, another app's window first lies over a page whose video's place isn't known, or the
      // windows over the page changed (moved, came, went): the page is asked where its video is again then, as its layout
      // may have moved meanwhile.
      if now.covered != before.covered || (now.overlapped && !before.overlapped && !target.hasPlace)
        || (now.overlapped && now.over != before.over) { changed = true }
    }
    if changed { DispatchQueue.main.async(execute: onChange) }
  }

  /// Other apps' ordinary windows in front of `window` (window-server coordinates): at the normal level, not see-through,
  /// 50 × 50 or more. Read from the window server's answer as it is, the level first: no Swift dictionaries.
  static func ordinaryWindowsInFront(of window: CGWindowID) -> [CGRect] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], window) else { return [] }
    let me = getpid()
    var rects: [CGRect] = []
    for i in 0..<CFArrayGetCount(list) {
      guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
      let info = unsafeBitCast(raw, to: CFDictionary.self)
      guard Self.int(info, kCGWindowLayer) == 0, let pid = Self.int(info, kCGWindowOwnerPID), pid != me,
            (Self.double(info, kCGWindowAlpha) ?? 1) > 0.05,
            let boundsRaw = CFDictionaryGetValue(info, unsafeBitCast(kCGWindowBounds, to: UnsafeRawPointer.self)) else { continue }
      var rect = CGRect.zero
      guard CGRectMakeWithDictionaryRepresentation(unsafeBitCast(boundsRaw, to: CFDictionary.self), &rect),
            rect.width >= 50, rect.height >= 50 else { continue }
      rects.append(rect)
    }
    return rects
  }

  private static func number(_ info: CFDictionary, _ key: CFString) -> CFNumber? {
    CFDictionaryGetValue(info, unsafeBitCast(key, to: UnsafeRawPointer.self)).map { unsafeBitCast($0, to: CFNumber.self) }
  }

  private static func int(_ info: CFDictionary, _ key: CFString) -> Int32? {
    guard let number = number(info, key) else { return nil }
    var value: Int32 = 0
    return CFNumberGetValue(number, .sInt32Type, &value) ? value : nil
  }

  private static func double(_ info: CFDictionary, _ key: CFString) -> Double? {
    guard let number = number(info, key) else { return nil }
    var value: Double = 0
    return CFNumberGetValue(number, .float64Type, &value) ? value : nil
  }
}
