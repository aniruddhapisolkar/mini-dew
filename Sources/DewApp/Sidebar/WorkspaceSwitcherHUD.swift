import AppKit
import DewCore

/// Holding ⌘ alone for 0.8 s shows workspace number badges (`TimestampedModifierFlags`); when the sidebar is hidden the
/// floating workspace switcher HUD appears instead. A workspace switch while the sidebar is hidden flashes the HUD
/// (0.1 s → hidden after 0.6 s).
/// Holding ⌥ alone for 0.8 s shows number badges on the favorites that ⌥ + their number opens
/// (`CommandEnvironment.favoriteShortcutPlaces`, kept in `KeyboardModeState.favoriteBadgePlaces`, which also lets ⌥ + a
/// shown number through from a page's text field). Badges stay through key presses while their modifier is still held
/// alone (⌘1, ⌘2… or ⌥1, ⌥2… with the numbers on screen), and go when the app stops being active (a release it
/// can't see).
///
/// With the workspace row on (Settings › Advanced › Experimental), the ⌘ hold opens the row instead (sliding a hidden
/// sidebar in, not the HUD: `WorkspaceRowController.commandHoldBegan`), and a click or drag with ⌘ down is a ⌘-click,
/// not a hold: it cancels the hold, and the row's numbers, until ⌘ is let go.
///
/// A hold starts only from the modifier pressed on its own: once a key goes down with it (a shortcut, `madeAChord`), it
/// holds nothing until it's let go. ⌘← hiding the sidebar, ⌘ kept down: the sidebar stays hidden.
@MainActor
final class CommandHoldMonitor {
  unowned let app: AppState
  private var monitor: Any?
  private var resignObserver: Any?
  private var holdTask: Task<Void, Never>?
  /// The modifier `holdTask` is timing, and its hold (a task canceled after its sleep ended still resumes: only the
  /// current hold shows badges or clears `holdTask`).
  private var holdFlags: NSEvent.ModifierFlags = []
  private var holdGeneration = 0
  /// The modifiers of the last key or mouse event seen (posted E2E keys never reach the hardware's state).
  private(set) var lastFlags: NSEvent.ModifierFlags = []
  /// Workspace row: a ⌘-click or ⌘-drag happened during this ⌘ press; no hold until it's let go.
  private var commandBlockedUntilRelease = false
  private var rowMode: Bool { app.workspaceRow.isOn }

  init(app: AppState) { self.app = app }

  /// A key went down with the modifiers held now (a shortcut Dew ran, ⌘← or ⌘;): holding them on isn't a hold until
  /// they're let go. The key pipeline's word for it: a key Dew takes may never reach this monitor (`handle`), since the
  /// first local monitor to take an event ends it for the rest, and AppKit calls them in no set order (it changes from
  /// launch to launch).
  private var madeAChord: Bool { app.commandSystem?.env.keyboard.modifiersMadeAChord ?? false }

  private var favoriteBadges: Set<Int> {
    get { app.commandSystem?.env.keyboard.favoriteBadgePlaces ?? [] }
    set { if favoriteBadges != newValue { app.commandSystem?.env.keyboard.favoriteBadgePlaces = newValue } }
  }

