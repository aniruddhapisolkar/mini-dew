import AppKit
import DewCore

/// What the shell asks about the cards up in a browser window, by what it wants to know rather than where the cards are
/// kept. Every reader goes through here: the lists (`ModalPresenter`) are read directly only by the code that presents
/// into them and draws them. Two kinds of list:
/// - the window's own (`AppState.modals`; a mini-window's, `MiniWindowController.modals`): Dew's questions (What's New,
///   an agent's question, a confirmation, the setup preview) and Peek, over the whole window;
/// - each page's (`PageCards`): its pop-up, its site's questions, its alerts, over that page wherever it shows.
@MainActor
struct ModalCards {
  let app: AppState

  /// The centered card on top of this browser window's own list: what its modal layer draws over the window (a corner
  /// card is never "the" modal).
  var windowTop: ModalPresenter.Modal? { app.modals.current }

  /// The Peek this browser window's modal layer shows (`drawnPeek(in:app:)`), with the page it was opened from.
  var windowPeek: (handle: any BrowserHandle, sourceID: UUID)? { Self.drawnPeek(in: app.modals, app: app) }

  /// The Peek a window's layer draws for `list` (the browser window's or a mini-window's): on top or under an extension's
  /// window or a pop-up over it (`peek(in:app:)`), or under a question over it or over such a pop-up
  /// (`underQuestion(in:app:)`).
  static func drawnPeek(in list: ModalPresenter, app: AppState) -> (handle: any BrowserHandle, sourceID: UUID)? {
    peek(in: list, app: app) ?? underQuestion(in: list, app: app)?.peek
  }

  /// A question on top of `list` over a Peek ("Close pop-up?", the Peek's or its pop-up's own alert or passkey), directly
  /// or over a pop-up over it (`popup`): the Peek and that pop-up stay drawn under it, dimmed, in a browser window
  /// (`ShellModalLayer`) and a mini-window (`MiniWindowRoot`) alike.
  static func underQuestion(in list: ModalPresenter, app: AppState)
    -> (peek: (handle: any BrowserHandle, sourceID: UUID), popup: (handle: any BrowserHandle, sourceID: UUID)?)? {
    guard let top = list.current, !top.isPopup else { return nil }
    let stack = list.stack
    guard let index = stack.lastIndex(where: \.isPopup), case .popup(let popup, let popupSource) = stack[index] else { return nil }
    if app.runtime.isPeek(popup) { return ((popup, popupSource), nil) }
    guard app.runtime.isOverPeek(popup) else { return nil }
    for case .popup(let below, let sourceID) in stack[..<index].reversed() where app.runtime.isPeek(below) {
      return ((below, sourceID), (popup, popupSource))
    }
    return nil
  }

  /// `responder` is in the page of a Peek or a pop-up in `list` while a question is over a Peek (`underQuestion`): it
  /// doesn't take the keyboard then. Their pages stay in the window, drawn under the question, and one that had the
  /// keyboard kept it, so a letter typed at "Close pop-up?" or a passkey card went into the pop-up's page (Return and
  /// Esc are the card's). Both windows' `acceptsResponder` ask it, so Chromium can't give it back either.
  static func heldOffByQuestion(_ responder: NSResponder, in list: ModalPresenter, app: AppState) -> Bool {
    guard let view = responder as? NSView, underQuestion(in: list, app: app) != nil else { return false }
    return list.stack.contains { modal in
      guard case .popup(let handle, _) = modal else { return false }
      return view === handle.view || view.isDescendant(of: handle.view)
    }
  }

  /// A Peek or pop-up is no longer one (`TabRuntime.onPopupGone`): the questions it asked over a Peek (`AppEffects.ask`)
  /// go with it, answered as a click beside them (a sign-in box or a camera question has no end of its own, and over the
  /// Peek it covered the whole window). Its browser made a page's (kept as a page, full screen, popped out, sent to the
  /// side), they go on that page's own list instead, asked as its: its page still waits on them. On the next turn, once
  /// the browser is a page's.
  static func askerGone(_ asker: any BrowserHandle, app: AppState) {
    let key = ObjectIdentifier(asker)
    guard ModalPresenter.askedOverPeek.values.contains(key) else { return }
    Task { @MainActor in
      let ids = Set(ModalPresenter.askedOverPeek.filter { $0.value == key }.keys)
      ModalPresenter.askedOverPeek = ModalPresenter.askedOverPeek.filter { $0.value != key }
      let taken = allPresenters(app).flatMap { $0.take(ids: ids) }
      guard !taken.isEmpty else { return }
      guard let page = app.runtime.tab(for: asker) else { taken.forEach(ModalPresenter.answerDefault); return }
      let list = PageCards.presenter(for: page.id)
      for modal in taken { list.present(modal, for: page.id) }
    }
  }

