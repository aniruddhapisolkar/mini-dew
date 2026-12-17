import AppKit
import DewCore

/// The list modals' and Lazy Search's field: a `NavigableNSTextField` and its delegate, given closures for what it
/// reads and sets (`Config`). ↑/↓/⇥ move the highlight, ⏎ (also ⌥⏎ / ⌘⏎) chooses, ⎋ cancels, a domain completes inline
/// with the rest selected. ⇥ / ⇧⇥ go to `onTab` first, ← / → to `horizontalMove`; ⌘⌫ to `onCommandDelete` only with
/// nothing typed before the caret and nothing selected, ⌥⌘⌫ always (`LazySearchDeleteKey`); `textRevision` makes the
/// field show the owner's text.
@MainActor
final class NavigableField: NSObject, NSTextFieldDelegate {
  /// What the field is given, read again at every update.
  struct Config {
    var isCommandBar = false
    var commandBarSession: UUID?
    var placeholder: String
    /// The placeholder's ink, instead of AppKit's placeholder gray (a New Page's own search: the contrast gate's 62 %,
    /// which holds 4.5:1 on its backings).
    var placeholderColor: NSColor?
    var text: () -> String
    var setText: (String) -> Void
    var fontSize: CGFloat = 20
    var fontWeight: NSFont.Weight = .regular
    var insertionColor: NSColor?
    var numberOfOptions: Int
    var wrapAround = true
    var highlightedIndex: () -> Int
    var setHighlightedIndex: (Int) -> Void
    var allowComplete = true
    var autoCompleteSuggestions: [String] = []
    var choose: (Int) -> Void
    var verticalMove: ((_ index: Int, _ down: Bool) -> Int)?
    /// ← / → for the options instead of the caret (`Options.horizontalMove`): true when it took the key.
    var horizontalMove: ((_ right: Bool) -> Bool)?
    var replaceSearchText: (() -> Void)?
    var onEmptyDelete: (() -> Void)?
    var onSuggestionChange: ((String?) -> Void)?
    var cancel: () -> Void
    var onCommandDelete: (() -> Bool)?
    /// ⌘Z while nothing is typed and the field has nothing of its own to undo (`onUndoWhenEmpty`).
    var onUndoWhenEmpty: (() -> Void)?
    /// ⌘C while nothing is selected in the field (only the caret): true when it copied something of its own
    /// (`onCopyWhenNothingSelected`, Lazy Search: the answer over the bar). Otherwise ⌘C stays the field's own.
    var onCopyWhenNothingSelected: (() -> Bool)?
    /// Tab / ⇧Tab before they move the highlight or accept the gray completion: true when it handled the key (`onTab`,
    /// Lazy Search's `LazySearchModel.handleTab`).
    var onTab: ((_ backward: Bool) -> Bool)?
    /// Bumped by the owner when it empties or rewrites the text itself (`textRevision`): the field then shows `text`,
    /// whatever it holds.
    var textRevision = 0
    var disabled = false
    var selectTextOnSubmit = false
    var autoFocus = true
  }

  let field = NavigableNSTextField()
  private var parent: Config
  private var lastEditedText: String
  private var lastRenderedText: String
  private var lastTextRevision: Int
  private var lastActionIsInsert = false
  private var freezeAutoComplete = false
  private var currentPrefix: String
  private var currentSuggestion: String? {
    didSet { if oldValue != currentSuggestion { parent.onSuggestionChange?(currentSuggestion) } }
  }
  private var allSuggestions: [String]
  private var candidateSuggestions: [String]
  private var allowComplete: Bool

