import AppKit
import DewCore

extension AppExtras {
  static var sidebar: (any SidebarExtras)? { object as? any SidebarExtras }
}

/// The sidebar's private parts: the Agents hub's rows, agent threads' icons and marks, Tidy's broom, Dew Agent's name for
/// a page being renamed. Without them (nil) the hub's rows are empty, a thread's row has no mark, and the broom doesn't
/// show.
@MainActor
protocol SidebarExtras: AnyObject {
  /// The Agents hub's own rows (`RowContent.Kind.newChat`, `.liveWall`, `.hubHeader`), applied to `current` when it's
  /// the right kind, else made.
  func hubRow(_ kind: RowContent.Kind, reusing current: NSView?, app: AppState) -> NSView?
  /// Whether `view` is one of the hub's rows (`hubRow`): a row that isn't built yet never reuses one.
  func isHubRow(_ view: NSView) -> Bool
  /// An agent thread's icon (`AgentThreadIconLook`), at `size` points, square.
  func threadIcon(_ look: AgentThreadIconLook, size: CGFloat, accent: NSColor, appearance: NSAppearance, scale: CGFloat) -> CGImage?
  /// A thread's row's ✋ or unread dot at its title's end (`ThreadRowMark`).
  func threadMark(app: AppState) -> (any ThreadRowMark)?
  /// The hub's New chat, from the sidebar's + in Agents.
  func newHubChat(in app: AppState)
  /// Whether Tidy is there at all (a bar's Tidy button applies: `BarButtons.applies`).
  func tidyIsOn(app: AppState) -> Bool
  /// What Tidy's broom shows for `workspace` (Organize in Quick); nil: no broom there.
  func tidy(_ workspace: Workspace, app: AppState) -> TidyBroomState?
  /// Whether Tidy is putting `workspace`'s pages in order now.
  func isTidying(_ workspace: Workspace, app: AppState) -> Bool
  /// Whether the list's next reorder of `workspace` is Tidy's and glides in (taken once).
  func takeTidyGlide(for workspace: UUID, app: AppState) -> Bool
  /// Dew Agent's name for `tab` in its rename field, given to `fill` when it comes (never when Dew Agent may not name it).
  func suggestTitle(for tab: BrowserTab, app: AppState, _ fill: @escaping @MainActor (String) -> Void)
}

/// Tidy's broom on a workspace's actions line (`SidebarExtras.tidy`).
struct TidyBroomState {
  /// Tidying (or organizing) now.
  var tidying: Bool
  /// There's something to tidy (or organize).
  var canTidy: Bool
}

/// A thread's row's mark at its title's end (`TabRow.threadMark`).
@MainActor
protocol ThreadRowMark: NSView {
  func show(tabID: UUID?, folderID: UUID?)
  /// The room its words may share with the row's title.
  var sharedRoom: CGFloat { get set }
  /// Its width as laid out now (0: nothing shows).
  var markWidth: CGFloat { get }
}
