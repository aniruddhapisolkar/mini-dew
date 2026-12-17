import AppKit
import DewCore

/// Each page's own cards: its pop-up, its site's questions (location, camera, devices, files, a passkey), its alerts,
/// its sign-in box, a certificate or another app's link. They are the page's, not the window's: each card shows over
/// its page wherever the page shows (a pane, either side of
/// split view, a mini-window, HTML full screen), dims only that page, and goes and comes back with it. Nothing moves
/// them when the page changes place: a page that leaves the screen keeps its cards, unseen, and shows them again with
/// it.
///
/// A page's list (`ModalPresenter`) is made with its first card and kept until its browser goes (`browserGone`). Its
/// cards are drawn by a view of their own (`makeHost`, a `PageCardsRoot`), made when the first card comes up (a present
/// comes from the engine or a click) and kept while one is up, so a page shown again puts the same view back. The view
/// showing the page puts it in the page's card layer (`PageCardsLayerView`), the top of the pane, above what the pane
/// draws over the page (the find bar, suggestions, the agent's pointer), as the window's modal layer was above them
/// all; a Peek and the window's own cards (`AppState.modals`) stay in that window layer.
@MainActor
enum PageCards {
  /// The pages' lists, observed: a view that asks whether a page has a card up is updated when its list is made.
  @MainActor @Observable final class Store {
    var presenters: [UUID: ModalPresenter] = [:]
    /// A site's questions (by id) each page asked while it showed nowhere (`unseenQuestions`).
    var askedUnseen: [UUID: Set<String>] = [:]
  }
  private static let store = Store()
  private static var presenters: [UUID: ModalPresenter] {
    get { store.presenters }
    set { store.presenters = newValue }
  }
  private static var hosts: [UUID: NSView] = [:]
  /// The cards each page's list held at its last change: what came up since is new (`askedUnseen`).
  private static var known: [UUID: Set<String>] = [:]
  /// The card layers showing each page now (a pane can be drawn twice for a moment: the one in a window takes the cards).
  private static var layers: [UUID: [WeakLayer]] = [:]
  private struct WeakLayer { weak var view: PageCardsLayerView? }

  /// Hosting views made (perf harness: one per page per time it has cards up, not one per show).
  static var hostsMade = 0

  /// `tabID`'s list of cards, made with its first.
  static func presenter(for tabID: UUID) -> ModalPresenter {
    if let presenter = presenters[tabID] { return presenter }
    let presenter = ModalPresenter()
    presenter.onStackChange = { [weak presenter] in
      guard let presenter else { return }
      stackDidChange(tabID, presenter)
    }
    presenter.onShownChange = { showing in pageCardShown(tabID, showing) }
    presenters[tabID] = presenter
    return presenter
  }

  /// A page's card came up or its last one went: the window showing the page remembers what had the keyboard and gives
  /// it back once no card is up there, as for its own cards (`AppState.shellModalShownChanged`, design rule M12): the
  /// find bar's field has it back once a page's prompt() is answered.
  private static func pageCardShown(_ tabID: UUID, _ showing: Bool) {
    guard let app = (NSApp.delegate as? AppDelegate)?.appState else { return }
    for window in app.allWindows where [window.displayedPrimaryTab, window.displayedSecondaryTab].contains(where: { $0?.id == tabID }) {
      window.shellModalShownChanged(showing)
    }
  }

  /// `tabID`'s list when it has one.
  static func existingPresenter(for tabID: UUID) -> ModalPresenter? { presenters[tabID] }

  /// `tabID` has a card up.
  static func hasCard(_ tabID: UUID?) -> Bool { tabID.flatMap { presenters[$0]?.current } != nil }

  /// Every page's list (`dew`, the tests, a pop-up found by its browser).
  static var allPresenters: [ModalPresenter] { Array(presenters.values) }

  private static func stackDidChange(_ tabID: UUID, _ presenter: ModalPresenter) {
    noteUnseen(tabID, presenter)
    if presenter.current == nil {
      hosts.removeValue(forKey: tabID)?.removeFromSuperview()
    } else if hosts[tabID] == nil {
      let host = makeHost(tabID: tabID, presenter: presenter)
      host.autoresizingMask = [.width, .height]
      hosts[tabID] = host
      hostsMade += 1
    }
    refreshLayers(of: tabID)
    if presenter.current != nil { for entry in layers[tabID] ?? [] { entry.view?.focusCardField() } }
    // The page under a card stops hovering, wherever it is (shown or not: it keeps that until its last card goes).
    guard let app = (NSApp.delegate as? AppDelegate)?.appState else { return }
    // A side page's card wider than its pane grows the right panel for now; its last card gone, it goes back. Its page
    // keeps its size meanwhile (`holdPage`).
    holdPage(tabID, app: app)
    for window in app.allWindows where window.displayedSecondaryTab?.id == tabID { window.fitSideCard() }
    if let tab = app.library.tab(withID: tabID), let browser = app.runtime.browser(for: tab) {
      let shownIn = app.allWindows.first { [$0.displayedPrimaryTab, $0.displayedSecondaryTab].contains { $0 === tab } }
      if let shownIn { shownIn.updateMouseShield() } else { browser.setIgnoresMouseMoves(presenter.current != nil) }
    }
  }

