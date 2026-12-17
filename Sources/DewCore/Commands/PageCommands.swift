import Foundation

/// The commands that act on one page named to them (`CommandInvocationTarget.page`), whatever page is in front: run on
/// a page, they pin, copy, rename, move, mark done… that page and touch nothing else. A button that belongs to one page
/// takes only these, and runs them on its page: a page row's (`ButtonLayout.Place.pageRow`), as the page's menu does.
/// One rule for every such place, so a window or workspace command (Show all workspaces, Focus mode) never sits where it
/// would read as the page's.
///
/// Dew's own here read their page through `CommandInvocation.tabID` or `withSelectionTarget` (a test runs each on a named
/// page that isn't the main one). A main page's command and its side page's twin both count: named a page, they act on
/// it, whichever section it's in. The person's own (`UserCommands`) count when they only ask Dew about the page
/// (`TweakRecipe.isAICommand`): one that opens pages or switches workspaces acts on the window.
public enum PageCommands {
  /// Dew's commands that act on the page named to them.
  public static let dews: Set<CommandID> = [
    .pinMainPage, .unpinMainPage, .pinSidePage, .unpinSidePage,
    .duplicateMainPage, .duplicateSidePage,
    .makeSubpage, .removeSubpage, .makeSideSubpage, .removeSideSubpage,
    .moveMainPageUp, .moveMainPageDown, .moveSidePageUp, .moveSidePageDown,
    .sendToSideView, .sendToMainView,
    .zoomIn, .zoomOut, .zoomReset, .reloadPage, .printPage, .fitPageWidth,
    .togglePipInMainPage, .togglePipInSidePage,
    .addPageToFavorites, .savePage, .saveSidePage,
    .goBackToMainPinnedUrl, .goBackToSidePinnedUrl,
    .doneMainPage, .doneSidePage, .doneMainSubPages, .doneSideSubPages,
    .copyLinkMainPage, .copyLinkSidePage,
    .renameMainPage, .renameSidePage,
    .moveMainPage, .moveSidePage,
    .editPinnedUrl, .editSidePinnedUrl,
    .toggleMainPagePopOut, .toggleSidePagePopOut,
    .summarizeMainPage, .summarizeSidePage, .translatePage,
  ]

  /// A main page's command's twin for the side page (Pin page, Pin side page): its row says how the command reads run on
  /// the side page (on or off, its keys). None: one command for either page (Zoom in, Reload), or the person's own.
  public static let sideTwins: [CommandID: CommandID] = [
    .pinMainPage: .pinSidePage, .unpinMainPage: .unpinSidePage, .duplicateMainPage: .duplicateSidePage,
    .makeSubpage: .makeSideSubpage, .removeSubpage: .removeSideSubpage,
    .moveMainPageUp: .moveSidePageUp, .moveMainPageDown: .moveSidePageDown,
    .togglePipInMainPage: .togglePipInSidePage, .savePage: .saveSidePage, .goBackToMainPinnedUrl: .goBackToSidePinnedUrl,
    .doneMainPage: .doneSidePage, .doneMainSubPages: .doneSideSubPages, .copyLinkMainPage: .copyLinkSidePage,
    .renameMainPage: .renameSidePage, .moveMainPage: .moveSidePage, .editPinnedUrl: .editSidePinnedUrl,
    .toggleMainPagePopOut: .toggleSidePagePopOut, .summarizeMainPage: .summarizeSidePage,
  ]

  /// The ones with nothing to do on a side page: it's in Side already (Send page to side). The Side Page's pill leaves
  /// them out.
  public static let mainOnly: Set<CommandID> = [.sendToSideView]

  /// Whether `id` acts on one page: one of Dew's (`dews`), or one of the person's own that only asks Dew about the page
  /// (`recipe` finds a person's command's tweak; nil: not one of theirs).
  public static func acts(_ id: CommandID, recipe: (CommandID) -> TweakRecipe? = { _ in nil }) -> Bool {
    if dews.contains(id) { return true }
    guard id.rawValue.hasPrefix(UserCommands.prefix), let recipe = recipe(id) else { return false }
    return recipe.isAICommand
  }

  /// `acts` with the person's commands looked up in `library`.
  @MainActor public static func acts(_ id: CommandID, library: BrowserLibrary?) -> Bool {
    acts(id) { id in UserCommands.tweakID(of: id).flatMap { library?.tweak(withID: $0)?.recipe } }
  }
}
