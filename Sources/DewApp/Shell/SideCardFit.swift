import AppKit
import DewCore

/// A side page's card wider than its pane: the right panel grows for now to fit the widest card in the page's list, and
/// goes back to the person's width when the last one closes (`RightPanelState.temporaryWidth`, never saved).
/// - A site's question, an alert, a sign-in box, any prompt card: its own width (`ContentModalCard`, 300 pt); the one
///   shown, as laid out: widened to keep its title and its row of buttons on one line, up to 460 pt
///   (`PageCards.shownCardWidth`), so the panel grows up to 492 pt.
/// - The screen share picker: the wide card (590 pt), so the panel grows up to 622 pt for it.
/// - A pop-up: the width it asked for: an extension's window its size (its card takes it), a page's `window.open` its
///   `width=`, up to the standard card's (548 pt). A pop-up that asked for none isn't grown for (it fits the pane,
///   `PageCardsRoot`), nor is a Peek.
/// - The usual margin each side (`PopupCardMetrics.margin`), as wherever the card fits.
/// - No wider than the window's share for the side view (`RightPanelState.maxWidth`, as a divider drag): the main pane
///   keeps the rest, and a card still wider fits the pane as before (`PageCards.paneCardWidth`).
/// - The divider dragged while it's grown: the person's new width stands and is saved; the page's cards don't grow it
///   again until its last one goes.
///
/// FedCM's account chooser (Sign in with Google and the like) in a side page narrower than it (pending Chromium patch
/// 0059) grows it too, while the chooser waits: to the page width Chromium asks for (the chooser and its right margin),
/// with the same spring, and back when the chooser goes (signed in, dismissed, the page navigated or closed). Only
/// for the window's displayed side page, when the window's share for the side view can give that width. Otherwise the
/// chooser shows at once in the page as it is (whole, over the page's edge only in a page narrower than it), and asks
/// again when it's next laid out: the page leaving the side pane, or the window narrowing too far, withdraws the room
/// that way, and the page back in the side pane grows it again. A divider drag meanwhile withdraws it for good (the
/// person's width stands). A side page at the usual width already holds the chooser whole and isn't asked about.
///
/// An agent's page beside its chat in the Agents hub grows it too, to the window's whole share for side pages
/// (`RightPanelState.maxWidth`, 45%) while it shows there, so websites stay usable for the agent (`agentPageNeed`). The
/// open goes straight to that width.
/// The divider dragged meanwhile: the person's width stands for that page until the panel closes or shows another.
extension AppState {
  /// Grows the right panel for the side page's cards, or gives the person's width back: after a page's cards change
  /// (`PageCards`) and whenever the displayed pages do.
  func fitSideCard() {
    if let declined = sideCardFitDeclined, PageCards.existingPresenter(for: declined)?.current == nil { sideCardFitDeclined = nil }
    // The side page held at its size before the panel moves for its cards (a page that became the side page with one up).
    if let side = displayedSecondaryTab { PageCards.holdPage(side.id, app: self) }
    if let declined = agentPageFitDeclined, !rightPanel.dividerDragging,
       !rightPanel.isShowingOrOpening || currentWorkspace?.secondaryTab?.id != declined {
      agentPageFitDeclined = nil
    }
    if let room = fedcmChooserRoom, !canGiveFedCmRoom(room.tabID, room.width) { withdrawFedCmRoom(forGood: false) }
    let needs = [sideCardNeed(), agentPageNeed(), fedcmChooserNeed()].compactMap { $0 }
    rightPanel.setTemporaryWidth(needs.max())
  }

  /// The split screen opening (`AppEffects.setSplitScreen`): an agent's page in the hub opens it at its widest at once,
  /// not at the person's width and then grown when the page shows (`fitSideCard`, after the open's step).
  func fitAgentPageAtOpen() {
    if let need = agentPageNeed() { rightPanel.setTemporaryWidth(need) }
  }

  /// An agent's page beside its chat in the Agents hub (`BrowserActions.showBesideThread`): the panel at the window's
  /// whole share for side pages (`.infinity`, capped at `maxWidth` as the window resizes), opening or open. nil: not one,
  /// or the person dragged the divider while it showed (`agentPageFitDeclined`).
  private func agentPageNeed() -> CGFloat? {
    guard !isClosed, rightPanel.isShowingOrOpening, !rightPanel.showHover, rightPanel.sideViewType == .sideWebView,
          let hub = currentWorkspace, hub.isAgents, let side = hub.secondaryTab, !side.isNativePage,
          side.liveState.miniWindowID == nil, !side.liveState.inFullscreenWindow, agentPageFitDeclined != side.id
    else { return nil }
    return .infinity
  }

  /// `tabID` is this window's side page and its cards grow the right panel (or keep it grown): its page keeps its size
  /// meanwhile (`PageCards`), as `setTemporaryWidth` will grow it (wider than the person's width).
  func sideCardGrows(for tabID: UUID) -> Bool {
    guard displayedSecondaryTab?.id == tabID, let need = sideCardNeed() else { return false }
    // An agent's page in the hub has the panel at its widest already: its cards can't grow it more.
    let width = agentPageNeed() != nil ? rightPanel.maxWidth : rightPanel.savedWidth
    return need > min(width, rightPanel.maxWidth)
  }