  /// `layer` shows `tabID` now (nil: no page); it was showing `previous`.
  static func layer(_ layer: PageCardsLayerView, shows tabID: UUID?, previous: UUID?) {
    if let previous, previous != tabID {
      layers[previous] = layers[previous]?.filter { $0.view != nil && $0.view !== layer }
      if layers[previous]?.isEmpty == true { layers[previous] = nil }
      refreshLayers(of: previous)
    }
    if let tabID, !(layers[tabID] ?? []).contains(where: { $0.view === layer }) {
      layers[tabID] = (layers[tabID] ?? []).filter { $0.view != nil } + [WeakLayer(view: layer)]
    }
  }

  private static func refreshLayers(of tabID: UUID) {
    for entry in layers[tabID] ?? [] { entry.view?.refresh() }
  }

  /// A site's question (`answerWaits`) asked while its page showed nowhere: a
  /// needs-you card names the page and what it asks (`NeedsYou`'s `.waitingPage`), Go to it only; it's answered on the
  /// page's own card. It goes once the page shows (`pageShown`), or the question is answered or ends (a reload, the page
  /// closed). Newest last. A site asking only to send notifications isn't one (`onlyAsksToNotify`): it just waits there.
  static func unseenQuestions() -> [(tabID: UUID, modal: ModalPresenter.Modal)] {
    store.askedUnseen.flatMap { tabID, ids in
      (presenters[tabID]?.all ?? []).filter { ids.contains($0.id) }.map { (tabID, $0) }
    }
  }

  /// `tabID`'s list changed: what it holds still of its unseen questions stays; a site's question that came up while the
  /// page showed nowhere is one.
  private static func noteUnseen(_ tabID: UUID, _ presenter: ModalPresenter) {
    let ids = Set(presenter.all.map(\.id))
    let new = presenter.all.filter { answerWaits($0) && !$0.onlyAsksToNotify && known[tabID]?.contains($0.id) != true }
    known[tabID] = ids
    var unseen = (store.askedUnseen[tabID] ?? []).intersection(ids)
    if !isShown(tabID) { unseen.formUnion(new.map(\.id)) }
    let now: Set<String>? = unseen.isEmpty ? nil : unseen
    guard store.askedUnseen[tabID] != now else { return }
    store.askedUnseen[tabID] = now
    needsYouChanged()
  }

  /// `tabID` shows in a window on screen: its questions are seen, on its own card.
  static func pageShown(_ tabID: UUID) {
    // Read before writing: `removeValue` on the observed store is a change even when there's nothing to remove, and
    // every card layer's refresh comes here: a view that reads the store would refresh its card layer again, and again
    // (a hang).
    guard store.askedUnseen[tabID] != nil else { return }
    store.askedUnseen[tabID] = nil
    needsYouChanged()
  }

  /// A card layer in a window on screen shows `tabID`.
  private static func isShown(_ tabID: UUID) -> Bool {
    (layers[tabID] ?? []).contains { $0.view?.window?.isVisible == true }
  }

  private static func needsYouChanged() {
    (NSApp.delegate as? AppDelegate)?.appState?.services.needsYou.refresh()
  }

  /// The card layers in `window` showing a page now.
  static func shownLayers(in window: NSWindow) -> [PageCardsLayerView] {
    layers.values.joined().compactMap(\.view).filter { $0.window === window }
  }

  /// A site's question (a permission, the camera or microphone, opening another app, a device, files): its answers wait
  /// out a double-click interval after its card comes up or moves (`PageCardsLayerView.filter`), as main's cards at the
  /// window's top right did and Chromium's bubbles do. An alert, a sign-in or a passkey card asks for typing or a click
  /// the page can't stage, and keeps no grant.
  static func answerWaits(_ modal: ModalPresenter.Modal) -> Bool {
    switch modal {
    case .permission, .mediaCapture, .externalProtocol, .deviceChooser, .fileAccess: return true
    default: return false
    }
  }

  /// When each shown site question's card last came up or moved (`PageCardsLayerView`), by its id.
  private static var placedAt: [String: TimeInterval] = [:]

  /// `id`'s card came up or moved now: its answers wait a double-click interval again.
  static func notePlaced(_ id: String) { placedAt[id] = ProcessInfo.processInfo.systemUptime }

  /// These questions left every list (answered, ended): their placements go (`ModalPresenter`).
  static func forgetPlaced(_ ids: some Sequence<String>) {
    for id in ids { placedAt[id] = nil }
  }

  /// `id`'s answers wait still: its card came up on top of its list (`ModalPresenter`, any list: a page's, a window's, a
  /// mini-window's) or moved less than a double-click interval ago. One not placed yet (not on top of a list) waits.
  static func answerWaiting(_ id: String) -> Bool {
    guard let at = placedAt[id] else { return true }
    return ProcessInfo.processInfo.systemUptime - at < NSEvent.doubleClickInterval
  }

  /// One answer on a site question's card: its title, its role and what it does, and the lasting answers in its ⌄ (as
  /// its cards at the window's top right have them, not a "Remember for this site" tick).
  struct Answer {
    let title: String
    let role: ActionButtonRole
    let action: @MainActor () -> Void
    var more: [DewMenuItem] = []
    var moreLabel = "More ways to allow"
  }

