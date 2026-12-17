import AppKit

/// The self-tests' host of a page view: a plain box the page view fills, which is how the app embeds
/// `BrowserHandle.view`.
@MainActor func selfTestHostView(_ view: NSView) -> NSView {
  let box = NSView()
  view.frame = box.bounds
  view.autoresizingMask = [.width, .height]
  box.addSubview(view)
  return box
}
