import Foundation

/// What Edit ▸ Undo does (and what it's called) where the keyboard is: one item, as Finder's or Mail's "Undo
/// Close Tab", instead of a text-only Undo next to Dew's own. ⌘Z is its key, so the key and the item agree.
public enum EditUndo: Equatable, Sendable {
  /// The responder's own undo (`undo:` down the responder chain): typing in one of Dew's fields ("Undo Typing"), or a
  /// page's field, where Chromium can't say whether there is typing to undo ("Undo", always enabled, as before).
  case responder(title: String)
  /// Dew's undo (`UndoStack`), named after the step it takes back ("Undo Mark as Done").
  case dew(title: String)
  /// Nothing to undo here: "Undo", grayed out.
  case none

  public var title: String {
    switch self {
    case .responder(let title), .dew(let title): return title
    case .none: return "Undo"
    }
  }

  public var isEnabled: Bool { self != .none }

  /// - `snapshot`: where the key window's keyboard is.
  /// - `fieldUndoTitle`: one of Dew's own fields has typing to undo, and its undo manager's title for it; nil otherwise.
  /// - `dewTitle`: `UndoStack.menuTitle` (nil: nothing to undo).
  /// - `byKey`: ⌘Z chose the item, not a click. ⌘Z runs Dew's undo only where the key may
  ///   (`CommandEnvironment.commandZReachesDewUndo`); a click always may.
  /// - `keyReachesDewUndo`: what that says here.
  public static func resolve(snapshot: KeyboardFocusSnapshot, fieldUndoTitle: String?, dewTitle: String?, byKey: Bool,
                             keyReachesDewUndo: Bool) -> EditUndo {
    if let fieldUndoTitle { return .responder(title: fieldUndoTitle) }
    switch snapshot.responder {
    // DevTools takes every key as a page's field does.
    case .devTools: return .responder(title: "Undo")
    case .webContent, .extensionPopup: if snapshot.editableFocused { return .responder(title: "Undo") }
    // The find bar's field is typed in like a page's: its own Undo, never Dew's (a page ⌘W was done with came back).
    case .findField: return .responder(title: "Undo")
    case .window, .textField: break
    }
    guard let dewTitle, !byKey || keyReachesDewUndo else { return .none }
    return .dew(title: dewTitle)
  }
}

public extension CommandEnvironment {
  /// ⌘Z outside a field may be Dew's undo: always where Dew's shortcuts are preferred; where the website's are ("Always
  /// the website", Classic's default), once the page had it first and passed on it. Not in Focus mode while the
  /// website is preferred: the sidebar is hidden there, so a ⌘Z a web app passes on mustn't undo a step the person can't
  /// see.
  func commandZMayUndo(_ snapshot: KeyboardFocusSnapshot) -> Bool {
    shortcutMode(snapshot: snapshot) == .preferDew || !context.chrome.focusMode
  }

  /// ⌘Z, reaching Edit ▸ Undo, may run Dew's undo.
  /// - `pagePassedOnIt`: the key comes after a page (or DevTools, an extension popup, the game) passed on it
  ///   (`KeyboardMonitor.performMenuKeyEquivalent`). The second pass has had it by then and ran Dew's undo or declined
  ///   (a mini-window's or Peek's page, whose shortcuts have no Undo; an HTML fullscreen video; a mini-window asking
  ///   something; Focus mode): the menu doesn't decide again, so never.
  /// - Otherwise AppKit offers it with no page having seen it (one of Dew's fields, the window under a modal): only where
  ///   the window's own shortcuts have Undo on ⌘Z (`guaranteedMappingState`: not a mini-window's or a popup's), never in
  ///   an HTML fullscreen window, and `commandZMayUndo` (or the override key held).
  func commandZReachesDewUndo(_ snapshot: KeyboardFocusSnapshot, pagePassedOnIt: Bool) -> Bool {
    guard !pagePassedOnIt else { return false }
    if case .other(htmlFullscreenTabID: .some) = snapshot.window { return false }
    let commandZ = shortcuts.onLayout(Shortcut("z", .command))
    let undoKeys = shortcuts.mapping(for: guaranteedMappingState(snapshot))[.undoLastAction] ?? []
    let isUndoKey = undoKeys.contains { $0 == commandZ && !shortcuts.isDisabled($0) }
    return isUndoKey && (keyboard.overrideMode || commandZMayUndo(snapshot))
  }

  /// Edit ▸ Undo's key: ⌘Z, unless the person gave ⌘Z to another command (then that command has it, as for the other
  /// standard items: `standardMenuKey`).
  var editUndoMenuKey: Shortcut? {
    let key = Shortcut("z", .command)
    let taken = shortcuts.standardMapping.entries.contains { entry in
      entry.id != .undoLastAction && entry.shortcuts.contains(key)
    }
    return taken ? nil : key
  }
}