  /// The answers of a site's permission, camera / microphone or open-app question, main answer first, each one waiting
  /// out the card's answer guard (`answerWaiting`: a row of a list opened before the card moved answers nothing), then
  /// `done`. Don't allow asks again next visit, Never allow (its ⌄) is the lasting block; Allow once, with Always
  /// allow in its ⌄ (an extension's camera / microphone: Always allow, with Allow once in its ⌄,
  /// `alwaysAllowFirst`); an engine that can't grant once: Not now and Always allow, no ⌄. Screen sharing: Don't allow and
  /// Allow, neither kept. Opening another app: Cancel, and Open <App> with Always open <App> in its ⌄. Nil: another kind.
  static func answers(for modal: ModalPresenter.Modal, done: @escaping () -> Void) -> [Answer]? {
    let id = modal.id
    // The card's own dismissal, run on the main actor with the answer.
    nonisolated(unsafe) let done = done
    func act(_ body: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
      {
        guard !answerWaiting(id) else { return }
        body()
        done()
      }
    }
    func row(_ title: String, checked: Bool, _ body: @escaping @MainActor () -> Void) -> DewMenuItem {
      DewMenuItem.button(title, image: checked ? nil : NSImage(size: NSSize(width: 16, height: 16)), checked: checked, action: act(body))
    }
    /// Allow once ⌄ (Always allow), or Always allow ⌄ (Allow once) when `always`, and Don't allow ⌄ (Never allow), for
    /// an engine that can grant once.
    func once(always: Bool = false, allow: @escaping @MainActor (_ remember: Bool) -> Void,
              deny: @escaping @MainActor (_ remember: Bool) -> Void) -> [Answer] {
      let first = always ? "Always allow" : "Allow once", second = always ? "Allow once" : "Always allow"
      return [Answer(title: first, role: .mainAction, action: act { allow(always) },
                     more: [row(first, checked: true) { allow(always) }, .divider, row(second, checked: false) { allow(!always) }]),
              Answer(title: "Don't allow", role: .cancelAction, action: act { deny(false) },
                     more: [row("Never allow", checked: false) { deny(true) }], moreLabel: "More ways to refuse")]
    }
    switch modal {
    case .permission(let request, _):
      if request.canAllowOnce {
        return once(allow: { request.respond(.allow, remember: $0) }, deny: { request.respond(.deny, remember: $0) })
      }
      let copy = PromptCopy.permissionAnswers(canAllowOnce: false)
      return [Answer(title: copy.allowTitle, role: .mainAction, action: act { request.respond(.allow, remember: copy.remember(allow: true, toggle: false)) }),
              Answer(title: copy.refuseTitle, role: .cancelAction,
                     action: act { request.respond(copy.refusal, remember: copy.remember(allow: false, toggle: false)) })]
    case .mediaCapture(let request, _, let isPrivate):
      if PromptCopy.isScreenShare(request.kinds) {
        return [Answer(title: "Allow", role: .mainAction, action: act { request.respond(allowed: request.kinds, remember: false) }),
                Answer(title: "Don't allow", role: .cancelAction, action: act { request.respond(allowed: [], remember: false) })]
      }
      if request.canAllowOnce {
        return once(always: alwaysAllowFirst(request), allow: { request.respond(allowed: request.kinds, remember: $0) },
                    deny: { request.respond(allowed: [], remember: $0) })
      }
      let copy = PromptCopy.mediaAnswers(screenShare: false, canAllowOnce: false, isPrivate: isPrivate)
      return [Answer(title: copy.allowTitle, role: .mainAction,
                     action: act { request.respond(allowed: request.kinds, remember: copy.remember(allow: true, toggle: false)) }),
              Answer(title: copy.refuseTitle, role: .cancelAction,
                     action: act { request.respond(allowed: [], remember: copy.remember(allow: false, toggle: false)) })]
    case .externalProtocol(let request):
      let name = PromptCopy.appName(at: NSWorkspace.shared.urlForApplication(toOpen: request.url)) ?? "another app"
      return [Answer(title: "Open \(name)", role: .mainAction, action: act { request.respond(open: true, remember: false) },
                     more: [row("Open \(name)", checked: true) { request.respond(open: true, remember: false) }, .divider,
                            row("Always open \(name)", checked: false) { request.respond(open: true, remember: true) }]),
              Answer(title: "Cancel", role: .cancelAction, action: act { request.respond(open: false, remember: false) })]
    default:
      return nil
    }
  }

  /// An extension's own page asking for the camera or microphone: Always allow comes first, Allow once in its ⌄. An
  /// extension records (a meeting recorder's offscreen document) long after the page that asked has closed, which ends
  /// a grant for this time; a website keeps Allow once first.
  static func alwaysAllowFirst(_ request: any MediaCaptureRequest) -> Bool {
    request.origin.flatMap { ExtensionFrames.extensionID(of: $0.absoluteString) } != nil
  }

  /// The screen share picker's answers (Share, Don't allow) wait out its card's answer guard as `answers` do: its id is
  /// the media question's (`ModalPresenter.Modal.id`).
  static func answerWaiting(screenShare request: any MediaCaptureRequest) -> Bool {
    answerWaiting(ModalPresenter.Modal.mediaCapture(request, tabTitle: nil, isPrivate: false).id)
  }

  /// `tabID`'s screen share picker, still unanswered, shown again (its page came back on screen): the pages to offer as
  /// they are now. A changed list makes the card again (its list, its pictures, the first choice); the same list keeps
  /// it as the person left it.
  static func refreshPicker(_ tabID: UUID, app: AppState) {
    guard case .mediaCapture(let request, _, _)? = presenters[tabID]?.current,
          let watched = request as? WatchedMediaCaptureRequest, let old = watched.picker, watched.outcome == nil,
          let fresh = app.effects.screenSharePicker(for: watched.base, askedBy: app.library.tab(withID: tabID)),
          fresh != old else { return }
    watched.picker = fresh
  }

