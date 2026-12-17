import AppKit
import DewCore

/// "🩹 Dew quit unexpectedly" / "Report saved on this Mac only." / [Report it] [Show report] / ✕ under the pages on the
/// launch after the app quit unexpectedly (Sidebar/CrashNoteCard.swift's `CrashNoteCard`, in AppKit), in the update card's
/// embossed card: 10 pt in at the top, 12 at the left, 11 at the bottom, 10 at the right; the emoji's 19 pt and 6 pt
/// before the title (13 pt, primary 85 %; 12 pt in a narrower column, then on two lines), ✕ at the end; the detail
/// (12 pt, secondary) 3 pt under it and the buttons (24 pt, r6, 12 pt bold, 6 pt apart, stacked in the narrowest) 9 pt
/// under that, both under the title. Pages that crashed have ✕ and Report it only.
@MainActor
final class CrashNoteCard: NSView {
  private let app: AppState
  let note: CrashNote
  private let background: EmbossedCard
  private let emoji = Label(labelWithString: "🩹")
  private let title = WrapLabel(wrappingLabelWithString: "")
  private let detail = WrapLabel(wrappingLabelWithString: "")
  private let close = CloseButton()
  private var buttons: [NoteButton] = []

  private static var emojiWidth: CGFloat { DewType.size(19) }
  private static let gap: CGFloat = 6

