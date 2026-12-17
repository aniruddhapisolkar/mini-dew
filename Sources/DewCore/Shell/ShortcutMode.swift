/// Which side wins when a key combo is both a Dew shortcut and a website shortcut.
///
/// The key-window / first-responder resolution depends on AppKit and belongs to the shortcut pipeline, so it is not
/// here.
public enum ShortcutMode: Hashable, Sendable {
  case preferDew
  case preferWebsite

  /// The user's persisted shortcut preference. Raw values are stored: they never change.
  public enum Preference: Int, CaseIterable, Hashable, Sendable {
    case preferDew = 1
    /// Chromium's order: Chrome's reserved shortcuts before the page, every other key to the page first, and Dew's
    /// shortcut when the page passes on it (`KeyEventPipeline.secondPass`), ⌘, ⌥ or ⌃; single keys stay the page's.
    /// Classic's default when the style is switched.
    case preferWebsite = -1
    /// Default: prefer Dew, unless in Focus Mode. Modern's style default.
    case preferWebsiteInFocusMode = 0

    public init(mode: ShortcutMode) {
      switch mode {
      case .preferDew: self = .preferDew
      case .preferWebsite: self = .preferWebsite
      }
    }
  }
}