  /// A page's card is up at `windowPoint` in `window` (its layer covers the page): hover stops there, as clicks do.
  static func covers(windowPoint: NSPoint, in window: NSWindow) -> Bool {
    layers.values.joined().contains { entry in
      guard let view = entry.view, view.window === window, !view.subviews.isEmpty else { return false }
      return view.bounds.contains(view.convert(windowPoint, from: nil))
    }
  }

  /// The hosting view of `tabID`'s cards, while one is up.
  static func host(for tabID: UUID) -> NSView? { hosts[tabID] }

  /// The page's browser went (freed, snoozed, a new browser for it, or closed): what it was asking goes, answered as a
  /// click beside it does. Its pop-up stays open with it, unseen, and shows again when it does (its list stays for it).
  static func browserGone(_ tabID: UUID) {
    guard let presenter = presenters[tabID] else { return }
    for modal in presenter.stack.reversed() where !modal.isPopup {
      presenter.remove(id: modal.id)
      ModalPresenter.answerDefault(modal)
    }
    if presenter.stack.isEmpty { forget(tabID) }
  }

  /// The page closed (marked done, its workspace deleted, closed on another Mac): its pop-up closes with it, its
  /// questions are answered as a click beside them does, and its list goes. Nothing would show the page again to bring
  /// its pop-up back.
  static func pageClosed(_ tab: BrowserTab, app: AppState) {
    if let popup = app.runtime.popupHandle(for: tab) {
      app.runtime.closePopup(popup)
      app.services.windows?.popupDidClose(popup)
    }
    guard let presenter = presenters[tab.id] else { return }
    for modal in presenter.take() {
      if case .popup(let handle, _) = modal { app.runtime.closePopup(handle) } else { ModalPresenter.answerDefault(modal) }
    }
    forget(tab.id)
  }

  /// A page under a card keeps its size while its pane grows for the card and gives back: one blocked on its alert,
  /// confirm or prompt, which can't lay out till it's answered, and any side page whose cards grow the panel (a site's
  /// question, a pop-up), which would otherwise lay out again under its card and move what the person was clicking.
  /// Worked out as its cards change, and wherever the side panel is fitted to them (`AppState.fitSideCard`: a page that
  /// becomes the side page with a question waiting, the divider dragged while grown).
  static func holdPage(_ tabID: UUID, app: AppState) {
    guard let tab = app.library.tab(withID: tabID), let browser = app.runtime.browser(for: tab),
          let container = browser.view.superview as? BrowserContainerView else { return }
    let holds = existingPresenter(for: tabID)?.stack.contains { if case .jsDialog = $0 { return true } else { return false } } == true
      || app.allWindows.contains { $0.sideCardGrows(for: tabID) }
    // The color the page's view shows where the page hasn't drawn: Chromium's host view's (the canvas the page last
    // reported), WebKit's under-page background.
    let fill = browser.pageEngine == .webkit ? browser.state.pageBackgroundColor?.nsColor.cgColor : browser.view.layer?.backgroundColor
    container.keepPageSize(of: browser.view, fill: holds ? fill ?? NSColor.white.cgColor : nil)
  }

  /// Where each page's top card is drawn, in its host's coordinates, and which card. `cardContains` asks the card view
  /// itself (`PageCardsRoot`).
  static var cardFrames: [UUID: (id: String, frame: CGRect)] = [:]

  private static func forget(_ tabID: UUID) {
    presenters[tabID]?.onStackChange = nil
    cardFrames[tabID] = nil
    presenters[tabID] = nil
    known[tabID] = nil
    if store.askedUnseen[tabID] != nil {
      store.askedUnseen[tabID] = nil
      needsYouChanged()
    }
    hosts.removeValue(forKey: tabID)?.removeFromSuperview()
    refreshLayers(of: tabID)
  }

  /// A pop-up closed by itself (window.close(), its page closed it): off its page's list.
  static func popupDidClose(_ popup: any BrowserHandle) {
    for presenter in presenters.values where presenter.holds(popup) { presenter.dismissPopup(popup) }
  }

  /// An extension's popup window moving to another page's list (`AppEffects.withdrawPopup`): off its page's, its
  /// questions kept.
  static func withdrawPopup(_ popup: any BrowserHandle) -> [ModalPresenter.Modal] {
    presenters.values.filter { $0.holds(popup) }.flatMap { $0.withdrawPopup(popup) }
  }
}

/// Holds the shown page's cards (`PageCards.host(for:)`), the size of the page's place; empty, it isn't hit.
final class PageCardsLayerView: NSView {
  private(set) var tabID: UUID?
  private weak var app: AppState?
  private var style: PageCardStyle = .pane
  private var keysBlocked = false
  /// The card shown here when it last came up or moved (`inAnswerGuard`).
  private var placedID: String?

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    isHidden = true
    layer?.masksToBounds = true
    layer?.cornerCurve = WindowCorners.layerCurve
    // Pointer action: none — a click anywhere on a page's card (its buttons too) focuses its pane, so its keys are its own
    let click = NSClickGestureRecognizer(target: self, action: #selector(clicked))
    click.delaysPrimaryMouseButtonEvents = false
    addGestureRecognizer(click)
  }

