import AppKit

/// Menu-bar description the app renders into `NSApp.mainMenu`. Key equivalents come from the current
/// mapping, so rebuilding after a remap (`ShortcutStore.revision`) keeps menus in sync.
public struct MenuBarModel: Sendable, Equatable {
  /// The Developer menu's Speed slider: its item's id and its control's name.
  public static let speedSlider = "developer.speedSlider"
  public struct Item: Sendable, Equatable, Identifiable {
    public indirect enum Kind: Sendable, Equatable {
      /// Run a Dew command.
      case command(CommandID)
      /// A submenu of these items, under this item's title.
      case submenu([Item])
      /// A control the app draws in the menu itself, by name (the Developer menu's Speed slider,
      /// `MenuBarModel.speedSlider`).
      case control(String)
      /// Standard AppKit action sent to the first responder (`undo:`, `copy:`, `performFindPanelAction:`…).
      case standardAction(String)
      /// Standard system item the app builds itself (About, Hide, Quit, text-editing groups…).
      case system(String)
      case separator
    }
    public var id: String
    public var title: String
    public var kind: Kind
    /// Key equivalent (lowercase character or special key) + modifiers; `nil` = none.
    public var shortcut: Shortcut?
    /// The keyboard pipeline always consumes this key (⌘Q hold-to-quit): don't install it as a real key equivalent.
    /// Other items keep real key equivalents: they fire only when the pipeline passed the key (e.g. ⌘K while a native
    /// text field has focus).
    public var handledByPipeline: Bool
    /// Shows a checkmark (the choice in use, in a submenu of choices).
    public var isChecked: Bool

    public init(id: String, title: String, kind: Kind, shortcut: Shortcut? = nil, handledByPipeline: Bool = false, isChecked: Bool = false) {
      self.id = id; self.title = title; self.kind = kind; self.shortcut = shortcut; self.handledByPipeline = handledByPipeline
      self.isChecked = isChecked
    }

    public static func separator(_ id: String) -> Item { Item(id: id, title: "", kind: .separator) }
  }

  public struct Menu: Sendable, Equatable, Identifiable {
    public var id: String { title }
    public var title: String
    public var items: [Item]
  }

  public var menus: [Menu]
  /// Keys of standard items the app builds inside a system group, by name ("findNext", "findPrevious": the Find group's
  /// ⌘G and ⇧⌘G); a name missing has no key (`CommandEnvironment.standardMenuKey`).
  public var systemKeys: [String: Shortcut]

  public init(menus: [Menu], systemKeys: [String: Shortcut] = [:]) {
    self.menus = menus
    self.systemKeys = systemKeys
  }
}

// MARK: - Patching a built menu

public extension MenuBarModel {
  /// Whether a menu built from this model can take `other`'s titles and key equivalents in place (`Item.apply(to:)`)
  /// instead of being built again: the same menus with the same items in the same order. A remap only changes
  /// shortcuts; an item added, gone, moved or of another kind needs a new build.
  func canPatch(to other: MenuBarModel) -> Bool {
    systemKeys == other.systemKeys && menus.count == other.menus.count && zip(menus, other.menus).allSatisfy { old, new in
      old.title == new.title && old.items.count == new.items.count && zip(old.items, new.items).allSatisfy { $0.sameSlot(as: $1) }
    }
  }
}

public extension MenuBarModel.Item {
  /// A command or standard-action item: one menu item that shows this item's title and shortcut. The other kinds are
  /// built by the app from their kind (a system item's own keys, a separator).
  var takesTitleAndShortcut: Bool {
    switch kind {
    case .command, .standardAction: return true
    case .system, .separator, .submenu, .control: return false
    }
  }

  /// The same place in the menu: same id, kind, pipeline flag and checkmark; a system item or a submenu also the
  /// same title and key (the app builds it from those, so a new title or key needs a new build).
  func sameSlot(as other: MenuBarModel.Item) -> Bool {
    guard id == other.id, kind == other.kind, handledByPipeline == other.handledByPipeline, isChecked == other.isChecked else { return false }
    return takesTitleAndShortcut || (title == other.title && shortcut == other.shortcut)
  }

  /// Writes this item's title and key equivalent on `item`, made for an item in the same slot: what a new menu item
  /// would get, whatever `item` showed before (a cleared shortcut goes back to a new item's empty key and ⌘ mask).
  /// Only what differs is set, so an unchanged item isn't touched.
  @MainActor
  func apply(to item: NSMenuItem) {
    if item.title != title { item.title = title }
    // A command's checkmark (a standard item's is AppKit's own, set as its menu opens).
    if case .command = kind {
      let state: NSControl.StateValue = isChecked ? .on : .off
      if item.state != state { item.state = state }
    }
    var key = ""
    var mask: NSEvent.ModifierFlags = .command
    var localizes = true
    if !handledByPipeline, let shortcut, !shortcut.isFake {
      (key, mask) = shortcut.menuKeyEquivalent
      // The shortcut is already the key pressed on the active layout (`ShortcutStore.keycap`), rewritten when it
      // changes: AppKit mustn't move it again (macOS 12's localization would, for some layouts).
      localizes = false
    }
    if item.keyEquivalent != key { item.keyEquivalent = key }
    if item.keyEquivalentModifierMask != mask { item.keyEquivalentModifierMask = mask }
    if item.allowsAutomaticKeyEquivalentLocalization != localizes { item.allowsAutomaticKeyEquivalentLocalization = localizes }
  }
}

