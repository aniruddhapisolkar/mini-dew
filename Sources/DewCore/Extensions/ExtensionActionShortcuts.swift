import Foundation

/// An extension's "Activate the extension" shortcut: its manifest's `_execute_action` command (`_execute_browser_action`,
/// `_execute_page_action` in older manifests), as the suggested key Chrome assigned at install or the key set at
/// dew://extensions/shortcuts. Pressed, it opens or closes the extension's popup, or runs its action when it has none,
/// as a click on its button does.
///
/// Chrome runs these from its toolbar's extensions container, which registers each action's key with the window. Dew's
/// pages have no Chrome toolbar, so nothing registers them and the key would reach the page; Dew runs them itself
/// (`KeyEventPipeline`, step 15). The extension's other commands stay Chromium's (`chrome.commands.onCommand`).
public struct ExtensionActionShortcut: Hashable, Sendable {
  public var extensionID: String
  public var shortcut: Shortcut

  public init(extensionID: String, shortcut: Shortcut) {
    self.extensionID = extensionID
    self.shortcut = shortcut
  }

  /// The command names Chrome runs as a click on the extension's action.
  public static let actionCommandNames: Set<String> = ["_execute_action", "_execute_browser_action", "_execute_page_action"]

  /// One entry of a profile's key bindings, Chrome's `extensions.commands` preference: the key (`"mac:Command+Shift+X"`)
  /// and the extension and command it's bound to.
  public struct BindingEntry: Hashable, Sendable {
    public var key: String
    public var extensionID: String
    public var commandName: String
    public init(key: String, extensionID: String, commandName: String) {
      self.key = key
      self.extensionID = extensionID
      self.commandName = commandName
    }
  }

  /// The action shortcuts among a profile's key bindings: this Mac's (`mac:`) action commands with a key Dew can match.
  /// Named commands, other platforms' keys and keys with no Mac equivalent are left out.
  public static func actionShortcuts(from entries: [BindingEntry]) -> [ExtensionActionShortcut] {
    entries.compactMap { entry in
      guard actionCommandNames.contains(entry.commandName), entry.key.hasPrefix("mac:"),
            let shortcut = shortcut(chromeAccelerator: String(entry.key.dropFirst("mac:".count))) else { return nil }
      return ExtensionActionShortcut(extensionID: entry.extensionID, shortcut: shortcut)
    }
    .sorted { $0.extensionID < $1.extensionID }
  }

  /// A key as Chrome writes it on the Mac (`Command::AcceleratorToString`: "Command+Shift+X", "Ctrl+Alt+Comma"), as a
  /// shortcut. On the Mac, Chrome's "Ctrl" there is ⌃ (a manifest's "Ctrl" was made "Command" before it was stored).
  /// Nil for anything else: no key, two keys, a media key (never an action's) or Insert (no Mac key has it).
  public static func shortcut(chromeAccelerator: String) -> Shortcut? {
    var modifiers: ShortcutModifiers = []
    var key: ShortcutKey?
    for token in chromeAccelerator.split(separator: "+", omittingEmptySubsequences: false).map({ $0.trimmingCharacters(in: .whitespaces) }) {
      switch token {
      case "Command": modifiers.insert(.command)
      case "Ctrl": modifiers.insert(.control)
      case "Alt": modifiers.insert(.option)
      case "Shift": modifiers.insert(.shift)
      default:
        guard key == nil, let named = namedKey(token) else { return nil }
        key = named
      }
    }
    // Chrome takes no action key without ⌘, ⌃ or ⌥.
    guard let key, !modifiers.isDisjoint(with: [.command, .control, .option]) else { return nil }
    return Shortcut(key, modifiers)
  }

  private static func namedKey(_ token: String) -> ShortcutKey? {
    switch token {
    case "Comma": return ShortcutKey(",")
    case "Period": return ShortcutKey(".")
    case "Up": return .upArrow
    case "Down": return .downArrow
    case "Left": return .leftArrow
    case "Right": return .rightArrow
    case "Delete": return .deleteForward
    case "Home": return .home
    case "End": return .end
    case "PageUp": return .pageUp
    case "PageDown": return .pageDown
    case "Space": return .space
    case "Tab": return .tab
    default:
      // A–Z and 0–9: shortcuts match the key's character lowercased (`ShortcutKeyCharacters.label`).
      guard token.count == 1, let character = token.first, character.isASCII,
            character.isUppercase || character.isNumber else { return nil }
      return ShortcutKey(Character(character.lowercased()))
    }
  }
}

/// The action keys of the page in front, kept between key presses: reading them (the profile's key bindings, parsed,
/// then the workspace's active extensions) costs about as much as the rest of a key press, and every key with ⌘, ⌃ or ⌥
/// going to a page asks. Kept while nothing they're made from changed: the same page (its profile), the same workspace,
/// the extensions model's `revision` (installs, updates, Chrome turning one off, scopes) and the engine's
/// `keyBindingsRevision` (a key set or cleared at dew://extensions/shortcuts, a suggested key assigned at install, in
/// any profile). Each is compared at every ask, so a change counts at the next key press.
@MainActor
public final class ExtensionActionShortcutCache {
  public struct Inputs: Equatable, Sendable {
    public var workspace: UUID?
    public var modelRevision: Int
    public var keyBindingsRevision: Int
    public init(workspace: UUID?, modelRevision: Int, keyBindingsRevision: Int) {
      self.workspace = workspace
      self.modelRevision = modelRevision
      self.keyBindingsRevision = keyBindingsRevision
    }
  }

  /// Held weakly: a page that went away never matches a new one made at its address.
  private weak var page: AnyObject?
  private var inputs: Inputs?
  private var shortcuts: [ExtensionActionShortcut] = []
  /// How many times `compute` ran (tests).
  public private(set) var computeCount = 0

  public init() {}

  public func shortcuts(page: AnyObject, inputs: Inputs, compute: () -> [ExtensionActionShortcut]) -> [ExtensionActionShortcut] {
    if self.page === page, self.inputs == inputs { return shortcuts }
    computeCount += 1
    shortcuts = compute()
    self.page = page
    self.inputs = inputs
    return shortcuts
  }
}