  @objc private func clicked() {
    guard let app, let tabID, let workspace = app.currentWorkspace, app.displayedSecondaryTab != nil else { return }
    let pane: FocusedPane? = app.displayedSecondaryTab?.id == tabID ? .secondary : app.displayedPrimaryTab?.id == tabID ? .primary : nil
    guard let pane else { return }
    if workspace.liveState.focusedOn != pane { workspace.liveState.focusedOn = pane }
    // Its card takes the keys now: its first field gets the keyboard, as when the card came up in the focused pane (not
    // when the keyboard is in the card already). Also when the pane was focused by the click before this ran.
    focusCardField()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Before a Tab reaches a field of a page's card (a mini-window's, full screen's), its card's fields are linked, as
  /// the main window links them (`MainWindow.linkLayerFields`).
  static func linkFieldsBeforeTab(_ event: NSEvent, in window: NSWindow) {
    guard event.type == .keyDown, event.keyCode == 48, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
          let field = editor.delegate as? NSView, let layer = containing(field) else { return }
    MainWindow.linkFields(in: layer)
  }

  /// The page card layer `view` is in, if any (Tab between a card's fields: `MainWindow.linkLayerFields`).
  static func containing(_ view: NSView) -> PageCardsLayerView? {
    var current: NSView? = view
    while let v = current {
      if let layer = v as? PageCardsLayerView { return layer }
      current = v.superview
    }
    return nil
  }

  /// A card's own key handling may act on a key now: always outside a page's card layer, and in one only while its card
  /// takes the keys (`PageCards.takesKeys`; the AppKit app's cards, whose keys are their own monitors').
  static func takesKeys(_ view: NSView) -> Bool {
    guard let layer = containing(view) else { return true }
    guard let app = layer.app, let tabID = layer.tabID, let window = layer.window else { return false }
    return PageCards.takesKeys(app, tabID: tabID, inBrowserWindow: window is MainWindow, keysBlocked: layer.keysBlocked)
  }

  /// What the windows' `sendEvent` does with an event first (`filter`).
  enum EventFilter { case pass, drop, resend(NSEvent) }

  /// The main window's, a mini-window's and HTML full screen's `sendEvent` ask this first: a click or a key that would
  /// answer a site's question too soon is dropped (`guardsAnswer`), and a quick click over a page's alert, confirm or
  /// prompt is resent as a first click (`asFirstClick`).
  static func filter(_ event: NSEvent, in window: NSWindow) -> EventFilter {
    if guardsAnswer(event, in: window) { return .drop }
    return asFirstClick(event, in: window).map { .resend($0) } ?? .pass
  }

  /// A site's question shows here and can't be answered yet: it came up or moved less than a double-click interval ago
  /// (`PageCards.answerWaits`). Centered over its page, at a spot a page can predict, a click it drew there, or the second
  /// click of a double-click that asked, would answer it unseen (an Always allow too).
  var inAnswerGuard: Bool {
    guard let tabID, let modal = PageCards.existingPresenter(for: tabID)?.current, PageCards.answerWaits(modal) else { return false }
    return placedID != modal.id || PageCards.answerWaiting(modal.id)
  }

  /// Its card came up, changed or moved: the answer guard starts again.
  private func notePlaced(moved: Bool) {
    guard let tabID, let modal = PageCards.existingPresenter(for: tabID)?.current else { placedID = nil; return }
    guard moved || placedID != modal.id else { return }
    placedID = modal.id
    PageCards.notePlaced(modal.id)
  }

  override func setFrameSize(_ newSize: NSSize) {
    let moved = newSize != frame.size
    super.setFrameSize(newSize)
    if moved, !subviews.isEmpty { notePlaced(moved: true) }
  }

  override func setFrameOrigin(_ newOrigin: NSPoint) {
    let moved = newOrigin != frame.origin
    super.setFrameOrigin(newOrigin)
    if moved, !subviews.isEmpty { notePlaced(moved: true) }
  }

  /// A click on a site's question's card in its guard (its down and its up), or Return, Enter or Space while such a card
  /// would take the keys, goes nowhere. A click beside the card, on the page's dim, isn't an answer: it does what a slow
  /// one does.
  private static func guardsAnswer(_ event: NSEvent, in window: NSWindow) -> Bool {
    switch event.type {
    case .leftMouseDown:
      // Pointer action: none — plumbing: a click on a site's question in its answer guard is dropped
      guard let hit = window.contentView?.superview?.hitTest(event.locationInWindow), let layer = containing(hit),
            layer.inAnswerGuard, layer.cardContains(event.locationInWindow) else { return false }
      upDropped = true
      return true
    case .leftMouseUp where upDropped:
      upDropped = false
      return true
    case .keyDown:
      // Return, Enter, and Space (with Full Keyboard Access it presses the focused button).
      guard [36, 76, 49].contains(event.keyCode) else { return false }
      // Only a question in sight: one placed under the sign-in or setup card leaves the keys to what shows.
      return PageCards.shownLayers(in: window).contains { !$0.isHiddenOrHasHiddenAncestor && $0.inAnswerGuard && takesKeys($0) }
    default:
      return false
    }
  }

  /// A quick click that goes on over a page's card from another view (the page's button that opened its alert, or an
  /// earlier alert's card, gone) reaches the card as a first click: AppKit sends a double or triple click's later clicks
  /// to the view its first click hit, here the page under the card, blocked on its alert, or a card no longer shown.
  /// Clicks that begin on the card shown (a double click in its field) are its own.
  private static func asFirstClick(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
    switch event.type {
    case .leftMouseDown:
      // Pointer action: none — plumbing: the first click this resent, let through as it is
      if event.timestamp == madeAt, event.clickCount == 1 { return nil }
      let hit = window.contentView?.superview?.hitTest(event.locationInWindow)
      // Pointer action: none — plumbing: a sequence's first click, remembered for its later clicks
      guard event.clickCount > 1 else { firstHit = hit; return nil }
      guard let hit, let layer = containing(hit),
            layer.showsPageDialog || layer.showsSiteQuestion && !layer.cardContains(event.locationInWindow) else { return nil }
      if let first = firstHit, first.window === window,
         hit === first || hit.isDescendant(of: first) || first.isDescendant(of: hit) { return nil }
      // A card that came up this turn (the click before opened its alert) is laid out at the window's next display
      // pass: laid out now, so the click lands on its dim, not on views not yet in place. Only here: laid out as it
      // attached, every alert's card appeared about two frames later (laid out at the narrow pane, then grown).
      layer.layoutSubtreeIfNeeded()
      upAsFirst = true
      return firstClick(event)
    case .leftMouseUp where upAsFirst:
      upAsFirst = false
      // Pointer action: none — plumbing: the resent click's mouse-up, resent with it
      return event.clickCount > 1 ? firstClick(event) : nil
    default:
      return nil
    }
  }

  /// Its card is a page's alert, confirm or prompt: the cards the quick-click resend is for. Never a site's question's
  /// card, whose answer a resent click would give unseen (`showsSiteQuestion`: only clicks beside it).
  private var showsPageDialog: Bool {
    guard let tabID, case .jsDialog? = PageCards.existingPresenter(for: tabID)?.current else { return false }
    return true
  }

  /// Its card is a site's question (`PageCards.answerWaits`): a quick click beside it, on the dim, is resent as the
  /// click-out it is (the question turned down, as a slow one does); never one on the card.
  private var showsSiteQuestion: Bool {
    guard let tabID, let modal = PageCards.existingPresenter(for: tabID)?.current else { return false }
    return PageCards.answerWaits(modal)
  }

  /// `windowPoint` is on the card shown here, not its dim. Not known yet (not laid out): taken as the card's.
  func cardContains(_ windowPoint: NSPoint) -> Bool {
    guard let tabID else { return false }
    return PageCards.cardContains(tabID: tabID, windowPoint: windowPoint) ?? true
  }

  /// What the click sequence's first click hit (AppKit's target for its later clicks).
  private static weak var firstHit: NSView?
  private static var upDropped = false
  private static var upAsFirst = false
  private static var madeAt: TimeInterval = -1

  private static func firstClick(_ event: NSEvent) -> NSEvent? {
    madeAt = event.timestamp
    return NSEvent.mouseEvent(with: event.type, location: event.locationInWindow, modifierFlags: event.modifierFlags,
                              timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                              eventNumber: event.eventNumber, clickCount: 1, pressure: event.pressure)
  }

  /// Clicks and hover go through while no card shows.
  override func hitTest(_ point: NSPoint) -> NSView? { subviews.isEmpty ? nil : super.hitTest(point) }

  func show(_ tabID: UUID?, app: AppState?, style: PageCardStyle, keysBlocked: Bool) {
    if tabID != self.tabID {
      PageCards.layer(self, shows: tabID, previous: self.tabID)
      self.tabID = tabID
    }
    if let app { self.app = app }
    self.style = style
    self.keysBlocked = keysBlocked
    refresh()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    refresh()
  }

  /// Puts the page's cards here, or takes them away (no page, no card up). Only a layer in a window takes them: a copy of
  /// the pane drawn outside one leaves them where they are seen.
  func refresh() {
    guard let tabID, let app, let host = PageCards.host(for: tabID) else {
      subviews.forEach { $0.removeFromSuperview() }
      isHidden = true
      return
    }
    guard window != nil else {
      if host.superview === self { host.removeFromSuperview() }
      isHidden = subviews.isEmpty
      return
    }
    for sub in subviews where sub !== host { sub.removeFromSuperview() }
    isHidden = false
    // In the window first, then the card: a card's field takes the keyboard as it appears (`onAppear`), which needs a
    // window to do it in.
    let attaching = host.superview !== self
    if attaching {
      PageCards.refreshPicker(tabID, app: app)
      host.removeFromSuperview()
      host.frame = bounds
      addSubview(host)
    }
    PageCards.update(host, app: app, style: style, inBrowserWindow: window is MainWindow, keysBlocked: keysBlocked)
    notePlaced(moved: attaching)
    if window?.isVisible == true { PageCards.pageShown(tabID) }
    if attaching { focusCardField() }
  }

  /// The card's first field (a sign-in's username, a prompt's text) takes the keyboard once the card is drawn, as the
  /// window's modal layer's did by itself: SwiftUI's own focus request from a hosting view inside the root's doesn't
  /// reliably reach the window (the page kept the keys and the typing). Only for the card that takes the keys, and not
  /// when the keyboard is in the card already.
  func focusCardField(tries: Int = 4) {
    // SwiftUI builds the card's fields on its next layout: looked for again a few times until they're there.
    DispatchQueue.main.asyncAfter(deadline: .now() + (tries == 4 ? 0 : 0.08)) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, let window = self.window, let host = self.subviews.first, let app = self.app, let tabID = self.tabID,
              PageCards.takesKeys(app, tabID: tabID, inBrowserWindow: window is MainWindow, keysBlocked: self.keysBlocked) else { return }
        if let responder = window.firstResponder as? NSView, responder.isDescendant(of: host) { return }
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, (editor.delegate as? NSView)?.isDescendant(of: host) == true { return }
        var fields: [NSTextField] = []
        func collect(_ v: NSView) {
          if let f = v as? NSTextField, f.isEditable, f.isEnabled, !f.isHidden { fields.append(f) }
          v.subviews.forEach(collect)
        }
        collect(host)
        let first = fields.min { a, b in
          let fa = a.convert(a.bounds, to: nil), fb = b.convert(b.bounds, to: nil)
          return abs(fa.maxY - fb.maxY) > 1 ? fa.maxY > fb.maxY : fa.minX < fb.minX
        }
        if let first { window.makeFirstResponder(first) } else if tries > 1 { self.focusCardField(tries: tries - 1) }
      }
    }
  }
}

