import AppKit
import DewCore
import ObjectiveC

/// An agent's click on a window of Dew while Dew is behind another app must not bring that window in front of the
/// person's work. AppKit orders the clicked window of an inactive app forward as it handles the press (and makes it
/// key), unless the view under the click answers `shouldDelayWindowOrdering(for:)` true: the ordering then waits for
/// the release, and `NSApp.preventWindowOrdering()` while the press is handled cancels it. The click itself goes the
/// normal way (`NSApplication.sendEvent`), so every event monitor and the window's own handling see it, and the window
/// never moves, becomes key or activates the app.
///
/// Only an agent's press while Dew is behind (`AgentInput.keepsWindowBehind`) is delayed: the views answer as they
/// always did for the person's input. The classes that answer `shouldDelayWindowOrdering(for:)` themselves include
/// `NSView`, `NSTextView` and `NSTableView`; the answer is changed on the ones along the clicked view's superclass
/// chain, the first time each is clicked, so a view class that defines it and isn't known here (a new one, or another
/// framework's) is covered too.
enum AgentClickNoRaise {
  private typealias Original = @convention(c) (AnyObject, Selector, NSEvent) -> Bool
  private static let selector = NSSelectorFromString("shouldDelayWindowOrderingForEvent:")
  nonisolated(unsafe) private static var handled = Set<ObjectIdentifier>()

  /// Before an agent's press goes to the window: the views along the chain under it answer true while it is handled.
  @MainActor static func willPress(_ event: NSEvent, in window: NSWindow) {
    guard let content = window.contentView else { return }
    let point = content.superview.map { $0.convert(event.locationInWindow, from: nil) } ?? event.locationInWindow
    guard let hit = content.hitTest(point) else { return }
    var cls: AnyClass? = type(of: hit)
    while let current = cls {
      if handled.insert(ObjectIdentifier(current)).inserted { delayOrdering(of: current) }
      cls = class_getSuperclass(current)
    }
  }

  /// After it was handled: the ordering AppKit put off until the release is canceled.
  @MainActor static func pressHandled() { NSApp.preventWindowOrdering() }

  private static func delayOrdering(of cls: AnyClass) {
    var count: UInt32 = 0
    guard let methods = class_copyMethodList(cls, &count) else { return }
    defer { free(methods) }
    for index in 0..<Int(count) where method_getName(methods[index]) == selector {
      let original = unsafeBitCast(method_getImplementation(methods[index]), to: Original.self)
      let selector = selector
      let answer: @convention(block) (AnyObject, NSEvent) -> Bool = { view, event in
        if MainActor.assumeIsolated({ AgentInput.keepsWindowBehind(appIsActive: NSApp.isActive) }) { return true }
        return original(view, selector, event)
      }
      method_setImplementation(methods[index], imp_implementationWithBlock(answer))
    }
  }
}
