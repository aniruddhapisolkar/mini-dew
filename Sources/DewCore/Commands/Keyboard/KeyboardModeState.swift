import Foundation
import Observation

/// Live keyboard state: override mode and modifier tracking.
/// The shell observes it for the focus overlay and ⌘-hold hints.
@MainActor
@Observable
public final class KeyboardModeState {
  /// Override modifier (fn/🌐 or ⌃) held: Dew has the keys, whatever the shortcut preference.
  public internal(set) var overrideMode = false

  /// Currently held modifiers (∩ flagsThatMatter).
  public internal(set) var currentModifiers: ShortcutModifiers = [] {
    didSet {
      guard currentModifiers != oldValue else { return }
      let pressed = currentModifiers.subtracting(oldValue)
      if !pressed.isEmpty {
        modifierPresses += 1
        for flag in Self.trackedFlags where pressed.contains(flag) { lastPress[flag] = modifierPresses }
      }
      onCommandPreloadModifiersChanged?()
    }
  }
  /// Counts modifier presses (a key going down): read when something opens, `modifiers(pressedAfter:)` then tells a
  /// modifier pressed since from one still held from before (⌘⇧K's ⇧ as Command line opens).
  @ObservationIgnored public private(set) var modifierPresses = 0
  /// Each modifier's last press, as `modifierPresses` counted it then. Kept after its release.
  @ObservationIgnored private var lastPress: [ShortcutModifiers: Int] = [:]
  private static let trackedFlags: [ShortcutModifiers] = [.command, .control, .option, .shift, .function]

  /// The modifiers of `flags` (by default the ones held now) less those last pressed at or before `presses`, an earlier
  /// `modifierPresses`: one held down since then doesn't count until it's let go and pressed again.
  public func modifiers(_ flags: ShortcutModifiers? = nil, pressedAfter presses: Int) -> ShortcutModifiers {
    let flags = flags ?? currentModifiers
    return flags.subtracting(ShortcutModifiers(Self.trackedFlags.filter { (lastPress[$0] ?? .max) <= presses }))
  }
  /// Invoked when `currentModifiers` changes (owned exclusively by `CommandSystem` to re-evaluate speculative
  /// preloading when `⌥` / `⌘` / `⇧` changes while Lazy Search is open). Never observed by views.
  @ObservationIgnored public var onCommandPreloadModifiersChanged: (@MainActor () -> Void)?
  public internal(set) var currentModifiersTimestamp: TimeInterval = 0
  /// A key went down while the modifiers now held were down (⌥⌫, ⌘←): they made a shortcut, so their release isn't the
  /// first tap of a double-tap (two quick ⌥⌫, a word each, would lock ⌥ Replace in Lazy Search), and holding them on isn't
  /// a hold (the workspace numbers and the ⌥ favorite badges wait for a fresh press). Cleared once all are let go. Set by
  /// the key pipeline, which sees every key Dew handles, also one it takes before other monitors see it.
  @ObservationIgnored public internal(set) var modifiersMadeAChord = false
  /// Current modifiers were held ≥ 0.8 s (long press).
  public internal(set) var modifiersLongPressed = false
  /// Current modifiers equal the previous non-empty flags pressed within 0.3 s (double tap).
  public internal(set) var modifiersDoubleTapped = false
  @ObservationIgnored public internal(set) var lastNonEmptyModifiers: (flags: ShortcutModifiers, timestamp: TimeInterval)?
  /// Increments on every modifier double-tap / long-press edge (Lazy Search locks modifiers on it).
  public internal(set) var modifierLockGestureCount = 0
  @ObservationIgnored public internal(set) var lastLockGestureModifiers: ShortcutModifiers = []

  /// The favorite places (0-based) whose ⌥ number badges are on screen (⌥ held alone 0.8 s; set by the shell from
  /// `CommandEnvironment.favoriteShortcutPlaces`). While they show, ⌥ + a shown number opens that favorite, also from a
  /// page's text field.
  public var favoriteBadgePlaces: Set<Int> = []

  /// Shortcut being recorded in the remap UI (`nil` shortcut = add a new one).
  public var recording: (id: CommandID, shortcut: Shortcut?)? = nil {
    didSet { if recordingRefused != nil { recordingRefused = nil } }
  }
  /// Keys this recording refused (⌘Q: `ShortcutStore.refusal`): its popover says why and it goes on recording. Any
  /// change of `recording` (a key taken, Esc, the popover closing, another slot) clears it.
  public var recordingRefused: Shortcut?
  /// Dew Agent's shortcut card ("Press the shortcut you want"): the next key combination goes here instead of to a command,
  /// nil for Esc, and nothing is written (the card checks it and the person confirms).
  @ObservationIgnored public var capture: (@MainActor (Shortcut?) -> Void)?
  /// Whether a capture is waiting (the card's field shows it).
  public var capturing = false

  public init() {}

  public nonisolated static let longPressInterval: TimeInterval = 0.8
  public nonisolated static let doubleTapInterval: TimeInterval = 0.3
}
