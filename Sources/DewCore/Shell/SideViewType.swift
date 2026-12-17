import CoreGraphics

/// A modal hosted in the right panel instead of the modal layer.
/// The modal system lives in the UI layer, so DewCore only carries an identifier.
public enum SideViewModal: Hashable, Sendable {
  /// An extension's toolbar popup docked in the side view.
  case extensionPopup(extensionID: String)
  /// An extension's side panel (`chrome.sidePanel`), shown in the right panel for the page in front.
  case extensionSidePanel(extensionID: String)
  /// Any other modal moved to the side; `screenName` is the modal's screen name.
  case other(screenName: String)

  public var screenName: String {
    switch self {
    case .extensionPopup: return "extensionPopup"
    case .extensionSidePanel: return "extensionSidePanel"
    case .other(let screenName): return screenName
    }
  }
}

/// Content of the right panel (split screen / side views).
///
/// The SF Symbol names are used as-is. Equality compares `.modal` payloads (use `isModal` to treat every `.modal` as
/// equal).
public enum SideViewType: Hashable, Sendable, CaseIterable, RawRepresentable {
  case home
  case sideWebView
  case extensions
  case cheatSheet
  case downloadManager
  case assistant
  case modal(SideViewModal)

  /// The side views in order (modal excluded).
  public static var allCases: [SideViewType] {
    [.home, .sideWebView, .assistant, .cheatSheet, .extensions, .downloadManager]
  }

  public var rawValue: String {
    switch self {
    case .home: return "home"
    case .sideWebView: return "sideWebView"
    case .extensions: return "extensions"
    case .cheatSheet: return "cheatSheet"
    case .downloadManager: return "downloadManager"
    case .assistant: return "assistant"
    case .modal: return "modal"
    }
  }

  /// Unknown values (including "modal", "tagsManager" from before tags became shelves, and "todoList" from before
  /// Reminders went) restore as `.home`; never returns nil.
  public init?(rawValue: String) {
    switch rawValue {
    case "home": self = .home
    case "sideWebView": self = .sideWebView
    case "extensions": self = .extensions
    case "cheatSheet": self = .cheatSheet
    case "downloadManager": self = .downloadManager
    case "assistant": self = .assistant
    default: self = .home
    }
  }

  // Explicit so the stdlib's rawValue-based `RawRepresentable` defaults (which would ignore the
  // `.modal` payload) are never picked.
  public static func == (lhs: SideViewType, rhs: SideViewType) -> Bool {
    switch (lhs, rhs) {
    case let (.modal(left), .modal(right)): return left == right
    default: return lhs.rawValue == rhs.rawValue
    }
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(rawValue)
    if case .modal(let modal) = self {
      hasher.combine(modal)
    }
  }

  public var isModal: Bool {
    if case .modal = self { return true }
    return false
  }

  /// Maximum right-panel width as a fraction of the window width.
  public var maxFraction: CGFloat {
    switch self {
    case .home: return 0.4
    case .sideWebView: return 0.45
    case .extensions: return 0.4
    case .cheatSheet: return 0.4
    case .downloadManager: return 0.22
    case .assistant: return 0.4
    case .modal: return 0.4
    }
  }
}
