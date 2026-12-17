import AppKit
import DewCore

extension AppExtras {
  static var shell: (any ShellExtras)? { object as? any ShellExtras }
}

/// The window's private parts: Dew Agent's report, overlays and notice on a page, the Agents hub's pages, the needs-you
/// corner and Dew Agent's chat in the right panel. Without them (nil) a page has none of these overlays, the hub's
/// agent pages draw nothing, there's no corner, and Ask Dew is the panel with only its composer (`AskDewPanel`).
/// Agents' pointers, marks and glows are the app's own (`AgentOverlays`, `AgentEdges`).
@MainActor
protocol ShellExtras: AnyObject {
  /// Dew Agent's report of a page over the whole card, made once per card (a `PageReportOverlay`).
  func reportLayer(app: AppState) -> NSView?
  /// Its overlays `tab` wants now (read, and so observed, with the card's page): Explain, Magic Previews, picking.
  func pageOverlays(app: AppState, tab: BrowserTab) -> PageOverlayKinds
  /// One overlay for `tab`: `kind` is a single one of its `PageOverlayKinds`.
  func pageOverlay(_ kind: PageOverlayKinds, app: AppState, tab: BrowserTab) -> (any PageOverlay)?
  /// Dew Agent's question while its chat is closed, beside its marker on the page or the card's edge.
  func agentNotice(app: AppState, question: AgentPresence.Question, dense: Bool, look: MarkerLook) -> (any AgentQuestionNoticeView)?
  /// The hub's middle: a setup started there over a chat with words draws its own chat (that chat's id) for now.
  func hubLiveChat(_ app: AppState, over tabID: UUID?) -> UUID?
  /// The Agents hub's page for `tab` (an agent thread's chat, Agents at work, `dew://agents`), or `liveChat`'s chat over
  /// whatever the page is; nil for every other page.
  func agentPage(app: AppState, tab: BrowserTab?, page: DewPage?, liveChat: UUID?) -> AgentPageMaker?
  /// What else names an agent page beyond its `DewPage` (the thread, or which agents page), compared by the card: an
  /// address edited in place keeps the same `DewPage`.
  func agentPageRoute(app: AppState, tab: BrowserTab) -> String?
  /// The Agents hub's chat `view` is in: its thread, and whether it's a setup's live chat.
  func agentChat(containing view: NSView) -> (thread: UUID, live: Bool)?
  /// Whether "Send to Agent" is picking on `tabID` (its overlay takes the pointer).
  func isPicking(_ tabID: UUID, app: AppState) -> Bool
  /// The right panel's Ask Dew (`SideViewType.assistant`).
  func askDewPanel(app: AppState) -> NSView?
  /// The side views' Ask Dew row was clicked: true when this side opened it (or Settings, with Ask Dew off).
  func openAskDew(_ app: AppState) -> Bool
}

/// The overlays on a page: agents' (`AgentOverlays.kinds`) and the private side's (`ShellExtras.pageOverlays`).
struct PageOverlayKinds: OptionSet, Hashable {
  let rawValue: Int
  /// "Dew Agent Explains" over the selection.
  static let explain = PageOverlayKinds(rawValue: 1 << 0)
  /// Magic Previews (⌘-hovered links).
  static let magicPreview = PageOverlayKinds(rawValue: 1 << 1)
  /// An agent's pointer and target box.
  static let agentCursor = PageOverlayKinds(rawValue: 1 << 2)
  /// What agents point out.
  static let agentPoint = PageOverlayKinds(rawValue: 1 << 3)
  /// "Send to Agent"'s picking.
  static let agentPick = PageOverlayKinds(rawValue: 1 << 4)
  /// An agent's marker, Dew Agent's notice and a question's banner.
  static let agentPage = PageOverlayKinds(rawValue: 1 << 5)
}

/// An overlay on a page (`ShellExtras.pageOverlay`), made for one tab.
@MainActor
protocol PageOverlay: NSView {
  /// The tab it was made for: another tab gets its own.
  var overlayTab: BrowserTab { get }
  /// The band's room over its top, for the overlays placed under it.
  var topInset: CGFloat { get set }
  /// The page's frame in the overlay, for one over the whole card.
  var contentFrame: CGRect { get set }
  /// Where the page view is in the card, for one that draws at page coordinates.
  var origin: CGPoint { get set }
  /// The card in the window and its band's height, for one that draws on the card's edge.
  func place(card: CGRect, band: CGFloat)
}

extension PageOverlay {
  var topInset: CGFloat { get { 0 } set {} }
  var contentFrame: CGRect { get { .zero } set {} }
  var origin: CGPoint { get { .zero } set {} }
  func place(card: CGRect, band: CGFloat) {}
}

/// Dew Agent's report over a page card (`ShellExtras.reportLayer`): it follows the card's page itself.
@MainActor
protocol PageReportOverlay: NSView {
  var followedTab: BrowserTab? { get }
  func follow(_ tab: BrowserTab?)
  /// Cut back behind a Peek by `inset`.
  func cutBack(_ inset: CGFloat, cornerRadius: CGFloat, animation: Animation?)
}

/// An agent page the card shows (`ShellExtras.agentPage`): `identity` names it, and a page with another one is made
/// again (another thread, a setup's live chat come or gone, the wall or a redirect).
struct AgentPageMaker {
  let identity: String
  let make: @MainActor () -> any DewPageView
}

/// Dew Agent's question while its chat is closed (`ShellExtras.agentNotice`): "✋ Dew Agent needs you | <the question>",
/// beside its marker; a click opens its chat.
@MainActor
protocol AgentQuestionNoticeView: NSView {
  var question: AgentPresence.Question { get }
  /// The palette's look, from its overlay's observation.
  var look: MarkerLook { get set }
  /// Hugs its words, cut at `maxWidth`.
  func fittingSize(maxWidth: CGFloat) -> NSSize
}

/// A right-panel view that keeps things for one showing (Dew Agent's chat: its preferences and tips), closed when the
/// panel is let go or shown again.
@MainActor
protocol SidePanelExtrasHolder: NSView {
  var showsExtras: Bool { get }
  func closeExtras()
}
