import AppKit
import DewCore

/// Holding back or forward 0.5 s (`TopBarHistoryButtonNSView`): up to six entries that way (back: the nearest first),
/// titles middle-truncated to 45; a picked entry goes to that history offset.
@MainActor
enum HistoryMenu {
  static func show(tab: BrowserTab, forward: Bool, app: AppState, in view: NSView, event: NSEvent) {
    guard let browser = app.runtime.browser(for: tab) else { return }
    Task { @MainActor in
      let entries = await browser.navigationHistory()
      let list = forward ? Array(entries.filter { $0.offset > 0 }.prefix(6)) : Array(entries.filter { $0.offset < 0 }.suffix(6).reversed())
      // The history comes back later: the button may have left its window meanwhile (its mini-window closed, another
      // workspace shown), and AppKit throws for a menu in a view without one.
      guard !list.isEmpty, view.window != nil else { return }
      let menu = NSMenu()
      let target = HistoryMenuTarget(browser: browser)
      for entry in list {
        let title = entry.title.isEmpty ? (entry.url?.absoluteString ?? "") : entry.title
        let item = NSMenuItem(title: middleTruncated(title, 45), action: #selector(HistoryMenuTarget.go(_:)), keyEquivalent: "")
        item.target = target
        item.tag = entry.offset
        item.image = NSImage(systemSymbolName: "rectangle.inset.fill", accessibilityDescription: nil)
        item.representedObject = target
        menu.addItem(item)
      }
      menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.maxY + 4), in: view)
    }
  }

  static func middleTruncated(_ s: String, _ max: Int) -> String {
    guard s.count > max else { return s }
    let head = s.prefix(max / 2 - 1), tail = s.suffix(max / 2 - 1)
    return "\(head)…\(tail)"
  }
}

@MainActor
final class HistoryMenuTarget: NSObject {
  let browser: any BrowserHandle
  init(browser: any BrowserHandle) { self.browser = browser }
  @objc func go(_ sender: NSMenuItem) { browser.goToHistoryOffset(sender.tag) }
}
