import Foundation

/// What to do with a key event.
public enum KeyDispatch: Equatable, Sendable {
  /// Deliver the event to the responder (web page / text field).
  case passThrough
  /// Swallow it (a Dew shortcut ran). The matching keyUp is swallowed too.
  case consume
  /// Swallow it and close the key window (⌘W in a non-main window: DevTools, sheets…).
  case consumeAndCloseKeyWindow
}

/// The ordered keyboard pipeline (key down, key up, flags changed).
///
/// Two entry points see key-downs:
/// - `handleKeyDown(_:snapshot:)` — **pre-dispatch**, from the NSEvent local monitor (before the web page).
///   Layer-behind shortcuts are skipped here unless native UI has focus.
/// - `handleUnconsumedKeyDown(_:snapshot:)` — **post-dispatch**, from the engine
///   (`BrowserHandleDelegate.browser(_:handleKeyEvent:isPreDispatch: false)`) when the page did not consume the key.
///   Runs the "second pass": any ⌘ shortcut and every layer-behind shortcut (old same-timestamp re-dispatch).
@MainActor
public final class KeyEventPipeline {
  public let env: CommandEnvironment
  public let translator: any KeyTranslating

  private var context: any CommandContext { env.context }
  private var keyboard: KeyboardModeState { env.keyboard }

  private var lastKeyDownTimestamp: TimeInterval?
  /// The key of a key-down Dew took: its key-up is taken too, whatever is held by then (⌃ or ⌘ let go before the letter:
  /// the page would get a key-up of a key it never saw go down).
  private var clearEventOnKeyUp: UInt16?
  /// A key handed to the page that matched a Dew shortcut; on its key-up, a quick second press shows a toast. `kept` is
  /// set when Dew would still run it after the page (the second pass): the page kept it, so "<Site> is using ⌘K".
  /// `nil`: Dew doesn't check after the page for it, so its shortcuts really are off there: "Shortcuts disabled".
  private var processShortcutOnKeyUp: (keyCode: UInt16, modifiers: ShortcutModifiers, kept: KeptShortcut?)?
  private var storedBlockedPress: (keyCode: UInt16, modifiers: ShortcutModifiers, timestamp: TimeInterval)?
  /// The last "<Site> is using …": which command, and when (a slow page passing on the first press after all takes it
  /// back, `secondPass`).
  private var lastPageKeptToast: (id: CommandID, key: String, at: Date)?

  /// A Dew shortcut handed to the page first that the second pass would run if the page passed on it.
  struct KeptShortcut {
    let id: CommandID
    let shortcut: Shortcut
    /// The page that has the key (in a Peek or sign-in popup, the popup's).
    let site: String
    /// Holding the override key makes Dew run it before the page, so the toast offers it ("Hold fn"). Not for a
    /// layer-behind one (⌘F, ⌘R, Classic's Chrome page-first keys): the page gets those first even then.
    let overrideRunsIt: Bool
  }
  /// The key ⌘Q is held on (its key-up ends the hold; ⌘ may be up by then, and the key types something else without it
  /// on Dvorak – QWERTY ⌘).
  private var holdingQuitKeyCode: UInt16?
  private let quitTimer = DelayedAction()
  /// Returns once the ⌘Q hold timer's action has run or been dropped (tests).
  func quitTimerSettled() async { await quitTimer.settled() }
  private let longPressTimer = DelayedAction()
  /// Returns once the modifier long-press timer's action has run or been dropped (tests).
  func longPressTimerSettled() async { await longPressTimer.settled() }
  private let escapeUnfocus = DelayedAction()
  /// Returns once Esc's delayed leaving of a page's field has run or been dropped (tests).
  func escapeUnfocusSettled() async { await escapeUnfocus.settled() }
  /// The last Esc a page got under Modern (its page and when, the event's timestamp): a second within
  /// `Timing.doubleEscapeWindow` is a double Esc (design rule M12). Any other key-down between them starts over.
  private var pageEscape: (tabID: UUID, timestamp: TimeInterval)?
  /// The last Esc DevTools docked beside a page got under Modern (the event's timestamp): a second within
  /// `Timing.doubleEscapeWindow` gives the keyboard to that page (design rule M12). Any other key-down between starts
  /// over.
  private var devToolsEscape: TimeInterval?
  /// The pages a firm leave put a hold on (`PageFocusScripts.leaveField`), until a click lands in one.
  private var heldPages: Set<UUID> = []
  /// Set by the shell: Esc gave a video's plain keys back to Dew (`KeyboardFocusSnapshot.mediaFocused` goes false until
  /// the next click in that page).
  public var releaseMediaKeys: (@MainActor () -> Void)?

