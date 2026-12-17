import AppKit
import DewCore

/// The chat's field's text view, in Ask Dew's box (`ChatFieldBox`) and the
/// composers: Enter asks, Shift+Enter (or ⌥ Enter) adds a line, Esc
/// gives up the keyboard; Enter while an input method composes confirms it. A click elsewhere in its window gives up
/// the keyboard too, as Esc does (`clickRegion`).
@MainActor
class DewAgentFieldTextView: NSTextView, NSTextViewDelegate {
  static var font: NSFont { DewType.font(NSFont.systemFontSize) }
  /// One line's height in the field, at the person's Text size.
  static var lineHeight: CGFloat { ceil(font.ascender - font.descender + font.leading) }
  /// The words' size at Default (13; a composer's 14): drawn at the person's Text size, and again at each change, in
  /// place (what's written, the selection, undo and the typing state stay).
  var baseSize: CGFloat = NSFont.systemFontSize {
    didSet { if baseSize != oldValue { applyTextSize() } }
  }

  /// The words and what's typed next at `baseSize` at the person's Text size.
  private func applyTextSize() {
    let font = DewType.font(baseSize)
    // An input method composing keeps its marked text; what's typed next takes the size, and the rest once it's done
    // (`unmarkText`, `didChangeText`).
    if hasMarkedText() { sizePending = true } else { self.font = font }
    typingAttributes[.font] = font
    agentTextSizeRelayout()
    onTextSize?()
  }

  /// A Text size change came while an input method was composing: the words take it once the composing ends.
  private var sizePending = false

  private func applyPendingSize() {
    guard sizePending, !hasMarkedText() else { return }
    sizePending = false
    font = DewType.font(baseSize)
    agentTextSizeRelayout()
    onTextSize?()
  }

  override func unmarkText() {
    super.unmarkText()
    applyPendingSize()
  }

  override func didChangeText() {
    super.didChangeText()
    applyPendingSize()
  }

  /// Its words took a new Text size (the owner measures the field again).
  var onTextSize: (() -> Void)?
  static let lineSpacing: CGFloat = 3

  var onSubmit: (() -> Void)?
  /// The right panel's Ask Dew box: Ask Dew's keys with ⌘ (Classic's ⌥⌘A) close the panel while it has the keyboard
  /// (`KeyboardFocusSnapshot.isAskDewField`). Not a hub chat's, a composer's or a report's field.
  var answersAskDewKeys = false
  var onFocus: ((Bool) -> Void)?
  var onEdit: ((Bool) -> Void)?
  /// ↑ with nothing written: true when the owner took it (the chat's Edit on its last question).
  var onUpWhenEmpty: (() -> Bool)?
  /// Esc: true when the owner handled it (Edit's cancel); else the field gives up the keyboard.
  var onEscape: (() -> Bool)?
  /// A paste or a drop that may hold pictures: true when the owner took it as pictures;
  /// else it goes on as text.
  var onPictures: ((NSPasteboard) -> Bool)?
  /// Whether the owner takes pictures now (a drag over the words shows it would).
  var takesPictures: (() -> Bool)?

  func configure() {
    delegate = self
    drawsBackground = false
    isRichText = false
    importsGraphics = false
    allowsUndo = true
    isAutomaticQuoteSubstitutionEnabled = false
    isAutomaticDashSubstitutionEnabled = false
    font = DewType.font(baseSize)
    textColor = .labelColor
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = Self.lineSpacing
    defaultParagraphStyle = paragraph
    typingAttributes = [.font: DewType.font(baseSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    DewType.observe(self) { [weak self] in self?.applyTextSize() }
    textContainerInset = .zero
    textContainer?.lineFragmentPadding = 0
    textContainer?.widthTracksTextView = true
    isHorizontallyResizable = false
    isVerticallyResizable = true
    autoresizingMask = [.width]
    maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    setAccessibilityIdentifier("dewAgent.chat.input")
    // Pointer action: dew-agent-attach-drop
    registerForDraggedTypes(acceptableDragTypes)
  }

  /// A plain-text field's drag types, and pictures (`ChatFieldExtras.pictureDragTypes`): a picture dropped on the words is
  /// taken as one, not as its file's path.
  override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
    Array(Set(super.acceptableDragTypes + (AppExtras.chatField?.pictureDragTypes ?? [])))
  }

  override func updateDragTypeRegistration() {
    super.updateDragTypeRegistration()
    // Pointer action: dew-agent-attach-drop
    registerForDraggedTypes(acceptableDragTypes)
  }

  /// A drag's answer, worked out as it comes in and kept for its moves: the drag it was for, and whether it holds
  /// pictures (`ChatFieldExtras.holdsPictures`).
  private var dropLook: (sequence: Int, pictures: Bool)?

  private func dropsPictures(_ sender: NSDraggingInfo, entering: Bool = false) -> Bool {
    guard takesPictures?() == true else { return false }
    if entering || dropLook?.sequence != sender.draggingSequenceNumber {
      dropLook = (sender.draggingSequenceNumber, AppExtras.chatField?.holdsPictures(sender.draggingPasteboard) == true)
    }
    return dropLook?.pictures == true
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    dropsPictures(sender, entering: true) ? .copy : super.draggingEntered(sender)
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    dropsPictures(sender) ? .copy : super.draggingUpdated(sender)
  }

  // Pointer action: dew-agent-attach-drop
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    if dropsPictures(sender), onPictures?(sender.draggingPasteboard) == true { return true }
    return super.performDragOperation(sender)
  }

