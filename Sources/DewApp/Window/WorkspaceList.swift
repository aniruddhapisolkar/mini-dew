import AppKit
import DewCore

/// A link's ⌄ list in its mini-window, in AppKit, 300 × 290 in its popover: a search field (28 pt, "Workspace…"), the
/// page's workspace first ("– default"), then every other one it can move to (32 pt rows); hovering a row shows "Go"
/// ("Save and Go" with "Remember for <site>" on). Typing filters it and lights the first row, ↩ goes there, Esc
/// cancels. The popover's color is the theme's background at the frame's glass fill (`DewPopoverFill`).
@MainActor
final class WorkspaceList: NSView, NSTextFieldDelegate {
  private typealias M = WorkspaceListMetrics
  private let app: AppState
  private let tab: BrowserTab
  private let session: WorkspaceListSession
  private let go: (Workspace, Bool) -> Void
  private let cancel: () -> Void
  private let glass = StillLayer()
  private let field = NSTextField()
  private let scroll = NSScrollView()
  private let rowsView = FlippedRows()
  private var rows: [Row] = []
  /// The row under the pointer, by its workspace: read again on each scroll and on a row's enter or exit (`ScrollHover`).
  private lazy var hover: ScrollHover<UUID> = ScrollHover(scroll, row: { [weak self] sample in sample.row(in: self?.rows ?? [])?.workspaceID },
                                             changed: { [weak self] old, new in
    for row in self?.rows ?? [] where row.workspaceID == old || row.workspaceID == new { row.hovering = row.workspaceID == new }
  })
  private let divider = StillLayer()
  private let remember = Label(labelWithString: "")
  private let toggle = NSSwitch()
  /// A regular switch's size on this macOS: the room the footer's switch keeps.
  private static let regularSwitchSize: CGSize = NSSwitch().intrinsicContentSize
  private var observation: StateObservation?
  private var lastFocus: Int
  private var lastReset: Int

  /// What it lays out, from its session, the library and the palette, made in its observation: `layout()` reads only
  /// this.
  private struct Listed {
    /// Each row's workspace, name and icon, with the icon's image once loaded (`WorkspaceIconImage.loadedImage`).
    var list: [(workspace: Workspace, title: String, icon: WorkspaceIcon, loaded: NSImage?)] = []
    weak var current: Workspace?
    var filtering = false
    var remember = false
    var site = "this website"
    var background: NSColor = .windowBackgroundColor
    var fillOpacity = (light: 1.0, dark: 1.0)
    var accent: NSColor = .accentMain
  }

  private var listed = Listed()