  /// `makeNSView` + the coordinator's `init`.
  init(_ config: Config) {
    parent = config
    let text = config.text()
    lastEditedText = text
    lastRenderedText = text
    lastTextRevision = config.textRevision
    currentPrefix = text
    allSuggestions = config.autoCompleteSuggestions
    candidateSuggestions = config.autoCompleteSuggestions
    allowComplete = config.allowComplete
    super.init()
    DewType.track(field, config.fontSize, weight: config.fontWeight)
    field.isBordered = false
    field.isBezeled = false
    field.drawsBackground = false
    field.backgroundColor = .clear
    field.focusRingType = .none
    field.allowsEditingTextAttributes = false
    field.usesSingleLineMode = true
    field.lineBreakMode = .byTruncatingHead
    field.cell?.wraps = false
    field.cell?.isScrollable = true
    field.delegate = self
    field.stringValue = text
    setPlaceholder(config)
    field.autoFocus = config.autoFocus
    field.commandBarSession = config.isCommandBar ? config.commandBarSession : nil
    field.insertionColor = config.insertionColor
    // (Only a config that brings one sets it: the Workspaces sheet sets the field's own, `WorkspaceOverviewSheet`.)
    if let undo = config.onUndoWhenEmpty { field.undoWhenEmpty = undo }
    field.copyWhenNothingSelected = config.onCopyWhenNothingSelected
    field.rowDelete = config.onCommandDelete
    if config.isCommandBar { CommandBarFieldRegistry.field = field }
  }

  /// The placeholder, in its own ink when the config gives one; set only when it changes.
  private func setPlaceholder(_ config: Config) {
    guard let color = config.placeholderColor else {
      if field.placeholderAttributedString != nil { field.placeholderAttributedString = nil }
      if field.placeholderString != config.placeholder { field.placeholderString = config.placeholder }
      return
    }
    let font = field.font ?? DewType.font(config.fontSize)
    let wanted = NSAttributedString(string: config.placeholder, attributes: [.foregroundColor: color, .font: font])
    if field.placeholderAttributedString?.isEqual(to: wanted) != true { field.placeholderAttributedString = wanted }
  }

  /// `dismantleNSView`.
  func dismantle() {
    if CommandBarFieldRegistry.field === field { CommandBarFieldRegistry.field = nil }
  }

  /// A kept command bar's field shown for a new presentation (then `NavigableNSTextField.startOver(autoFocus:)`):
  /// everything `init` sets, from the new presentation, and it takes the keyboard once, as a new field does. The last
  /// presentation's completion is dropped without telling the new model (it has none).
  func startOver(_ config: Config) {
    parent.onSuggestionChange = nil
    currentSuggestion = nil
    parent = config
    let text = config.text()
    lastEditedText = text
    lastRenderedText = text
    lastTextRevision = config.textRevision
    lastActionIsInsert = false
    freezeAutoComplete = false
    currentPrefix = text
    allSuggestions = config.autoCompleteSuggestions
    candidateSuggestions = config.autoCompleteSuggestions
    allowComplete = config.allowComplete
    field.isHidden = false
    field.stringValue = text
    setPlaceholder(config)
    field.commandBarSession = config.isCommandBar ? config.commandBarSession : nil
    field.insertionColor = config.insertionColor
    field.applyInsertionColor()
    // The kept command bar starts each opening with this one's undo, or none; a field whose owner set its own (the
    // Workspaces sheet) keeps it.
    if config.isCommandBar || config.onUndoWhenEmpty != nil { field.undoWhenEmpty = config.onUndoWhenEmpty }
    field.copyWhenNothingSelected = config.onCopyWhenNothingSelected
    field.rowDelete = config.onCommandDelete
    if config.isCommandBar { CommandBarFieldRegistry.field = field }
    field.startOver(autoFocus: config.autoFocus)
  }

  /// A kept command bar's field as its card closes: it lets go of the keyboard (only while it still has it), is hidden
  /// (no keyboard, clicks or VoiceOver) and belongs to no presentation.
  func leave() {
    field.commandBarSession = nil
    field.leave()
    field.isHidden = true
    if CommandBarFieldRegistry.field === field { CommandBarFieldRegistry.field = nil }
  }

