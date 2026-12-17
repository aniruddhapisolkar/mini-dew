import AppKit
import DewCore

/// Selectable, non-editable text with clickable links: an `NSTextView` sized to its text.
@MainActor
final class SelectableText: NSTextView, NSTextViewDelegate {
  /// The size of a chat's and an ask card's text (Dew Agent's answers, `AgentDialogCard` inline), a recipe at Default:
  /// every run, heading, code block, list and table scales once from it at use (`DewType.font`), never from a
  /// pre-scaled size.
  static let chatFontSize: CGFloat = 14

  private let openLink: (URL) -> Void

  init(_ text: NSAttributedString, openLink: @escaping (URL) -> Void) {
    self.openLink = openLink
    let storage = NSTextStorage(attributedString: text)
    let layout = NSLayoutManager()
    storage.addLayoutManager(layout)
    let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    container.widthTracksTextView = true
    layout.addTextContainer(container)
    super.init(frame: .zero, textContainer: container)
    isEditable = false
    isSelectable = true
    drawsBackground = false
    textContainerInset = .zero
    isVerticallyResizable = false
    isHorizontallyResizable = false
    linkTextAttributes = [.cursor: NSCursor.pointingHand]
    delegate = self
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
    openLink = { _ in }
    super.init(frame: frameRect, textContainer: container)
  }

  func height(width: CGFloat) -> CGFloat {
    guard let container = textContainer, let layout = layoutManager else { return 0 }
    container.size = NSSize(width: max(1, width), height: .greatestFiniteMagnitude)
    layout.ensureLayout(for: container)
    return ceil(layout.usedRect(for: container).height)
  }

  /// The first line's baseline, from the top.
  var firstBaseline: CGFloat {
    guard let layout = layoutManager, let storage = textStorage, storage.length > 0 else { return 0 }
    let font = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont ?? DewType.font(SelectableText.chatFontSize)
    let rect = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
    return rect.minY + font.ascender
  }

  func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
    if let url = link as? URL { openLink(url) } else if let s = link as? String, let url = URL(string: s) { openLink(url) }
    return true
  }

  /// Off: it scrolls what holds it to show itself only while it has the keyboard (the person moving the selection by
  /// keys) or VoiceOver is on. Laid out partly out of sight, a text view scrolls its scroll view to show its start, so a
  /// list that makes its rows as they come near and keeps what the person reads in place itself turns it off for its
  /// rows (an outside agent's thread). On everywhere else.
  var scrollsIntoView = true

  /// Set while its own size is being set. Resized, a text view scrolls what holds it to show itself (with its top cut
  /// off by the edge, the list moves up to show it), which a chat following its answer's end reads as the person
  /// scrolling up. A resize never scrolls; keys and VoiceOver still bring text into view.
  private var resizing = false

  override func setFrameSize(_ newSize: NSSize) {
    let was = resizing
    resizing = true
    defer { resizing = was }
    super.setFrameSize(newSize)
  }

  override func scrollToVisible(_ rect: NSRect) -> Bool {
    guard !resizing else { return false }
    guard scrollsIntoView || window?.firstResponder === self || NSWorkspace.shared.isVoiceOverEnabled else { return false }
    return super.scrollToVisible(rect)
  }
}
