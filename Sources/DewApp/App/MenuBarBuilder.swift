import AppKit
import DewCore

/// Renders the command system's `MenuBarModel` into `NSApp.mainMenu`. Command items run through
/// `CommandEnvironment.performMenuCommand`; `system` placeholders expand to the standard AppKit items (text editing,
/// Services, Window). When the shortcut mapping changes (`ShortcutStore.revision`) the items already in the menu take
/// their new titles and key equivalents in place; the whole tree is built again only when the items themselves change
/// (`MenuBarModel.canPatch`). `DEW_MENU_REBUILD_ALWAYS=1` builds it again on every change, as before.
@MainActor
final class MenuBarBuilder: NSObject, NSMenuItemValidation, NSMenuDelegate {
  let env: CommandEnvironment
  /// Target for the app's own items (Find, Import).
  weak var appTarget: AppDelegate?
  /// The last build: its model, whether it had What's New, and the menu it made.
  private var built: (model: MenuBarModel, hasWhatsNew: Bool, menu: NSMenu)?
  /// The last build's command and standard-action items, by model item id.
  private var modelItems: [String: NSMenuItem] = [:]
  /// The keys of the standard items inside system groups for the build under way (`MenuBarModel.systemKeys`).
  private var systemKeys: [String: Shortcut] = [:]

  static let rebuildAlways = ProcessInfo.processInfo.environment["DEW_MENU_REBUILD_ALWAYS"] == "1"
  /// The Developer menu's Speed slider: brought up to date as the menu opens.
  private weak var speedSlider: SpeedMenuSlider?

  init(env: CommandEnvironment, appTarget: AppDelegate) {
    self.env = env
    self.appTarget = appTarget
  }

  /// Installs the menu and keeps it in sync with remaps (idempotent).
  func install() {
    guard built == nil else { return }
    NSApp.mainMenu = build()
    observeRevision()
  }