  /// `updateNSView`.
  func update(_ config: Config) {
    guard !config.disabled else { return }
    parent = config
    let text = config.text()
    let modelChanged = lastRenderedText != text
    lastRenderedText = text
    if lastTextRevision != config.textRevision {
      lastTextRevision = config.textRevision
      if !isComposing, field.stringValue != text {
        field.stringValue = text
        lastEditedText = text
        currentPrefix = text
        currentSuggestion = nil
      }
    }
    field.insertionColor = config.insertionColor
    if let undo = config.onUndoWhenEmpty { field.undoWhenEmpty = undo }
    field.copyWhenNothingSelected = config.onCopyWhenNothingSelected
    field.rowDelete = config.onCommandDelete
    field.applyInsertionColor()
    setPlaceholder(config)

    let index = config.highlightedIndex()
    if index >= config.numberOfOptions && config.numberOfOptions > 0 {
      let last = config.numberOfOptions - 1
      DispatchQueue.main.async { config.setHighlightedIndex(last) }
    }
    updateSuggestionsIfNeeded(config.autoCompleteSuggestions, allowComplete: config.allowComplete)

    if modelChanged, !isComposing, field.stringValue != text && lastEditedText != text,
       field.stringValue != currentSuggestion || currentPrefix != text {
      field.stringValue = text
      lastEditedText = text
      currentPrefix = text
    }
  }

  private var editor: NSTextView? { field.currentEditor() as? NSTextView }
  private var isComposing: Bool { editor?.hasMarkedText() ?? false }

  private func updateSuggestionsIfNeeded(_ suggestions: [String], allowComplete newAllow: Bool) {
    guard !isComposing else { return }
    if newAllow != allowComplete, let suggestion = currentSuggestion {
      allowComplete = newAllow
      if newAllow {
        if suggestion.hasPrefix(field.stringValue), caretIsAtEnd {
          let position = editor?.selectedRange().location ?? 0
          field.stringValue = suggestion
          editor?.selectedRange = NSRange(location: position, length: Self.length(suggestion) - position)
        }
      } else if field.stringValue == suggestion {
        field.stringValue = currentPrefix
        editor?.selectedRange = NSRange(location: Self.length(currentPrefix), length: 0)
      }
    }
    allowComplete = newAllow
    if suggestions != allSuggestions {
      allSuggestions = suggestions
      candidateSuggestions = suggestions
      resetAndUpdateText(clearAutocomplete: true)
    }
  }

  private func resetAndUpdateText(clearAutocomplete: Bool) {
    guard !freezeAutoComplete, !isComposing else { return }
    let showsCompletion = currentSuggestion.map { !currentPrefix.isEmpty && field.stringValue == $0 && $0 != currentPrefix } ?? false
    if clearAutocomplete, showsCompletion {
      field.stringValue = currentPrefix
    }
    currentSuggestion = nil
    currentPrefix = ""
    if lastActionIsInsert { lastEditedText = "" }
    if showsCompletion || !clearAutocomplete { editor?.selectedRange = NSRange(location: Self.length(field.stringValue), length: 0) }
    textUpdated()
  }

  static func length(_ string: String) -> Int { (string as NSString).length }

  private var caretIsAtEnd: Bool {
    guard let editor else { return true }
    let range = editor.selectedRange()
    return range.length == 0 && range.location == Self.length(field.stringValue)
  }

  func controlTextDidChange(_ obj: Notification) {
    // ⌘T's first-commit record: whether the bar was laid out when the typing started (a no-op unless it's recording).
    if CommandBarFieldRegistry.field === field { CommandBarCommits.barTyped() }
    textUpdated()
    if CommandBarFieldRegistry.field === field { CommandBarFieldRegistry.fieldDidEdit?(field.commandBarSession) }
  }