  /// The Peek `list` shows: the card on top when it's one, or the Peek under an extension's window or a pop-up over it
  /// (`TabRuntime.isOverPeek`), which stays drawn, laid out as a Peek, under the window's card.
  static func peek(in list: ModalPresenter, app: AppState) -> (handle: any BrowserHandle, sourceID: UUID)? {
    guard case .popup(let top, let topSource)? = list.current else { return nil }
    if app.runtime.isPeek(top) { return (top, topSource) }
    guard app.runtime.isOverPeek(top) else { return nil }
    for case .popup(let below, let sourceID) in list.stack.dropLast().reversed() where app.runtime.isPeek(below) {
      return (below, sourceID)
    }
    return nil
  }

  /// One of the window's own centered cards is up: it covers the whole window (the sidebar's and top bar's hover,
  /// tooltips and the zoom button stand down). A page's card covers only its page; a corner card takes nothing.
  var coversWindow: Bool { windowTop != nil }

  /// The pages this window shows now, in its panes.
  private var shownPages: [UUID] { [app.displayedPrimaryTab, app.displayedSecondaryTab].compactMap { $0?.id } }

  /// Some card is up in this browser window, the window's own centered card or a shown page's: the page's keyboard focus
  /// and Dew's own offers wait. Corner cards take no keyboard and count for nothing here.
  var anyShownInWindow: Bool { coversWindow || shownPages.contains(where: PageCards.hasCard) }

  /// A question is showing in this browser window: one of its own (centered or at the top right), a needs-you card it
  /// shows (a held ask, a chat's), or a shown page's card. What's New waits, and an extension's popup doesn't open by
  /// itself over it. A hidden page's cards wait unseen and count for nothing.
  var questionInWindow: Bool {
    let needsYou = app.services.needsYou
    return !app.modals.all.isEmpty || !needsYou.cards(for: needsYou.host(of: app)).isEmpty || shownPages.contains(where: PageCards.hasCard)
  }

  /// The key mini-window shows a question: one of its own cards, a needs-you card of its own, or its page's card.
  var questionInFocusedMiniWindow: Bool {
    guard let tabID = app.miniWindowTabID else { return false }
    if !app.services.needsYou.cards(for: .miniWindow(tabID)).isEmpty || PageCards.hasCard(tabID) { return true }
    return app.effects.miniWindows.modals(for: tabID)?.all.isEmpty == false
  }

  /// The card on top of the focused page's list (the key mini-window's page, else this window's focused pane's).
  var focusedPageCard: ModalPresenter.Modal? {
    let page = app.miniWindowTabID ?? app.focusedTab?.id
    return page.flatMap(PageCards.existingPresenter(for:))?.current
  }

  /// The list the keys and menu commands act on (Esc, Return, a pop-up's commands, Print): the key mini-window's, else
  /// this window's; its own when a centered card is up there (Peek), else its focused page's when that has one.
  var focusedPresenter: ModalPresenter { presenter(focusedMiniWindow: app.miniWindowTabID) }

  /// The list in focus when `tabID`'s mini-window is the one in focus (nil: this window, its focused pane's page).
  func presenter(focusedMiniWindow tabID: UUID?) -> ModalPresenter {
    let own = tabID.flatMap { app.effects.miniWindows.modals(for: $0) } ?? app.modals
    if own.current != nil { return own }
    let page = tabID ?? app.focusedTab?.id
    if let pageList = page.flatMap(PageCards.existingPresenter(for:)), pageList.current != nil { return pageList }
    return own
  }

  /// The list on top in this browser window: its own when a card is up there, else its focused page's.
  var topList: ModalPresenter { presenter(focusedMiniWindow: nil) }

  /// The card on top in this browser window (`topList`'s).
  var top: ModalPresenter.Modal? { topList.current }

  /// The card on top of `focusedPresenter`.
  var focusedTop: ModalPresenter.Modal? { focusedPresenter.current }

  /// The pop-up on top of `focusedPresenter` (a Peek is one), with the page it was opened from.
  var focusedPopup: (handle: any BrowserHandle, sourceTabID: UUID)? {
    guard case .popup(let handle, let sourceTabID)? = focusedTop else { return nil }
    return (handle, sourceTabID)
  }

  /// This window's list, its shown pages', then its mini-windows' and their pages' (a popped-out page's cards show there).
  var presentersWithMiniWindows: [ModalPresenter] {
    let minis = app.effects.miniWindowTabs
    return [app.modals] + shownPages.compactMap(PageCards.existingPresenter(for:))
      + minis.compactMap { app.effects.miniWindows.modals(for: $0.id) } + minis.compactMap { PageCards.existingPresenter(for: $0.id) }
  }

