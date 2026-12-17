import AppKit
import DewCore

/// A swipe preview's workspace as the window will show it once current (`WorkspaceColumnPreview`): predicts whether the
/// split screen will show the workspace's Side page (from its pair or per-workspace side-page memory, unless a non-split
/// panel stays open), and a Side page with the keyboard that it won't show hands the keyboard to Main as the workspace
/// lands.
struct PreviewLook: Equatable {
  var splitShowsSide = false
  /// The pane with the keyboard.
  var focus: FocusedPane?
  /// The page that will sit in the secondary pane on landing (post-`followPair` / Agents New Chat).
  var secondaryTabID: UUID?

  init() {}

  @MainActor init(_ app: AppState, _ workspace: Workspace) {
    // The window's reading, written only as the panel opens or closes, not on each step of its width.
    let inputs = RowInputs.of(app)
    inputs?.refreshIfStale()
    if workspace === app.currentWorkspace {
      let sidePagesShow = inputs?.sidePagesShow ?? RowInputs.sidePagesShow(app)
      splitShowsSide = sidePagesShow && workspace.secondaryTab != nil
      secondaryTabID = workspace.secondaryTab?.id
      let focus = workspace.liveState.focusedOn
      self.focus = focus == .secondary && !splitShowsSide ? .primary : focus
    } else {
      // Reads panel state only through `RowInputs` so divider drags don't wake previews on every width step.
      let extActive = inputs?.extensionSidePanelActive ?? RowInputs.extensionSidePanelActive(app)
      let isPaired = !workspace.isAgents && workspace.primaryTab.flatMap { workspace.attachedSide(of: $0) } != nil
      let agentsNewChat = workspace.isAgents && AgentHub.wantsNewChat(workspace, now: app.actions.clock())
      let landedSecondary = RightPanelState.previewLandedSecondary(in: workspace, agentsNewChat: agentsNewChat)
      let targetTab = RightPanelState.previewFocusedTab(
        primary: workspace.primaryTab,
        landedSecondary: landedSecondary,
        focusedOn: workspace.liveState.focusedOn
      )
      let extShowsOnDestination = app.extensions?.sidePanels.panelStays(
        on: targetTab, runtime: app.runtime, afterPairTakesPanel: isPaired
      ) ?? (isPaired ? false : extActive)
      let nonSplitStays = workspace.isAgents
        ? (inputs?.nonSplitPanelStaysInAgents ?? RowInputs.nonSplitPanelStays(app, inAgents: true))
        : (inputs?.nonSplitPanelStays ?? RowInputs.nonSplitPanelStays(app, inAgents: false))
      let prediction = RightPanelState.previewDestination(
        in: workspace,
        agentsNewChat: agentsNewChat,
        looseSideRememberedOpen: app.preferences.rememberSidePagePerWorkspace && app.actions.sidePageMemory.isOpen(workspace),
        nonSplitPanelStays: nonSplitStays,
        extensionSidePanelShowsOnDestination: extShowsOnDestination
      )
      splitShowsSide = prediction.splitShowsSide
      focus = prediction.focus
      secondaryTabID = prediction.secondaryTabID
    }
  }
}