  private func textUpdated() {
    // Typed up to the completion's last letter (the key replaced its selected remainder with that letter): it's all typed
    // now, nothing of it completed. Read as the completion still, the last letter wasn't the bar's text ("notion.s"
    // searched while the field showed "notion.so"), and the suggestions for that older text, a moment later, took the
    // letter out of the field again or selected it as a completion.
    if let suggestion = currentSuggestion, field.stringValue == suggestion, currentPrefix != suggestion, caretIsAtEnd {
      currentPrefix = suggestion
    }
    defer {
      let newText = field.stringValue == currentSuggestion ? currentPrefix : field.stringValue
      if newText != parent.text() {
        parent.setText(newText)
        // The model rewrote what was typed ("/ " lists the commands and empties the field; an extension's keyword and a
        // space switch to it): show that now. A render may never see the change.
        let kept = parent.text()
        if kept != newText, !isComposing {
          field.stringValue = kept
          currentPrefix = kept
          currentSuggestion = nil
          lastRenderedText = kept
        }
      }
      // What's typed, less a completion shown after it: a key typed over the completion's selected remainder is typing,
      // not deleting, though the field gets shorter ("notion.so" with "so" selected, then "c").
      let typed = field.stringValue == currentSuggestion ? currentPrefix : field.stringValue
      lastActionIsInsert = typed.count > lastEditedText.count || currentSuggestion != nil
      lastEditedText = typed
    }
    guard !isComposing else { return }
    let value = field.stringValue
    if !value.hasPrefix(currentPrefix) { updatePrefix(value) }
    if let suggestion = currentSuggestion, value != suggestion, value.isEmpty || !caretIsAtEnd || !suggestion.hasPrefix(value) {
      currentSuggestion = nil
    }
    guard !value.isEmpty, value != currentSuggestion, !candidateSuggestions.isEmpty, caretIsAtEnd,
          lastEditedText.count < value.count || currentSuggestion != nil else { return }
    guard let suggestion = candidateSuggestions.first(where: { $0.hasPrefix(value) }) else {
      currentPrefix = value
      candidateSuggestions = []
      currentSuggestion = nil
      return
    }
    updatePrefix(value)
    currentSuggestion = suggestion
    guard allowComplete else { return }
    let position = editor?.selectedRange().location ?? 0
    field.stringValue = suggestion
    editor?.selectedRange = NSRange(location: position, length: Self.length(suggestion) - position)
  }

  private func updatePrefix(_ prefix: String) {
    if !prefix.hasPrefix(currentPrefix) { candidateSuggestions = allSuggestions }
    currentPrefix = prefix
    candidateSuggestions = candidateSuggestions.filter { $0.hasPrefix(prefix) }
  }

  /// The inline completion the field shows (written in, its remainder selected) becomes what's typed: the bar searches it
  /// and the caret goes to its end. False when the field shows none.
  private func acceptCompletion() -> Bool {
    guard let suggestion = currentSuggestion, field.stringValue == suggestion, currentPrefix != suggestion else { return false }
    parent.setText(suggestion)
    resetAndUpdateText(clearAutocomplete: false)
    return true
  }