extension PageCards {
  /// The margin kept beside a card in a pane too narrow for a pop-up card's smallest size
  /// (`PopupCardMetrics.minimum`): the narrowest side pane. The card fits the pane (a pop-up's action bar over its
  /// right edge).
  static let paneCardMargin: CGFloat = 8

  /// The widest a card can be in a pane `width` wide: the usual margin each side (`PopupCardMetrics.margin`)
  /// wherever a pop-up card's smallest size fits; in a narrower pane, the pane's width less `paneCardMargin` each side,
  /// however narrow. A card is never wider than its pane: a pop-up's (`popupLimit`), and a site's question's or an
  /// alert's (`ContentModalCard`, 300 to 460 wide, through `modalCardRoom`). A mini-window's cards are no wider than its
  /// page less 20 pt each side, as over the mini-window.
  static func paneCardWidth(in width: CGFloat) -> CGFloat {
    max(0, max(min(PopupCardMetrics.minimum.width, width - 2 * paneCardMargin), width - 2 * PopupCardMetrics.margin))
  }

  /// The card the person sees on top takes the keys: not while one of the window's own cards (an agent's question, a
  /// confirmation, Peek) or a command modal is over it, and in split view only the focused pane's (a mini-window's or full
  /// screen's page is the only one there). Return must never answer a site's question the person can't see or isn't in.
  static func takesKeys(_ app: AppState, tabID: UUID, inBrowserWindow: Bool, keysBlocked: Bool) -> Bool {
    guard !keysBlocked else { return false }
    guard inBrowserWindow else { return true }
    guard app.modals.current == nil, !app.isCommandModalShowing else { return false }
    // In split view only the focused pane's: the key monitor sees every key in the window, and a Return typed into the
    // other page must never answer this page's question. A click on the card focuses its pane (`PageCardsLayerView`).
    return app.displayedSecondaryTab == nil || app.focusedTab?.id == tabID
  }
}

