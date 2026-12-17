import Foundation

/// What has keyboard focus when a key event arrives. Built by the AppKit monitor from `NSApp.keyWindow` /
/// `firstResponder` (tests construct it directly).
public struct KeyboardFocusSnapshot: Sendable, Equatable {
  public enum Window: Sendable, Equatable {
    /// The main Dew window.
    case main
    /// A pop-out mini-window showing `tabID`.
    case miniWindow(tabID: UUID)
    /// Any other window (settings sheet, DevTools, HTML5 fullscreen video…). `htmlFullscreenTabID` is set for a
    /// page's fullscreen window (the PiP shortcut still works there).
    case other(htmlFullscreenTabID: UUID?)
    /// No key window.
    case none
  }

  public enum Responder: Sendable, Equatable {
    /// A page web view of the given area.
    case webContent(FocusArea)
    /// The window itself (or a non-text native view): "app chrome".
    case window
    /// A native text field. `isCommandBar` for the Lazy Search field (with its emptiness).
    case textField(isCommandBar: Bool, isEmpty: Bool)
    /// The find bar's field (a page's, a mini-window's or a Peek's): typed in like a field of that page, not like Dew's
    /// own fields. Chrome's reserved shortcuts run before it, and a ⌘ key it leaves alone runs Dew's shortcut as one a
    /// page's field passed on (`KeyEventPipeline.handleFindFieldKeyDown`), as in Chrome's find bar.
    case findField
    /// A DevTools (inspector) view: its keys are its own, but for those `KeyEventPipeline` step 6 runs before it (⌥⌘I,
    /// ⌥⌘J; docked beside a page also the keys that run before a page's typing, and ⌘Q). A ⌘ key it passes on reaches
    /// Dew's shortcuts after it.
    case devTools
    /// An extension popup hosted in the side panel.
    case extensionPopup

    /// One of Dew's native text fields, the find bar's included (its typing has an undo manager).
    public var isNativeField: Bool {
      switch self {
      case .textField, .findField: return true
      case .webContent, .window, .devTools, .extensionPopup: return false
      }
    }
  }

  public var window: Window
  public var responder: Responder
  /// The responding web view has an editable element focused (always, for the find bar's field).
  public var editableFocused: Bool
  /// The native text field is the right panel's Ask Dew box: Ask Dew's keys with ⌘ close the panel from it
  /// (`KeyEventPipeline` step 9c).
  public var isAskDewField: Bool
  /// The responding page's focus is a video or audio element, or a player holding one (`BrowserState.isMediaFocused`):
  /// the plain keys (no ⌘, ⌃ or ⌥) are its (`KeyEventPipeline` step 13b).
  public var mediaFocused: Bool

  public init(window: Window = .main, responder: Responder = .window, editableFocused: Bool = false, isAskDewField: Bool = false,
              mediaFocused: Bool = false) {
    self.window = window; self.responder = responder; self.editableFocused = editableFocused; self.isAskDewField = isAskDewField
    self.mediaFocused = mediaFocused
  }

  public var isWebContent: Bool { if case .webContent = responder { return true }; return false }
  public var miniWindowTabID: UUID? { if case .miniWindow(let id) = window { return id }; return nil }
}