  init(app: AppState, tab: BrowserTab, session: WorkspaceListSession, go: @escaping (Workspace, Bool) -> Void, cancel: @escaping () -> Void) {
    self.app = app
    self.tab = tab
    self.session = session
    self.go = go
    self.cancel = cancel
    lastFocus = session.focusRequest
    lastReset = session.scrollResetRequest
    super.init(frame: NSRect(origin: .zero, size: M.contentSize))
    wantsLayer = true
    // The magnifying glass: drawn in layout, in its appearance (`SymbolImages`).
    layer?.addSublayer(glass)
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.placeholderString = "Workspace"
    DewType.track(field, 13)
    field.delegate = self
    AccessibilityFixes.setIdentifier("miniWindow.openIn.filter", on: field)
    addSubview(field)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.documentView = rowsView
    addSubview(scroll)
    layer?.addSublayer(divider)
    DewType.track(remember, 10)
    addSubview(remember)
    toggle.controlSize = .mini
    toggle.target = self
    toggle.action = #selector(toggled)
    AccessibilityFixes.setIdentifier("miniWindow.openIn.remember", on: toggle)
    addSubview(toggle)
    setAccessibilityIdentifier("miniWindow.openIn.popover")
    ViewAnchors.tag(self, "miniWindow.openIn.popover")
    _ = hover
    observation = StateObservation(value: { [weak self] in self?.read() ?? Reads() }, changed: { [weak self] _ in self?.update() })
    update()
    // A Text size change: "Remember for <site>" and the rows made again at the new size.
    DewType.observe(self) { [weak self] in self?.update() }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Only workspaces the page can move to, the page's own first (`OpenInWorkspaceList.workspaces`).
  private var all: [Workspace] {
    let current = tab.workspace
    return (current.map { [$0] } ?? []) + app.library.workspacesArray.filter { $0 !== current && app.actions.canMove(tab, to: $0) }
  }

  private var shown: [Workspace] {
    let trimmed = session.query.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? all : all.filter { $0.displayTitle.localizedCaseInsensitiveContains(trimmed) }
  }

  /// What the list shows, compared as a whole: a workspace renamed or given another icon is laid out again.
  private func read() -> Reads {
    var r = Reads()
    r.add(session.query)
    r.add(session.remember)
    r.add(session.focusRequest)
    r.add(session.scrollResetRequest)
    for workspace in shown {
      r.same(workspace)
      r.add(workspace.displayTitle)
      r.add(workspace.workspaceIcon)
      // Its image or site icon as loaded: read here (following the loader), so the row draws it again once it loads
      // and never reads the loader in its layout.
      r.same(WorkspaceIconImage.loadedImage(workspace.workspaceIcon))
    }
    r.same(tab.workspace)
    r.add(tab.url)
    r.add(app.palette.background)
    r.add(app.palette.frameGlassFillOpacity(dark: false))
    r.add(app.palette.frameGlassFillOpacity(dark: true))
    r.add(app.palette.accent)
    r.add(app.palette.resolvedColorScheme == .dark)
    return r
  }

  /// `OpenInWorkspaceListRoot.preferredColorScheme(palette.resolvedColorScheme)`: the popover's window takes the theme's
  /// light or dark, live, not the system's.
  private func applyThemeAppearance() {
    let theme = NSAppearance(named: app.palette.resolvedColorScheme == .dark ? .darkAqua : .aqua)
    if appearance?.name != theme?.name { appearance = theme }
    if let window, window.appearance?.name != theme?.name { window.appearance = theme }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    applyThemeAppearance()
    // Laid out once at `prepare`, outside any popover, inside a plain container: in the popover now, its color
    // (`DewPopoverFill.paint`, from `layout`) reaches it only from a layout here, before its first frame.
    needsLayout = true
  }

  private func update() {
    defer { observation?.resync() }
    applyThemeAppearance()
    var m = Listed()
    m.list = shown.map { ($0, $0.displayTitle, $0.workspaceIcon, WorkspaceIconImage.loadedImage($0.workspaceIcon)) }
    m.current = tab.workspace
    m.filtering = !session.query.trimmingCharacters(in: .whitespaces).isEmpty
    m.remember = session.remember
    m.site = LinkRule.siteText(for: tab.url) ?? "this website"
    m.background = app.palette.background
    m.fillOpacity = (app.palette.frameGlassFillOpacity(dark: false), app.palette.frameGlassFillOpacity(dark: true))
    m.accent = app.palette.accent
    listed = m
    if field.stringValue != session.query, field.currentEditor() == nil { field.stringValue = session.query }
    toggle.state = session.remember ? .on : .off
    Accent.apply(app.palette.accent, to: toggle)  // `.tint(palette.accent)`
    if session.focusRequest != lastFocus {
      lastFocus = session.focusRequest
      window?.makeFirstResponder(field)
    }
    if session.scrollResetRequest != lastReset {
      lastReset = session.scrollResetRequest
      scroll.contentView.scroll(to: .zero)
      hover.clear()
    }
    needsLayout = true
    // Rows filtered or made again under a still pointer: the hover is read again once they're laid out.
    hover.syncSoon()
  }

  @objc private func toggled() { session.remember = toggle.state == .on }

  func controlTextDidChange(_ notification: Notification) { session.query = field.stringValue }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      if let first = shown.first { go(first, session.remember) }
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      cancel()
      return true
    default:
      return false
    }
  }

  override func cancelOperation(_ sender: Any?) { cancel() }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    // `popoverFill`: the theme's background at the frame's glass fill, the popover's own color over the arrow too.
    let listed = listed
    DewPopoverFill.paint(.frost,
                         DewPopoverFill.Colors(background: listed.background, light: listed.fillOpacity.light,
                                               dark: listed.fillOpacity.dark),
                         under: self, appearance: appearance)
    let inner = bounds.insetBy(dx: M.inset, dy: M.inset)
    var y = inner.minY
    // The search row: the glass (secondary), 6 pt, the field; 10 pt in.
    if let image = SymbolImages.image("magnifyingglass", pointSize: 13, color: .secondaryLabelColor, appearance: appearance,
                                     scale: window?.backingScaleFactor ?? 2) {
      image.apply(to: glass)
      glass.frame = CGRect(x: inner.minX + 10, y: y + (M.searchHeight - image.size.height) / 2, width: image.size.width, height: image.size.height)
    }
    let fs = field.intrinsicContentSize
    field.frame = CGRect(x: glass.frame.maxX + 6 - 2, y: y + (M.searchHeight - fs.height) / 2, width: max(0, inner.maxX - 10 - glass.frame.maxX - 6 + 4),
                         height: fs.height)
    y += M.searchHeight + M.spacing
    // The rows.
    scroll.frame = CGRect(x: inner.minX, y: y, width: inner.width, height: M.rowsHeight)
    let list = listed.list
    let current = listed.current
    while rows.count < list.count {
      let row = Row(app: app)
      row.pointerMoved = { [weak self] in self?.hover.sync() }
      rowsView.addSubview(row)
      rows.append(row)
    }
    while rows.count > list.count { rows.removeLast().removeFromSuperview() }
    rowsView.frame = CGRect(x: 0, y: 0, width: inner.width, height: CGFloat(list.count) * M.rowHeight)
    for (k, (row, entry)) in zip(rows, list).enumerated() {
      let workspace = entry.workspace
      row.frame = CGRect(x: 0, y: CGFloat(k) * M.rowHeight, width: inner.width, height: M.rowHeight)
      row.show(workspace, title: entry.title, icon: entry.icon, loaded: entry.loaded, accent: listed.accent, isDefault: !listed.remember && workspace === current,
               remember: listed.remember && !workspace.isAgents, highlighted: listed.filtering && k == 0,
               hovering: hover.current == workspace.id) { [weak self] in
        guard let self else { return }
        self.go(workspace, self.session.remember)
      }
    }
    y += M.rowsHeight - M.rowsOverlap + M.spacing
    divider.frame = CGRect(x: inner.minX + 7, y: y, width: inner.width - 14, height: M.dividerHeight)
    // `Divider().opacity(0.5)`: the separator at half its own alpha (half of 100 % drew it about ten times too dark).
    divider.backgroundColor = NSColor.separatorColor.opacity(0.5).cgColor(in: appearance)
    y += M.dividerHeight + M.spacing
    // "Remember for <site>" (caption, the site medium; secondary 70 %) and its switch (60 %, the accent).
    let site = listed.site
    let text = NSMutableAttributedString(string: "Remember for ", attributes: [.font: DewType.font(10)])
    text.append(NSAttributedString(string: site, attributes: [.font: DewType.font(10, weight: .medium)]))
    text.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor.opacity(0.7), range: NSRange(location: 0, length: text.length))
    remember.attributedStringValue = text
    // `Toggle(.switch).scaleEffect(0.6)`: the scale doesn't change the layout, so the switch keeps a regular switch's
    // room at the end (the words 5 pt before it) and is drawn at 60 % in its middle, clear of the edge. Sized as a share
    // of a mini switch, ours came out larger on macOS 27 and flush with the bubble's edge, the words that much right.
    let full = Self.regularSwitchSize
    let slot = CGRect(x: inner.maxX - full.width, y: y + (M.footerHeight - full.height) / 2, width: full.width, height: full.height)
    let shown = CGSize(width: full.width * 0.6, height: full.height * 0.6)
    toggle.frame = CGRect(x: slot.midX - shown.width / 2, y: slot.midY - shown.height / 2, width: shown.width, height: shown.height)
    let rs = remember.intrinsicContentSize
    remember.frame = CGRect(x: slot.minX - 5 - rs.width + 2, y: y + (M.footerHeight - rs.height) / 2, width: rs.width, height: rs.height)
  }

  final class FlippedRows: NSView {
    override var isFlipped: Bool { true }
  }

  /// A workspace's row (`OpenInWorkspaceRow`): its icon (15 pt, in 18), 5 pt, its name (body medium; primary for the
  /// default, hovered or lit row, else secondary) and " – default"; "Go →" (or "Save and Go →") in the accent while
  /// hovered or lit, on the accent at 10 % (r6); 10 pt in.
  final class Row: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private let app: AppState
    private let iconLayer = StillLayer()
    private let name = Label(labelWithString: "")
    private let goLabel = Label(labelWithString: "")
    private let arrow = StillLayer()
    private var tracking: NSTrackingArea?
    var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
    /// The pointer came onto or off this row: the list reads the hover again from where it is (`ScrollHover`).
    var pointerMoved: (() -> Void)?
    private var action: (() -> Void)?
    private var workspace: Workspace?
    /// The workspace shown, the row's key in the list's hover.
    var workspaceID: UUID? { workspace?.id }
    private var title = ""
    private var icon: WorkspaceIcon?
    /// The icon's image as the list's observation read it (nil: not loaded, or a glyph).
    private var loaded: NSImage?
    /// Dew's own workspaces' tile glyph, drawn in the icon's place (`SpecialWorkspaceGlyph`).
    private var glyph: SpecialWorkspaceGlyph?
    private var accent: NSColor = .accentMain
    private var isDefault = false
    private var remember = false
    private var highlighted = false

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 6
      layer?.cornerCurve = .continuous
      for l in [iconLayer, arrow] {
        l.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(l)
      }
      for label in [name, goLabel] {
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
      }
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityIdentifier("miniWindow.openIn.workspace")
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ workspace: Workspace, title: String, icon: WorkspaceIcon, loaded: NSImage?, accent: NSColor, isDefault: Bool,
              remember: Bool, highlighted: Bool, hovering: Bool, action: @escaping () -> Void) {
      self.workspace = workspace
      self.title = title
      self.icon = icon
      self.loaded = loaded
      self.glyph = SpecialWorkspaceGlyph.glyph(for: workspace)
      self.accent = accent
      self.isDefault = isDefault
      self.remember = remember
      self.highlighted = highlighted
      // A row handed another workspace takes that one's hover.
      self.hovering = hovering
      self.action = action
      ViewAnchors.tag(self, "miniWindow.openIn.workspace.\(workspace.id.uuidString)")
      setAccessibilityLabel(title)
      needsLayout = true
    }

    override func layout() {
      super.layout()
      guard workspace != nil, let shown = icon else { return }
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let lit = hovering || highlighted
      layer?.backgroundColor = accent.opacity(lit ? 0.1 : 0).cgColor(in: appearance)
      var box: CGFloat = 15
      if case .symbolOrEmoji = shown { box = 18 }
      if let drawn = WorkspaceIconImage.draw(shown, glyph: glyph, loaded: loaded, color: nil, fontSize: 15, weight: .regular, box: box, imageCornerRadius: 3,
                                            maxGlyphWidth: nil, appearance: appearance, scale: scale) {
        drawn.apply(to: iconLayer)
        iconLayer.contentsScale = scale
        iconLayer.frame = drawn.frame.offsetBy(dx: 10 + (18 - box) / 2, dy: (bounds.height - box) / 2)
      }
      let font = DewType.font(13, weight: .medium)
      let text = NSMutableAttributedString(string: title, attributes: [
        .font: font, .foregroundColor: isDefault || lit ? NSColor.labelColor : NSColor.secondaryLabelColor,
      ])
      if isDefault { text.append(NSAttributedString(string: " – default", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])) }
      name.attributedStringValue = text
      var end = bounds.width - 10
      goLabel.isHidden = !lit
      arrow.isHidden = !lit
      if lit {
        if let image = SymbolImages.image("arrow.right", pointSize: 13, weight: .medium, color: accent, appearance: appearance, scale: scale) {
          image.apply(to: arrow)
          end -= image.size.width
          arrow.frame = CGRect(x: end, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
        }
        goLabel.attributedStringValue = NSAttributedString(string: remember ? "Save and Go" : "Go", attributes: [
          .font: DewType.font(13, weight: .medium), .foregroundColor: accent.opacity(0.8),
        ])
        let gs = goLabel.intrinsicContentSize
        end -= 4 + gs.width - 4
        goLabel.frame = CGRect(x: end - 2, y: (bounds.height - gs.height) / 2, width: gs.width, height: gs.height)
        end -= 5
      }
      let ns = name.intrinsicContentSize
      let nameX: CGFloat = 10 + 18 + 5
      name.frame = CGRect(x: nameX - 2, y: (bounds.height - ns.height) / 2, width: max(0, min(ns.width, end - nameX + 4)), height: ns.height)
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
    override func mouseEntered(with event: NSEvent) { pointerMoved?() }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { pointerMoved?() }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
  }
}
