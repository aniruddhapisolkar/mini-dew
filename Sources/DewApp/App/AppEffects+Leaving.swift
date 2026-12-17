import AppKit
import DewCore

/// Pages asked before the person's action leaves them: a page with unsaved changes asks first, as in Chrome ("Leave
/// site?", its beforeunload; Chromium patch 0087 asks without closing it). `TabRuntime.askBeforeLeaving` asks the pages
/// and holds their dialogs; here the one question shows, and its answer is every page's.
extension AppEffects {
  func askBeforeLeaving(_ pages: [BrowserTab], _ action: LeaveAction, go: @escaping @MainActor () -> Void) {
    app.runtime.askBeforeLeaving(pages, action, go: go)
  }

  /// Dew is quitting or opening another account's data.
  var isEnding: Bool { (NSApp.delegate as? AppDelegate)?.leavesPagesWithoutAsking == true }

  /// A job's unseen page never asks: its work doesn't wait on a question nobody is there to answer.
  func leavesWithoutAsking(_ tab: BrowserTab) -> Bool {
    AppExtras.needsYouAgents?.isUnseenJobPage(tab, services: app.services) == true
  }

  /// The one question: over the page when one page asked and it's on screen (wherever it shows: a pane, a mini-window),
  /// else in this window, naming the pages. Esc and a click beside it are Stay (design rule K8).
  func ask(leaving question: LeaveQuestion) {
    let page = question.pages.count == 1 ? question.pages.first : nil
    let presenter = page.flatMap { app.runtime.isOnScreen($0) ? modals(for: $0) : nil } ?? app.modals
    let shown = ShownQuestion(presenter)
    let request = LeaveCopy.confirmation(for: question) { leave in
      question.answer(leave: leave)
      shown.remove()
    }
    let modal = ModalPresenter.Modal.confirmation(request)
    shown.id = modal.id
    question.onWithdrawn = { shown.remove() }
    presenter.present(modal, for: page?.id)
  }
}

/// Where a question shows, to take it down once answered.
@MainActor
private final class ShownQuestion {
  weak var presenter: ModalPresenter?
  var id = ""
  init(_ presenter: ModalPresenter) { self.presenter = presenter }
  func remove() { presenter?.remove(id: id) }
}

/// The words of the question before pages are left (design rules W1, W2, W5): what happens to them, the site that
/// asked, and a verb on each button.
@MainActor
enum LeaveCopy {
  /// The icon, in the danger color (design rule K8: a destructive confirm).
  static let icon = PromptCopy.fallbackAlertIcon

  static func confirmation(for question: LeaveQuestion, answer: @escaping @MainActor @Sendable (Bool) -> Void) -> ConfirmationRequest {
    let one = question.pages.count == 1
    let sites = names(question.pages)
    let lost = "changes you made on \(sites) may not be saved."
    let title: String, message: String, verb: String
    switch question.action {
    case .close:
      title = one ? "Close this page?" : "Close these pages?"
      message = "Changes you made on \(sites) may not be saved."
      verb = "Close"
    case .move(let profile):
      title = one ? "Move this page?" : "Move these pages?"
      message = "\(one ? "It opens" : "They open") again in **\(profile)**, so \(lost)"
      verb = "Move"
    case .changeProfile(let profile):
      title = "Change profile?"
      message = "\(one ? "A page opens" : "Pages open") again in **\(profile)**, so \(lost)"
      verb = "Change"
    case .incognito(let on, let profile):
      title = on ? "Turn on Incognito?" : "Turn off Incognito?"
      message = "\(one ? "A page opens" : "Pages open") again in **\(profile)**, so \(lost)"
      verb = on ? "Turn On" : "Turn Off"
    case .deleteProfile(let profile):
      title = "Delete profile?"
      message = "\(one ? "A page" : "Pages") on **\(profile)** \(one ? "opens" : "open") again in another profile, so \(lost)"
      verb = "Delete"
    }
    let items = one ? [] : question.pages.map { page in
      ConfirmationRequest.Item(icon: "doc", title: page.titleForTabRow, detail: PromptCopy.host(page.url))
    }
    return ConfirmationRequest(
      title: title, message: message, icon: icon, items: items,
      buttons: [
        .init(title: verb, style: .danger, keyboardShortcut: ["return"]) { answer(true) },
        .init(title: "Stay", style: .cancel) { answer(false) },
      ],
      buttonsShareRow: true, iconIsDanger: true, onDismiss: { answer(false) })
  }

  /// The sites that asked, by host: "docs.google.com", "docs.google.com and mail.google.com", "docs.google.com,
  /// mail.google.com and 2 more".
  static func names(_ pages: [BrowserTab]) -> String {
    var seen = Set<String>()
    let hosts = pages.map { PromptCopy.host($0.url) }.filter { seen.insert($0).inserted }.map { "**\($0)**" }
    switch hosts.count {
    case 0: return "this page"
    case 1: return hosts[0]
    case 2: return "\(hosts[0]) and \(hosts[1])"
    default: return "\(hosts[0]), \(hosts[1]) and \(hosts.count - 2) more"
    }
  }

  /// A page's own "Leave site?" (a reload, a link, a typed address, Back or Forward): its card over the page.
  static func pageDialog(isReload: Bool, origin: URL?) -> (title: String, message: String, verb: String) {
    let message = "Changes you made on **\(PromptCopy.host(origin))** may not be saved."
    return isReload ? ("Reload this page?", message, "Reload") : ("Leave this page?", message, "Leave")
  }
}