  /// The person dragged the divider while the panel was grown for the side page's cards.
  func sideCardFitDropped() {
    // A chooser waiting for room shows at once at the person's width, and isn't grown for again.
    withdrawFedCmRoom(forGood: true)
    sideCardFitDeclined = displayedSecondaryTab?.id
    if currentWorkspace?.isAgents == true { agentPageFitDeclined = currentWorkspace?.secondaryTab?.id }
    // Its page lays out at the person's width again, no longer held for the grow.
    if let side = displayedSecondaryTab { PageCards.holdPage(side.id, app: self) }
  }

  /// FedCM's chooser on page `tabID` asks for the page to be `width` points wide (patch 0059): true when this window
  /// widens it (its displayed side page, room in the window's share). Only records it: the panel moves on the next turn,
  /// never inside Chromium's layout of the chooser.
  func fedcmChooserWantsRoom(_ tabID: UUID, _ width: CGFloat) -> Bool {
    guard canGiveFedCmRoom(tabID, width) else { return false }
    fedcmChooserRoom = (tabID, width)
    DispatchQueue.main.async { [weak self] in self?.fitSideCard() }
    return true
  }

  /// The chooser given room on `tabID` is gone: the panel goes back to the person's width.
  func fedcmChooserGone(_ tabID: UUID) {
    guard fedcmChooserRoom?.tabID == tabID else { return }
    fedcmChooserRoom = nil
    DispatchQueue.main.async { [weak self] in self?.fitSideCard() }
  }

  /// The room given can't be kept: the chooser shows at once in the page as it is. `forGood` after the person dragged the
  /// divider (their width stands); otherwise (the page no longer this window's side page, the window too narrow) it asks
  /// again when it's next laid out, so a page back in the side pane grows it again.
  private func withdrawFedCmRoom(forGood: Bool) {
    guard let room = fedcmChooserRoom else { return }
    fedcmChooserRoom = nil
    if let tab = library.tab(withID: room.tabID), let browser = runtime.browser(for: tab) {
      browser.withdrawFedCmRoom(forGood: forGood)
    }
  }

  private func canGiveFedCmRoom(_ tabID: UUID, _ width: CGFloat) -> Bool {
    guard !isClosed, rightPanel.showing, splitScreenShowsSideTab, let side = displayedSecondaryTab, side.id == tabID,
          side.liveState.miniWindowID == nil, !side.liveState.inFullscreenWindow, sideCardFitDeclined != side.id
    else { return false }
    return width + sidePageInset(side) <= rightPanel.maxWidth
  }

  /// The panel width the side page's FedCM chooser needs while it waits (nil: none).
  private func fedcmChooserNeed() -> CGFloat? {
    guard let room = fedcmChooserRoom, let side = displayedSecondaryTab, side.id == room.tabID else { return nil }
    return room.width + sidePageInset(side)
  }

  /// The panel width the side page's widest card needs (nil: none to grow for).
  private func sideCardNeed() -> CGFloat? {
    guard !isClosed, rightPanel.showing, splitScreenShowsSideTab, let side = displayedSecondaryTab,
          side.liveState.miniWindowID == nil, !side.liveState.inFullscreenWindow, sideCardFitDeclined != side.id,
          let list = PageCards.existingPresenter(for: side.id),
          let widest = list.all.compactMap({ naturalCardWidth($0, shown: $0.id == list.current?.id, page: side.id) }).max()
    else { return nil }
    return widest + 2 * PopupCardMetrics.margin + sidePageInset(side)
  }

  /// How much narrower the side page is than the panel (the window's margin, the card's edge): read off the page's
  /// layout while the panel is at the person's width, kept for while it's grown (`sidePageInsetSeen`). The layout's, not
  /// the page's own: a card that came up as the pane's spring ended read a point off (199 of a 200 pt panel), and the
  /// panel grew a point short of its card.
  private func sidePageInset(_ side: BrowserTab) -> CGFloat {
    if rightPanel.temporaryWidth == nil, rightPanel.width == rightPanel.contentWidth,
       let page = runtime.browser(for: side)?.view, page.window != nil,
       let container = page.superview as? BrowserContainerView {
      let inset = rightPanel.width - container.layoutPageSize.width
      if inset >= 0, inset <= 4 * ShellGeometry.margin { sidePageInsetSeen = inset }
    }
    return sidePageInsetSeen ?? (isFullScreen && focus.focusMode ? 0 : ShellGeometry.margin) + 2
  }

  /// The width `modal` takes where it fits: a prompt card's own (the shown one's as laid out, widened), a pop-up's
  /// asked-for width (nil: none asked, or a Peek).
  private func naturalCardWidth(_ modal: ModalPresenter.Modal, shown: Bool, page: UUID) -> CGFloat? {
    if case .popup(let handle, _) = modal {
      guard !runtime.isPeek(handle) else { return nil }
      // An extension's window takes the size it asked for (`PresentedModalView.popupCardSize`); a page's pop-up the
      // standard card, which the width it asked for fits within.
      if let size = runtime.popupContentSize(of: handle) { return max(size.width, PopupCardMetrics.minimum.width) }
      return runtime.popupRequestedWidth(of: handle).map { min($0, Metrics.popupModalSize.width) }
    }
    // The screen share picker: the wide card, its list beside the chosen page's picture (the side pane grows to fit
    // the whole picker; only where the window can't give it does the picker drop its picture column).
    if case .mediaCapture(let request, _, _) = modal, let picker = (request as? WatchedMediaCaptureRequest)?.picker,
       !picker.isThisPageOnly {
      return Metrics.modalWidthWide
    }
    return (shown ? PageCards.shownCardWidth(tabID: page, app: self) : nil) ?? Metrics.modalWidthSkinny
  }
}