  private func observeRevision() {
    // The keys a menu shows also hang on the single-key switch and "When shortcuts clash" (`ShortcutStore.hintShortcut`).
    withObservationTracking {
      _ = env.shortcuts.revision
      _ = env.settings.settings.shortcutPreference
      _ = env.settings.settings.enableSingleKeyShortcuts
      // Developer mode's menu comes and goes with its switch (its titles are read when it opens: `validateMenuItem`), and
      // shows Speed's checkbox (a person's choice, `DeveloperSpeed`; the slider shows the speed itself, `SpeedMenuSlider`).
      _ = env.context.developerMode
      _ = env.context.developerSlowsWholeClock
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self else { return }
          self.refresh()
          self.observeRevision()
        }
      }
    }
  }

  /// After a remap: patches the menu in place when it can, else builds it again.
  private func refresh() {
    let model = env.menuBarModel()
    if !Self.rebuildAlways, let built, NSApp.mainMenu === built.menu, built.hasWhatsNew == (appTarget?.hasWhatsNew == true),
       built.model.canPatch(to: model), patch(model) {
      self.built = (model, built.hasWhatsNew, built.menu)
      return
    }
    NSApp.mainMenu = build(model)
  }

  /// Writes the model's titles and key equivalents on the items the last build made; false when one is missing.
  private func patch(_ model: MenuBarModel) -> Bool {
    let entries = model.menus.flatMap(\.items).filter(\.takesTitleAndShortcut)
    guard entries.allSatisfy({ modelItems[$0.id] != nil }) else { return false }
    for entry in entries { entry.apply(to: modelItems[entry.id]!) }
    return true
  }

  func build() -> NSMenu { build(env.menuBarModel()) }

  private func build(_ model: MenuBarModel) -> NSMenu {
    let main = NSMenu()
    modelItems = [:]
    systemKeys = model.systemKeys
    let hasWhatsNew = appTarget?.hasWhatsNew == true
    for menu in model.menus {
      let item = NSMenuItem()
      let submenu = NSMenu(title: menu.title)
      if menu.title == "Developer" { submenu.delegate = self }
      for entry in menu.items { add(entry, to: submenu) }
      if menu.title == "Dew", hasWhatsNew {
        // The notes of recent updates (published builds only).
        let index = submenu.items.firstIndex { $0.representedObject as? String == CommandID.checkForUpdates.rawValue }
        let whatsNew = NSMenuItem(title: "What's New", action: #selector(AppDelegate.showWhatsNew(_:)), keyEquivalent: "")
        whatsNew.target = appTarget
        submenu.insertItem(whatsNew, at: index.map { $0 + 1 } ?? min(1, submenu.items.count))
      }
      if menu.title == "File" {
        // Import from other browsers (ImportSystem). SigmaOS has its own row in that import window.
        submenu.addItem(.separator())
        let browserImport = submenu.addItem(withTitle: "Import from Browser", action: #selector(AppDelegate.importFromBrowser(_:)), keyEquivalent: "")
        browserImport.target = appTarget
      }
      item.submenu = submenu
      main.addItem(item)
      switch menu.title {
      case "Window": NSApp.windowsMenu = submenu
      case "Help": NSApp.helpMenu = submenu
      default: break
      }
    }
    built = (model, hasWhatsNew, main)
    return main
  }

  private func add(_ entry: MenuBarModel.Item, to menu: NSMenu) {
    switch entry.kind {
    case .separator:
      menu.addItem(.separator())
    case .command(let id):
      let item = NSMenuItem(title: entry.title, action: #selector(runCommand(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = id.rawValue
      entry.apply(to: item)
      modelItems[entry.id] = item
      menu.addItem(item)
    case .standardAction(let selector):
      let item = NSMenuItem(title: entry.title, action: NSSelectorFromString(selector), keyEquivalent: "")
      entry.apply(to: item)
      modelItems[entry.id] = item
      menu.addItem(item)
    case .system(let name):
      addSystem(name, entry: entry, to: menu)
    case .submenu(let entries):
      let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
      let submenu = NSMenu(title: entry.title)
      for child in entries { add(child, to: submenu) }
      item.submenu = submenu
      menu.addItem(item)
    case .control(let name):
      guard name == MenuBarModel.speedSlider else { return }
      let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
      let slider = SpeedMenuSlider(context: env.context)
      item.view = slider
      speedSlider = slider
      menu.addItem(item)
    }
  }

  /// The Developer menu opens: its slider shows the speed now (set from the command bar too), its title lined up with
  /// the items' (`SpeedMenuSlider.sync`).
  func menuWillOpen(_ menu: NSMenu) {
    speedSlider?.sync(stateColumn: menu.items.contains { $0.state != .off })
  }

  /// Command items follow their command-bar row's state (no page → Zoom In / Out / Actual Size and Print grayed). Undo
  /// and developer mode's Run this page without Dew take the title of what they do here.
  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    if item.action == #selector(editUndo(_:)) {
      let undo = editUndo()
      item.title = undo.title
      return undo.isEnabled
    }
    guard item.action == #selector(runCommand(_:)), let raw = item.representedObject as? String else { return true }
    if raw == CommandID.developerRunWithoutDew.rawValue {
      // What a press does on the page in front, read as the menu opens.
      item.title = DeveloperAction.runWithoutDew.title(runsWithoutDew: env.context.activePageRunsWithoutDew)
    }
    return env.isMenuCommandEnabled(CommandID(rawValue: raw))
  }

  // MARK: Edit ▸ Undo

  /// Set while `KeyboardMonitor` offers a key the page passed on to the menu: the menu runs it as the key, not a click,
  /// and Undo leaves Dew's undo to the second pass that came first (`commandZReachesDewUndo`).
  static var offeringKeyEquivalent = false

  /// ⌘Z itself: AppKit asking the menu for that key equivalent (the current event stays the last one taken from the queue,
  /// so another key pressed before the menu was clicked doesn't count).
  private static func isCommandZ(_ event: NSEvent) -> Bool {
    event.type == .keyDown && event.modifierFlags.intersection(.deviceIndependentFlagsMask).intersection([.command, .shift, .option, .control]) == .command
      && event.charactersIgnoringModifiers?.lowercased() == "z"
  }

  /// What Undo does where the keyboard is now (`EditUndo.resolve`).
  private func editUndo() -> EditUndo {
    let snapshot = env.focusSnapshot
    let byKey = Self.offeringKeyEquivalent || NSApp.currentEvent.map(Self.isCommandZ) == true
    var fieldUndoTitle: String?
    // Dew's own fields (the command bar, Rename, Settings) and the find bar's: their typing, while there is any to undo.
    if snapshot.responder.isNativeField, let manager = NSApp.keyWindow?.firstResponder?.undoManager, manager.canUndo {
      fieldUndoTitle = manager.undoMenuItemTitle
    }
    return EditUndo.resolve(snapshot: snapshot, fieldUndoTitle: fieldUndoTitle, dewTitle: (env.context as? AppState)?.undoStack.menuTitle,
                            byKey: byKey,
                            keyReachesDewUndo: env.commandZReachesDewUndo(snapshot, pagePassedOnIt: Self.offeringKeyEquivalent))
  }

  @objc private func editUndo(_ sender: NSMenuItem) {
    switch editUndo() {
    case .responder:
      // The field's or page's own `undo:`, down the responder chain from the key window's first responder.
      NSApp.sendAction(Selector(("undo:")), to: nil, from: sender)
    case .dew:
      let event = NSApp.currentEvent
      env.performMenuCommand(.undoLastAction, keyEvent: event?.type == .keyDown ? event.map(KeyEvent.init) : nil)
    case .none:
      break
    }
  }

  @objc private func runCommand(_ sender: NSMenuItem) {
    guard let raw = sender.representedObject as? String else { return }
    let id = CommandID(rawValue: raw)
    let event = NSApp.currentEvent
    env.performMenuCommand(id, keyEvent: event?.type == .keyDown ? event.map(KeyEvent.init) : nil)
  }

  // MARK: System groups

  private func addSystem(_ name: String, entry: MenuBarModel.Item, to menu: NSMenu) {
    func item(_ title: String, _ action: Selector?, _ key: String = "", _ mask: NSEvent.ModifierFlags = [.command], target: AnyObject? = nil) {
      let i = menu.addItem(withTitle: title, action: action, keyEquivalent: MenuBarModel.keyEquivalent(key, shift: mask.contains(.shift)))
      if !key.isEmpty { i.keyEquivalentModifierMask = mask }
      i.target = target
    }
    /// A standard item on the model's key for it (none when the person gave that key to a command).
    func keyed(_ title: String, _ action: Selector?, _ shortcut: Shortcut?, in menu: NSMenu, target: AnyObject? = nil) -> NSMenuItem {
      let i = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
      if let shortcut, !shortcut.isFake {
        (i.keyEquivalent, i.keyEquivalentModifierMask) = shortcut.menuKeyEquivalent
      }
      i.target = target
      return i
    }
    func submenu(_ title: String, _ items: [(String, Selector, String, NSEvent.ModifierFlags)]) {
      let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      let sub = NSMenu(title: title)
      for (t, action, key, mask) in items {
        let i = sub.addItem(withTitle: t, action: action, keyEquivalent: MenuBarModel.keyEquivalent(key, shift: mask.contains(.shift)))
        if !key.isEmpty { i.keyEquivalentModifierMask = mask }
      }
      parent.submenu = sub
      menu.addItem(parent)
    }
    switch name {
    case "about":
      item(entry.title, #selector(AppDelegate.showAboutPanel(_:)), target: appTarget)
    case "services":
      let parent = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
      let services = NSMenu(title: entry.title)
      parent.submenu = services
      NSApp.servicesMenu = services
      menu.addItem(parent)
    case "hide":
      _ = keyed(entry.title, #selector(NSApplication.hide(_:)), entry.shortcut, in: menu)
    case "hideOthers":
      _ = keyed(entry.title, #selector(NSApplication.hideOtherApplications(_:)), entry.shortcut, in: menu)
    case "showAll":
      item(entry.title, #selector(NSApplication.unhideAllApplications(_:)))
    case "quit":
      // ⌘Q is the pipeline's (hold / double-tap); a real key equivalent would bypass it.
      item(entry.title, #selector(NSApplication.terminate(_:)))
    case "undoRedo":
      // One Undo: typing in a field, else Dew's last step ("Undo Mark as Done"), grayed out with neither (`EditUndo`).
      let undo = keyed("Undo", #selector(editUndo(_:)), systemKeys["undo"], in: menu, target: self)
      undo.allowsAutomaticKeyEquivalentLocalization = false
      item("Redo", Selector(("redo:")), "z", [.command, .shift])
    case "pasteboard":
      item("Cut", #selector(NSText.cut(_:)), "x")
      item("Copy", #selector(NSText.copy(_:)), "c")
      item("Paste", #selector(NSText.paste(_:)), "v")
    case "find":
      let parent = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
      let sub = NSMenu(title: "Find")
      // Find on Find in page's keys, as the person's layout shows them (already the key pressed there, as a command
      // item's): AppKit mustn't move it again. Find Next / Previous on ⌘G / ⇧⌘G unless those are a command's.
      let find = keyed("Find", #selector(AppDelegate.findInPage(_:)), entry.shortcut, in: sub, target: appTarget)
      if entry.shortcut != nil { find.allowsAutomaticKeyEquivalentLocalization = false }
      _ = keyed("Find Next", #selector(AppDelegate.findNext(_:)), systemKeys["findNext"],
                in: sub, target: appTarget)
      _ = keyed("Find Previous", #selector(AppDelegate.findPrevious(_:)), systemKeys["findPrevious"], in: sub, target: appTarget)
      parent.submenu = sub
      menu.addItem(parent)
    case "spelling":
      submenu(entry.title, [
        ("Show Spelling and Grammar", #selector(NSText.showGuessPanel(_:)), ":", .command),
        ("Check Document Now", #selector(NSText.checkSpelling(_:)), "", []),
        ("Check Spelling While Typing", #selector(NSTextView.toggleContinuousSpellChecking(_:)), "", []),
        ("Check Grammar With Spelling", #selector(NSTextView.toggleGrammarChecking(_:)), "", []),
        ("Correct Spelling Automatically", #selector(NSTextView.toggleAutomaticSpellingCorrection(_:)), "", []),
      ])
    case "substitutions":
      submenu(entry.title, [
        ("Show Substitutions", #selector(NSTextView.orderFrontSubstitutionsPanel(_:)), "", []),
        ("Smart Copy/Paste", #selector(NSTextView.toggleSmartInsertDelete(_:)), "", []),
        ("Smart Quotes", #selector(NSTextView.toggleAutomaticQuoteSubstitution(_:)), "", []),
        ("Smart Dashes", #selector(NSTextView.toggleAutomaticDashSubstitution(_:)), "", []),
        ("Smart Links", #selector(NSTextView.toggleAutomaticLinkDetection(_:)), "", []),
        ("Text Replacement", #selector(NSTextView.toggleAutomaticTextReplacement(_:)), "", []),
      ])
    case "transformations":
      submenu(entry.title, [
        ("Make Upper Case", #selector(NSResponder.uppercaseWord(_:)), "", []),
        ("Make Lower Case", #selector(NSResponder.lowercaseWord(_:)), "", []),
        ("Capitalize", #selector(NSResponder.capitalizeWord(_:)), "", []),
      ])
    case "speech":
      submenu(entry.title, [
        ("Start Speaking", #selector(NSTextView.startSpeaking(_:)), "", []),
        ("Stop Speaking", #selector(NSTextView.stopSpeaking(_:)), "", []),
      ])
    case "window":
      item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
      item("Zoom", #selector(NSWindow.performZoom(_:)))
      menu.addItem(.separator())
      item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
    default:
      item(entry.title, nil)
    }
  }
}