  func controlTextDidEndEditing(_ obj: Notification) {}

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    let options = parent
    let count = options.numberOfOptions
    func setIndex(_ index: Int) { options.setHighlightedIndex(min(max(index, 0), max(count - 1, 0))) }
    switch selector {
    case #selector(NSResponder.moveUp(_:)):
      let index = options.highlightedIndex()
      if let move = options.verticalMove { setIndex(move(index, false)); NSCursor.setHiddenUntilMouseMoves(true); return true }
      setIndex(index > 0 ? index - 1 : (options.wrapAround ? count - 1 : index))
      NSCursor.setHiddenUntilMouseMoves(true)
    case #selector(NSResponder.moveDown(_:)):
      let index = options.highlightedIndex()
      if let move = options.verticalMove { setIndex(move(index, true)); NSCursor.setHiddenUntilMouseMoves(true); return true }
      setIndex(index < count - 1 ? index + 1 : (options.wrapAround ? 0 : index))
      NSCursor.setHiddenUntilMouseMoves(true)
    case #selector(NSResponder.moveLeft(_:)):
      guard let move = options.horizontalMove, move(false) else { return false }
      NSCursor.setHiddenUntilMouseMoves(true)
    case #selector(NSResponder.moveRight(_:)):
      if let move = options.horizontalMove, move(true) { NSCursor.setHiddenUntilMouseMoves(true); return true }
      guard acceptCompletion() else { return false }
    case #selector(NSResponder.moveToEndOfLine(_:)), #selector(NSResponder.moveToRightEndOfLine(_:)),
         #selector(NSResponder.moveToEndOfParagraph(_:)), #selector(NSResponder.moveToEndOfDocument(_:)):
      // ⌘→ over a completion takes it, as → does; otherwise the caret goes to the end as usual.
      guard acceptCompletion() else { return false }
    case #selector(NSResponder.complete(_:)), #selector(NSResponder.cancelOperation(_:)):
      parent.cancel()
    case #selector(NSResponder.insertNewline(_:)):
      guard count != 0 else { return true }
      if parent.selectTextOnSubmit {
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: Self.length(field.stringValue))
        freezeAutoComplete = true
      }
      options.choose(options.highlightedIndex())
    case #selector(NSResponder.insertBacktab(_:)):
      if parent.onTab?(true) == true { return true }
      // The previous row, also while a gray completion shows (only ⇥ accepts it).
      var index = options.highlightedIndex()
      if index == 0 { index = count }
      if index > 0 { index -= 1 }
      options.setHighlightedIndex(index)
    case #selector(NSResponder.insertTab(_:)):
      if parent.onTab?(false) == true { return true }
      if let replace = parent.replaceSearchText {
        replace()
      } else if acceptCompletion() {
        // An inline completion with nothing gray after it (Go to's own address): Tab takes it, as → does. Moving the caret
        // to its end only left the bar searching what was typed, and the next suggestions put that back.
      } else if textView.selectedRange().length > 0 {
        textView.selectedRange = NSRange(location: Self.length(field.stringValue), length: 0)
      } else {
        var index = options.highlightedIndex() + 1
        if index == count { index = 0 }
        options.setHighlightedIndex(index)
      }
    case #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteToBeginningOfLine(_:)),
         #selector(NSResponder.deleteWordBackward(_:)):
      // ⌘⌫ acts on the highlighted row only with nothing typed before the caret and nothing selected; otherwise it deletes
      // as in any field (`LazySearchDeleteKey`). The gray completion's selected remainder isn't a selection: the line goes
      // with it. ⌥⌘⌫ is always the row's (`NavigableNSTextField.rowDelete` takes it first); ⇧⌘⌫ never is.
      let selected = textView.selectedRange()
      let completionRemainder = currentSuggestion.map { suggestion -> Bool in
        let typed = Self.length(currentPrefix), whole = Self.length(suggestion)
        return field.stringValue == suggestion && whole > typed && selected == NSRange(location: typed, length: whole - typed)
      } ?? false
      // Pointer action: none — keys, not a click
      if selector != #selector(NSResponder.deleteBackward(_:)), let flags = NSApp.currentEvent?.modifierFlags, flags.contains(.command),
         let onCommandDelete = parent.onCommandDelete {
        let target = LazySearchDeleteKey.target(option: flags.contains(.option), shift: flags.contains(.shift),
                                                caret: selected.location, selectionLength: selected.length,
                                                completionRemainderSelected: completionRemainder)
        if target == .row, !textView.hasMarkedText(), onCommandDelete() || flags.contains(.option) { return true }
        // Typed text and its gray rest: all of it goes, as the line before the caret and the completion after it.
        if target == .field, completionRemainder { textView.selectedRange = NSRange(location: 0, length: Self.length(field.stringValue)) }
      }
      if currentSuggestion != nil { currentSuggestion = nil }
      if parent.text().isEmpty { parent.onEmptyDelete?() }
      return false
    case #selector(NSResponder.deleteForward(_:)), #selector(NSResponder.deleteWordForward(_:)),
         #selector(NSResponder.deleteToEndOfLine(_:)), #selector(NSResponder.deleteToEndOfParagraph(_:)):
      // fn-⌫ over a completion's selected remainder takes it away, as ⌫ does: it came straight back.
      if currentSuggestion != nil { currentSuggestion = nil }
      return false
    default:
      guard let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76,
            event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command), count != 0 else { return false }
      options.choose(options.highlightedIndex())
    }
    return true
  }
}