  /// ⌘V with pictures on the pasteboard: they're taken as pictures (`onPictures`); words paste as words.
  override func paste(_ sender: Any?) {
    if onPictures?(NSPasteboard.general) == true { return }
    super.paste(sender)
  }

  func textDidChange(_ notification: Notification) { onEdit?(AgentInput.isActive) }

  /// The field is off: it still takes the keyboard when clicked, so keys typed there stay in it rather than reaching the
  /// window's own one-letter keys, but no edit lands (typing, pasting, dropping, deleting). Return and Esc keep their
  /// own handling (`onSubmit`, `cancelOperation`).
  var refusesText = false

  override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
    refusesText ? false : super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
  }

  override func keyDown(with event: NSEvent) {
    let isReturn = event.keyCode == 36 || event.keyCode == 76
    let flags = event.modifierFlags.intersection([.shift, .option, .command, .control])
    if isReturn, flags.isEmpty, !hasMarkedText() {
      onSubmit?()
      return
    }
    if isReturn, flags == .shift || flags == .option {
      insertNewlineIgnoringFieldEditor(nil)
      return
    }
    if event.keyCode == 126, flags.isEmpty, string.isEmpty, !hasMarkedText(), onUpWhenEmpty?() == true { return }
    super.keyDown(with: event)
  }

  override func insertNewline(_ sender: Any?) {
    if hasMarkedText() { return super.insertNewline(sender) }
    onSubmit?()
  }

  override func cancelOperation(_ sender: Any?) {
    if hasMarkedText() { return super.cancelOperation(sender) }
    if onEscape?() == true { return }
    window?.makeFirstResponder(nil)
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    // Leaving its window with the keyboard (the panel closed by `rightPanel.showing`, not `closePanel`):
    // AppKit gives the keyboard to the window without a `resignFirstResponder`, so the field says it let go itself, or
    // the chat's focus flag stays true with nothing focused. The input box usually gives it up first (its own
    // `viewWillMove`); this covers the field leaving on its own.
    if newWindow == nil, window?.firstResponder === self { onFocus?(false) }
    if newWindow == nil { stopWatchingClicks() }
    dropUndoSteps(leaving: newWindow)
    super.viewWillMove(toWindow: newWindow)
  }

  override func becomeFirstResponder() -> Bool {
    let became = super.becomeFirstResponder()
    if became {
      watchClicksAway()
      onFocus?(true)
    }
    return became
  }

  override func resignFirstResponder() -> Bool {
    let resigned = super.resignFirstResponder()
    if resigned {
      stopWatchingClicks()
      onFocus?(false)
    }
    return resigned
  }

  /// Where a click keeps the keyboard in the field (the box around it, its chip and Send too); a click
  /// anywhere else in its window gives it up. Nil: no click-away.
  weak var clickRegion: NSView?
  private var clickAwayMonitor: Any?

  /// While the field has the keyboard, a mouse-down in its window outside `clickRegion` (the page, the sidebar, the
  /// panel around it, the window's empty background) gives it up first, as Esc does; the click itself goes on as usual,
  /// so a page or a field it lands on takes the keyboard next, and what's written stays. Clicks in
  /// other windows leave it, and so do another agent's
  /// (`dew ui click`, `WindowInput.isAgents`). Lives only while the field has the keyboard; per event it compares a
  /// responder and a window and converts one point: no layout, nothing observed.
  private func watchClicksAway() {
    guard clickAwayMonitor == nil, clickRegion != nil else { return }
    // Pointer action: none — a click outside Dew Agent's field ends typing there
    clickAwayMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
      nonisolated(unsafe) let e = event
      MainActor.assumeIsolated {
        guard let self, let window = self.window else { self?.stopWatchingClicks(); return }
        guard window.firstResponder === self else { self.stopWatchingClicks(); return }
        guard e.window === window, !WindowInput.isAgents(e) else { return }
        let area: NSView = self.clickRegion.flatMap { $0.window === window ? $0 : nil } ?? self.enclosingScrollView ?? self
        guard !area.bounds.contains(area.convert(e.locationInWindow, from: nil)) else { return }
        _ = window.makeFirstResponder(nil)
      }
      return event
    }
  }

  private func stopWatchingClicks() {
    if let monitor = clickAwayMonitor { NSEvent.removeMonitor(monitor) }
    clickAwayMonitor = nil
  }
}

extension NSTextView {
  /// Leaving its window, its typing goes from that window's Undo. The window's undo manager doesn't keep a step's target
  /// (this view's text storage) alive: a text view made anew in its place (Ask Dew's field after a workspace switch, a
  /// closed report's) left steps that the next Undo there ran on freed memory, and Dew quit.
  func dropUndoSteps(leaving newWindow: NSWindow?) {
    guard newWindow !== window, let storage = textStorage else { return }
    undoManager?.removeAllActions(withTarget: storage)
  }
}
