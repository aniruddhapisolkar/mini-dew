import DewCore
import Foundation

/// Saved logins and addresses in a pop-up a page opened (a site's "Sign in" window, `window.open`): the pop-up is a page
/// of its own here, under a page id of its own, as a tab is under its id. Its page's messages come with that id, its
/// logins are checked against its own document (`mainFrameURL`), fills go to its browser (`browserForTab`), and the list
/// under its field shows over its card (`PopupModalContainer`). Private or not, it's as its opener: the same profile.
/// When it goes, an unanswered "Save password?" from it is asked over the page that opened it (`popupGone`).
extension PasswordsSystem {
  struct PopupPage {
    weak var popup: (any BrowserHandle)?
    let openerTabID: UUID
  }

  /// The page id of `popup`, made on first use (a pop-up shown, or its page's first message).
  @discardableResult
  func popupPageID(for popup: any BrowserHandle, openerTabID: UUID) -> UUID {
    if let id = popupPageID(of: popup) { return id }
    popupPages = popupPages.filter { $0.value.popup != nil }  // pop-ups gone without a close (their engine went)
    let id = UUID()
    popupPages[id] = PopupPage(popup: popup, openerTabID: openerTabID)
    return id
  }

  /// `popup`'s page id, if it has one.
  func popupPageID(of popup: any BrowserHandle) -> UUID? {
    popupPages.first { $0.value.popup === popup }?.key
  }

  /// The pop-up whose page id is `id`.
  func popup(forPage id: UUID) -> (any BrowserHandle)? { popupPages[id]?.popup }

  /// A message from a script in a pop-up's page (`TabRuntime.onPopupScriptMessage`).
  func handlePopupScriptMessage(name: String, body: String, origin: URL?, isMainFrame: Bool, popup: any BrowserHandle,
                                openerTabID: UUID) {
    guard name == PasswordsPageScript.messageName || name == AutofillPageScript.messageName else { return }
    let id = popupPageID(for: popup, openerTabID: openerTabID)
    handleScriptMessage(name: name, body: body, origin: origin, isMainFrame: isMainFrame, tabID: id)
  }

  /// A pop-up's page started a new document: its fields and list were the last one's.
  func popupDidNavigate(_ popup: any BrowserHandle) {
    guard let id = popupPageID(of: popup) else { return }
    tabDidNavigate(id)
  }

  /// A pop-up or Peek is no longer one (`TabRuntime.onPopupGone`): closed by its page, the person (Done, "Close pop-up?",
  /// a Peek's ✓) or Dew, or its browser now a page's (popped out, sent to the side, kept). Its state goes; an unanswered
  /// save of its login goes to the page its browser became, else to the page that opened it while that's still open,
  /// which asks. On the next turn: the caller dismisses its card first, and a page closing with it is gone by then.
  func popupGone(_ popup: any BrowserHandle) {
    guard let id = popupPageID(of: popup), let page = popupPages.removeValue(forKey: id) else { return }
    if credentialsFillPage == id { credentialsFillPage = nil }
    autofill?.tabDidClose(id)
    Task { @MainActor [weak self] in
      guard let self else { return }
      let successor = self.pageOfBrowser(popup) ?? (self.browserForTab(page.openerTabID) != nil ? page.openerTabID : nil)
      guard let successor else { self.controller.tabDidClose(id); return }
      if let handed = self.controller.tabDidClose(id, handingSaveTo: successor) { self.pendingSaveDidChange(successor, handed) }
    }
  }
}
