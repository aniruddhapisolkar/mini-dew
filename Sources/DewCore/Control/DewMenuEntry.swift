import AppKit

/// A menu's item as `dew ui click` lists it with Dew in the background, and what `dew ui pick` does with it: what
/// choosing it in the open menu would.
@MainActor
public struct DewMenuEntry {
  /// Its place: "3", or "2.1" for the first item of the second's submenu. Dividers and section titles aren't counted.
  /// A place can name another item once the menu changes, so a pick by id carries the title too (`3:Rename`).
  public let id: String
  public let title: String
  public let enabled: Bool
  public let checked: Bool
  public let submenu: [DewMenuEntry]?
  let perform: (@MainActor () -> Void)?

  public init(id: String, title: String, enabled: Bool = true, checked: Bool = false, submenu: [DewMenuEntry]? = nil,
              perform: (@MainActor () -> Void)?) {
    self.id = id; self.title = title; self.enabled = enabled; self.checked = checked; self.submenu = submenu
    self.perform = perform
  }

  /// Does what choosing it does. Only for an enabled item without a submenu (`DewMenuEntry.find` says which).
  public func pick() { perform?() }

  public var json: [String: Any] {
    var out: [String: Any] = ["id": id, "title": title, "enabled": enabled, "checked": checked]
    if let submenu { out["submenu"] = submenu.map(\.json) }
    return out
  }

  /// The listing for a person or an agent to read, one item a line, a submenu's indented under it.
  public static func text(_ entries: [DewMenuEntry], indent: String = "  ") -> String {
    entries.map { entry in
      var line = "\(indent)\(entry.id)  \(entry.title)"
      if entry.checked { line += " ✓" }
      if entry.submenu != nil { line += " ›" }
      if !entry.enabled { line += " (disabled)" }
      if let submenu = entry.submenu, !submenu.isEmpty { line += "\n" + text(submenu, indent: indent + "  ") }
      return line
    }.joined(separator: "\n")
  }

  // MARK: Reading menus

  /// A Dew menu's entries, from the items it's drawn from (`DewMenuContent`).
  public static func entries(_ items: [DewMenuItem], prefix: String = "") -> [DewMenuEntry] {
    var out: [DewMenuEntry] = []
    func add(_ items: [DewMenuItem]) {
      for item in items {
        let id = prefix + String(out.count + 1)
        switch item.kind {
        case .action(let action):
          out.append(DewMenuEntry(id: id, title: item.title, enabled: item.enabled, checked: item.checked, perform: action))
        case .submenu(let children):
          out.append(DewMenuEntry(id: id, title: item.title, enabled: item.enabled, checked: item.checked,
                                  submenu: entries(children, prefix: id + "."), perform: nil))
        case .divider: break
        case .section(let children): add(children)
        }
      }
    }
    add(items)
    return out
  }

  /// An AppKit menu's, as it would show (its items validated first, as opening does); each picked with
  /// `performActionForItem(at:)`, as choosing it does, or `fallback` for an item with no action of its own. `skipFirst`:
  /// a pull-down button's first item, its title, which its menu doesn't show.
  public static func entries(_ menu: NSMenu, prefix: String = "", skipFirst: Bool = false, enabled: Bool = true,
                             fallback: ((NSMenuItem) -> Void)? = nil) -> [DewMenuEntry] {
    // Delegates that fill a menu as it opens (`menuNeedsUpdate`), then AppKit's validation.
    menu.delegate?.menuNeedsUpdate?(menu)
    menu.update()
    var out: [DewMenuEntry] = []
    for (index, item) in menu.items.enumerated() {
      if skipFirst, index == 0 { continue }
      guard !item.isSeparatorItem, !item.isHidden, !item.isSectionHeader else { continue }
      let id = prefix + String(out.count + 1)
      let title = item.title.isEmpty ? (item.attributedTitle?.string ?? "") : item.title
      let on = enabled && item.isEnabled
      if let submenu = item.submenu {
        out.append(DewMenuEntry(id: id, title: title, enabled: on, checked: item.state == .on,
                                submenu: entries(submenu, prefix: id + ".", enabled: on, fallback: fallback), perform: nil))
        continue
      }
      nonisolated(unsafe) let item = item
      nonisolated(unsafe) let menu = menu
      out.append(DewMenuEntry(id: id, title: title, enabled: on, checked: item.state == .on, perform: {
        if item.action == nil, let fallback { fallback(item); return }
        guard let index = menu.items.firstIndex(where: { $0 === item }) else { return }
        menu.performActionForItem(at: index)
      }))
    }
    return out
  }

  /// A pop-up or pull-down button's: a pick selects the item (a pop-up) and sends the button's action, as a choice in
  /// its open menu does, so its bindings and a `Picker`'s selection follow.
  public static func entries(of popUp: NSPopUpButton) -> [DewMenuEntry] {
    guard let menu = popUp.menu, let cell = popUp.cell as? NSPopUpButtonCell else { return [] }
    if popUp.pullsDown, let filler = swiftUIFiller(of: popUp, menu: menu) {
      _ = filler.perform(fillSelector, with: cell, with: menu)
    }
    return entries(menu, skipFirst: popUp.pullsDown, enabled: popUp.isEnabled) { item in
      if !popUp.pullsDown { popUp.select(item) }
      popUp.sendAction(popUp.action, to: popUp.target)
    }
  }

