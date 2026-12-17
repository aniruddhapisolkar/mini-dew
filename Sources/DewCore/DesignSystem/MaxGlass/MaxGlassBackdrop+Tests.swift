#if DEBUG
import Foundation

extension MaxGlassBackdrop {
  /// E2E only (Debug builds): shows `backdrop` now, as the lab's ⌃⌥⌘G would; every main window follows it. In the product
  /// the live backdrop is only a fallback (a desktop that can't be read), which a test can't make on a shared Mac: the
  /// glass legibility table uses this to open the workspace row over the page rows with live glass (the row's resting
  /// glass mustn't stay clear there). Its own file, so the lab's and the product's MaxGlass.swift both have it.
  public func showForTests(_ backdrop: MaxGlass.Backdrop) {
    guard backdrop != self.backdrop else { return }
    self.backdrop = backdrop
    MaxGlass.log("backdrop shown for a test: \(backdrop.rawValue)")
    NotificationCenter.default.post(name: Self.didChange, object: nil)
  }
}
#endif
