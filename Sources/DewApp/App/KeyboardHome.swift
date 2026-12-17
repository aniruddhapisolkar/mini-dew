import AppKit
import DewCore

/// The keyboard's home is the shown page (design rule M12). Whenever the key Dew window's keyboard drops to nothing
/// (the window itself is the first responder, or a view that left the window still is: a removed field's editor, a
/// removed popup's page) and nothing of Dew's holds it on purpose, the window's page takes it back on the next turn.
/// Each surface that let go of the keyboard (the find bar's Esc, a rename's Return, a click on the top bar, Dew Agent's
/// Esc, a side popup closing, a command modal's field taken out in the AppKit app's flush) needs no give-back of its
/// own.
///
/// Giving the page the keyboard only makes it the first responder (`focusContent`): the engine brings back the page's own
/// focus as it was. Dew never focuses or blurs a page's field here.
///
/// Checked as the main run loop goes to sleep (after the AppKit app's update flush, which takes fields out), by edge: the
/// moment a key window's keyboard is lost with no hold, not again while it stays lost. A browser window that becomes key
/// with its keyboard lost counts as that moment; a mini-window doesn't (a page popped out starts with the window holding
/// the keys, so D and ⌘W are Dew's, `BrowserHost.waitsForOrderIn`).
@MainActor
final class KeyboardHome {
  static let shared = KeyboardHome()

  private var observer: CFRunLoopObserver?
  private weak var lastKeyWindow: NSWindow?
  private var lastWanted = false
  /// The windows a Dew surface took the keyboard to on purpose (`keepOnWindow`), one each, with the view that holds it.
  private struct Hold {
    weak var window: NSWindow?
    weak var by: NSView?
  }
  private var holds: [Hold] = []

  /// Starts watching (the first browser window does it); once per app. `DEW_KEYBOARD_HOME=0`: not at all, as before
  /// (an E2E arm comparing the two).
  func install() {
    guard observer == nil, ProcessInfo.processInfo.environment["DEW_KEYBOARD_HOME"] != "0" else { return }
    let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { _, _ in
      MainActor.assumeIsolated { KeyboardHome.shared.check() }
    }
    // The default mode only: not inside a menu's, a drag's or a resize's tracking loop; it's checked again once it ends.
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .defaultMode)
    self.observer = observer
  }

  /// `window` holds the keyboard on purpose while `view` is in it and shown, until something else takes it: a card
  /// whose keys answer it (Dew Agent's question, as it takes the keyboard from Dew Agent's field). Takes it now. Once the view
  /// goes (answered, or the chat it's in closed or left for the list), the keyboard is lost again and goes home.
  func keepOnWindow(_ window: NSWindow, by view: NSView) {
    holds.removeAll { $0.window == nil || $0.window === window }
    holds.append(Hold(window: window, by: view))
    window.makeFirstResponder(nil)
  }

  private func isKept(_ window: NSWindow) -> Bool { holds.contains { $0.window === window } }

  /// Drops each hold whose window's keyboard went elsewhere, or whose view left that window or is hidden.
  private func dropEndedHolds() {
    holds.removeAll { hold in
      guard let window = hold.window, let view = hold.by else { return true }
      return window.firstResponder !== window || view.window !== window || view.isHiddenOrHasHiddenAncestor
    }
  }

  func check() {
    let window = NSApp.keyWindow
    dropEndedHolds()
    let wanted = window.map(wantsHome) ?? false
    let wasWanted = window === lastKeyWindow && lastWanted
    let becameKey = window !== lastKeyWindow
    lastKeyWindow = window
    lastWanted = wanted
    guard let window, wanted, !wasWanted else { return }
    if becameKey, home(of: window) is MiniWindowController { return }
    // On the next turn, as every give-back: a give-back of the surface's own queued before this one (a card's field
    // getting the keys back, `AppState.shellModalShownChanged`) runs first, and this finds nothing left to do.
    DispatchQueue.main.async { [weak window] in
      guard let window, window.isKeyWindow else { return }
      KeyboardHome.shared.sendHome(window)
    }
  }

  /// The keyboard goes home in `window` if it's still lost there and nothing holds it.
  func sendHome(_ window: NSWindow) {
    guard wantsHome(window) else { return }
    // A view out of the window can't be left as the first responder: the focus passes skip a field editor, and a key
    // typed would go to a field nobody sees.
    if Self.holderLeftWindow(window) { window.makeFirstResponder(nil) }
    switch home(of: window) {
    case let app as AppState: app.keyboardHomePass()
    case let mini as MiniWindowController: mini.keyboardHomePass()
    default: break
    }
  }

  /// `window`'s keyboard is lost and nothing holds it.
  private func wantsHome(_ window: NSWindow) -> Bool {
    guard Self.isLost(in: window), !isKept(window) else { return false }
    switch home(of: window) {
    case let app as AppState: return !app.holdsKeyboardOffPage
    case let mini as MiniWindowController: return !mini.holdsKeyboardOffPage
    default: return false
    }
  }

  /// Whose window it is: a browser window's `AppState`, a mini-window's controller, or nothing of ours (a popover, a
  /// panel, DevTools, an extension's window).
  private func home(of window: NSWindow) -> AnyObject? {
    if let controller = window.windowController as? MainWindowController, controller.app.window === window { return controller.app }
    if let mini = window.windowController as? MiniWindowController { return mini }
    return nil
  }

  /// Nothing has the keyboard: the window itself, or a view (or the field a field editor types for) no longer in it.
  static func isLost(in window: NSWindow) -> Bool {
    guard let responder = window.firstResponder else { return true }
    return responder === window || holderLeftWindow(window)
  }

  static func holderLeftWindow(_ window: NSWindow) -> Bool {
    guard let view = window.firstResponder as? NSView else { return false }
    if let editor = view as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView { return field.window !== window }
    return view.window !== window
  }
}