/// Where a page's cards show: a pane (dims only the page, cards no wider than it), or a mini-window's page.
enum PageCardStyle { case pane, miniWindow }

/// A pop-up's card, wherever it shows (`PresentedModalView` draws it): the margin kept around it and its smallest size.
/// Shared, so the side panel's fit (`AppState.fitSideCard`) reads the same numbers.
enum PopupCardMetrics {
  static let margin: CGFloat = 16
  /// The smallest card an extension's popup window gets (its action bar stays over it).
  static let minimum = CGSize(width: 200, height: 120)
}

extension AppState {
  /// A click into a page's card (its pop-up's page, a field of its question) makes that page's pane the focused one, as a
  /// click on the page does: its card then takes the keys (`PageCards.takesKeys`), and the pop-up's commands (⌘W, ⌘L, the
  /// action bar's) act on it, not on the other pane's page.
  /// The same for the Agents hub's chat (Dew Agent's or an outside agent's, `ShellExtras.agentChat`): a field of it taking the
  /// keyboard makes its pane the focused one, so its row is the lit one (`TabRowPill`), not the side page's still.
  func focusPane(ofCardResponder responder: NSResponder?) {
    guard let view = responder as? NSView, let workspace = currentWorkspace else { return }
    if workspace.isAgents, let chat = AppExtras.shell?.agentChat(containing: view) {
      let threadID = chat.thread
      // A setup's live chat is drawn over the main pane's page (`hubSetupShown`).
      let pane: FocusedPane? = chat.live || DewPage.agentThreadID(displayedPrimaryTab?.url) == threadID ? .primary
        : DewPage.agentThreadID(displayedSecondaryTab?.url) == threadID ? .secondary : nil
      if let pane, workspace.liveState.focusedOn != pane { workspace.liveState.focusedOn = pane }
      return
    }
    guard let layer = PageCardsLayerView.containing(view), let tabID = layer.tabID else { return }
    let pane: FocusedPane? = displayedSecondaryTab?.id == tabID ? .secondary : displayedPrimaryTab?.id == tabID ? .primary : nil
    guard let pane, workspace.liveState.focusedOn != pane else { return }
    workspace.liveState.focusedOn = pane
  }
}

// The view that draws a page's cards (`PageCardsRoot`). A page's place puts it in its card layer
// (`PageCardsLayerView`): a pane (`PageCard`), a mini-window's page (`MiniWindowRoot`) and HTML full screen
// (`HTMLFullscreenRoot`).

extension PageCards {
  /// The view that draws `tabID`'s cards (`PageCardsRoot`), made with its first card.
  static func makeHost(tabID: UUID, presenter: ModalPresenter) -> NSView {
    PageCardsRoot(tabID: tabID, presenter: presenter)
  }

  /// `host` (from `makeHost`) as the layer showing it now has it: its place's style. Its keys are the card's own
  /// monitors', which ask the layer (`PageCardsLayerView.takesKeys`) as each key comes.
  static func update(_ host: NSView, app: AppState, style: PageCardStyle, inBrowserWindow: Bool, keysBlocked: Bool) {
    (host as? PageCardsRoot)?.update(app: app, style: style)
  }