  func install() {
    // Pointer action: none — a ⌘-click cancels holding ⌘
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
      nonisolated(unsafe) let e = event
      MainActor.assumeIsolated { self?.handle(e) }
      return event
    }
    resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                                            queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.endHolds() }
    }
  }

  /// The window closed: its monitors go.
  func uninstall() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    monitor = nil
    resignObserver = nil
    endHolds()
  }

  /// Badges and holds end (the app or this window stopped being the active one).
  func endHolds() {
    holdTask?.cancel()
    holdTask = nil
    holdGeneration += 1
    commandBlockedUntilRelease = false
    // Not a key-up (the window or the setting changed): no hand-over to the pointer.
    hideWorkspaceNumbers(released: false)
    favoriteBadges = []
  }

  /// The single modifier (⌘ in Modern, ⌃ in Classic) that jumps to workspaces by number; nil if none use ⌘/⌃ + digit.
  var workspaceHoldModifier: NSEvent.ModifierFlags? {
    guard let shortcuts = app.commandSystem?.env.shortcuts else { return .command }
    let mapping = shortcuts.appMapping
    let candidates: [ShortcutModifiers] = shortcuts.mappingMode == .classic ? [.control, .command] : [.command, .control]
    for mod in candidates {
      let hasAny = (0..<9).contains { index in
        (mapping[.goToWorkspace(index)] ?? []).contains { $0.modifiers == mod && $0.key.character == Character("\(index + 1)") }
      }
      if hasAny { return mod == .command ? .command : .control }
    }
    return nil
  }

  /// Workspace row: a modal or the editor came up: the modifier down now (pending or shown) holds nothing until it's let go.
  func blockCommandUntilRelease() {
    guard rowMode, let wsFlag = workspaceHoldModifier,
          NSEvent.modifierFlags.contains(wsFlag) || lastFlags.contains(wsFlag) else { return }
    disarmCommand()
  }

  private func hideWorkspaceNumbers(released: Bool = true) {
    if app.sidebar.showWorkspaceNumbers { app.sidebar.showWorkspaceNumbers = false }
    if rowMode { app.workspaceRow.commandHoldEnded(released: released) }
  }

  /// Workspace row: ⌘ is being used for something else (another ⌘ key, a ⌘-click): no hold, nor numbers, until it's let
  /// go.
  private func disarmCommand() {
    commandBlockedUntilRelease = true
    holdTask?.cancel()
    holdTask = nil
    holdGeneration += 1
    if app.sidebar.showWorkspaceNumbers { hideWorkspaceNumbers(released: false) } else { app.workspaceRow.commandHoldEnded(released: false) }
  }

  /// ⌘1…⌘9 (by the key's character: the row's numbers stay for them).
  private static func isWorkspaceNumber(_ event: NSEvent) -> Bool {
    guard let c = event.charactersIgnoringModifiers, c.count == 1, let d = Int(c) else { return false }
    return (1...9).contains(d)
  }

  private func handle(_ event: NSEvent) {
    // More windows: the active one shows the badges (the favorite badges are the command system's, shared).
    guard app.isActiveWindow else { return }
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .function, .numericPad])
    lastFlags = flags
    let wsFlag = workspaceHoldModifier
    let hasWsFlag = wsFlag.map { flags.contains($0) } ?? false
    // A key without the workspace modifier (typing) while nothing is timed, blocked or shown: what the steps below do for
    // it comes down to ending a hold that isn't there. `DEW_KEY_PATH_FULL=1`: every step, as before.
    if !KeyPathSwitch.full, event.type == .keyDown, !hasWsFlag, holdTask == nil, !commandBlockedUntilRelease,
       !app.sidebar.showWorkspaceNumbers, favoriteBadges.isEmpty {
      holdGeneration += 1
      return
    }
    let isMouse = event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown
    if isMouse {
      // Only the workspace row cares (the column's badges never did): a modifier-click is no hold.
      guard rowMode, hasWsFlag else { return }
      disarmCommand()
      return
    }
    // Workspace row: a modifier key that isn't a workspace's number (⌘L, ⌘F…) ends the hold too.
    if rowMode, event.type == .keyDown, let wsFlag, flags == wsFlag, !Self.isWorkspaceNumber(event) {
      disarmCommand()
      return
    }
    if !hasWsFlag { commandBlockedUntilRelease = false }
    if app.sidebar.showWorkspaceNumbers && flags != wsFlag { hideWorkspaceNumbers(released: !hasWsFlag) }
    if flags != .option { favoriteBadges = [] }
    let isWorkspaceHold = wsFlag != nil && flags == wsFlag
    let isHoldTrigger = isWorkspaceHold || flags == .option
    if event.type == .keyDown || !isHoldTrigger || (holdTask != nil && holdFlags != flags) {
      holdTask?.cancel()
      holdTask = nil
      holdGeneration += 1
      if event.type == .keyDown || !isHoldTrigger { return }
    }
    let shown = isWorkspaceHold ? app.sidebar.showWorkspaceNumbers : !favoriteBadges.isEmpty
    guard holdTask == nil, !shown, !(isWorkspaceHold && commandBlockedUntilRelease), !madeAChord else { return }
    // Workspace row: not with a mouse button down (a drag, a click being made).
    if rowMode, isWorkspaceHold, NSEvent.pressedMouseButtons != 0 || app.sidebar.isDragging { return }
    holdFlags = flags
    holdGeneration += 1
    let generation = holdGeneration
    holdTask = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
      guard let self, !Task.isCancelled, self.holdGeneration == generation else { return }
      self.holdTask = nil
      guard !self.madeAChord else { return }
      if isWorkspaceHold {
        self.app.sidebar.showWorkspaceNumbers = true
        if self.rowMode { self.app.workspaceRow.commandHoldBegan() }
      } else {
        self.favoriteBadges = self.app.commandSystem?.env.favoriteShortcutPlaces() ?? []
      }
    }
  }
}

