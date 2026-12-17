import Foundation

extension TabRuntime {
  /// Before the person's action leaves `tabs` (closes them, opens them again in other cookies): a loaded page with
  /// unsaved changes asks first, as in Chrome ("Leave site?", its beforeunload, Chromium patch 0087). Pages without a
  /// handler, unloaded pages, WebKit pages and jobs' pages never ask, so `go` runs at once for nearly every action.
  /// Otherwise the pages run their handlers without closing; those that ask make one question (`TabRuntimeHost
  /// .ask(leaving:)`), and `go` runs after Leave, never after Stay. Actions of one kind in the same turn share the question
  /// (`LeavingPages`). An action on a page already being asked for an earlier one does nothing: the question up answers
  /// it.
  public func askBeforeLeaving(_ tabs: [BrowserTab], _ action: LeaveAction, go: @escaping @MainActor () -> Void) {
    // An agent's action (Dew Agent's, or `dew run`, `dew ui`, `dew press`) goes ahead: nobody is there to answer, and
    // the person didn't ask for it.
    guard !AgentInput.isActive else { go(); return }
    var seen = Set<UUID>()
    var pages: [(tab: BrowserTab, handle: any BrowserHandle)] = []
    for tab in tabs where seen.insert(tab.id).inserted {
      guard let handle = browser(for: tab) else { continue }
      if pagesAsked.isAsking(handle, for: action) { return }
      guard handle.mayAskBeforeLeaving || pagesAsked.isSettling(handle), host?.leavesWithoutAsking(tab) != true else { continue }
      pages.append((tab, handle))
    }
    guard !pages.isEmpty else { go(); return }
    pagesAsked.ask = { [weak self] question in
      guard let host = self?.host else { question.answer(leave: false); return }
      host.ask(leaving: question)
    }
    pagesAsked.isEnding = { [weak self] in self?.host?.isEnding == true }
    pagesAsked.start(pages, action: action, go: go)
  }
}