  /// A SwiftUI `.borderlessButton` `Menu` (an AppKit pull-down SwiftUI subclasses) fills its menu only as the click shows
  /// it, from its coordinator, the menu's delegate, in `popUpButtonCell:willShowMenu:` (not `menuNeedsUpdate:` or
  /// `menuWillOpen:`, seen 2026-11-06). It isn't public, so it's only asked when the button and its coordinator are
  /// SwiftUI's and the method takes what it took then (a cell and a menu, returning nothing). Otherwise the menu stays
  /// empty, can't be listed, and a click is refused as before.
  static func swiftUIFiller(of popUp: NSPopUpButton, menu: NSMenu) -> NSObject? {
    guard let filler = menu.delegate as? NSObject, isSwiftUI(type(of: popUp)), isSwiftUI(type(of: filler)),
          let method = class_getInstanceMethod(type(of: filler), fillSelector),
          let encoding = method_getTypeEncoding(method), String(cString: encoding) == fillEncoding else { return nil }
    return filler
  }

  static let fillSelector = NSSelectorFromString("popUpButtonCell:willShowMenu:")
  static let fillEncoding = "v32@0:8@16@24"

  static func isSwiftUI(_ type: AnyClass) -> Bool {
    Bundle(for: type).bundleIdentifier == "com.apple.SwiftUI"
  }

  // MARK: Finding one

  public enum Match {
    case found(DewMenuEntry, path: [String])
    /// Nothing by that name; titles with it in them, to suggest.
    case none(suggestions: [String])
    case ambiguous([String])
    /// A bare id: what it is now, to pick with its title (`3:Rename`).
    case needsTitle(String)
    /// An id whose item has another title now: the menu changed since it was listed.
    case changed(expected: String, now: String)
  }

  /// The item `query` names: its title, titles down to a submenu's item ("Color > Blue", or `›`), or its id with its title
  /// ("2.1:Blue"). Titles are matched whole, case aside and without a trailing "…": never by part, which could run
  /// "Delete Profile" for "profile".
  public static func find(_ query: String, in entries: [DewMenuEntry]) -> Match {
    let query = query.trimmingCharacters(in: .whitespaces)
    let idPattern = #"^\d+(\.\d+)*"#
    if let range = query.range(of: idPattern + ":", options: .regularExpression) {
      let id = String(query[range].dropLast())
      let title = String(query[range.upperBound...])
      guard let (entry, path) = entry(id: id, in: entries) else { return .none(suggestions: suggestions(title, in: entries)) }
      guard normalized(entry.title) == normalized(title) else { return .changed(expected: title, now: "\(entry.id):\(entry.title)") }
      return .found(entry, path: path)
    }
    let parts = query.components(separatedBy: CharacterSet(charactersIn: ">›")).map { $0.trimmingCharacters(in: .whitespaces) }
    guard !parts.contains(where: \.isEmpty) else { return .none(suggestions: []) }
    var level = entries
    var path: [String] = []
    for (index, part) in parts.enumerated() {
      let hits = level.filter { normalized($0.title) == normalized(part) }
      if hits.count > 1 { return .ambiguous(hits.map { "\($0.id):\($0.title)" }) }
      guard let hit = hits.first else {
        if parts.count == 1, query.range(of: idPattern + "$", options: .regularExpression) != nil,
           let (entry, _) = entry(id: query, in: entries) {
          return .needsTitle("\(entry.id):\(entry.title)")
        }
        return .none(suggestions: suggestions(part, in: entries))
      }
      path.append(hit.title)
      if index == parts.count - 1 { return .found(hit, path: path) }
      level = hit.submenu ?? []
    }
    return .none(suggestions: [])
  }

  static func entry(id: String, in entries: [DewMenuEntry]) -> (DewMenuEntry, [String])? {
    var level = entries
    var path: [String] = []
    var found: DewMenuEntry?
    for part in id.split(separator: ".") {
      guard let entry = level.first(where: { $0.id.split(separator: ".").last == part }) else { return nil }
      path.append(entry.title)
      found = entry
      level = entry.submenu ?? []
    }
    return found.map { ($0, path) }
  }

  /// Titles with `part` in them, as paths to pick by: suggested, never picked.
  static func suggestions(_ part: String, in entries: [DewMenuEntry]) -> [String] {
    let wanted = normalized(part)
    guard !wanted.isEmpty else { return [] }
    return flattened(entries).filter { normalized($0.0.title).contains(wanted) }.map { $0.1.joined(separator: " > ") }
  }

  static func flattened(_ entries: [DewMenuEntry], under path: [String] = []) -> [(DewMenuEntry, [String])] {
    entries.flatMap { entry in [(entry, path + [entry.title])] + flattened(entry.submenu ?? [], under: path + [entry.title]) }
  }

  static func normalized(_ title: String) -> String {
    var text = title.lowercased().trimmingCharacters(in: .whitespaces)
    for tail in ["…", "..."] where text.hasSuffix(tail) { text.removeLast(tail.count) }
    return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}
