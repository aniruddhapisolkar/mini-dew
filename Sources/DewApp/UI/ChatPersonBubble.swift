import AppKit
import DewCore

/// The chat's measures (`DewAgentPersonBubble`'s and the input box's statics).
enum DewAgentChatMetrics {
  /// From the chat's sides to its text and bubbles: as far as the field's box is from them.
  static let sideInset: CGFloat = 15
  /// A sidebar card's corners (`FolderMetrics.cardCornerRadius`): the bubbles', the field's and Dew Agent's card's.
  static var cornerRadius: CGFloat { FolderMetrics.cardCornerRadius }
  /// The widest a bubble gets, of the chat's width.
  static let widthFraction: CGFloat = 0.75
  /// Between the bubble's bottom and its Copy under it.
  static let copyGap: CGFloat = 4
  /// The hub's reading column and its room from the pane's edges once the pane is narrower.
  static let readingWidth: CGFloat = 720
  static let columnMargin: CGFloat = 16
  /// Between one exchange's last line and the next question: a pause in the conversation, no rule.
  static let exchangeSpacing: CGFloat = 26
}

/// What the person gave with their words, over them in their bubble in the order they added it (`DewAgentPersonBubble`):
/// a picture's thumbnail, a tile in a row of them, or a file's line.
enum PersonBubbleAttachment {
  case picture(CGImage)
  case line(any PersonBubbleLine)
}

/// A file's line in the person's bubble (`PersonBubbleAttachment.line`).
@MainActor
protocol PersonBubbleLine: NSView {
  /// Its height in the bubble.
  var lineHeight: CGFloat { get }
  /// Its width, at most `limit`.
  func width(limit: CGFloat) -> CGFloat
}

/// The person's bubble as the `dewagentretry` UI scenario sets it (`DewAgentPersonBubble.scenarioHovered`): the
/// bubble whose Copy has this id shows its buttons as if hovered (`DewAgentPersonBubble`). Here, not with the suites'
/// names: the bubble reads it in every build, Release included.
extension DewAgentPersonBubble {
  nonisolated(unsafe) static var scenarioHovered: String?
}

/// The person's words in the chat (`DewAgentPersonBubble`, in AppKit): a bubble on the trailing side, at most three quarters
/// of the chat's width, as narrow as its words, a sidebar card's corners, on the accent at 18 % (20 % in dark), embossed;
/// 13 × 9 pt in, the chat's 14 pt text with 2 pt between lines. A card's press, a job's update, a worker's question or an
/// answer Dew started a turn on each have their mark before the words (quiet, the last in the accent), those words gray.
/// Another agent's words sit on the primary at 6 % (9 % in dark) under their caption. The person's own words have a Copy
/// under the bubble's trailing edge, shown while the pointer is on its row, always laid out; the last question, while it
/// can be taken back, has Edit 2 pt before it (as ChatGPT's and Claude's Edit sits). What came of the
/// words (an outside agent's reply: "Delivered", 11 pt gray, wrapping, its lines on the trailing side) and what can be
/// done about it (`accessory`: Reply in) sit in a row under the bubble, 4 pt down, 6 pt apart, centered on each other and
/// ending on the bubble's edge, as a messaging app's "Delivered"; then the Copy hangs 4 pt before that row, centered on it,
/// without setting its height. What the person gave with the words sits over them, inside the bubble, in the order they
/// added it (`PersonBubbleAttachment`, made from Dew Agent's attachments on the private side): pictures side by
/// side in a row (56 pt tiles, smaller when the bubble's room is less, 6 pt apart, radius 8, filled), a file a line
/// (`PersonBubbleLine`); lines 6 pt apart, a row of pictures 8 pt from what's next to it,
/// and 8 pt over the words.
@MainActor
final class DewAgentPersonBubble: NSView, ListRow {
  private let app: AppState
  private let words: String
  private let fill = StillLayer()
  private let emboss = Emboss()
  private let text: SelectableText
  private let captionLabel: Label?
  private let noteLabel: WrapLabel?
  /// What came of the words (`DewAgentPersonBubble.status`): in the row under the bubble.
  private let statusLabel: WrapLabel?
  /// What can be done about it (`DewAgentPersonBubble.accessory`): after the status, in the row under the bubble.
  private let accessory: NSView?
  private let mark = StillLayer()
  private let markElement = NSView()
  private let markSpec: (symbol: String, accent: Bool, label: String)?
  private let byAgent: Bool
  private let copy: TabActionIconButton?
  private var copyTip: ToolTip?
  /// Edit, before Copy under the person's last question while it can be taken back.
  private let edit: TabActionIconButton?
  private var editTip: ToolTip?
  /// Copy's frame name: a UI scenario shows the buttons of the bubble with this one as if hovered (`scenarioHovered`).
  private let copyID: String?
  private var hovering = false
  private var tracking: NSTrackingArea?
  private var accent: NSColor
  private var accentObservation: StateObservation?
  /// The pictures' tiles (`Exchange.pictures`' thumbnails), and the elements VoiceOver reads each row of them as.
  private let tiles: [StillLayer]
  private var tileElements: [NSView] = []
  /// Tiles and file lines as they go down the bubble: a row of tiles (their indices) or a file's line (its index).
  private enum Block { case tiles(Range<Int>), file(Int) }
  private let blocks: [Block]
  /// The files' lines (`Exchange.files`).
  private let fileLines: [any PersonBubbleLine]