public extension Shortcut {
  /// The key equivalent and modifier mask a menu item needs to show this shortcut and answer it. AppKit reads ⇧ on a
  /// letter from the key's case and ignores it in the mask: a lowercase "w" with ⇧⌘ shows ⌘W and answers ⌘W, not ⇧⌘W
  /// (File › Close Window did, and a ⌘W offered to the menu bar closed the window). So a letter with ⇧ is its capital.
  var menuKeyEquivalent: (key: String, mask: NSEvent.ModifierFlags) {
    var mask: NSEvent.ModifierFlags = []
    if modifiers.contains(.command) { mask.insert(.command) }
    if modifiers.contains(.shift) { mask.insert(.shift) }
    if modifiers.contains(.option) { mask.insert(.option) }
    if modifiers.contains(.control) { mask.insert(.control) }
    if modifiers.contains(.function) { mask.insert(.function) }
    return (MenuBarModel.keyEquivalent(String(key.character), shift: modifiers.contains(.shift)), mask)
  }
}

public extension MenuBarModel {
  /// `character` as a menu item's key equivalent: lowercase, or a letter's capital with ⇧ (`Shortcut.menuKeyEquivalent`),
  /// when that is one character (ß's is "SS").
  static func keyEquivalent(_ character: String, shift: Bool) -> String {
    let lower = character.lowercased(), upper = lower.uppercased()
    return shift && upper != lower && upper.count == 1 ? upper : lower
  }
}

