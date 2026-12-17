import AppKit
import DewCore

/// What the person wrote in a window's Ask Dew (`AskDewPanel`), kept while the window is open: the panel closing and
/// opening again shows it as it was.
@MainActor
final class AskDewTranscript {
  var messages: [String] = []
}

/// Ask Dew in a build without Dew Agent (`ShellExtras.askDewPanel` nil): the right panel's × and title, the person's
/// messages and the chat's field. Return puts what's written in the person's bubble; nothing is asked and no answer or
/// error comes. Laid out as Dew Agent's panel, from its canonical parts: the right panel's header
/// (`SidePanelHeader`), the person's bubbles 15 pt from the sides (`DewAgentPersonBubble`, design rule A2) and the
/// chat's field in its box (`ChatFieldBox`, design rules A1, A4).
@MainActor
final class AskDewPanel: NSView {
  private let app: AppState
  private let transcript: AskDewTranscript
  private let close = DewCloseButton(identifier: "askDew.close")
  private let title = Label(labelWithString: "Ask Dew")
  private let scroll = NSScrollView()
  private let list = Column()
  private let composer: ChatFieldBox
  private var bubbles: [DewAgentPersonBubble] = []
  private var accentObservation: StateObservation?
  private var shownObservation: StateObservation?

  /// Over the first bubble; between them, a pause in the conversation (`DewAgentChatMetrics.exchangeSpacing`).
  static let listTop: CGFloat = 10

  init(app: AppState) {
    self.app = app
    transcript = app.extras.get { AskDewTranscript() }
    composer = ChatFieldBox(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    close.action = { [weak app] in app?.closeSideViewToHome() }
    // Design exception T1: the right panel's title, 17 pt bold, shared with Downloads and Extensions; the three move to
    // the ladder together
    SidePanelHeader.trackTitle(title)
    title.textColor = .labelColor
    title.lineBreakMode = .byTruncatingTail
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    scroll.documentView = list
    composer.placeholderWords = "Ask Dew anything"
    composer.field.onSubmit = { [weak self] in self?.submit() }
    composer.field.onEdit = { [weak self] _ in
      self?.composer.measure()
      self?.refreshField()
    }
    composer.send.action = { [weak self] in self?.submit() }
    // A click elsewhere in the window ends typing, as Esc does; the box's own clicks keep it.
    composer.field.clickRegion = composer
    composer.onHeightChange = { [weak self] in self?.needsLayout = true }
    accentObservation = StateObservation(value: { [weak app] in app?.palette.accent }, changed: { [weak self] _ in
      self?.refreshField()
    })
    refreshField()
    // Opened again (Ask Dew's key or button, the side views' row): the field takes the keyboard.
    shownObservation = StateObservation(value: { [weak app] in
      app.map { $0.rightPanel.showing && $0.rightPanel.sideViewType == .assistant } ?? false
    }, changed: { [weak self] _ in
      guard let self, self.app.rightPanel.showing, self.app.rightPanel.sideViewType == .assistant else { return }
      DispatchQueue.main.async { [weak self] in self?.composer.focusField() }
    })
    for view in [scroll, close, title, composer] as [NSView] { addSubview(view) }
    for words in transcript.messages { bubbles.append(makeBubble(words)) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // Opened: the field takes the keyboard, as Dew Agent's does.
    if window != nil { DispatchQueue.main.async { [weak self] in self?.composer.focusField() } }
  }

  /// Send's look and the placeholder follow what's written: Send on once there's something to send.
  private func refreshField() {
    composer.placeholder.isHidden = !composer.field.string.isEmpty
    composer.send.update(stops: false, enabled: !composer.trimmed.isEmpty, tip: "Send")
    composer.needsLayout = true
  }

  /// Return or Send: what's written goes into the person's bubble, and the field is empty again.
  private func submit() {
    let words = composer.trimmed
    guard !words.isEmpty else { return }
    composer.field.string = ""
    composer.measure()
    refreshField()
    add(words)
  }

  /// Words in the field as if typed, and with `send` sent (UI scenarios).
  func typeForSnapshot(_ words: String, send: Bool) {
    composer.field.string = words
    composer.measure()
    refreshField()
    if send { submit() }
  }

  /// The person's message: kept for the window, shown as their bubble at the end of the list.
  private func add(_ words: String) {
    transcript.messages.append(words)
    bubbles.append(makeBubble(words))
    needsLayout = true
    layoutSubtreeIfNeeded()
    list.scroll(NSPoint(x: 0, y: max(0, list.frame.height - scroll.contentView.bounds.height)))
  }

  private func makeBubble(_ words: String) -> DewAgentPersonBubble {
    let bubble = DewAgentPersonBubble(app: app, text: words, attachments: [], copyID: "askDew.message.\(bubbles.count).copy")
    list.addSubview(bubble)
    return bubble
  }

  override func layout() {
    super.layout()
    let scale = window?.backingScaleFactor ?? 2
    // Center Close on the title's capitals, as in the chat list.
    let inner = bounds.insetBy(dx: 1, dy: 1)
    let font = SidePanelHeader.titleFont
    let line = ceil((font.ascender - font.descender + font.leading) * scale) / scale
    let ts = title.intrinsicContentSize
    let titleLine = max(ceil(ts.height), line)
    let head = SidePanelHeader.headerRows(titleTop: 15, titleLine: titleLine, back: DewCloseButton.side, icons: 0)
    let centerLine = SidePanelHeader.centerLine(of: title, titleTop: inner.minY + head.titleTop)
    close.frame = SidePanelHeader.chatCloseFrame(in: inner, on: centerLine, scale: scale)
    let available = max(0, inner.width - 2 * (15 + DewCloseButton.side + 8))
    let textWidth = min(ceil(ts.width) - 4, available)
    let tx = (inner.minX + (inner.width - textWidth) / 2).rounded(.down)
    title.frame = CGRect(x: tx - 2, y: inner.minY + head.titleTop, width: textWidth + 4, height: titleLine)
    // The composer at the bottom, the list between it and the header.
    let ch = composer.height(width: bounds.width)
    composer.frame = CGRect(x: 0, y: bounds.maxY - ch, width: bounds.width, height: ch)
    let listTop = inner.minY + head.height
    scroll.frame = CGRect(x: 0, y: listTop, width: bounds.width, height: max(0, composer.frame.minY - listTop))
    let rowWidth = max(0, bounds.width - 2 * DewAgentChatMetrics.sideInset)
    var y = Self.listTop
    for bubble in bubbles {
      let h = bubble.height(width: rowWidth)
      bubble.frame = CGRect(x: DewAgentChatMetrics.sideInset, y: y, width: rowWidth, height: h)
      bubble.needsLayout = true
      y += h + DewAgentChatMetrics.exchangeSpacing
    }
    list.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: max(y, scroll.contentSize.height))
  }

  /// The list's document view, top down.
  private final class Column: NSView { override var isFlipped: Bool { true } }
}
