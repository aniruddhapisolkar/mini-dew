import AppKit
import DewCore

/// Tracks the Lazy Search text field so the keyboard pipeline can recognize its field editor.
@MainActor
enum CommandBarFieldRegistry {
  /// Registered before it takes the keyboard. It takes addresses and searches, never a sign-in: with no content type,
  /// macOS's AutoFill looked the field over as it took the keyboard, and the first time in a launch its one-time-code
  /// card came up empty over Lazy Search's results for a frame or two and went again (the first-open flicker;
  /// `SPRoundedWindow` via `NSAutoFillHeuristicController`, traced on two test Macs, 2026-11-27). As an address
  /// field, AutoFill makes no card.
  static weak var field: NavigableNSTextField? {
    didSet { field?.contentType = .URL }
  }
  /// The field of the presentation (`ModalCenter.modalID`) took the keyboard (`KeyboardMonitor` hands it the keys typed
  /// while the bar was opening).
  static var fieldTookKeyboard: ((_ session: UUID?) -> Void)?
  /// The presentation is still the one showing (a field kept for a dismissed or replaced bar never takes the keyboard).
  static var isCurrentSession: (_ session: UUID?) -> Bool = { _ in true }
  /// The text was first edited in the field of the presentation (`KeyboardMonitor`'s opening timings).
  static var fieldDidEdit: ((_ session: UUID?) -> Void)?

  /// Whether `responder` is the field editor currently editing the Lazy Search field.
  static func isCommandBarFieldEditor(_ responder: NSResponder) -> Bool {
    guard let field, let textView = responder as? NSTextView, textView.isFieldEditor else { return false }
    return (textView.delegate as? NSTextField) === field
  }
}