public extension CommandEnvironment {
  /// Current menu bar. Text-editing groups (Undo/Redo, Cut/Copy/Paste, Find, Spelling…) are `system` placeholders the
  /// app expands with the standard AppKit items. File has New Window (⌘N) and Close Window (⇧⌘W) but no Save/Close on
  /// ⌘S / ⌘W (⌘W is done with the page, never closing a window).
  func menuBarModel() -> MenuBarModel {
    func commandItem(_ id: CommandID, _ title: String, handledByPipeline: Bool = false) -> MenuBarModel.Item {
      MenuBarModel.Item(id: id.rawValue, title: title, kind: .command(id), shortcut: shortcuts.displayShortcut(for: id), handledByPipeline: handledByPipeline)
    }
    // Developer mode's menu (`DeveloperMode`), before Window: only while it's on. Its first item's title follows the page
    // in front when the menu opens (`MenuBarBuilder.validateMenuItem`), not on every page switch.
    // Speed (`DeveloperSpeed`): its slider (which shows the speed itself, so the menu bar isn't built again as it's
    // dragged) and "Slow the whole clock" under it, checked while on.
    var wholeClock = commandItem(DeveloperSpeed.wholeClockCommandID, "Slow the whole clock")
    wholeClock.isChecked = context.developerSlowsWholeClock
    let speeds: [MenuBarModel.Item] = [MenuBarModel.Item(id: MenuBarModel.speedSlider, title: "Speed", kind: .control(MenuBarModel.speedSlider)), wholeClock]
    let developer: [MenuBarModel.Menu] = !context.developerMode ? [] : [
      .init(title: "Developer", items: [
        commandItem(.developerRunWithoutDew, DeveloperAction.runWithoutDew.title(runsWithoutDew: false)),
        .separator("developer.sep1"),
        commandItem(.developerExtensions, DeveloperAction.extensions.title(runsWithoutDew: false)),
        .separator("developer.sep2"),
        commandItem(.developerCopyPageReport, DeveloperAction.copyPageReport.title(runsWithoutDew: false)),
        .separator("developer.sep3"),
        commandItem(.developerReplayIntro, DeveloperAction.replayIntro.title(runsWithoutDew: false)),
        .separator("developer.sep4"),
      ] + speeds),
    ]
    return MenuBarModel(menus: [
      .init(title: "Dew", items: [
        .init(id: "about", title: "About Dew", kind: .system("about")),
        commandItem(.openAcknowledgements, "Acknowledgements"),
        commandItem(.checkForUpdates, "Check for updates"),
        .separator("app.sep1"),
        commandItem(.accountPreferences, "Settings…"),
        .separator("app.sep2"),
        .init(id: "services", title: "Services", kind: .system("services")),
        .separator("app.sep3"),
        .init(id: "hide", title: "Hide Dew", kind: .system("hide"), shortcut: standardMenuKey(Shortcut("h", .command))),
        .init(id: "hideOthers", title: "Hide Others", kind: .system("hideOthers"), shortcut: standardMenuKey(Shortcut("h", [.command, .option]))),
        .init(id: "showAll", title: "Show All", kind: .system("showAll")),
        .separator("app.sep4"),
        // ⌘Q is intercepted by the pipeline (hold / double-tap to quit).
        .init(id: "quit", title: "Quit Dew", kind: .system("quit"), shortcut: Shortcut("q", .command), handledByPipeline: true),
      ]),
      .init(title: "File", items: [
        commandItem(.newPage, "New Tab"),
        commandItem(.newWindow, "New Window"),
        commandItem(.newPrivateWindow, "New Private Window"),
        commandItem(.closeWindow, "Close Window"),
        .separator("file.sep1"),
        commandItem(.printPage, "Print"),
      ]),
      .init(title: "Edit", items: [
        .init(id: "undoRedo", title: "Undo/Redo", kind: .system("undoRedo")),
        .separator("edit.sep1"),
        .init(id: "pasteboard", title: "Cut/Copy/Paste", kind: .system("pasteboard")),
        .init(id: "pasteAndMatchStyle", title: "Paste & Match Style", kind: .command(.pasteAndMatchStyle), shortcut: standardMenuKey(Shortcut("v", [.command, .option, .shift]))),
        .init(id: "pasteWithoutFormatting", title: "Paste without formatting", kind: .command(.pasteAndMatchStyle), shortcut: standardMenuKey(Shortcut("v", [.command, .shift]))),
        .init(id: "selectAll", title: "Select All", kind: .standardAction("selectAll:"), shortcut: Shortcut("a", .command)),
        .separator("edit.sep2"),
        // Find → startFind(active tab), on Find in page's keys; Find Next/Previous → start find + next/previous match.
        .init(id: "find", title: "Find", kind: .system("find"), shortcut: shortcuts.displayShortcut(for: .findText)),
        .init(id: "spelling", title: "Spelling and Grammar", kind: .system("spelling")),
        .init(id: "substitutions", title: "Substitutions", kind: .system("substitutions")),
        .init(id: "transformations", title: "Transformations", kind: .system("transformations")),
        .init(id: "speech", title: "Speech", kind: .system("speech")),
        .separator("edit.sep3"),
        .init(id: "emoji", title: "Emoji & Symbols", kind: .command(.showEmojiPicker), shortcut: Shortcut(" ", [.command, .control])),
      ]),
      .init(title: "View", items: [
        // The zoom group: a way to zoom out where the keyboard has none.
        commandItem(.zoomReset, "Actual Size"),
        commandItem(.zoomIn, "Zoom In"),
        commandItem(.zoomOut, "Zoom Out"),
        commandItem(.fitPageWidth, "Fit Page Width"),
        .separator("view.sep1"),
        .init(id: "fullScreen", title: "Enter Full Screen", kind: .command(.windowFullscreen), shortcut: shortcuts.displayShortcut(for: .windowFullscreen)),
      ]),
      .init(title: "History", items: [
        commandItem(.lazySearchHistory, "Show History"),
        commandItem(.toggleDownloadsManager, "Downloads"),
      ]),
      .init(title: "Bookmarks", items: [
        commandItem(.savePage, "Bookmark This Tab"),
        commandItem(.showShelves, "Show Bookmarks"),
        commandItem(.searchShelves, "Search Bookmarks"),
        .separator("bookmarks.import"),
        commandItem(.importBookmarks, "Import Bookmarks…"),
        commandItem(.exportShelves, "Export Bookmarks…"),
      ]),
      .init(title: "Commands", items: [
        commandItem(.lazySearchCommands, "Command Line"),
      ]),
    ] + developer + [
      .init(title: "Window", items: [
        .init(id: "window", title: "Window", kind: .system("window")),
        .separator("window.sep1"),
        commandItem(.showTaskManager, "Task Manager"),
      ]),
      .init(title: "Help", items: [
        commandItem(.showHelp, "Dew Help"),
      ]),
    ], systemKeys: [
      "undo": editUndoMenuKey,
      "findNext": standardMenuKey(Shortcut("g", .command)),
      "findPrevious": standardMenuKey(Shortcut("g", [.command, .shift])),
    ].compactMapValues { $0 })
  }

  /// A standard menu item's key (Hide ⌘H, Find Next ⌘G…), unless the person's shortcuts give it to one of Dew's
  /// commands: then the item has none, so their command runs, also while a page's field is typed in (where the menu is
  /// asked first). Menu keys follow remaps.
  func standardMenuKey(_ key: Shortcut) -> Shortcut? {
    let taken = shortcuts.standardMapping.entries.contains { $0.shortcuts.contains(key) }
    return taken ? nil : key
  }
}

public extension CommandEnvironment {
  /// Run a menu item's command. `keyEvent` is the key-down that triggered it (nil for mouse clicks).
  func performMenuCommand(_ id: CommandID, keyEvent: KeyEvent?) {
    run(id, keyboardShortcut: keyEvent != nil, source: keyEvent != nil ? .shortcut : .menu)
  }

  /// A command item is grayed out (and its key equivalent left to the pipeline) when its command-bar row is: zoom
  /// with no page, Print with no page. Commands without a row stay enabled.
  func isMenuCommandEnabled(_ id: CommandID) -> Bool {
    registry[id]?.row?(self)?.disabled != true
  }
}