  /// Day formatter for the once-a-day "Shortcuts disabled" toast.
  public var today: () -> String = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.locale = Locale(identifier: "en_US_POSIX")
    return formatter.string(from: Date())
  }

  /// The shortcut checks skip what can't match before walking every shortcut (a key typed into a page's field, a key no
  /// reserved shortcut has): same results, less work per key. Off: every walk as before (the tests compare the two).
  var usesKeyFastPaths = true

  public init(env: CommandEnvironment, translator: any KeyTranslating) {
    self.env = env
    self.translator = translator
  }

  // MARK: - Key down (pre-dispatch)

  public func handleKeyDown(_ event: KeyEvent, snapshot: KeyboardFocusSnapshot) -> KeyDispatch {
    let dispatch = keyDownDispatch(event, snapshot: snapshot)
    // The responder got this key after Dew took a press of it (its repeats, once ⌃ or ⌘ was let go with the letter still
    // held; or that press's key-up never came): the release is the responder's too, not a key-down left without one.
    if dispatch == .passThrough, clearEventOnKeyUp == event.keyCode { clearEventOnKeyUp = nil }
    return dispatch
  }

  private func keyDownDispatch(_ event: KeyEvent, snapshot: KeyboardFocusSnapshot) -> KeyDispatch {
    guard env.allowsBrowserCommands() else { return .passThrough }
    // The New Page's own search isn't up for this key when its page left the pane, or the keyboard is in the other pane's
    // page: that page's Esc, single keys and shortcuts are its own (it goes; the New Page keeps its words).
    if case .webContent(let area) = snapshot.responder, snapshot.miniWindowTabID == nil {
      env.dropEmbeddedNewPageSearchIfNotItsPages(keyboardIn: area)
    } else {
      env.dropEmbeddedNewPageSearchIfNotItsPages()
    }
    // The person's commands hold keys only where they're commands (the workspace in front, Ask Dew on).
    env.followUserCommands()
    let keys = shortcutCharacters(event)
    let keyCharacter = keys.label
    let flags = event.relevantModifiers
    // A key the pipeline sees between two modifier presses: the second press isn't a double-tap (⌥ tap, a letter, ⌥
    // again), and the modifiers held with it don't count as a tap when let go. Held: what flagsChanged reported, not the
    // event's flags, which carry fn on every arrow (↓ to a row, then double-tap ⌘ still locks).
    keyboard.lastNonEmptyModifiers = nil
    if !keyboard.currentModifiers.isEmpty { keyboard.modifiersMadeAChord = true }
    // 英数 / かな (`KeyCode.inputSourceKeys`) go to the input method, whatever has the keyboard: on a JIS keyboard
    // they type a space, which isn't Space (Lazy Search's empty field, Modern's Space on a page), nor a key to record.
    if event.switchesInputSource { return .passThrough }

    // 0. Shortcut recording (remap UI): any key but Esc becomes the new shortcut, whichever window has the keyboard (its
    // "Recording shortcut…" popover may: Dew's own popover takes it, and isn't a browser window). Keys the store refuses
    // (⌘Q, ⌥⌘Q: `Shortcut.quitsDew`) leave the command's keys as they were; the popover stays and says why.
    if let recording = keyboard.recording {
      if event.keyCode != KeyCode.escape {
        // What the key matches first (AZERTY's ⌘ + the "&" key is ⌘1, ⌥ + it ⌥1).
        let digit = flags == .command ? keys.numberRowDigit ?? keys.digit : keys.digit
        let key = ShortcutKey.fromTranslated(digit ?? keyCharacter ?? "_")
        let modifiers = flags.subtracting(env.overrideFlag)
        let shortcut = Shortcut(key, modifiers)
        if env.shortcuts.refusal(shortcut, for: recording.id) != nil {
          keyboard.recordingRefused = shortcut
          return consumed(event)
        }
        env.shortcuts.update(shortcut, replacing: recording.shortcut, for: recording.id)
      }
      keyboard.recording = nil
      return consumed(event)
    }

    // 1. Non-app windows: ⌘W closes them; the HTML-fullscreen video window keeps the PiP shortcut.
    if case .other(let fullscreenTabID) = snapshot.window {
      if flags.contains(.command) && keyCharacter == "w" { return consumed(event, .consumeAndCloseKeyWindow) }
      // Any of the command's bound keys (not only the one hints show), as their keys read on the layout.
      if let fullscreenTabID, env.shortcuts.shortcuts(for: .togglePipInMainPage).contains(where: { bound in
           let pip = env.shortcuts.keycap(bound)
           return !env.shortcuts.isDisabled(bound) && flags == pip.modifiers && keyCharacter == pip.key.character
         }) {
        context.togglePictureInPicture(fullscreenTabID)
        return consumed(event)
      }
      return .passThrough
    }
    if case .none = snapshot.window { return .passThrough }

    // 2. Same event seen again (re-dispatched because the page didn't handle it): second pass.
    if event.timestamp == lastKeyDownTimestamp {
      return secondPass(event, snapshot: snapshot)
    }
    // 3.
    lastKeyDownTimestamp = event.timestamp
    // A double Esc is two Escs in a row to a page: any other key between them, or an Esc something else takes, ends it.
    let previousPageEscape = pageEscape
    pageEscape = nil
    let previousDevToolsEscape = devToolsEscape
    devToolsEscape = nil

    // 4b. Dew Agent's shortcut card: the keys go back to it, unwritten.
    if let capture = keyboard.capture {
      keyboard.capture = nil
      keyboard.capturing = false
      if event.keyCode == KeyCode.escape {
        capture(nil)
      } else {
        let digit = flags == .command ? keys.numberRowDigit ?? keys.digit : keys.digit
        capture(Shortcut(ShortcutKey.fromTranslated(digit ?? keyCharacter ?? "_"), flags.subtracting(env.overrideFlag)))
      }
      return consumed(event)
    }

    // 5. A key press ends a modifier long-press.
    longPressTimer.cancel()

    // 6. No shortcuts while typing in DevTools, but DevTools' own ⌥⌘I and ⌥⌘J (their bound keys), and from DevTools
    // docked beside the page the keys Chrome takes before it (as before a page's typing) and ⌘Q. ⌥⌘I and ⌥⌘J inside
    // DevTools docked beside the page close it (⌥⌘I) as in Chrome: passed on, DevTools leaves them to the page's window,
    // where the engine runs no Chrome command. Its other ⌘ keys reach Dew after it, when it passes on them.
    if snapshot.responder == .devTools {
      for id in [CommandID.showInspectorMain, .showConsoleMain] where env.shortcuts.shortcuts(for: id).contains(where: { bound in
        let key = env.shortcuts.keycap(bound)
        return !env.shortcuts.isDisabled(bound) && flags == key.modifiers && keyCharacter == key.key.character
      }) {
        if !event.isARepeat { env.run(id, keyboardShortcut: true) }
        return consumed(event)
      }
      // The keys that run before a page being typed in run before DevTools too (step 13): Chrome's reserved ones in
      // Classic (⌃Tab, ⌘T, ⌘W, ⌃PgDn…), Modern's own few. Chrome takes them before DevTools, which binds none of them.
      let asPageTyping = KeyboardFocusSnapshot(window: snapshot.window, responder: .webContent(.primary), editableFocused: true)
      if let dispatch = reservedDispatch(event, keys: keys, snapshot: asPageTyping) {
        return dispatch
      }
      // ⌘Q: hold or double-tap, as from a page (step 7). The menu's Quit has no key for DevTools to pass it on to.
      if Shortcut.quitsDew(flags, keyCharacter) {
        return handleQuit(event)
      }
      // Modern (not in Focus): Esc twice within the double-Esc window gives the keyboard back to the page beside it and
      // leaves its field, so Space and Dew's single keys work again. One Esc is DevTools' alone (autocomplete, an edit,
      // the Console drawer); both reach it, so a drawer the first toggled the second toggles back.
      if event.keyCode == KeyCode.escape, flags.isEmpty, !event.isARepeat,
         env.shortcutMode(ignoreTextField: true, snapshot: snapshot) == .preferDew {
        if let previous = previousDevToolsEscape, event.timestamp - previous <= env.timing.doubleEscapeWindow {
          scheduleLeaveDevTools()
        } else {
          devToolsEscape = event.timestamp
        }
      }
      return .passThrough
    }

    // 6b. The favorites' ⌥ number badges are on screen (⌥ held alone 0.8 s): ⌥ + a shown number opens that favorite, also
    // from a page's text field, where a quick ⌥ + number types its character. The state is checked
    // again: a native field, a modal, a popup or a mini-window can have come up while ⌥ was held, or the sidebar gone.
    if flags == .option, !keyboard.favoriteBadgePlaces.isEmpty, env.favoriteShortcutsAllowed(snapshot),
       let place = keyboard.favoriteBadgePlaces.first(where: { place in
         guard let shortcut = env.shortcuts.appMapping[.goToFavorite(place)]?.first,
               shortcut.modifiers == .option else { return false }
         return shortcut.key.character == keys.label || shortcut.key.character == keys.digit
       }) {
      env.run(.goToFavorite(place), keyboardShortcut: true, eventCharacters: event.characters)
      return consumed(event)
    }

    // 7. ⌘Q: hold (1 s) or double-tap to quit; auto-repeat swallowed.
    if Shortcut.quitsDew(flags, keyCharacter) {
      return handleQuit(event)
    }

    // 8. Esc.
    if event.keyCode == KeyCode.escape {
      // A small panel over the modal / page (the import options) closes first, not what's under it.
      if flags.isEmpty, env.escapeClosesTransientPanel?() == true { return consumed(event) }
      // Only from the window the modal shows in (the main window's Help stays when Esc is pressed in a mini-window).
      if let modal = env.modals.modal, !modal.isPopup, env.modals.showingInMiniWindowTabID == snapshot.miniWindowTabID {
        // Settings' Esc clears its search first: a held Esc doesn't go on to close it.
        if event.isARepeat, case .accountPreferences = modal { return consumed(event) }
        env.modals.clickOut(keyboardShortcut: true)
        return consumed(event)
      }
      // Esc in a Peek's find field closes the find bar (the field's own Esc), not the Peek.
      if context.popupModalIsPeek, context.peekIsFinding, snapshot.responder == .findField {
        return .passThrough
      }
      // Esc closes a Peek, but first leaves a field of its page being typed in (below).
      if context.popupModalIsPeek, let popupID = context.popupModalTabID, flags.isEmpty,
         !(snapshot.isWebContent && snapshot.editableFocused) {
        context.handlePopup(popupID, action: .close)
        return consumed(event)
      }
      if context.isSelectMode, env.shortcutMode(includePanelOverride: true, snapshot: snapshot) == .preferDew {
        context.selectedTabIDs = []
        return consumed(event)
      }
      // A video holding the plain keys (step 13b) gives them back to Dew, as Modern's Esc leaves a page's field; the
      // page still gets the Esc. Not in its full screen (the shell's own window takes the Esc before this: step 1),
      // where Esc only ends the full screen (`releaseMediaKeys` checks a page in full screen in its pane too).
      if flags.isEmpty, !event.isARepeat, snapshot.isWebContent, snapshot.mediaFocused { releaseMediaKeys?() }
      if flags.contains(.command) {
        if context.chrome.focusMode { env.run(.focusMode, keyboardShortcut: true) }
      } else if case .webContent(let area) = snapshot.responder,
                env.shortcutMode(ignoreTextField: true, snapshot: snapshot) == .preferDew,
                let tabID = pageTabID(area: area, snapshot: snapshot) {
        // Modern: Esc leaves the page's field so single keys work again; the key still reaches the page. A second Esc
        // to the same page soon after (not a held key's repeat) is the firm leave: in every frame, and the page can't
        // take a field back by script until the person clicks or types in it. It's Dew's while a field has the focus,
        // so the page's own Esc can't put it back; else the page gets it (its dialogs close one per Esc).
        let counts = flags.isEmpty && !event.isARepeat
        if counts, let previous = previousPageEscape, previous.tabID == tabID,
           event.timestamp - previous.timestamp <= env.timing.doubleEscapeWindow {
          pageEscape = (tabID, event.timestamp)
          scheduleLeaveField(tabID, firm: true)
          return snapshot.editableFocused ? consumed(event) : .passThrough
        }
        if counts { pageEscape = (tabID, event.timestamp) }
        if snapshot.editableFocused { scheduleLeaveField(tabID, firm: false) }
      }
      return .passThrough
    }

    // 9a. Search from anywhere's keys close the window's Lazy Search they opened (the command toggles), though its field
    // has the keyboard: a native field's keys go on to the menus, and no menu item has ⌥⌘N. Only keys with ⌘, as for
    // the Workspaces sheet below.
    if case .textField(true, _) = snapshot.responder, env.modals.modal?.isLazySearch == true, flags.contains(.command),
       isShortcut(event, keys: keys, of: .searchFromAnyApp) {
      if !event.isARepeat { env.run(.searchFromAnyApp, keyboardShortcut: true) }
      return consumed(event)
    }

    // 9a'. The New Page's own field is its page's (the page is the search): a ⌘ key it doesn't type, move, delete or
    // pick with runs Dew's shortcut there, as a key a page's field passes on (⌘T, ⇧⌘T, ⌘L, ⌘W, ⌘1), on that page and its
    // pane (the Side Page's ⌘W closes the Side New Page, never main's page); the Edit menu's keys stay the field's.
    // When empty and workspace-switch New Page is on, ⌘↑/⌘↓ and Classic's ⌃1…⌃9 also switch workspaces so keyboard
    // switching keeps working when each workspace lands on a New Page. A floating bar's field keeps them all.
    if case .textField(true, let isEmpty) = snapshot.responder,
       flags.contains(.command) || (isEmpty && flags.contains(.control)
         && env.context.workspaceSwitchLanding == .newPage && env.context.currentWorkspace?.isQuick != true),
       case .lazySearch(let request)? = env.modals.modal, env.isEmbeddedNewPageSearch(env.modals.modal) {
      let pane: FocusArea = request.modifiers?.contains(.side) == true ? .secondary : .primary
      let typing = KeyboardFocusSnapshot(window: snapshot.window, responder: .webContent(pane), editableFocused: true)
      if let match = secondPassMatch(event, snapshot: typing), !Self.fieldEditMenuShortcuts.contains(match.shortcut) {
        let isControlWorkspaceJump = !flags.contains(.command)
          && (0..<9).contains { match.id == .goToWorkspace($0) }
        if flags.contains(.command) || isControlWorkspaceJump {
          let blocked = Self.fieldEditingKeyCodes.union(Self.fieldPickingKeyCodes).contains(event.keyCode)
          let workspaceStep = isEmpty && env.context.workspaceSwitchLanding == .newPage
            && env.context.currentWorkspace?.isQuick != true
            && (match.id == .nextWorkspace || match.id == .previousWorkspace)
          if !blocked || workspaceStep {
            if !(event.isARepeat && DefaultShortcuts.chromeUnrepeated.contains(match.id)) {
              env.run(match.id, keyboardShortcut: true, eventCharacters: event.characters, isRepeat: event.isARepeat, inPane: pane)
            }
            return consumed(event)
          }
        }
      }
    }

    // 9a'+. The New Page's own field, empty or not: the keys without ⌘ that run before a page's field being typed in
    // (step 13) run before it too, in both styles: ⌃Tab and ⌃⇧Tab (Recent Pages), Classic's ⌃PgDn and ⌃PgUp. Its search
    // is a modal, where step 13 runs none. Its ⌘ keys are 9a''s. A floating bar's field keeps them all.
    if case .textField(true, _) = snapshot.responder, !flags.contains(.command),
       case .lazySearch(let request)? = env.modals.modal, env.isEmbeddedNewPageSearch(env.modals.modal),
       let id = reservedCommand(event, keys: keys, snapshot: snapshot, state: .app) {
      let pane: FocusArea = request.modifiers?.contains(.side) == true ? .secondary : .primary
      if !(event.isARepeat && DefaultShortcuts.chromeUnrepeated.contains(id)) {
        env.run(id, keyboardShortcut: true, eventCharacters: event.characters, isRepeat: event.isARepeat, inPane: pane)
      }
      return consumed(event)
    }

    // 9a''. A Lazy Search bar's field: Lazy Search's own keys with ⌘ (⌘J in both styles) close the plain bar,
    // and make any other (history, commands, the Side Page's, a page's address) the plain one: a native field's keys go
    // on to the menus, and no menu item has them. Only keys with ⌘: Space and / type in the field. Not ⌥⌘N's bar over
    // another app, nor a New Page's own search (its keys run on its page, 9a'). Held, they act once.
    if case .textField(true, _) = snapshot.responder, env.floatingLazySearchShown, env.modals.modal?.isQuickSearch != true,
       flags.contains(.command), isShortcut(event, keys: keys, of: .lazySearch) {
      if !event.isARepeat { env.toggleQuickSearch() }
      return consumed(event)
    }

    // 9d. A floating Lazy Search bar's field (the quick search, incognito's ⌘T): a page's number (⌘1…⌘9 in Classic) goes
    // to that page and the bar goes, as from a page's field. The field types no ⌘ or ⌃ digit, and no menu item has them.
    // Not ⌥⌘N's bar over another app, nor in a mini-window. Held, it acts once.
    if case .textField(true, _) = snapshot.responder, env.floatingLazySearchShown, env.modals.modal?.isQuickSearch != true,
       snapshot.miniWindowTabID == nil, !flags.isDisjoint(with: [.command, .control]),
       let place = (0..<9).first(where: { isShortcut(event, keys: keys, of: .goToPage($0)) }) {
      if !event.isARepeat {
        // An action, not a cancel: a bar opened from a mini-window leaves the keyboard in the browser window.
        env.modals.dismiss()
        env.run(.goToPage(place), keyboardShortcut: true, eventCharacters: event.characters)
      }
      return consumed(event)
    }

    // 9. Lazy Search field: only ⌥A (voice) and Space on an empty field (closes it) are shortcuts.
    var overrideMapping: ShortcutMappingState?
    if case .textField(true, let isEmpty) = snapshot.responder {
      let eventShortcut = Shortcut(ShortcutKey.fromTranslated(keyCharacter ?? "_"), flags)
      let voice = env.shortcuts.shortcuts(for: .toggleRecordingForAssistant).filter { !env.shortcuts.isDisabled($0) }
      // The New Page's own field: never a second bar. Under Classic Space is typed there; under Modern Space on its
      // empty field (a mode's chip alone counts as empty) leaves it as Esc does, the page kept (`toggleNewPagesOwnSearch`).
      let ownField = env.isEmbeddedNewPageSearch(env.modals.modal)
      let space = ownField && env.shortcuts.mappingMode != .modern ? []
        : env.shortcuts.shortcuts(for: .lazySearch).filter { !env.shortcuts.isDisabled($0) && $0 == Shortcut(.space) }
      guard voice.contains(eventShortcut) || (isEmpty && space.contains(eventShortcut)) else { return .passThrough }
      if isEmpty, space.contains(eventShortcut), ownField {
        if !event.isARepeat { env.toggleNewPagesOwnSearch() }
        return consumed(event)
      }
      // Space on an empty field closes whichever bar is up (history, commands too), not only the plain one the command
      // toggles: the ⌘ key's switch to the plain bar (9a'') is that key's alone.
      if isEmpty, space.contains(eventShortcut), env.floatingLazySearchShown {
        if !event.isARepeat { env.modals.dismissCancelled() }
        return consumed(event)
      }
      overrideMapping = env.guaranteedMappingState(snapshot)
    }

    // 9b. The Workspaces sheet: the keys that open it close it again (the command toggles), though its search field
    // has the keyboard and a modal is up (no mapping applies there). Only keys with ⌘, as in any field being typed in:
    // a single key someone gave the command types its letter in the search. Held, they close it once.
    if env.modals.modal == .workspaceOverview, snapshot.miniWindowTabID == nil, overrideMapping == nil,
       flags.contains(.command), isShortcut(event, keys: keys, of: .showAllWorkspaces) {
      if !event.isARepeat { env.run(.showAllWorkspaces, keyboardShortcut: true) }
      return consumed(event)
    }

    // 9c. The right panel's Ask Dew box: Ask Dew's keys with ⌘ (Classic's ⌥⌘A) close the panel they opened, though its
    // field has the keyboard: a native field's keys go on to the menus, and no menu item has them. Only keys with ⌘, as
    // for the Workspaces sheet: a single key (A) types its letter there. Held, they act once (main dispatch drops the
    // repeats that come once the field is gone).
    if case .textField(false, _) = snapshot.responder, snapshot.isAskDewField, flags.contains(.command),
       isShortcut(event, keys: keys, of: .toggleAssistant) {
      if !event.isARepeat { env.run(.toggleAssistant, keyboardShortcut: true) }
      return consumed(event)
    }

    // 10. ⌃H/J/K/L: move focus to main (⇧: split) web area first; the page's smooth scroller does the scrolling. Not
    // with ⌃ as the override key: held, it is the override key for these four as for any other key (⌃J in a page's
    // field is J, next page). They stopped here before and never reached Dew's shortcuts.
    if flags.contains(.control), !env.overrideFlag.contains(.control), let character = keyCharacter, "jhkl".contains(character) {
      guard env.strictMappingState(snapshot) == .app else { return .passThrough }
      let target: FocusArea = flags.contains(.shift) ? .secondary : .primary
      if context.focusedArea == target { return .passThrough }
      context.setKeyboardFocus(target)
      return context.focusedArea == target ? .passThrough : consumed(event)
    }

    // 11. ⌘A selects all pages in multi-select mode. ⌘A alone: ⇧⌘A is a shortcut's (the Workspaces sheet).
    if env.strictMappingState(snapshot) == .app, flags == .command, keyCharacter == "a" {
      guard context.isSelectMode else { return .passThrough }
      env.run(.selectAllPages, keyboardShortcut: true)
      return consumed(event)
    }

    // 13. Chrome's reserved shortcuts (Classic: ⌘T, ⌘W, ⌘N, ⌘⇧N, ⌘⇧T's quick search, next / previous page) run before the page,
    // which never gets them: also while one of its fields is typed in, whatever the "If shortcuts conflict…"
    // preference or the override key (Chrome's `IsReservedCommandOrKey`). Dew's own fields and modals keep them.
    if let dispatch = reservedDispatch(event, keys: keys, snapshot: snapshot) {
      return dispatch
    }

    // 13b. A video, audio or a player the person put the page's focus on gets every plain key (none of ⌘, ⌃, ⌥; ⇧ is
    // plain), as a page's field being typed in does: Space and ↑ ↓ play / pause and change the volume as in Chrome and
    // Safari, and a player's own letters, digits and ⇧ keys (YouTube's J K L, F, M, < >) are its, a person's single-key
    // shortcuts on them included. Dew's own still run with the override key held, and once the focus leaves the player
    // (Esc, step 8, or a click elsewhere).
    if snapshot.isWebContent, snapshot.mediaFocused, !keyboard.overrideMode,
       flags.subtracting([.function, .shift]).isEmpty {
      return .passThrough
    }

    // 14. Main dispatch.
    if let dispatch = mainDispatch(event, keys: keys, snapshot: snapshot, overrideMapping: overrideMapping) {
      return dispatch
    }

    // 15. Extension shortcuts, after Dew's own: the key would reach the page here, where Chromium runs an extension's
    // `chrome.commands` shortcuts before the page. Not its "Activate the extension" key, which Chrome runs from its
    // toolbar and Dew's pages have none: Dew runs that one, toggling the extension's popup as a click on its button
    // (also with only the window focused, as an open popup leaves it).
    if let dispatch = extensionActionDispatch(event, keys: keys, snapshot: snapshot) {
      return dispatch
    }

    // 16. (Old override pass-through, gone: the override key held never gives a key to the page now,
    // `ShortcutModePreference.mode`.)
    // A key going to the page that Dew runs only if the page passes on it (layer-behind ones, ⌘ ones in a page's
    // field): if the page keeps it, a quick second press says so.
    if !matchesBlockedPress(event), let kept = keptShortcut(event, snapshot: snapshot) {
      processShortcutOnKeyUp = (event.keyCode, event.modifiers, kept)
    }
    return .passThrough
  }

  // MARK: - Key down (the find bar's field)

  /// A key-down the find bar's field has (`KeyboardFocusSnapshot.Responder.findField`), after `handleKeyDown` passed it
  /// on: a ⌘ shortcut of Dew's runs, as one a page's field passed on (⌘W, ⌘T, ⌘L, ⌘1…), as Chrome's find bar
  /// do. Not the field's own keys: what it moves and deletes with (⌘←, ⌘⌫) and the Edit menu's (⌘A, ⌘C, ⌘V, ⌘X, ⌘Z),
  /// which AppKit gives it after. Keys without ⌘ are typed. Returns whether Dew ran a shortcut (true: the field and the
  /// menus don't get the key).
  public func handleFindFieldKeyDown(_ event: KeyEvent, snapshot: KeyboardFocusSnapshot) -> Bool {
    guard snapshot.responder == .findField, event.relevantModifiers.contains(.command),
          !Self.fieldEditingKeyCodes.contains(event.keyCode) else { return false }
    // A field being typed in: only ⌘ shortcuts, and ⌘Z stays the field's (`secondPassMatch`).
    var typing = snapshot
    typing.editableFocused = true
    guard let match = secondPassMatch(event, snapshot: typing), !Self.fieldEditMenuShortcuts.contains(match.shortcut) else { return false }
    return handleUnconsumedKeyDown(event, snapshot: typing)
  }

  /// Keys a text field moves or deletes with, ⌘ held too (⌘← to the line's start, ⌘⌫ to delete to it): the field's.
  /// ←, →, ↓, ↑, ⌫, ⌦, Home, End, Page Up, Page Down.
  static let fieldEditingKeyCodes: Set<UInt16> = KeyCode.arrows.union([51, 117, 115, 119, 116, 121])

  /// Keys the command bar's field picks or moves between rows and modes with, ⌘ or ⌥ held too: ⏎, the keypad's Enter,
  /// Tab, Esc.
  static let fieldPickingKeyCodes: Set<UInt16> = [36, 76, 48, KeyCode.escape]

  /// The Edit menu's keys for a field: its selecting, pasteboard, undo and paste-as-plain-text keys.
  private static let fieldEditMenuShortcuts: Set<Shortcut> = editMenuShortcuts.union([
    Shortcut("v", [.command, .shift]), Shortcut("v", [.command, .option, .shift]),
  ])

  // MARK: - Key down (post-dispatch, engine)

  /// The page didn't consume the key: run layer-behind / ⌘ shortcuts. Returns whether the app handled it.
  public func handleUnconsumedKeyDown(_ event: KeyEvent, snapshot: KeyboardFocusSnapshot) -> Bool {
    guard env.allowsBrowserCommands() else { return false }
    env.followUserCommands()
    if case .other = snapshot.window { return false }
    return secondPass(event, snapshot: snapshot) != .passThrough
  }

  private func secondPass(_ event: KeyEvent, snapshot: KeyboardFocusSnapshot) -> KeyDispatch {
    guard let match = secondPassMatch(event, snapshot: snapshot) else { return .passThrough }
    // Held, Ask Dew acts once here too (main dispatch's rule): a page handing its repeats back doesn't reopen the panel.
    if event.isARepeat, match.id == .toggleAssistant { return consumed(event) }
    // The page passed on it and Dew runs it: no toast for a quick second press. A slow page answering the first press
    // after the second one's key-up: the toast just shown for it is taken back.
    if matchesBlockedPress(event) { processShortcutOnKeyUp = nil }
    storedBlockedPress = nil
    if let shown = lastPageKeptToast, shown.id == match.id, env.now().timeIntervalSince(shown.at) < 1.5 {
      context.dismissToast(id: "pageKeptShortcut")
      // Not shown after all: a page that really keeps it later today still gets it.
      env.settings.settings.pageKeptShortcutToastKeys.removeAll { $0 == shown.key }
      lastPageKeptToast = nil
    }
    // A classic alias is a key, but not the one "the Dew way" teaches (`HintVia.classicKey`).
    env.run(match.id, keyboardShortcut: true, eventCharacters: event.characters,
            via: env.classicAliasCommand(for: match.shortcut) == nil ? .key : .classicKey)
    env.classicShortcutNudgeIfNeeded(for: match.shortcut)
    return consumed(event)
  }

  /// The command the "page didn't handle it" second pass would run for `event` (a ⌘ or layer-behind shortcut), if any:
  /// what a key handed to the page becomes when the page passes on it.
  public func secondPassCommand(_ event: KeyEvent, snapshot: KeyboardFocusSnapshot) -> CommandID? {
    secondPassMatch(event, snapshot: snapshot)?.id
  }

  /// A number command (Go to workspace N, Go to page N) on ⌃ + a digit (⇧ too): the key types nothing in a field and is
  /// none of its editing keys (macOS gives ⌃2 a control character), so a page's field passes it on to Dew as it does ⌘
  /// keys: Classic's workspace numbers (⌃1…⌃9). Other commands someone put on a ⌃ digit stay the field's.
  private static func isControlDigit(_ shortcut: Shortcut, flags: ShortcutModifiers, of id: CommandID) -> Bool {
    flags.subtracting(.shift) == .control && ("0"..."9").contains(shortcut.key.character) && numberCommands.contains(id)
  }

  private static let numberCommands = Set((0..<9).map(CommandID.goToWorkspace) + (0..<9).map(CommandID.goToPage))

  /// A number-row key, by what it prints or the digit it is (AZERTY's & key is 1).
  private static func isDigitKey(_ keys: ShortcutKeyCharacters) -> Bool {
    keys.digit != nil || keys.label.map { ("0"..."9").contains($0) } == true
  }

  private func secondPassMatch(_ event: KeyEvent, snapshot: KeyboardFocusSnapshot) -> (id: CommandID, shortcut: Shortcut)? {
    // 英数 / かな a page passed on are still not Space, as before the page (`keyDownDispatch`).
    if event.switchesInputSource { return nil }
    // A mini-window asking something ("Open subpage?", a page's question): the page under the question keeps its keys
    // from the shortcuts too. A popup there takes its own commands (`guaranteedMappingState`).
    if let tabID = snapshot.miniWindowTabID, context.isMiniWindowPrompting(tabID), context.popupModalTabID == nil { return nil }
    // Strip `.function` when fn is the override modifier (macOS sets fn on arrow / Page Up / Page Down events, and
    // `matchingModifiers(overrideFlag: .function)` leaves it off those shortcuts), or the override flag when held.
    let flags = env.overrideFlag == .function || keyboard.overrideMode
      ? event.relevantModifiers.subtracting(env.overrideFlag)
      : event.relevantModifiers
    // Typed into a field without ⌘ (and no override key): only a ⌘ shortcut or a number on ⌃ + a digit may run after the
    // page (the field rule below), and a ⌘ shortcut matches only an event with ⌘ (`MatchKey`: its own modifiers, or none of ⌘ for
    // a key typed with ⇧), a ⌃ digit only a ⌃ key on the number row. So no shortcut does, and the walk over every
    // shortcut is skipped: it ran for each key typed into a page, before the page had it and again after.
    if usesKeyFastPaths, snapshot.editableFocused, !keyboard.overrideMode, !flags.contains(.command),
       !(flags.subtracting(.shift) == .control && Self.isDigitKey(shortcutCharacters(event))) { return nil }
    let state = env.guaranteedMappingState(snapshot)
    let mapping = env.shortcuts.mapping(for: state)
    let pairs = mapping.pairs
    // "Always the website": every shortcut with ⌥ or ⌃ the page passed on too, as Chromium runs any browser shortcut the
    // page didn't consume. Not single keys (⇧ or none): Chrome has none, and Blink reports a key-down it didn't cancel
    // as unhandled even when it acts on the key later (Space scrolls on keypress), so D or Space would run in both.
    // Others: ⌘ and layer-behind ones.
    let everyKey = env.settings.settings.shortcutPreference == .preferWebsite
    for tier in matchTiers(event, keys: shortcutCharacters(event)) {
      for pair in pairs {
        let shortcut = pair.shortcut
        // ⌘Z the page passed on is Dew's undo, also under "Always the website" (whose page had it first); not while a
        // field is being edited (there it undoes typing, like ⌘C / ⌘V are the field's), nor in Focus mode while the
        // website is preferred (`commandZMayUndo`).
        guard shortcut != Shortcut("z", .command) || keyboard.overrideMode
                || (!snapshot.editableFocused && env.commandZMayUndo(snapshot)) else { continue }
        let shortcutFlags = shortcut.matchingModifiers(overrideFlag: env.overrideFlag)
        // Typing in a field: Chromium reports a typed character's key-down as unhandled (WebKit counted it as handled),
        // so without this `>` typed into a page's field ran ⇧> "Make subpage". Only ⌘ shortcuts and ⌃ digits
        // (`isControlDigit`), or override mode. Dew's own rule, also under "Always the website": Chrome offers that
        // key-down to the browser too, but has no Mac shortcut on a letter or an ⌥ letter for it to run. Checked before
        // the layer-behind test: it is the cheap one, and for every key typed into a page's field it ends the pair.
        guard !shortcut.isSingleKey || env.settings.settings.enableSingleKeyShortcuts else { continue }
        guard shortcutFlags.contains(.command) || !snapshot.editableFocused || keyboard.overrideMode
                || Self.isControlDigit(shortcut, flags: shortcutFlags, of: pair.id) else { continue }
        // The one rule for what runs after the page; `ShortcutStore.isOffOverPages` reads it too, so a key that never runs
        // over a page shows as off.
        guard shortcut.runsAfterPage(everyKey: everyKey, commandLayerBehind: env.isLayerBehind(pair.id)) else { continue }
        guard tier.matches(shortcut, shortcutFlags: shortcutFlags, eventFlags: flags) else { continue }
        return (pair.id, shortcut)
      }
    }
    return nil
  }

  /// Whether the event is one of `id`'s keys in the app's mapping, matched as the dispatch matches them.
  private func isShortcut(_ event: KeyEvent, keys: ShortcutKeyCharacters, of id: CommandID) -> Bool {
    let eventFlags = event.relevantModifiers.subtracting(env.overrideFlag)
    let shortcuts = (env.shortcuts.appMapping[id] ?? []).filter { !env.shortcuts.isDisabled($0) }
    return matchTiers(event, keys: keys).contains { tier in
      shortcuts.contains { tier.matches($0, shortcutFlags: $0.matchingModifiers(overrideFlag: env.overrideFlag), eventFlags: eventFlags) }
    }
  }

  // MARK: - Main dispatch (step 14)

  private func mainDispatch(_ event: KeyEvent, keys: ShortcutKeyCharacters, snapshot: KeyboardFocusSnapshot,
                            overrideMapping: ShortcutMappingState?) -> KeyDispatch? {
    guard var label = keys.label else { return nil }
    let override = keyboard.overrideMode
    if override {
      // fn+↑/↓ arrive as PageUp/PageDown: match them as arrows.
      if label == "\u{0B}" { label = "\u{1E}" } else if label == "\u{0C}" { label = "\u{1F}" }
    }
    let typed: Character? = event.characters?.first.map { character in
      guard override else { return character }
      if character == ShortcutKey.pageUp.character { return ShortcutKey.upArrow.character }
      if character == ShortcutKey.pageDown.character { return ShortcutKey.downArrow.character }
      return character
    }
    var keys = keys
    keys.label = label
    let eventFlags = event.relevantModifiers.subtracting(env.overrideFlag)
    let isSingleKey = eventFlags.subtracting(.shift).isEmpty
    guard let state = overrideMapping ?? env.strictMappingState(snapshot),
          !isSingleKey || env.settings.settings.enableSingleKeyShortcuts else { return nil }

    let shortcutsBlocked = env.shortcutMode(includePanelOverride: true, snapshot: snapshot) == .preferWebsite
    // Layer-behind shortcuts run now when no page has the key (none will hand it back): native UI of the main window,
    // or a mini-window whose page doesn't hold the keyboard (the window itself, just opened or its header clicked).
    let appChromeFocused = snapshot.miniWindowTabID == nil ? context.focusedArea == .app : !snapshot.isWebContent
    let pairs = env.shortcuts.mapping(for: state).pairs
    for tier in matchTiers(event, keys: keys, typed: typed) {
      var waitsForPage = false
      for pair in pairs {
        let shortcut = pair.shortcut
        guard tier.matches(shortcut, shortcutFlags: shortcut.matchingModifiers(overrideFlag: env.overrideFlag), eventFlags: eventFlags) else { continue }
        let layerBehind = env.isLayerBehind(pair.id) || shortcut.layerBehind
        guard overrideMapping != nil || !layerBehind || appChromeFocused else {
          // The mapping's keys went through the layout table; Chrome's list didn't.
          waitsForPage = waitsForPage || DefaultShortcuts.chrome.contains { chrome in
            chrome.priority == .pageFirst && chrome.command == pair.id && env.shortcuts.onLayout(chrome.shortcut) == shortcut
          }
          continue
        }
        if shortcutsBlocked && !env.isGlobal(pair.id) {
          // Blocked: the key goes to the page; a quick second press shows a toast (on keyUp, `processShortcutOnKeyUp`).
          // (Never with the override key held: Dew has the keys then.)
          processShortcutOnKeyUp = (event.keyCode, event.modifiers, keptShortcut(event, snapshot: snapshot))
          return nil
        }
        // Held, the Workspaces sheet's keys open it once (and close it once, step 9b): no opening and closing in turns.
        // Ask Dew's too: held, its panel closes and stays closed (step 9c).
        if event.isARepeat, pair.id == .showAllWorkspaces || pair.id == .toggleAssistant { return consumed(event) }
        env.run(pair.id, keyboardShortcut: true, eventCharacters: event.characters, isRepeat: event.isARepeat,
                via: env.classicAliasCommand(for: shortcut) == nil ? .key : .classicKey)
        env.classicShortcutNudgeIfNeeded(for: shortcut)
        return consumed(event)
      }
      // Classic: the key's page-first Chrome shortcut waits for the page; a later tier doesn't take the key from it
      // (a custom table moving ⌘, to the key typing "d": that key waits for the page, it isn't ⌘D). Dew's own keys are
      // left as they were.
      if waitsForPage && env.shortcuts.mappingMode == .classic { return nil }
    }
    return nil
  }

  // MARK: - Extensions' action shortcuts (step 15)

  /// An extension's "Activate the extension" shortcut (`ExtensionActionShortcut`) on a key going to a page, an
  /// extension's popup or the window itself (Chrome registers it with the whole browser window): its popup opens, or
  /// closes when it's open (a held key toggles it once). Not in Dew's own fields or DevTools, which keep their keys.
  /// Matched as Dew's own shortcuts are (`matchTiers`), but for fn and the override key, which Chrome's keys don't have.
  private func extensionActionDispatch(_ event: KeyEvent, keys: ShortcutKeyCharacters, snapshot: KeyboardFocusSnapshot) -> KeyDispatch? {
    switch snapshot.responder {
    case .webContent, .extensionPopup, .window: break
    case .textField, .findField, .devTools: return nil
    }
    let flags = event.relevantModifiers.subtracting(.function)
    // Chrome's action keys all have ⌘, ⌃ or ⌥: other keys don't ask the extensions system.
    guard !flags.isDisjoint(with: [.command, .control, .option]), let extensions = env.extensions else { return nil }
    // Where Dew's own shortcuts are off (a modal, a page's prompt over the window or the page in front, a Peek or a
    // sign-in pop-up over the page, a mini-window's question), so is this key: a click on the extension's button can't
    // happen there either. The rule is Dew's own, as if nothing were typed in. The centered pop-up, itself a modal, is the
    // exception where it's in front: its extension's key closes it. In another window (the main window, the pop-up in a
    // mini-window) every key works as there.
    var centered: String?
    if case .extensionPopup(let id) = env.modals.modal { centered = id }
    let appKeys = env.strictMappingState(KeyboardFocusSnapshot(window: snapshot.window, responder: .window))
    let open = appKeys == .app || appKeys == .popout
    guard open || centered != nil else { return nil }
    let shortcuts = extensions.actionShortcuts.filter { open || $0.extensionID == centered }
    guard !shortcuts.isEmpty else { return nil }
    for tier in matchTiers(event, keys: keys) {
      guard let hit = shortcuts.first(where: { tier.matches($0.shortcut, shortcutFlags: $0.shortcut.modifiers, eventFlags: flags) }) else {
        continue
      }
      if !event.isARepeat { env.toggleExtensionPopup(hit.extensionID) }
      // The extension took it, not the page: no "Shortcuts disabled" / "<Site> is using…" for a Dew shortcut it holds.
      processShortcutOnKeyUp = nil
      return consumed(event)
    }
    return nil
  }

  // MARK: - Chrome's reserved shortcuts (step 13)

  private func reservedDispatch(_ event: KeyEvent, keys: ShortcutKeyCharacters, snapshot: KeyboardFocusSnapshot) -> KeyDispatch? {
    guard let id = reservedCommand(event, keys: keys, snapshot: snapshot) else { return nil }
    // A held ⌘T / ⌘N / ⌘⇧N opens one page or workspace: Chrome drops its repeats.
    if !(event.isARepeat && DefaultShortcuts.chromeUnrepeated.contains(id)) {
      env.run(id, keyboardShortcut: true, eventCharacters: event.characters, isRepeat: event.isARepeat)
    }
    return consumed(event)
  }

  /// The reserved shortcut's command `event` runs before the page (step 13), if any, without running it. `state`: the
  /// mapping to look in when it isn't the snapshot's (the New Page's own field, whose search is a modal: step 9a'+).
  func reservedCommand(_ event: KeyEvent, keys: ShortcutKeyCharacters, snapshot: KeyboardFocusSnapshot,
                       state: ShortcutMappingState? = nil) -> CommandID? {
    guard let state = state ?? env.strictMappingState(snapshot, overPageTyping: true) else { return nil }
    let flags = event.relevantModifiers
    let overrideFlag = env.overrideFlag
    let tiers = matchTiers(event, keys: keys)
    func hits(_ tier: [MatchKey], _ shortcut: Shortcut) -> Bool {
      let shortcutFlags = shortcut.matchingModifiers(overrideFlag: overrideFlag)
      return tier.matches(shortcut, shortcutFlags: shortcutFlags, eventFlags: flags)
        || tier.matches(shortcut, shortcutFlags: shortcutFlags, eventFlags: flags.subtracting(overrideFlag))
    }
    let entries = env.shortcuts.mapping(for: state).entries
    // Only a reserved shortcut runs here: when none matches the key in any tier, nothing does, and the pass below is
    // skipped (it ran for every key typed into a page).
    guard !usesKeyFastPaths || entries.contains(where: { entry in
      entry.shortcuts.contains { shortcut in shortcut.reserved && tiers.contains { hits($0, shortcut) } }
    }) else { return nil }
    let pairs = entries.flatMap { entry in entry.shortcuts.map { (id: entry.id, shortcut: $0) } }
    // Tier by tier, as in main dispatch. A reserved shortcut runs only when the first shortcut the key matches is it.
    for tier in tiers {
      let matches = pairs.filter { hits(tier, $0.shortcut) }
      if matches.isEmpty { continue }
      return matches.first(where: { $0.shortcut.reserved })?.id
    }
    return nil
  }

  // MARK: - Key up

  public func handleKeyUp(_ event: KeyEvent, snapshot: KeyboardFocusSnapshot) -> KeyDispatch {
    guard env.allowsBrowserCommands() else { return .passThrough }
    if event.keyCode == holdingQuitKeyCode { holdingQuitKeyCode = nil }

    if let previous = clearEventOnKeyUp {
      clearEventOnKeyUp = nil
      if previous == event.keyCode { return .consume }
    }

    // Arrows, also with ⌘ (and ⇧): the page's default action uses them (moving the caret, scrolling), so never a toast.
    let arrowModifiers = event.modifiers.intersection(ShortcutModifiers.flagsThatMatter.subtracting(.function))
    let isArrowKey = KeyCode.arrows.contains(event.keyCode)
      && (arrowModifiers.isEmpty || (arrowModifiers.contains(.command) && arrowModifiers.isSubset(of: [.command, .shift])))
    if let blocked = processShortcutOnKeyUp, blocked.keyCode == event.keyCode, blocked.modifiers == event.modifiers, !isArrowKey {
      if let stored = storedBlockedPress, stored.keyCode == event.keyCode, stored.modifiers == event.modifiers,
         event.timestamp - stored.timestamp <= env.timing.blockedShortcutDoublePress {
        if let kept = blocked.kept { showPageKeptShortcutToast(kept) } else { showShortcutsDisabledToast(for: event) }
        storedBlockedPress = nil
      } else {
        storedBlockedPress = (event.keyCode, event.modifiers, event.timestamp)
      }
    } else {
      storedBlockedPress = nil
    }
    processShortcutOnKeyUp = nil
    return .passThrough
  }

  private func matchesBlockedPress(_ event: KeyEvent) -> Bool {
    processShortcutOnKeyUp.map { $0.keyCode == event.keyCode && $0.modifiers == event.modifiers } ?? false
  }

  /// The Dew shortcut `event` would run after the page (`secondPassMatch`), when a page has the key and a toast may name
  /// it: never with the override key held, under "Always Dew", for single keys (they're the page's) or Edit-menu keys.
  private func keptShortcut(_ event: KeyEvent, snapshot: KeyboardFocusSnapshot) -> KeptShortcut? {
    guard !keyboard.overrideMode, env.settings.settings.shortcutPreference != .preferDew,
          case .webContent(let area) = snapshot.responder, !event.relevantModifiers.subtracting(.shift).isEmpty else { return nil }
    if case .other = snapshot.window { return nil }
    guard let match = secondPassMatch(event, snapshot: snapshot), !match.shortcut.isSingleKey,
          !Self.editMenuShortcuts.contains(match.shortcut) else { return nil }
    let overrideRunsIt = !(env.isLayerBehind(match.id) || match.shortcut.layerBehind)
    // A Peek or sign-in popup reports as the main page: it's the popup's page that has the key.
    if context.popupModalTabID != nil {
      return KeptShortcut(id: match.id, shortcut: match.shortcut, site: Self.siteName(renamed: nil, url: context.popupModalURL),
                          overrideRunsIt: overrideRunsIt)
    }
    let tabID = snapshot.miniWindowTabID ?? (area == .secondary ? context.secondaryTabID : context.primaryTabID)
    let tab = tabID.flatMap(context.tab)
    return KeptShortcut(id: match.id, shortcut: match.shortcut, site: Self.siteName(renamed: tab?.overriddenTitle, url: tab?.url),
                        overrideRunsIt: overrideRunsIt)
  }

  private static let editMenuShortcuts: Set<Shortcut> = [
    Shortcut("c", .command), Shortcut("v", .command), Shortcut("x", .command), Shortcut("a", .command),
    Shortcut("z", .command), Shortcut("z", [.command, .shift]),
  ]

  /// The page kept a Dew shortcut Dew would have run after it: "<Site> is using ⌘K", and "Hold fn" when holding the
  /// override key would make Dew run it (`KeptShortcut.overrideRunsIt`). Once a day at most for the same site and shortcut, like "Shortcuts disabled" (a key used on purpose,
  /// ⌘D for another cursor in a code editor, doesn't keep asking).
  private func showPageKeptShortcutToast(_ kept: KeptShortcut) {
    let site = kept.site
    let key = Self.stableHash("\(site)|\(kept.id.rawValue)")
    let day = today()
    var settings = env.settings.settings
    if settings.pageKeptShortcutToastDay != day { settings.pageKeptShortcutToastDay = day; settings.pageKeptShortcutToastKeys = [] }
    guard !settings.pageKeptShortcutToastKeys.contains(key) else { return }
    settings.pageKeptShortcutToastKeys.append(key)
    env.settings.settings = settings
    lastPageKeptToast = (kept.id, key, env.now())
    context.showToast(ToastRequest(
      id: "pageKeptShortcut", title: "\(site) is using \(env.shortcuts.glyphs(for: kept.shortcut))", icon: "keyboard.fill",
      importance: .critical, shortcut: kept.overrideRunsIt ? Shortcut(fake: "", env.overrideFlag) : nil,
      shortcutText: kept.overrideRunsIt ? "Hold" : nil))
  }

  /// The name the sidebar shows when the page was renamed, else the host without "www.".
  static func siteName(renamed: String?, url: URL?) -> String {
    if let renamed = renamed?.trimmingCharacters(in: .whitespacesAndNewlines), !renamed.isEmpty { return renamed }
    if var host = url?.host, !host.isEmpty {
      if host.hasPrefix("www.") { host.removeFirst(4) }
      return host
    }
    return "This page"
  }

  /// FNV-1a, stable across launches (Swift's `Hasher` isn't).
  static func stableHash(_ text: String) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
    return String(hash, radix: 16)
  }

  private func showShortcutsDisabledToast(for event: KeyEvent) {
    let day = today()
    guard env.settings.settings.shortcutsDisabledToastDay != day else { return }
    env.settings.settings.shortcutsDisabledToastDay = day
    context.showToast(ToastRequest(
      id: "shortcutsDisabled-\(day)", title: "Shortcuts disabled",
      subtitle: "Currently, \(env.currentShortcutMode == .preferDew ? "Dew" : "website") shortcuts are preferred.",
      icon: "keyboard.fill", importance: .critical, sentiment: .negative, decaying: true,
      shortcut: Shortcut(fake: "", env.overrideFlag), shortcutText: "Hold"))
  }

  // MARK: - Modifier flags

  /// `flagsChanged`: override mode, modifier double-tap (0.3 s) and long-press (0.8 s) tracking.
  public func handleFlagsChanged(_ rawModifiers: ShortcutModifiers, timestamp: TimeInterval) {
    guard env.allowsBrowserCommands() else { return }
    let flags = rawModifiers.intersection(.flagsThatMatter)
    longPressTimer.cancel()
    if keyboard.modifiersLongPressed { keyboard.modifiersLongPressed = false }

    env.setOverrideMode(flags.contains(env.overrideFlag))

    var doubleTapped = false
    if !flags.isEmpty, let last = keyboard.lastNonEmptyModifiers {
      doubleTapped = last.flags == flags && abs(last.timestamp - timestamp) < env.timing.modifierDoubleTap
    }
    if !keyboard.currentModifiers.isEmpty, !keyboard.modifiersMadeAChord {
      keyboard.lastNonEmptyModifiers = (keyboard.currentModifiers, keyboard.currentModifiersTimestamp)
    }
    if flags.isEmpty { keyboard.modifiersMadeAChord = false }
    keyboard.currentModifiers = flags
    keyboard.currentModifiersTimestamp = timestamp
    keyboard.modifiersDoubleTapped = doubleTapped
    updateLockGesture()

    if !flags.isEmpty {
      longPressTimer.schedule(after: env.timing.modifierLongPress) { [weak self] in
        guard let self else { return }
        self.keyboard.modifiersLongPressed = true
        self.updateLockGesture()
      }
    }
  }

  /// Lazy Search modifier locking: evaluated on every
  /// flags change and on the long-press edge; a double-tap *or* a long-press (not both) toggles the held modifiers' lock.
  private func updateLockGesture() {
    guard keyboard.modifiersDoubleTapped != keyboard.modifiersLongPressed else { return }
    keyboard.lastLockGestureModifiers = keyboard.currentModifiers
    keyboard.modifierLockGestureCount += 1
  }

  // MARK: - Helpers

  /// ⌘ alone + a number-row key typing something other than its digit (French PC's "-" key, Czech's "+", AZERTY's ( ):
  /// the key event as ⌘ + that digit, for the main menu. Chrome decides the digit before any menu item, so a menu item
  /// on the character the key types (View ▸ Zoom Out's ⌘-) doesn't take ⌘6. Nil when the event is already the digit.
  /// The page gets the real event (its `event.key` is the layout's).
  public func menuEvent(_ event: KeyEvent) -> KeyEvent? {
    guard event.relevantModifiers == .command,
          let digit = translator.shortcutCharacters(forKeyCode: event.keyCode, command: true).numberRowDigit,
          event.characters?.first != digit || event.charactersIgnoringModifiers?.first != digit else { return nil }
    var menuEvent = event
    menuEvent.characters = String(digit)
    menuEvent.charactersIgnoringModifiers = String(digit)
    return menuEvent
  }

  /// What `event`'s key stands for on the active layout (`ShortcutKeyCharacters`).
  private func shortcutCharacters(_ event: KeyEvent) -> ShortcutKeyCharacters {
    translator.shortcutCharacters(forKeyCode: event.keyCode, command: event.modifiers.contains(.command))
  }

  /// The characters a key matches shortcuts by, in tiers: a shortcut matching an earlier tier wins, within a tier the
  /// mapping's order decides. Chrome on Mac's rules:
  /// - ⌘ alone + a number-row key: only its digit, by key code, whatever the layout types there (AZERTY's & é " …,
  ///   Czech's + ě š…, French PC's -); not on Dvorak – Left / Right Hand.
  /// - Otherwise:
  ///   1. the key's label (what the layout prints on it: ⌘T is the key labeled T on Dvorak, AZERTY, Colemak…; the ⌘
  ///      table on Dvorak – QWERTY ⌘ and non-Latin layouts), and a digit-row key's shifted digit (⌥1 on AZERTY);
  ///   2. the character the event types (`typed`, default `event.characters`: ⇧> / ⇧<, arrows; not a control character
  ///      ⌃ makes). Without ⌘, the ⇧ a layout needs to type it is part of the character: Spanish ⇧7 types "/", Lazy
  ///      Search, not ⇧/ (Lazy Search in the side view).
  ///   3. the ⌘ shortcut macOS puts on the key when no key prints its character (`KeyTranslating.commandCharacter`,
  ///      AppKit's key-equivalent localization): French ⌘[ / ⌘] are ⌘^ / ⌘$, German
  ///      ⌘Ö / ⌘Ä. One lookup per key.
  ///   4. "+" as "=" off the number row (Chrome zooms in on ⌘+ as on ⌘=: German and Nordic have a "+" key and
  ///      no "=" key).
  private func matchTiers(_ event: KeyEvent, keys: ShortcutKeyCharacters, typed: Character?? = nil) -> [[MatchKey]] {
    let flags = event.relevantModifiers
    if flags == .command, let digit = keys.numberRowDigit { return [[.character(digit)]] }
    let first = [keys.label, keys.digit].compactMap { $0 }.map { MatchKey.character($0) }
    // With ⌃ a letter types a control character (⌃I is a tab): that's not a key's character.
    let typed = (typed ?? event.characters?.first).flatMap { character in
      flags.contains(.control) && character.unicodeScalars.allSatisfy({ $0.value < 0x20 }) ? nil : character
    }
    let second = [typed].compactMap { $0 }.map { character in
      flags.contains(.shift) && !flags.contains(.command) && !translator.types(character) ? MatchKey.typedWithShift(character) : .character(character)
    }
    let third = [flags.contains(.command) ? translator.commandCharacter(forKeyCode: event.keyCode, modifiers: flags) : nil]
      .compactMap { $0 }.map { MatchKey.character($0) }
    // Off the number row (Czech's "+" key is 1).
    let fourth: [MatchKey] = keys.numberRowDigit == nil && (keys.label == "+" || typed == "+") ? [.character("=")] : []
    return [first, second, third, fourth].filter { !$0.isEmpty }
  }

  /// Swallow the event and remember it so the matching keyUp is swallowed too (e.g. Space opening Lazy Search must not
  /// let YouTube see the keyup and pause).
  private func consumed(_ event: KeyEvent, _ dispatch: KeyDispatch = .consume) -> KeyDispatch {
    clearEventOnKeyUp = event.keyCode
    return dispatch
  }

  private func handleQuit(_ event: KeyEvent) -> KeyDispatch {
    // AppKit can omit a key-up during a full-screen transition. A fresh, non-repeated key-down is still
    // a second press; stale hold state must not swallow the user's confirmation.
    guard !event.isARepeat else { return .consume }
    QuitMarks.mark("quit.keyDown")
    // Quit protection off quits at once, unless downloads are running: the card says they'll stop (as Log out's does).
    // Dew Agent working doesn't hold it: its chats come back with Continue.
    if env.modals.modal == .quitting || (env.settings.settings.blockAccidentalQuitProtection && context.activeDownloadCount == 0) {
      quit()
      return consumed(event)
    }
    env.modals.present(.quitting)
    holdingQuitKeyCode = event.keyCode
    quitTimer.schedule(after: env.timing.quitHold) { [weak self] in
      guard let self else { return }
      if self.holdingQuitKeyCode != nil { self.quit() }
      if self.env.modals.modal == .quitting { self.env.modals.dismiss() }
    }
    return consumed(event)
  }

  private func quit() {
    QuitMarks.mark("quit.confirmed")
    quitTimer.cancel()
    (env.terminate ?? { [context] in context.terminateApp() })()
  }

  /// The page a key to web content of `area` goes to: a popup on top holds the window's web keyboard (the page under it
  /// can't take it), a mini-window has its own.
  private func pageTabID(area: FocusArea, snapshot: KeyboardFocusSnapshot) -> UUID? {
    context.popupModalTabID ?? snapshot.miniWindowTabID ?? (area == .secondary ? context.secondaryTabID : context.primaryTabID)
  }

  /// Leaves `tabID`'s field after the page had the key (`PageFocusScripts.leaveField`). The plain leave stays in the
  /// main frame on Google Docs and Sheets, whose typing target is a frame that takes its own focus back (the main
  /// frame's blur of that frame moves the focus out of it).
  private func scheduleLeaveField(_ tabID: UUID, firm: Bool) {
    let isGoogleDocs = PageFocusScripts.isGoogleDocs(host: context.focusedPageHost)
    let script = PageFocusScripts.leaveField(hold: firm)
    if firm { heldPages.insert(tabID) }
    escapeUnfocus.schedule(after: isGoogleDocs ? env.timing.escapeUnfocusGoogleDocsDelay : env.timing.escapeUnfocusDelay) { [weak self] in
      self?.context.runPageFocusScript(tabID, script: script, mainFrameOnly: isGoogleDocs && !firm)
    }
  }

  /// After DevTools had the second Esc: the page it's docked beside takes the keyboard, and its field is left plainly
  /// (no hold: a field the Console focuses next by script keeps it).
  private func scheduleLeaveDevTools() {
    escapeUnfocus.schedule(after: env.timing.escapeUnfocusDelay) { [weak self] in
      guard let self, let tabID = self.env.keyboardFromDevToolsToPage?() else { return }
      let mainFrameOnly = PageFocusScripts.isGoogleDocs(host: self.context.focusedPageHost)
      self.context.runPageFocusScript(tabID, script: PageFocusScripts.leaveField(hold: false), mainFrameOnly: mainFrameOnly)
    }
  }

  /// The pages a firm leave's hold may still be on: a click landing in one ends it (`pageWasClicked`).
  public var heldPageTabIDs: Set<UUID> { heldPages }

  /// A click landed in `tabID`'s page (any of its frames): the hold ends in every frame, also one the hold's own
  /// listeners aren't in (a frame made after the leave; on WebKit, one that never said what its focus is).
  public func pageWasClicked(_ tabID: UUID) {
    guard heldPages.remove(tabID) != nil else { return }
    context.runPageFocusScript(tabID, script: PageFocusScripts.endHold, mainFrameOnly: false)
  }

  /// A click on empty chrome (the top bar's or the sidebar's empty space, design rule M12) would leave the page's
  /// field: Modern (Dew's shortcuts first once no field has the keys, not in Focus), in a browser window or a
  /// mini-window, with nothing of Dew's on top. Classic keeps the field (the caret comes back, as in Chrome).
  public var emptyChromeClickLeavesField: Bool {
    env.clickOutLeavesNewPagesOwnSearch || chromeClickPage(env.focusSnapshot) != nil
  }

  /// The key window's page has its keyboard (its web view is the first responder).
  public var pageHasKeyboard: Bool { env.focusSnapshot.isWebContent }

  /// The page a click on empty chrome leaves the field of: the one the keyboard is with, or goes back to.
  private func chromeClickPage(_ snapshot: KeyboardFocusSnapshot) -> UUID? {
    guard env.allowsBrowserCommands(), env.modals.modal == nil || env.modals.modal?.isPopup == true else { return nil }
    switch snapshot.window {
    case .main, .miniWindow: break
    case .other, .none: return nil
    }
    let area: FocusArea
    if case .webContent(let responding) = snapshot.responder { area = responding } else { area = context.focusedArea }
    guard env.shortcutMode(ignoreTextField: true, snapshot: snapshot, ignoringOverride: true) == .preferDew else { return nil }
    return pageTabID(area: area, snapshot: snapshot)
  }

  /// A click on empty chrome landed (`emptyChromeClickLeavesField`): the page leaves its field firmly, at once and in
  /// every frame, so Space and Dew's single keys work; a New Page's own search is left, what's typed kept
  /// (`CommandEnvironment.leaveNewPagesOwnSearchOnClickOut`). Says whether it did.
  @discardableResult
  public func leavePageFieldForChromeClick() -> Bool {
    if env.leaveNewPagesOwnSearchOnClickOut() { return true }
    guard let tabID = chromeClickPage(env.focusSnapshot) else { return false }
    pageEscape = nil
    escapeUnfocus.cancel()
    heldPages.insert(tabID)
    context.runPageFocusScript(tabID, script: PageFocusScripts.leaveField(hold: true), mainFrameOnly: false)
    return true
  }
}

/// What a key matches shortcuts by (`KeyEventPipeline.matchTiers`).
enum MatchKey {
  /// The shortcut's character, with the event's modifiers.
  case character(Character)
  /// A character typed with the ⇧ the layout needs for it: a shortcut without ⌘ on it matches with or without its ⇧.
  case typedWithShift(Character)
}

extension Array where Element == MatchKey {
  /// The shortcut is one of these, with its modifiers.
  func matches(_ shortcut: Shortcut, shortcutFlags: ShortcutModifiers, eventFlags: ShortcutModifiers) -> Bool {
    contains { key in
      switch key {
      case .character(let character):
        return character == shortcut.key.character && shortcutFlags == eventFlags
      case .typedWithShift(let character):
        return character == shortcut.key.character && !shortcutFlags.contains(.command)
          && shortcutFlags.subtracting(.shift) == eventFlags.subtracting(.shift)
      }
    }
  }
}