  /// The lists a view in `window` can be under: this window's, the mini-window's when `window` is one, and every page's,
  /// hidden pages' too (whichever holds the pop-up). Only to find the pop-up a responder is in
  /// (`AppState.popupModalBrowser(containing:)`).
  func presenters(for window: NSWindow?) -> [ModalPresenter] {
    let mini = window.flatMap { app.effects.miniWindows.tabID(for: $0) }.flatMap { app.effects.miniWindows.modals(for: $0) }
    return [app.modals] + (mini.map { [$0] } ?? []) + PageCards.allPresenters
  }

  /// The lists of the pages this window shows now, its main pane's first.
  var shownPageLists: [ModalPresenter] { shownPages.compactMap(PageCards.existingPresenter(for:)) }

  /// Every browser window's list, each followed by its shown pages', then each mini-window's and its page's, then every
  /// other page's (hidden pages, their cards waiting): everything `dew` and the tests can see.
  static func allPresenters(_ app: AppState, windows: [AppState]? = nil) -> [ModalPresenter] {
    var lists: [ModalPresenter] = []
    for window in windows ?? app.allWindows { lists += [window.modals] + window.cards.shownPageLists }
    for tab in app.effects.miniWindowTabs {
      lists += [app.effects.miniWindows.modals(for: tab.id), PageCards.existingPresenter(for: tab.id)].compactMap { $0 }
    }
    for list in PageCards.allPresenters where !lists.contains(where: { $0 === list }) { lists.append(list) }
    return lists
  }

  /// Every card held for this browser window, centered and at the top right, then its shown pages' (what `dew` and the
  /// tests look through).
  var shownInWindow: [ModalPresenter.Modal] {
    app.modals.all + shownPages.compactMap(PageCards.existingPresenter(for:)).flatMap(\.all)
  }

  /// This window's own list.
  var windowPresenter: ModalPresenter { app.modals }

  /// Every card of this window's list (centered and at the top right, newest first) and of its shown pages' taken down as
  /// a click beside it does, as the account gate and the UI scenarios need. A page's pop-up stays up with its page
  /// (`closingPopups`: it closes); one in the window's list stays open, unseen, and shows again with its page.
  func dismissAllInWindow(closingPopups: Bool = false) {
    while let modal = app.modals.all.last {
      if closingPopups, case .popup(let handle, _) = modal {
        app.runtime.closePopup(handle)
        app.modals.dismissPopup(browserID: handle.id)
      } else {
        app.modals.dismissNewest()
      }
    }
    for list in shownPages.compactMap(PageCards.existingPresenter(for:)) {
      for modal in list.all.reversed() {
        if case .popup(let handle, _) = modal {
          guard closingPopups else { continue }
          app.runtime.closePopup(handle)
          list.dismissPopup(browserID: handle.id)
        } else {
          list.remove(id: modal.id)
          ModalPresenter.answerDefault(modal)
        }
      }
    }
  }
}

extension AppState {
  /// This window's cards, by what is asked of them (`ModalCards`).
  var cards: ModalCards { ModalCards(app: self) }
}

/// Keeps the keyboard off the pages under a question over a Peek, for one window's own list (a browser window's, a
/// mini-window's), told after every change of it (`ModalPresenter.onStackChange`). The question come up, the Peek's or a
/// pop-up's page that has the keyboard gives it up (a sign-in box's field takes it as its card shows), and while it's up
/// they can't take it back (`ModalCards.heldOffByQuestion`). The question gone with a Peek or pop-up on top again, that
/// one has the keyboard back, on the next turn (the card's field lets go of it as its view leaves), unless something
/// took it meanwhile.
@MainActor
final class PeekQuestionKeyboard {
  private var questionUp = false

  func listChanged(_ list: ModalPresenter, app: AppState, window: NSWindow?) {
    let up = ModalCards.underQuestion(in: list, app: app) != nil
    let was = questionUp
    questionUp = up
    guard let window else { return }
    if up {
      if let responder = window.firstResponder, ModalCards.heldOffByQuestion(responder, in: list, app: app) { window.makeFirstResponder(nil) }
    } else if was {
      DispatchQueue.main.async { [weak window, weak list, weak app] in
        guard let window, let list, let app, case .popup(let top, _)? = list.current, top.view.window === window,
              KeyboardHome.isLost(in: window) else { return }
        app.runtime.focusPage(top, in: window)
      }
    }
  }
}