  static let tileSide: CGFloat = 56
  static let tileGap: CGFloat = 6

  init(app: AppState, text words: String, attachments: [PersonBubbleAttachment], fromCard: Bool = false, fromJob: Bool = false, fromWorker: Bool = false, fromDew: Bool = false,
       restarted: Bool = false, caption: String? = nil, byAgent: Bool = false, note: String? = nil, status: String? = nil, copyID: String? = nil,
       accessory: NSView? = nil, onEdit: (() -> Void)? = nil) {
    self.app = app
    self.accessory = accessory
    self.words = words
    self.byAgent = byAgent
    self.copyID = copyID
    accent = app.palette.accent
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 2
    // The standard line-breaking strategy, no word left alone on the last line: without it a bubble could break as
    // "…say about / cables?" rather than "…say / about cables?", and come out wider for it.
    paragraph.lineBreakStrategy = .standard
    let quiet = note != nil || fromJob || fromDew || restarted
    text = SelectableText(NSAttributedString(string: words, attributes: [
      .font: DewType.font(SelectableText.chatFontSize), .paragraphStyle: paragraph,
      .foregroundColor: quiet ? NSColor.secondaryLabelColor : NSColor.labelColor,
    ]), openLink: { _ in })
    text.agentRefontOnTextSize { DewType.font(SelectableText.chatFontSize) }
    captionLabel = caption.map { words in
      let label = Label(labelWithString: words)
      DewType.track(label, 10)
      label.textColor = .secondaryLabelColor
      return label
    }
    noteLabel = note.map { words in
      let label = WrapLabel(wrappingLabelWithString: words)
      DewType.track(label, 10)
      label.textColor = .secondaryLabelColor
      label.isSelectable = false
      return label
    }
    statusLabel = status.map { words in
      let label = WrapLabel(wrappingLabelWithString: words)
      DewType.track(label, 11)
      label.textColor = .secondaryLabelColor
      label.alignment = .right
      label.isSelectable = false
      label.setAccessibilityIdentifier("agents.outside.reply.status")
      return label
    }
    // A card's press, else a worker's question, a job's update, an answer Dew started a turn on, or a run Dew carried on
    // by itself after a restart.
    markSpec = restarted ? ("arrow.clockwise", false, "Dew restarted") : fromCard ? ("hand.tap", false, "Chosen")
      : fromWorker ? ("questionmark.bubble", false, "A worker's question")
      : fromJob ? ("checklist", false, "Job update") : fromDew ? ("bubble.left.fill", true, "An agent answered") : nil
    copy = copyID == nil ? nil : TabActionIconButton(symbol: "doc.on.doc", fitsInk: true)
    edit = copyID == nil || onEdit == nil ? nil : TabActionIconButton(symbol: "pencil", fitsInk: true)
    var tiles: [StillLayer] = [], lines: [any PersonBubbleLine] = [], blocks: [Block] = []
    for attached in attachments {
      switch attached {
      case .picture(let image):
        let tile = StillLayer()
        tile.contents = image
        tile.contentsGravity = .resizeAspectFill
        tile.masksToBounds = true
        tile.cornerRadius = 8
        tile.cornerCurve = .continuous
        tile.zPosition = 1
        if case .tiles(let run)? = blocks.last { blocks[blocks.count - 1] = .tiles(run.lowerBound..<tiles.count + 1) } else {
          blocks.append(.tiles(tiles.count..<tiles.count + 1))
        }
        tiles.append(tile)
      case .line(let line):
        blocks.append(.file(lines.count))
        lines.append(line)
      }
    }
    self.tiles = tiles
    self.blocks = blocks
    fileLines = lines
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(emboss.shadow)
    fill.cornerCurve = .continuous
    fill.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(fill)
    layer?.addSublayer(emboss.light)
    mark.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    mark.zPosition = 2
    layer?.addSublayer(mark)
    if let markSpec {
      markElement.setAccessibilityElement(true)
      markElement.setAccessibilityRole(.image)
      markElement.setAccessibilityLabel(markSpec.label)
      addSubview(markElement)
    }
    if let captionLabel { addSubview(captionLabel) }
    for tile in tiles { layer?.addSublayer(tile) }
    for block in blocks {
      switch block {
      case .tiles(let run):
        let element = NSView()
        element.setAccessibilityElement(true)
        element.setAccessibilityRole(.image)
        element.setAccessibilityLabel(run.count == 1 ? "A picture" : "\(run.count) pictures")
        addSubview(element)
        tileElements.append(element)
      case .file(let index): addSubview(fileLines[index])
      }
    }
    addSubview(text)
    if let noteLabel { addSubview(noteLabel) }
    if let statusLabel { addSubview(statusLabel) }
    if let accessory { addSubview(accessory) }
    if let copy, let copyID {
      copy.action = { [words] in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(words, forType: .string)
      }
      copy.setAccessibilityLabel("Copy message")
      copy.setAccessibilityIdentifier(copyID)
      ViewAnchors.tag(copy, copyID)
      copy.fadeTo(0, animation: nil)
      copy.takesClicks = false
      copyTip = ToolTip(on: copy, app: app, text: { "Copy message" })
      addSubview(copy)
    }
    if let edit, let copyID, let onEdit {
      let editID = copyID.replacingOccurrences(of: ".copy", with: ".edit")
      edit.action = onEdit
      edit.setAccessibilityLabel("Edit message")
      edit.setAccessibilityIdentifier(editID)
      ViewAnchors.tag(edit, editID)
      edit.fadeTo(0, animation: nil)
      edit.takesClicks = false
      editTip = ToolTip(on: edit, app: app, text: { "Edit message (↑ in an empty field)" })
      addSubview(edit)
      // VoiceOver: Edit from the message itself, as the hover's button (`.accessibilityActions`).
      setAccessibilityCustomActions([YourButtons.action("Edit message") { onEdit() }])
    }
    // DevTools only (`--ui-scenario=dewagentretry`): its buttons shown as if hovered.
    if let copyID, DewAgentPersonBubble.scenarioHovered == copyID { setHover(true, animated: false) }
    // The fill's tint and a Dew-started turn's mark are the accent's.
    accentObservation = StateObservation(value: { [weak app] in app?.palette.accent }, changed: { [weak self] _ in
      guard let self else { return }
      self.accent = self.app.palette.accent
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var scale: CGFloat { window?.backingScaleFactor ?? 2 }

  private func markImage() -> SymbolImages.Rendered? {
    guard let markSpec else { return nil }
    return SymbolImages.image(markSpec.symbol, pointSize: SelectableText.chatFontSize, color: markSpec.accent ? accent : .secondaryLabelColor,
                             appearance: effectiveAppearance, scale: scale)
  }

  /// The mark's room before the words (its width and the HStack's 6 pt).
  private var markRoom: CGFloat { markImage().map { ceil($0.size.width) + 6 } ?? 0 }

  /// The words' own width at most `limit` wide (a short question stays a short bubble).
  private func wordsWidth(limit: CGFloat) -> CGFloat {
    guard let storage = text.textStorage else { return 0 }
    let rect = storage.boundingRect(with: NSSize(width: max(1, limit), height: .greatestFiniteMagnitude),
                                    options: [.usesLineFragmentOrigin, .usesFontLeading])
    return min(limit, ceil(rect.width))
  }

  /// The most pictures in one row.
  private var widestRow: Int {
    blocks.map { block -> Int in
      guard case .tiles(let run) = block else { return 0 }
      return run.count
    }.max() ?? 0
  }

  /// The pictures' tile side in a bubble whose inside may be `room` wide: 56 pt, less when the widest row doesn't fit.
  private func tileSide(room: CGFloat) -> CGFloat {
    guard widestRow > 0 else { return 0 }
    let n = CGFloat(widestRow)
    return max(24, min(Self.tileSide, floor((room - (n - 1) * Self.tileGap) / n)))
  }

  /// A row of `count` tiles' width at `side`.
  private func tilesWidth(_ count: Int, side: CGFloat) -> CGFloat {
    count == 0 ? 0 : CGFloat(count) * side + CGFloat(count - 1) * Self.tileGap
  }

  /// Each block's height at tile `side`.
  private func blockHeight(_ block: Block, side: CGFloat) -> CGFloat {
    guard case .file(let line) = block else { return side }
    return fileLines[line].lineHeight
  }

  /// The room after `blocks[index]`: 8 pt over the words or next to a row of pictures, 6 pt between lines.
  private func blockGap(after index: Int) -> CGFloat {
    guard index + 1 < blocks.count else { return 8 }
    if case .file = blocks[index], case .file = blocks[index + 1] { return 6 }
    return 8
  }

  /// The tiles' and lines' room over the words, at tile `side`.
  private func attachedHeight(side: CGFloat) -> CGFloat {
    blocks.indices.reduce(0) { $0 + blockHeight(blocks[$1], side: side) + blockGap(after: $1) }
  }

  /// The bubble's size in a row `width` wide.
  private func bubbleSize(width: CGFloat) -> CGSize {
    let most = width * DewAgentChatMetrics.widthFraction
    let textLimit = max(1, most - 26 - markRoom)
    let tw = wordsWidth(limit: textLimit)
    let cw = captionLabel.map { ceil($0.intrinsicContentSize.width) - 4 } ?? 0
    let side = tileSide(room: most - 26)
    let fw = fileLines.map { $0.width(limit: most - 26) }.max() ?? 0
    var inner = max(tw + markRoom, min(cw, most - 26), tilesWidth(widestRow, side: side), fw)
    var h = text.height(width: max(1, tw)) + attachedHeight(side: side)
    if let captionLabel {
      h += TextLine.height(captionLabel.font ?? DewType.font(10)) + 2
    }
    if let noteLabel {
      noteLabel.preferredMaxLayoutWidth = max(1, inner)
      let ns = noteLabel.intrinsicContentSize
      inner = max(inner, min(ns.width - 4, most - 26))
      noteLabel.preferredMaxLayoutWidth = max(1, inner)
      h += 2 + ceil(noteLabel.intrinsicContentSize.height)
    }
    return CGSize(width: ceil(inner + 26), height: ceil(h + 18))
  }

  private var hasRow: Bool { statusLabel != nil || accessory != nil }

  /// The row under the bubble (`HStack(alignment: .center, spacing: 6) { status; accessory }`), at most the bubble's widest:
  /// the status as wide as its words on one line, up to what the accessory leaves, wrapping under that.
  private func rowParts(width: CGFloat) -> (status: CGSize, accessory: CGSize, size: CGSize) {
    let most = width * DewAgentChatMetrics.widthFraction
    let a = accessory?.fittingSize ?? .zero
    var st = CGSize.zero
    if let statusLabel {
      let room = max(1, most - (accessory == nil ? 0 : a.width + 6))
      let one = ceil(statusLabel.attributedStringValue.size().width)
      let w = min(one, room)
      let h = ceil(statusLabel.sizeThatFits(NSSize(width: w + 4, height: .greatestFiniteMagnitude)).height)
      st = CGSize(width: w, height: h)
    }
    let gap: CGFloat = statusLabel != nil && accessory != nil ? 6 : 0
    return (st, a, CGSize(width: st.width + gap + a.width, height: max(st.height, a.height)))
  }

  private var copyHeight: CGFloat { copy.map { DewAgentChatMetrics.copyGap + $0.fittingSize.height } ?? 0 }

  func height(width: CGFloat) -> CGFloat {
    bubbleSize(width: width).height + (hasRow ? DewAgentChatMetrics.copyGap + rowParts(width: width).size.height : copyHeight)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let size = bubbleSize(width: bounds.width)
    let bubble = CGRect(x: bounds.width - size.width, y: 0, width: size.width, height: size.height)
    let radius = DewAgentChatMetrics.cornerRadius
    fill.frame = bubble
    fill.cornerRadius = min(radius, bubble.height / 2)
    // In light, strong enough to stand off the workspace's own warm surface.
    let color: NSColor = byAgent ? NSColor.labelColor.opacity(dark ? 0.09 : 0.06) : accent.opacity(dark ? 0.2 : 0.18)
    fill.backgroundColor = color.cgColor(in: appearance)
    emboss.update(rect: bubble, cornerRadius: radius, dark: dark, isOn: true)
    var y = bubble.minY + 9
    let x = bubble.minX + 13
    let inner = bubble.width - 26
    if let captionLabel {
      let cs = captionLabel.intrinsicContentSize
      captionLabel.frame = CGRect(x: x - 2, y: y, width: min(cs.width, inner + 4), height: cs.height)
      y += TextLine.height(captionLabel.font ?? DewType.font(10)) + 2
    }
    let side = tileSide(room: bounds.width * DewAgentChatMetrics.widthFraction - 26)
    var row = 0
    for (index, block) in blocks.enumerated() {
      switch block {
      case .tiles(let run):
        for (i, tile) in run.map({ tiles[$0] }).enumerated() {
          tile.frame = CGRect(x: x + CGFloat(i) * (side + Self.tileGap), y: y, width: side, height: side)
        }
        tileElements[row].frame = CGRect(x: x, y: y, width: tilesWidth(run.count, side: side), height: side)
        row += 1
      case .file(let line):
        fileLines[line].frame = CGRect(x: x, y: y, width: fileLines[line].width(limit: inner), height: fileLines[line].lineHeight)
      }
      y += blockHeight(block, side: side) + blockGap(after: index)
    }
    let room = markRoom
    let tw = max(1, inner - room)
    let th = text.height(width: tw)
    text.frame = CGRect(x: x + room, y: y, width: tw, height: th)
    if let image = markImage() {
      image.apply(to: mark)
      // On the words' first baseline (`HStack(alignment: .firstTextBaseline)`).
      let baseline = y + text.firstBaseline
      mark.frame = CGRect(x: x, y: (baseline - image.size.height + 2).rounded(), width: image.size.width, height: image.size.height)
      markElement.frame = mark.frame
    }
    y += th
    if let noteLabel {
      noteLabel.preferredMaxLayoutWidth = max(1, inner)
      let nh = ceil(noteLabel.intrinsicContentSize.height)
      noteLabel.frame = CGRect(x: x - 2, y: y + 2, width: inner + 4, height: nh)
      y += 2 + nh
    }
    // The row under the bubble, ending on its edge; the Copy 4 pt before it, centered on it.
    var copyRight = bounds.width
    var copyMidY: CGFloat?
    if hasRow {
      let parts = rowParts(width: bounds.width)
      let top = bubble.maxY + DewAgentChatMetrics.copyGap
      let rx = bounds.width - parts.size.width
      if let statusLabel {
        statusLabel.frame = CGRect(x: rx - 2, y: top + (parts.size.height - parts.status.height) / 2, width: parts.status.width + 4, height: parts.status.height)
      }
      if let accessory {
        accessory.frame = CGRect(x: bounds.width - parts.accessory.width, y: top + (parts.size.height - parts.accessory.height) / 2,
                                 width: parts.accessory.width, height: parts.accessory.height)
      }
      copyRight = rx - 4
      copyMidY = top + parts.size.height / 2
    }
    if let copy {
      let cs = copy.fittingSize
      let cy = copyMidY.map { $0 - cs.height / 2 } ?? bubble.maxY + DewAgentChatMetrics.copyGap
      copy.frame = CGRect(x: copyRight - cs.width, y: cy, width: cs.width, height: cs.height)
      // Edit 2 pt before it (`HStack(spacing: 2)`).
      if let edit {
        let es = edit.fittingSize
        edit.frame = CGRect(x: copy.frame.minX - 2 - es.width, y: copy.frame.minY, width: es.width, height: es.height)
      }
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    guard copy != nil else { return }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// A UI scenario's bubble shows its buttons as if hovered, whatever the pointer does.
  private var scenarioShown: Bool { copyID != nil && DewAgentPersonBubble.scenarioHovered == copyID }

  private func setHover(_ on: Bool, animated: Bool = true) {
    let on = on || scenarioShown
    guard let copy, on != hovering else { return }
    hovering = on
    // `.opacity(hovering ? 0.85 : 0)` easing 0.12 s with the row's hover (the button's own 85 % inside); no clicks while
    // hidden (`.allowsHitTesting(hovering)`).
    for button in [copy, edit].compactMap({ $0 }) {
      button.wantsLayer = true
      button.takesClicks = on
      button.fadeTo(on ? 0.85 : 0, animation: animated ? AnimationPolicy.app(.easeInOut(duration: 0.12)) : nil)
    }
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { guard !isInLeavingSideCard else { return }; setHover(true) }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { setHover(false) }
}
