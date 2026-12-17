import Foundation

/// Decides when the Ask Dew right panel collapses as a window moves to another page or workspace
/// (`Preferences.autoCollapseAskDew`).
///
/// Tracks the `(workspaceID, pageID)` context the panel was opened on (or kept open on while held or while the
/// setting was off). Moving to another page or workspace while the setting is on and nothing holds the panel open
/// collapses it; staying on the same page (re-clicking it, navigating inside it, favoriting or unfavoriting it in
/// place) leaves it alone.
public struct AskDewAutoCollapse: Equatable, Sendable {
  public struct Context: Equatable, Sendable {
    public var workspaceID: UUID?
    public var pageID: UUID?

    public init(workspaceID: UUID?, pageID: UUID?) {
      self.workspaceID = workspaceID
      self.pageID = pageID
    }
  }

  public enum Action: Equatable, Sendable {
    case none
    case collapsePanel
    case collapseExtensionReturn
  }

  /// The page context the panel was opened on (or last settled on while held or while the setting was off).
  public private(set) var openedOn: Context?

  public init(openedOn: Context? = nil) {
    self.openedOn = openedOn
  }

  /// Records the page the panel just opened (or restored) on.
  public mutating func anchor(on context: Context) {
    openedOn = context
  }

  /// Clears any tracked anchor.
  public mutating func reset() {
    openedOn = nil
  }

  /// Evaluates a window's current state and returns whether Ask Dew should collapse now.
  ///
  /// - Parameters:
  ///   - context: the window's current `(workspaceID, mainPaneTabID)`.
  ///   - panelOnAssistant: the right panel is showing or opening on `.assistant`.
  ///   - extensionReturnsToAssistant: an extension side panel is covering an open `.assistant` panel.
  ///   - enabled: `Preferences.autoCollapseAskDew`.
  ///   - heldOpen: something keeps Ask Dew open across switches (welcome card, hint automation, Dew Agent's own
  ///     tool call, active voice recording for Ask Dew, or Set Up with Dew).
  public mutating func evaluate(
    context: Context,
    panelOnAssistant: Bool,
    extensionReturnsToAssistant: Bool = false,
    enabled: Bool,
    heldOpen: Bool
  ) -> Action {
    guard panelOnAssistant || extensionReturnsToAssistant else {
      openedOn = nil
      return .none
    }
    guard let previous = openedOn else {
      openedOn = context
      return .none
    }
    guard previous != context else { return .none }
    guard enabled, !heldOpen else {
      openedOn = context
      return .none
    }
    openedOn = nil
    return panelOnAssistant ? .collapsePanel : .collapseExtensionReturn
  }
}
