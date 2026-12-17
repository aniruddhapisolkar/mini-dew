import Foundation

/// "Keep loaded" (`BrowserTab.keepLoaded`): a page Dew's automatic passes don't free (`SuspensionPolicy.KeepReason`), set
/// on purpose from the page's menu, the command bar or its row's mug (off), after a warning unless the person said not to
/// ask again (`Preferences.askBeforeKeepingLoaded`).
public extension BrowserActions {
  /// The warning's words (`setKeepLoaded`).
  enum KeepLoadedCopy {
    public static let title = "Keep this page loaded?"
    public static let message = "It stays ready in the background and keeps using memory and battery. If your Mac runs very "
      + "low on memory, Dew still unloads it."
    public static let icon = DewSymbol.keepLoaded.rawValue
    public static let confirm = "Keep loaded"
    /// The row in Keep loaded's ⌄ (design rule K5): keeps it and turns the warning off on this Mac.
    public static let confirmAndStopAsking = "Keep loaded and don't ask again"
    public static let cancel = "Cancel"
    /// Taking the mark off: its toast, with Undo, and its Undo step.
    public static let allowed = "Unloading allowed"
    /// The row's mug: its tooltip and what VoiceOver calls it (a click takes the mark off).
    public static let rowMark = "Allow page to unload"
  }

  /// Where "Keep loaded" is offered: a web page in a workspace. Not a Favorite (never freed anyway), a New Page or one of
  /// Dew's own pages (nothing of the web to keep), nor the tour's practice pages.
  static func canKeepLoaded(_ tab: BrowserTab) -> Bool {
    !tab.isFavorite && tab.workspace != nil && !tab.liveState.pendingDeletion && !tab.isNativePage && !tab.liveState.isDewsOwn
      && !tab.isPlaygroundPractice
  }

  /// The person's alone, both ways (`AgentInput`): an agent's click, key or `dew run` neither opens the warning nor takes
  /// the mark off.
  static let agentRefusal = "Only the person keeps a page loaded, or lets it unload: tell them it's in the page's menu."

  /// Off: at once. On: only once the person has read what it costs and said "Keep loaded" in Dew, or at once after they
  /// chose "Keep loaded and don't ask again" there; never from an agent: a page that never unloads is a choice about this
  /// Mac's memory. The answer is checked again: the page may have closed or become a Favorite while the warning showed.
  /// An unloaded page only takes the mark; it loads when it's next shown.
  func setKeepLoaded(_ on: Bool, for tab: BrowserTab) {
    guard !AgentInput.refuse(Self.agentRefusal) else { return }
    guard on else {
      guard tab.keepLoaded else { return }
      tab.keepLoaded = false
      registerKeepAgainUndo(tab)
      let title = tab.titleForTabRow
      fx.present(toast: .init(title: KeepLoadedCopy.allowed + (title.isEmpty ? "" : ": \(title)"), subtitle: tab.url?.host(),
                              icon: "moon.zzz", sentiment: .neutral, primary: !tab.displayInSideView, showsUndo: true))
      return
    }
    guard !tab.keepLoaded, Self.canKeepLoaded(tab) else { return }
    guard preferences.askBeforeKeepingLoaded else {
      tab.keepLoaded = true
      return
    }
    // The person's answer (an agent's click, Return or ⌄ row leaves the warning open, unanswered); `stopAsking`: the ⌄'s.
    let answer: @MainActor @Sendable (_ stopAsking: Bool) -> Void = { [weak self, weak tab] stopAsking in
      guard !AgentInput.refuse(Self.agentRefusal) else { return }
      // Both only while the page is still offered it: a warning left open on a page that closed changes nothing.
      if let tab, Self.canKeepLoaded(tab) {
        tab.keepLoaded = true
        if stopAsking { self?.preferences.askBeforeKeepingLoaded = false }
      }
      self?.fx.dismissModal()
    }
    fx.present(confirmation: .init(
      title: KeepLoadedCopy.title, message: KeepLoadedCopy.message, icon: KeepLoadedCopy.icon,
      buttons: [
        .init(title: KeepLoadedCopy.confirm, style: .main, more: [.init(title: KeepLoadedCopy.confirmAndStopAsking) { answer(true) }]) {
          answer(false)
        },
        .init(title: KeepLoadedCopy.cancel, style: .cancel) { [weak self] in self?.fx.dismissModal() },
      ],
      personOnly: true, buttonsShareRow: true))
  }

  /// One click on the row's mug could cost the page it kept (left longer than "Unload after", the next pass frees it): Undo,
  /// as Unpin has, puts the person's own choice back with no warning. An agent's Undo (⌘Z it sends) puts nothing back,
  /// and the step goes back on the stack the Undo took it from, so the person's Undo still has it.
  private func registerKeepAgainUndo(_ tab: BrowserTab) {
    fx.registerUndo(title: KeepLoadedCopy.allowed, menuName: "Allow Unloading", stack: false, scope: .pages([tab]), undo: { [weak self, weak tab] in
      guard let tab else { return }
      if AgentInput.refuse(Self.agentRefusal) {
        self?.registerKeepAgainUndo(tab)
        return
      }
      if Self.canKeepLoaded(tab) { tab.keepLoaded = true }
    }, cleanup: nil)
  }
}
