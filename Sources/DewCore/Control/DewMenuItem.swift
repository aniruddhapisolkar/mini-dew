import AppKit

/// A menu item's role (`Menus` draws a destructive one in the danger color).
public enum DewMenuRole: Sendable {
  case destructive, cancel
}

/// One item of a menu that `dew ui` lists and picks from without opening it (`DewBackgroundMenus`): the menu is drawn
/// from these (the AppKit app's `Menus`) and the same list goes to `NSView.opensMenu(_:)`, so what `dew` lists is
/// what the menu shows.
public struct DewMenuItem {
  public enum Kind {
    case action(@MainActor () -> Void)
    case submenu([DewMenuItem])
    case divider
    /// A titled group: its items are listed in the menu's own, as AppKit draws them.
    case section([DewMenuItem])
  }

  public var title: String
  public var systemImage: String?
  public var image: NSImage?
  public var checked = false
  public var enabled = true
  public var role: DewMenuRole?
  public var kind: Kind
  /// A color choice's color: in a row of swatches (`swatches`) the item is a dot of it; its title names it to VoiceOver,
  /// in its tooltip and to `dew ui`.
  public var swatch: NSColor?
  /// A section drawn as one row of color dots (`swatches`), Finder's tags row; lists that don't draw dots show its items
  /// by name.
  public var isSwatchRow = false

  public static func button(_ title: String, systemImage: String? = nil, image: NSImage? = nil, checked: Bool = false,
                            enabled: Bool = true, role: DewMenuRole? = nil, action: @escaping @MainActor () -> Void) -> DewMenuItem {
    DewMenuItem(title: title, systemImage: systemImage, image: image, checked: checked, enabled: enabled, role: role,
                kind: .action(action))
  }

  public static func menu(_ title: String, systemImage: String? = nil, enabled: Bool = true, _ items: [DewMenuItem]) -> DewMenuItem {
    DewMenuItem(title: title, systemImage: systemImage, enabled: enabled, kind: .submenu(items))
  }

  public static func section(_ title: String, _ items: [DewMenuItem]) -> DewMenuItem {
    DewMenuItem(title: title, kind: .section(items))
  }

  public static var divider: DewMenuItem { DewMenuItem(title: "", kind: .divider) }

  /// A color choice for a row of swatches: its name, its color, ticked when it's the one now.
  public static func swatch(_ title: String, color: NSColor, checked: Bool, action: @escaping @MainActor () -> Void) -> DewMenuItem {
    var item = DewMenuItem.button(title, checked: checked, action: action)
    item.swatch = color
    return item
  }

  /// A row of color dots (`swatch` items), titled for VoiceOver and `dew ui`.
  public static func swatches(_ title: String, _ items: [DewMenuItem]) -> DewMenuItem {
    var item = DewMenuItem(title: title, kind: .section(items))
    item.isSwatchRow = true
    return item
  }

  /// A card's split button's ⌄ list, as the needs-you card's (every card's ⌄ the same): the button's own answer first,
  /// ticked, running the button's action, then a line, then its other answers (`more`). A list that already starts with a
  /// ticked row names the answer in its own words (an outside agent's Allow once, an agent's lengths) and stays as it is.
  /// With no other answers there's no list.
  public static func splitList(answer: String, action: @escaping @MainActor () -> Void, more: [DewMenuItem]) -> [DewMenuItem] {
    guard let first = more.first else { return [] }
    if first.checked, case .action = first.kind { return more }
    return [.button(answer, checked: true, action: action), .divider] + more
  }
}