  /// The width `tabID`'s top card takes where nothing narrows it: a prompt card's own, widened to keep its title and its
  /// row of buttons on one line (`PromptCard.naturalWidth`, up to 460 pt). nil: no prompt card up (a pop-up).
  static func shownCardWidth(tabID: UUID, app: AppState) -> CGFloat? {
    (host(for: tabID) as? PageCardsRoot)?.shownCardWidth(app: app)
  }

  /// The point (in the window) is on `tabID`'s top card, not its dim (`PageCardsLayerView`'s answer guard). nil: no card.
  static func cardContains(tabID: UUID, windowPoint: NSPoint) -> Bool? {
    (host(for: tabID) as? PageCardsRoot)?.cardContains(windowPoint: windowPoint)
  }
}

/// What a page's card layer draws (`PageCardsRoot`): the page dimmed (only the page: gray at 30 % in luminosity in a pane,
/// black at 10 % in a mini-window) and its top card centered over it, sized to the page's place. A click on the dim does
/// what one beside the window's modal does (`ShellModalLayer.backdropTapped`). In a pane no card is wider than the
/// pane allows (`PageCards.paneCardWidth`): a pop-up's (`PopupStack.inPane`) and a site's question's or an alert's
/// (`PromptCard.fit(room:)`); a mini-window's no wider than its page less 20 pt each side.
@MainActor
final class PageCardsRoot: NSView {
  let tabID: UUID
  let presenter: ModalPresenter
  private weak var app: AppState?
  private var style: PageCardStyle = .pane
  private let backdrop = ShellModalLayer.Backdrop()
  private var card: NSView?
  private var cardKey: String?
  /// The top card as the observation last read it (`layout()` reads this copy).
  private var shown: ModalPresenter.Modal?
  private var observation: StateObservation?

  init(tabID: UUID, presenter: ModalPresenter) {
    self.tabID = tabID
    self.presenter = presenter
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(backdrop)
    backdrop.tap = { [weak self] in
      guard let self, let app = self.app, let modal = self.presenter.current else { return }
      ShellModalLayer.backdropTapped(modal, in: self.presenter, app: app)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Nothing of its own takes a click: the dim and the card do.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  func update(app: AppState, style: PageCardStyle) {
    let restyled = style != self.style
    self.app = app
    self.style = style
    guard observation == nil else {
      if restyled { takeShown() }
      return
    }
    // Value-compared: the top card by its view key (which request, which pop-up and its page).
    observation = StateObservation(value: { [weak self] () -> Reads in
      var r = Reads()
      guard let self else { return r }
      let modal = self.presenter.current
      r.add(modal.map { PromptCards.viewKey(for: $0) })
      if case .popup(_, let sourceID)? = modal { r.add(sourceID) }
      return r
    }, changed: { [weak self] _ in self?.takeShown() })
    takeShown()
  }

  /// The top card's width where nothing narrows it (`PageCards.shownCardWidth`): made now if it isn't yet (its page's
  /// list just changed, and the side panel grows for it before the card's observation runs).
  func shownCardWidth(app: AppState) -> CGFloat? {
    if self.app == nil { self.app = app }
    if shown?.id != presenter.current?.id || card == nil { takeShown() }
    return card.flatMap(PromptCard.first(in:))?.naturalWidth
  }

  /// The point (in the window) is on the card shown, not the dim. nil: no card, or not yet made or placed for the top of
  /// the list.
  func cardContains(windowPoint: NSPoint) -> Bool? {
    guard shown?.id == presenter.current?.id else { return nil }
    if needsLayout { layoutSubtreeIfNeeded() }
    guard let card, !card.isHidden, !card.frame.isEmpty else { return nil }
    return card.frame.contains(convert(windowPoint, from: nil))
  }

  /// The card for the top of the page's list, made as it changes (a new one per view key; the pop-ups' stack kept while
  /// pop-ups are on top), not in `layout()`, which only places it.
  private func takeShown() {
    guard let app else { return }
    let modal = presenter.current
    shown = modal
    let key = modal.map { $0.isPopup ? "popups" : PromptCards.viewKey(for: $0) }
    if key != cardKey {
      cardKey = key
      card?.removeFromSuperview()
      card = nil
      if let modal {
        let view = modal.isPopup ? PopupStack(app: app, presenter: presenter) : PromptCards.view(for: modal, presenter: presenter, app: app)
        addSubview(view)
        card = view
      }
    }
    if let popups = card as? PopupStack {
      popups.inPane = style == .pane
      popups.inMiniWindow = style == .miniWindow
    }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    backdrop.frame = bounds
    switch style {
    case .pane:
      backdrop.layer?.backgroundColor = nil
      backdrop.showTone(effectiveAppearance, hole: .zero)
    case .miniWindow:
      backdrop.showTone(nil, hole: .zero)
      backdrop.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.1).cgColor
    }
    guard let card else { return }
    if let popups = card as? PopupStack, case .popup(let handle, let sourceID)? = shown {
      popups.frame = bounds
      popups.show(front: handle, sourceTabID: sourceID)
      return
    }
    // No wider than the pane allows, or than the mini-window's page less 20 pt each side (`modalCardRoom`).
    PromptCard.fitAll(in: card, room: style == .pane ? PageCards.paneCardWidth(in: bounds.width) : bounds.width - 40)
    let size = card.fittingSize
    card.frame = CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(),
                        width: size.width, height: size.height)
  }
}
