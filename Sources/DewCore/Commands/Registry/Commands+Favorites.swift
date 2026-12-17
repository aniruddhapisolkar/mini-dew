import Foundation

extension Commands {
  /// Favorites: add the main page, remove the open favorite, add one from the picker.
  static var favorites: [CommandDefinition] {
    [
      CommandDefinition(.addPageToFavorites, row: { env in
        CommandRow(title: "Add to Favorites", subtitle: "At the top of the sidebar", icon: .symbol("star"),
                   disabled: !(env.context.primaryTabID.map(env.context.canMakeFavorite) ?? false), category: .pages,
                   keywords: "favorite favourite star applet app dock", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.primaryTab), inv.context.canMakeFavorite(tabID) else { return }
        inv.context.makeFavorite(tabID)
      },

      CommandDefinition(.unfavorite, row: { env in
        CommandRow(title: "Remove from Favorites", subtitle: "Keep it as a page of this workspace", icon: .symbol("star.slash"),
                   disabled: !env.context.editsFavorites || !(env.context.primaryTabID.map(env.context.isFavorite) ?? false),
                   category: .pages, keywords: "favorite favourite star applet app dock remove", priority: .low)
      }) { inv in
        guard inv.context.editsFavorites, let tabID = inv.tabID(.primaryTab), inv.context.isFavorite(tabID) else { return }
        inv.context.unfavorite(tabID)
      },

      CommandDefinition(.addFavorite, row: { env in
        CommandRow(title: "Add favorite", subtitle: "A site at the top of the sidebar", icon: .symbol("star"),
                   disabled: !env.context.editsFavorites || env.context.favoritePlacesLeft == 0, category: .pages,
                   keywords: "favorite favourite star applet app dock web apps", priority: .low)
      }) { inv in
        guard inv.context.editsFavorites, inv.context.favoritePlacesLeft > 0 else { return }
        inv.modals.present(.favoritePicker)
      },
    ]
  }

  /// ⌥1–⌥9: opens the current workspace's favorite at that place, like a click on its tile; one for every place a set
  /// keeps (`BrowserLibrary.favoriteCeiling`), past the ninth with no default key. No command-bar row (like ⌘1–⌘9 for
  /// workspaces).
  static var goToFavorites: [CommandDefinition] {
    (0..<BrowserLibrary.favoriteCeiling).map { index in
      CommandDefinition(.goToFavorite(index)) { inv in
        let favorites = inv.context.favoriteIDs
        guard index < favorites.count else { return }
        inv.context.goToFavorite(favorites[index])
      }
    }
  }
}

extension Commands {
  /// The place (0-based) Go to favorite `id` opens; nil for any other command.
  static func favoritePlace(of id: CommandID) -> Int? {
    guard id.rawValue.hasPrefix("goToFavorite") else { return nil }
    return Int(id.rawValue.dropFirst("goToFavorite".count))
  }
}

public extension CommandEnvironment {
  /// Whether `id` is one this Dew offers now: Go to favorite past "Favorite rows" isn't (not listed in Settings ›
  /// Shortcuts, `dew` or Dew Agent's Help, bound to no key); it comes back with the rows.
  func showsCommand(_ id: CommandID) -> Bool {
    guard let place = Commands.favoritePlace(of: id) else { return true }
    return place < BrowserLibrary.favoriteLimit(rows: context.favoriteRows)
  }

  /// The favorite places (0-based) to badge while ⌥ is held: those ⌥ + their number opens once the
  /// badges show (`KeyboardModeState.favoriteBadgePlaces`). The hold is deliberate, so a page's text field doesn't stop
  /// them (chat favorites keep theirs focused; a quick ⌥ + number there still types its character). Only places that
  /// hold a favorite, with the sidebar showing their tiles. None in a native field (the command bar, a rename), behind a
  /// modal, in another window or while the website's shortcuts win; none for a place whose shortcut an earlier command
  /// takes (⌥5 / ⌥6 on a German layout: the last-accessed pages).
  func favoriteShortcutPlaces() -> Set<Int> {
    // A badge is the place's digit: the first nine places at most (`DefaultShortcuts.favoriteDigitKeys`).
    let count = min(context.favoriteIDs.count, DefaultShortcuts.favoriteDigitKeys)
    guard count > 0, favoriteShortcutsAllowed(focusSnapshot) else { return [] }
    let mapping = shortcuts.appMapping
    let pairs = mapping.pairs
    return Set((0..<count).filter { index in
      guard let shortcut = mapping[.goToFavorite(index)]?.first,
            shortcut.modifiers == .option,
            shortcut.key.character == Character("\(index + 1)") else { return false }
      return pairs.first { $0.shortcut == shortcut }?.id == .goToFavorite(index)
    })
  }

  /// ⌥ + a shown number can open a favorite with the keyboard in `snapshot`'s state, a page's text field aside (the hold is
  /// deliberate): with the sidebar showing the tiles, not in another window, a mini-window, a native field (the command
  /// bar, a rename), behind a modal or a popup, or while the website's shortcuts win. Checked when the badges show and
  /// again at the key (`KeyEventPipeline` step 6b): a modal or a mini-window can come up while ⌥ is held, or the sidebar
  /// go.
  func favoriteShortcutsAllowed(_ snapshot: KeyboardFocusSnapshot) -> Bool {
    guard context.chrome.leftPanelShowing else { return false }
    var snapshot = snapshot
    if case .other = snapshot.window { return false }
    snapshot.editableFocused = false
    return strictMappingState(snapshot) == .app
      && shortcutMode(includePanelOverride: true, snapshot: snapshot) != .preferWebsite
  }
}
