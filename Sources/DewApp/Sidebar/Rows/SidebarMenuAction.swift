import AppKit
import DewCore

/// An `NSMenuItem` running a closure: its target, kept alive by the item (a menu item's target is weak).
@MainActor
final class ClosureMenuAction: NSObject {
  private let handler: @MainActor () -> Void
  init(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
  @objc func run() { handler() }

  static func item(title: String, symbol: String? = nil, handler: @escaping @MainActor () -> Void) -> NSMenuItem {
    let action = ClosureMenuAction(handler)
    let item = NSMenuItem(title: title, action: #selector(run), keyEquivalent: "")
    item.target = action
    item.representedObject = action
    if let symbol { item.image = NSImage.symbol(named: symbol) }
    return item
  }
}