extension AppState {
  /// Something of Dew's has this window's keyboard on purpose, or there's no page for it to go to (design rule M12):
  /// the sign-in, the setup, a swipe chain, a command modal or a question (dialogs hold the keys themselves; a Peek or
  /// a pop-up is a page, its own home), customizing the buttons, a rename, a workspace's name or icon being edited, a
  /// New Page, Catch the Raccoon after its Esc, Dew Agent's shortcut card waiting for a key.
  var holdsKeyboardOffPage: Bool {
    if requiresSignIn || onboarding != nil || isClosed || presentationHold != nil || isCommandModalShowing { return true }
    if let modal = modals.current, !Self.isPageModal(modal) { return true }
    if buttonEditing.isEditing || sidebar.renamingTabID != nil || sidebar.renamingFolderItemID != nil
      || currentWorkspace?.liveState.editingAttribute != nil { return true }
    if commandSystem?.env.keyboard.capturing == true || commandSystem?.env.keyboard.recording != nil { return true }
    if modals.current != nil { return false }
    guard let tab = focusedTab, !tab.isNewPage else { return true }
    if let game = RaccoonGameWebView.game(for: tab.id), game.gaveKeyboardBack { return true }
    return false
  }

  private static func isPageModal(_ modal: ModalPresenter.Modal) -> Bool {
    if case .popup = modal { return true }
    return false
  }

  /// The keyboard goes home (`KeyboardHome`): the Peek's or pop-up's page on top, the game of Catch the Raccoon, else the
  /// shown page's pass (`focusDisplayedPage`, with its own rules).
  func keyboardHomePass() {
    guard let window else { return }
    if case .popup(let handle, _)? = modals.current {
      runtime.focusPage(handle, in: window)
      return
    }
    if let tab = focusedTab, let game = RaccoonGameWebView.game(for: tab.id), game.window === window {
      if !game.gaveKeyboardBack { window.makeFirstResponder(game) }
      return
    }
    focusDisplayedPage()
  }
}

extension MiniWindowController {
  /// The mini-window's keyboard stays off its page: a question, a modal shown here, no page. A Peek or a pop-up on top of
  /// its list is a page, the keyboard's home (`keyboardHomePass`), as in the main window (`AppState.isPageModal`).
  var holdsKeyboardOffPage: Bool {
    guard let tab, app.runtime.browser(for: tab) != nil else { return true }
    if case .popup? = modals.current, prompt.request == nil, !PageCards.hasCard(tab.id) {
      // The rest of `isPrompting`, past its modal check: a command modal shown in this mini-window.
      guard let commands = app.commandSystem else { return false }
      return CommandModalLayer.showsContent(commands.env.modals, miniWindowTabID: tab.id)
    }
    return isPrompting
  }

  /// Where a lost keyboard goes in a mini-window (`KeyboardHome.sendHome`): the Peek or pop-up on top of its list, as in
  /// the main window (`AppState.keyboardHomePass`), else its page.
  func keyboardHomePass() {
    if let window, case .popup(let handle, _)? = modals.current, handle.view.window === window {
      app.runtime.focusPage(handle, in: window)
      return
    }
    focusPage()
  }
}
