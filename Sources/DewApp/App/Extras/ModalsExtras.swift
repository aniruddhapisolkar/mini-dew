import AppKit
import DewCore

extension AppExtras {
  static var modals: (any ModalsExtras)? { object as? any ModalsExtras }
}

/// The command modals' private parts: Set Up with Dew's preview sheet, Organize's quick sheet and a new workspace's
/// Magic Rename. Without them (nil) the preview is a plain question card, Organize shows nothing and a new workspace
/// keeps the name typed.
@MainActor
protocol ModalsExtras: AnyObject {
  /// Set Up with Dew's preview sheet for `model`.
  func setupPreview(_ model: any SetupPreviewModal, app: AppState) -> NSView?
  /// Organize's quick sheet (`Modal.organizeQuick`) for the session waiting for it, or nil with none.
  func organizeQuick(app: AppState, env: CommandEnvironment) -> (any WideModal)?
  /// A workspace just made from what was typed in Move to: Dew Agent names it, the title kept from then on.
  func magicRename(_ workspace: Workspace, app: AppState)
}

/// A wide dialog of the private side's (`ModalsExtras.organizeQuick`): 590 pt, centered, offered what's left under its
/// top (`maxHeight`) so its buttons stay in the window.
@MainActor
protocol WideModal: NSView {
  var maxHeight: CGFloat? { get set }
}