  init(app: AppState, note: CrashNote) {
    self.app = app
    self.note = note
    background = EmbossedCard(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    for view in [background, emoji, title, detail, close] as [NSView] { addSubview(view) }
    title.stringValue = note.title
    detail.stringValue = note.detail
    AccessibilityFixes.setIdentifier("sidebar.crashNote.title", on: title)
    close.action = { [weak app] in app?.actOnCrashNote(note, showReport: false) }
    buttons.append(NoteButton(app: app, title: "Report it", id: "sidebar.crashNote.reportIt", main: true) { [weak app] in app?.reportCrashNote(note) })
    if note.hasReport {
      buttons.append(NoteButton(app: app, title: "Show report", id: "sidebar.crashNote.showReport", main: false) { [weak app] in
        app?.actOnCrashNote(note, showReport: true)
      })
    }
    for button in buttons { addSubview(button) }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("sidebar.crashNote")
    ViewAnchors.tag(self, "sidebar.crashNote")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// `ViewThatFits`: 13 pt on one line, else 12 pt, else 12 pt wrapping onto two.
  private func look(for width: CGFloat) -> (size: CGFloat, wraps: Bool) {
    let inner = width - 12 - 10
    let lead = Self.emojiWidth + Self.gap
    let buttonsWidth = buttons.reduce(0) { $0 + $1.fittingSize.width } + CGFloat(max(0, buttons.count - 1)) * 6
    let detailWidth = (note.detail as NSString).size(withAttributes: [.font: DewType.font(12)]).width
    for size in [CGFloat(13), 12] {
      let titleWidth = (note.title as NSString).size(withAttributes: [.font: DewType.font(size)]).width
      if lead + titleWidth + 4 + 18 <= inner, lead + detailWidth <= inner, lead + buttonsWidth <= inner { return (size, false) }
    }
    return (12, true)
  }

  func height(for width: CGFloat) -> CGFloat {
    layout(width: width, apply: false)
  }

  override func layout() {
    super.layout()
    background.frame = bounds
    _ = layout(width: bounds.width, apply: true)
  }

  @discardableResult
  private func layout(width: CGFloat, apply: Bool) -> CGFloat {
    let (size, wraps) = look(for: width)
    let inner = CGRect(x: 12, y: 10, width: max(0, width - 22), height: 0)
    let lead = inner.minX + Self.emojiWidth + Self.gap
    let font = DewType.font(size)
    title.font = font
    title.textColor = NSColor.labelColor.opacity(0.85)
    title.maximumNumberOfLines = wraps ? 2 : 1
    title.lineBreakMode = wraps ? .byWordWrapping : .byClipping
    emoji.font = font
    let titleRoom = max(0, inner.maxX - 18 - 4 - lead)
    let ts = title.sizeThatFits(NSSize(width: titleRoom + 4, height: .greatestFiniteMagnitude))
    let rowHeight = max(ceil(ts.height), 18)
    let es = emoji.intrinsicContentSize
    detail.font = DewType.font(12)  // set at each measure (the card is measured and laid out by this, at the size now)
    detail.textColor = .secondaryLabelColor
    detail.maximumNumberOfLines = wraps ? 2 : 1
    let detailRoom = max(0, inner.maxX - lead)
    let ds = detail.sizeThatFits(NSSize(width: detailRoom + 4, height: .greatestFiniteMagnitude))
    var y = inner.minY
    if apply {
      // Centered on the title's line, or on its top line when it wraps.
      let rowMid = wraps ? y + font.boundingRectForFont.height / 2 : y + rowHeight / 2
      emoji.frame = CGRect(x: inner.minX - 2, y: rowMid - es.height / 2, width: es.width, height: es.height)
      title.frame = CGRect(x: lead - 2, y: y + (rowHeight - ts.height) / 2, width: min(ts.width, titleRoom + 4), height: ts.height)
      close.frame = CGRect(x: inner.maxX - 18, y: wraps ? y : y + (rowHeight - 18) / 2, width: 18, height: 18)
    }
    y += rowHeight + 3
    if apply { detail.frame = CGRect(x: lead - 2, y: y, width: min(ds.width, detailRoom + 4), height: ds.height) }
    y += ceil(ds.height)
    if !buttons.isEmpty {
      y += 9
      var x = lead
      for (k, button) in buttons.enumerated() {
        let bs = button.fittingSize
        if wraps && k > 0 { y += 24 + 6; x = lead }
        if apply { button.frame = CGRect(x: x, y: y, width: bs.width, height: 24) }
        x += bs.width + 6
      }
      y += 24
    }
    return y + 11
  }

  /// Report it and Show report: 24 pt, r6, 12 pt bold, 9 pt in; the main one in the browser's main-action colors.
  final class NoteButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private let app: AppState
    private let main: Bool
    private let action: () -> Void
    private let label = Label(labelWithString: "")
    private var hovering = false
    private var tracking: NSTrackingArea?
    /// The palette's background and accent (what its colors come from), kept from their observation: `layout()` reads
    /// only these.
    private struct Shown: Equatable {
      var background = NSColor.clear
      var accent = NSColor.clear
      var onAccent = NSColor.clear
    }
    private var shown = Shown()
    private var observation: StateObservation?

    init(app: AppState, title: String, id: String, main: Bool, action: @escaping () -> Void) {
      self.app = app
      self.main = main
      self.action = action
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 6
      layer?.cornerCurve = .continuous
      label.stringValue = title
      DewType.track(label, 12, weight: .bold)
      addSubview(label)
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityLabel(title)
      setAccessibilityIdentifier(id)
      ViewAnchors.tag(self, id)
      Pointer.button(self)
      shown = Shown(background: app.palette.background, accent: app.palette.accent, onAccent: HintInk.onAccentFill(app.palette))
      observation = StateObservation(value: { [weak self] in
        self.map { Shown(background: $0.app.palette.background, accent: $0.app.palette.accent, onAccent: HintInk.onAccentFill($0.app.palette)) } ?? Shown()
      }, changed: { [weak self] _ in
        guard let self else { return }
        self.shown = Shown(background: self.app.palette.background, accent: self.app.palette.accent,
                          onAccent: HintInk.onAccentFill(self.app.palette))
        self.needsLayout = true
      })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { NSSize(width: label.intrinsicContentSize.width - 4 + 18, height: 24) }

    override func layout() {
      super.layout()
      let c = ActionColors.colors(for: main ? .mainAction : .secondaryAction, background: shown.background, accent: shown.accent,
                                  onAccent: shown.onAccent)
      layer?.backgroundColor = (hovering ? c.hovered : c.fill).cgColor(in: effectiveAppearance)
      label.textColor = hovering ? c.hoveredInk : c.ink
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: 9 - 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }
  }

  /// ✕: 18 pt, its glyph (9.5 pt bold) in the secondary color at 90 %, a faint chip under it on hover (r5).
  final class CloseButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    private let glyph = StillLayer()
    private var hovering = false
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      layer?.cornerRadius = 5
      layer?.cornerCurve = .continuous
      glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(glyph)
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityLabel("Close")
      setAccessibilityIdentifier("sidebar.crashNote.close")
      ViewAnchors.tag(self, "sidebar.crashNote.close")
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      layer?.backgroundColor = NSColor.labelColor.opacity(hovering ? 0.07 : 0).cgColor(in: appearance)
      if let image = SymbolImages.image("xmark", pointSize: 9.5, weight: .bold, color: NSColor.secondaryLabelColor.opacity(0.9),
                                       appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: glyph)
        glyph.bounds = CGRect(origin: .zero, size: image.size)
        glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
  }
}
