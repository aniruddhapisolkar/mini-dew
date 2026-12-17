import Foundation

/// The "If shortcuts conflict…" preference (`ShortcutMode` lives in `DewCore/Shell`).
public typealias ShortcutModePreference = ShortcutMode.Preference

extension ShortcutMode.Preference: Codable {}

public extension ShortcutMode.Preference {
  var text: String {
    switch self {
    case .preferDew: return "Always Dew"
    case .preferWebsiteInFocusMode: return "Dew (not in Focus)"
    case .preferWebsite: return "Always the website"
    }
  }
}

/// Which mapping applies for the key window: the main window's, a pop-up's in front (a sign-in's, one over a Peek), a
/// mini-window's, or a Peek's in front in the main window or in a mini-window (its own keys, then the app's that work
/// over it: `ShortcutStore.peekMapping`).
public enum ShortcutMappingState: Sendable, Equatable { case app, popup, popout, peek, miniWindowPeek }

/// Inputs of the shortcut-mode computation, gathered by the caller.
public struct ShortcutModeInputs: Sendable {
  public var preference: ShortcutModePreference
  public var overrideMode: Bool
  public var focusMode: Bool
  /// Skip the text-field check: Esc asks which shortcuts apply once the page's field is left.
  public var ignoreTextField: Bool
  public var includePanelOverride: Bool
  public var mappingState: ShortcutMappingState
  /// First responder is a web view (vs. native UI / window).
  public var firstResponderIsWebContent: Bool
  /// That web view has an editable element focused.
  public var webContentEditableFocused: Bool
  /// Left panel or top bar currently showing (peeking at the chrome in focus mode).
  public var chromePeeking: Bool

  public init(preference: ShortcutModePreference, overrideMode: Bool = false, focusMode: Bool = false, ignoreTextField: Bool = false,
              includePanelOverride: Bool = false, mappingState: ShortcutMappingState = .app, firstResponderIsWebContent: Bool = true,
              webContentEditableFocused: Bool = false, chromePeeking: Bool = false) {
    self.preference = preference; self.overrideMode = overrideMode; self.focusMode = focusMode; self.ignoreTextField = ignoreTextField
    self.includePanelOverride = includePanelOverride; self.mappingState = mappingState
    self.firstResponderIsWebContent = firstResponderIsWebContent; self.webContentEditableFocused = webContentEditableFocused
    self.chromePeeking = chromePeeking
  }
}

public extension ShortcutMode.Preference {
  /// The override key, held, gives Dew the keys everywhere. Intentionally not a swap to the other side, which would
  /// send the key to the website where Dew had it already (a page not being typed in, outside Focus mode).
  static func mode(_ inputs: ShortcutModeInputs) -> ShortcutMode {
    inputs.overrideMode ? .preferDew : withoutOverride(inputs)
  }

  /// Which side has the keys with the override key up.
  static func withoutOverride(_ inputs: ShortcutModeInputs) -> ShortcutMode {
    var preference = inputs.preference
    if !inputs.ignoreTextField {
      if inputs.firstResponderIsWebContent {
        if inputs.webContentEditableFocused { preference = .preferWebsite }
      } else {
        return .preferDew
      }
    }
    switch preference {
    case .preferDew: return .preferDew
    // The page first; the second pass runs what it passes on (`KeyEventPipeline.secondPassMatch`).
    case .preferWebsite: return .preferWebsite
    case .preferWebsiteInFocusMode:
      guard inputs.mappingState == .app else { return .preferDew }
      if inputs.includePanelOverride, inputs.focusMode, inputs.chromePeeking { return .preferDew }
      return inputs.focusMode ? .preferWebsite : .preferDew
    }
  }
}

/// Modern (single-key friendly, default) or Classic (all browser-classic ⌘ shortcuts).
public enum ShortcutMappingMode: String, Codable, CaseIterable, Sendable {
  case modern
  /// Saved and synced as the style's old name (Old name: `commands.json`, live sync's `commandsettings` `style`), so
  /// settings saved under it, and earlier builds on the person's other Macs, keep reading it.
  case classic = "traditional"

  /// The style's name: what Settings shows (capitalized), `dew settings` and Dew's tools take and give, and the UI's ids.
  public var name: String {
    switch self {
    case .modern: return "modern"
    case .classic: return "classic"
    }
  }

  public var title: String { name.capitalizingFirstLetter() }

  /// A style by its name (`DewSettings.check` has already turned an old name into it).
  public init?(name: String) {
    guard let mode = Self.allCases.first(where: { $0.name == name }) else { return nil }
    self = mode
  }

  /// The names a style had before, and its name now (Old name: the saved value): what `dew settings` and Dew Agent still
  /// take (`DewSetting.choiceAliases`), and what an undo list saved under an older name reads as (`HelpSettingChange`).
  public static let oldNames: [String: String] = Dictionary(uniqueKeysWithValues: allCases.filter { $0.rawValue != $0.name }
    .map { ($0.rawValue, $0.name) })
}

/// The override modifier: held, Dew has the keys (`ShortcutModePreference.mode`).
public enum OverrideModifier: String, Codable, CaseIterable, Sendable {
  case function, control
  public var flag: ShortcutModifiers { self == .function ? .function : .control }
}
