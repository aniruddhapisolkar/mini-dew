import AppKit
import DewCore

extension AppExtras {
  static var topBar: (any TopBarExtras)? { object as? any TopBarExtras }
}

/// The title pill's private parts: Dew Agent's summary button, Translate's button and popover, an agent's label on the
/// page card's edge by the title. Without them (nil) the pill has no summary or Translate button, and publishes its gap
/// only for an extension's marker.
@MainActor
protocol TopBarExtras: AnyObject {
  /// The summary's button before the title (`TitlePill.summaryButtonShown`).
  func summaryButton(app: AppState, side: Bool) -> (any TitleSummaryButton)?
  /// Whether Translate's button shows for `tab`: its language isn't the Mac's, and Reword and translate may run on it.
  func showsTranslator(on tab: BrowserTab, app: AppState) -> Bool
  /// Translate's button pressed: Translate page, on `tab`.
  func translate(_ tab: BrowserTab, app: AppState)
  /// Translate's popover, hung from its button while it shows.
  func translatorPopover(app: AppState) -> (any TranslatorPopoverHost)?
  /// Whether an outside agent's thread has a run going (its title is drawn in the thread's header then).
  func threadHasRun(_ thread: UUID) -> Bool
  /// Whether the page has an agent's mark or Dew Agent's notice placed by its title: the pill publishes its title's gap
  /// then (`PageMarkerSpace`), as it does for an extension's marker.
  func agentLabelShows(on tabID: UUID) -> Bool
}

/// The summary's button in the title pill (`TopBarExtras.summaryButton`).
@MainActor
protocol TitleSummaryButton: NSView {
  var tab: BrowserTab? { get set }
  var ink: ToolbarInk? { get set }
}

/// Translate's popover (`TopBarExtras.translatorPopover`).
@MainActor
protocol TranslatorPopoverHost: AnyObject {
  /// Hangs from `view` for `tab`'s translation.
  func attach(to view: NSView, tab: BrowserTab)
  func detach()
}