/// Field that focuses itself on appear (text pre-selected) and applies the highlight color to caret and selection.
final class NavigableNSTextField: NSTextField {
  var autoFocus = true
  var insertionColor: NSColor?
  /// Set on the command bar's field: its presentation (`ModalCenter.modalID`).
  var commandBarSession: UUID?
  /// ⌘Z with an empty field (`NavigableTextField.onUndoWhenEmpty`).
  var undoWhenEmpty: (() -> Void)?
  /// ⌘C with nothing selected in the field (`NavigableTextField.onCopyWhenNothingSelected`): true when it copied.
  var copyWhenNothingSelected: (() -> Bool)?
  /// ⌥⌘⌫ (`NavigableTextField.onCommandDelete`, Lazy Search): the highlighted or picked rows, whatever is
  /// typed; the text is never edited (`LazySearchDeleteKey`). AppKit binds no command to ⌥⌘⌫, so it's taken here, before
  /// the field.
  var rowDelete: (() -> Bool)?
  private var didAutoFocus = false
  private(set) var tookKeyboard = false
  /// The caret or selection to put back as the field next takes the keyboard (a New Page's own search coming back from
  /// under another bar or a dialog), instead of selecting all; used once.
  var selectionOnFocus: NSRange?
  private var keyWindowObserver: NSObjectProtocol?

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { stopWaitingForKeyWindow() }
    guard autoFocus, !didAutoFocus, !isHidden, let window else { return }
    didAutoFocus = true
    // Usually a no-op for the command bar: the key that opened it focused the field already (`KeyboardMonitor`).
    DispatchQueue.main.async { [weak self] in
      guard let self, self.window === window else { return }
      self.takeKeyboardFocus()
    }
  }

  /// Focuses the field with its text selected (typing replaces a prefilled address), once: on appear, or sooner when the
  /// key that opened the command bar lays it out (`KeyboardMonitor`). Selecting again later would select what was typed.
  /// The command bar's field only while its presentation is the one showing. True once the field has the keyboard.
  @discardableResult
  func takeKeyboardFocus() -> Bool {
    guard !tookKeyboard else { return true }
    guard let window else { return false }
    let registered = CommandBarFieldRegistry.field === self
    // A command bar's field left from a bar that was dismissed or replaced meanwhile.
    if commandBarSession != nil, !registered || !CommandBarFieldRegistry.isCurrentSession(commandBarSession) { return false }
    guard window.makeFirstResponder(self), let editor = currentEditor(), window.firstResponder === editor else { return false }
    tookKeyboard = true
    if let range = selectionOnFocus, range.location + range.length <= (stringValue as NSString).length {
      editor.selectedRange = range
    } else {
      editor.selectAll(nil)
    }
    selectionOnFocus = nil
    applyInsertionColor()
    if registered { announceKeyboard(in: window) }
    return true
  }

  /// The command bar's field has the keyboard once its window is key too: keys held for the bar would reach another
  /// window before that.
  private func announceKeyboard(in window: NSWindow) {
    if window.isKeyWindow {
      CommandBarFieldRegistry.fieldTookKeyboard?(commandBarSession)
      return
    }
    guard keyWindowObserver == nil else { return }
    keyWindowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.stopWaitingForKeyWindow()
        guard self.window === window, let editor = self.currentEditor(), window.firstResponder === editor,
              CommandBarFieldRegistry.field === self, CommandBarFieldRegistry.isCurrentSession(self.commandBarSession) else { return }
        CommandBarFieldRegistry.fieldTookKeyboard?(self.commandBarSession)
      }
    }
  }

  /// A kept command bar's field shown for a new presentation (`NavigableTextField.isShown`): it takes the keyboard
  /// again, once, as a new field does on appearing (sooner when the opening key lays it out: `KeyboardMonitor`).
  func startOver(autoFocus: Bool) {
    stopWaitingForKeyWindow()
    tookKeyboard = false
    didAutoFocus = false
    self.autoFocus = autoFocus
    guard autoFocus, let window else { return }
    didAutoFocus = true
    DispatchQueue.main.async { [weak self] in
      guard let self, self.window === window, !self.isHidden else { return }
      self.takeKeyboardFocus()
    }
  }

  /// A kept command bar's field as its card closes: it lets go of the keyboard, as a field taken out of the window
  /// does. Only while it still has it: whatever the close focused (the page) keeps the keyboard.
  func leave() {
    stopWaitingForKeyWindow()
    tookKeyboard = false
    if let window, let editor = currentEditor(), window.firstResponder === editor {
      window.makeFirstResponder(nil)
    }
  }

  private func stopWaitingForKeyWindow() {
    if let keyWindowObserver { NotificationCenter.default.removeObserver(keyWindowObserver) }
    keyWindowObserver = nil
  }

  override func becomeFirstResponder() -> Bool {
    let result = super.becomeFirstResponder()
    applyInsertionColor()
    return result
  }

  /// The keyboard went elsewhere (a click on another field, the window's first responder cleared): the caret is kept for
  /// `retakeKeyboard`.
  override func textDidEndEditing(_ notification: Notification) {
    selectionAtEnd = (notification.object as? NSText)?.selectedRange
    super.textDidEndEditing(notification)
  }

  /// The caret or selection as the field last let go of the keyboard without being left (`textDidEndEditing`).
  private var selectionAtEnd: NSRange?

  /// Takes the keyboard back after it went elsewhere while the field stayed shown (a New Page's own field, its picture
  /// clicked): the caret where it was. True once the field has it.
  @discardableResult
  func retakeKeyboard() -> Bool {
    if let window, let editor = currentEditor(), window.firstResponder === editor { return true }
    tookKeyboard = false
    if selectionOnFocus == nil { selectionOnFocus = selectionAtEnd }
    return takeKeyboardFocus()
  }

  /// ⌘Z while the field is being typed in, is empty and has nothing of its own to undo (a search typed and deleted
  /// comes back first) goes to `undoWhenEmpty`.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if let undoWhenEmpty, event.type == .keyDown, let editor = currentEditor(), stringValue.isEmpty,
       editor.undoManager?.canUndo != true,
       event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]) == .command,
       event.charactersIgnoringModifiers?.lowercased() == "z" {
      undoWhenEmpty()
      return true
    }
    // ⌘C with only the caret in the field: nothing of the field's to copy, so Lazy Search's answer over the bar is copied.
    if let copyWhenNothingSelected, event.type == .keyDown, !event.isARepeat, let editor = currentEditor(), editor.selectedRange.length == 0,
       window?.firstResponder === editor, (editor as? NSTextView)?.hasMarkedText() != true,
       event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]) == .command,
       event.commandKeyCharacter == "c", copyWhenNothingSelected() {
      return true
    }
    // ⌥⌘⌫: the rows', never the text's, also when no row takes it. ⇧⌘⌫ isn't: it stays the field's.
    if let rowDelete, event.type == .keyDown, event.keyCode == 51, let editor = currentEditor(), window?.firstResponder === editor,
       (editor as? NSTextView)?.hasMarkedText() != true,
       case let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]),
       flags == [.command, .option] {
      _ = rowDelete()
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  // No key-view neighbors: ⇥ / ⇧⇥ are handled by the delegate (option navigation / ghost completion). Resolving the
  // window's key-view loop walks the shell's whole view tree, and AppKit's password AutoFill heuristic asks for both
  // neighbors every time the field is focused.
  override var nextValidKeyView: NSView? { nil }
  override var previousValidKeyView: NSView? { nil }

  func applyInsertionColor() {
    guard let color = insertionColor, let editor = currentEditor() as? NSTextView else { return }
    editor.insertionPointColor = color
    editor.selectedTextAttributes[.backgroundColor] = color.withAlphaComponent(0.3)
  }
}
