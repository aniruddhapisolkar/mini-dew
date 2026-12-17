import AppKit
import DewCore

/// Lazy Search's answer over the bar, hung from the card's top edge: an answer worked out on the Mac
/// (`LazySearchModel.answerAboveBar`), the bar's width, 8 pt over it, as tall as it is (its credit opens upward, so the
/// line stays by the bar). Not in the bar's layout (the bar never moves) and not one of its rows: ⏎ and the arrows stay
/// with the top rows. Not while the tour's line has that place (`hints.lazySearchLine`).
///
/// The answer's row (`LazySearch.AnswerRow` over the bar: a list row's 45 pt, "⌘ C" then "Copy" on the right), 2 pt
/// above and below it and 4 pt short of the trailing edge (its keys' edge on the bar's chips'), on the bar's own glass
/// (r14, rim 1 pt in; light mode over the near-opaque fill), clipped 1 pt in, its faint outline, and the glass panel's
/// own shadow round it (`GlassPanelShadow`, r13, 1 pt in; macOS 26 on). The pointer over it highlights the row (its
/// pointer mark: none); a click on the line, VoiceOver's press, or ⌘C in the field with nothing selected
/// (`NavigableField.Config.onCopyWhenNothingSelected`) copies it and the bar closes (`copyAnswerAboveBar`). VoiceOver
/// says it, and "Command C copies it", 0.7 s after it settles (again when the answer or its question changes).
///
/// Placed by the modal layer (`ModalLayer.placeAnswerAboveBar`), as the tour's line is. It shows and goes at once (no
/// transition); a new opening makes it afresh.
@MainActor
final class LazySearchAnswerAboveBar: NSView {
  let model: LazySearchModel
  let sessionID: UUID?
  private let app: AppState
  private let system: CommandSystem
  private let clip = SettingsPage.Flipped()
  private let glass: PanelGlass
  private let outline = StillShapeLayer()
  private let panelShadow = CardShadow(style: .glassPanel)
  private var row: LazySearch.AnswerRow!
  private var tracking: NSTrackingArea?
  private var hovering = false
  private var observation: StateObservation?
  /// Something it shows changed (the answer, its credit, the tour's line): the layer places it again.
  var changed: (() -> Void)?
  /// The room over the bar in its window, to its top (`lazySearchRoomAboveBar`): an open credit scrolls within it.
  var roomAboveBar: CGFloat = .infinity
  /// In a New Page's own search: no glass, outline or panel shadow of its own; the host's backing (or the frost) is
  /// under it.
  var plain = false { didSet { if plain != oldValue { needsLayout = true } } }

  /// What it shows, as its observation last read it (`layout()` reads only this).
  private struct Shown: Equatable {
    var option: LazySearchOption?
    var creditOpen = false
    var accent: NSColor = .accentMain
    var isMagic = false
    var isPrivate = false
    var revision = 0

    static func == (a: Shown, b: Shown) -> Bool {
      a.option == b.option && a.creditOpen == b.creditOpen && a.accent == b.accent && a.isMagic == b.isMagic && a.isPrivate == b.isPrivate
    }
  }
  private var shown = Shown()
  /// The row's height as last prepared (`prepare(width:)`).
  private var rowHeight: CGFloat = 0
  private var announcement: Task<Void, Never>?
  private var announced: String?

  /// The answer's line (45 pt and 2 above and below) and the 8 pt gap to the bar, and 8 pt from the window's edge.
  private static let lineRoom: CGFloat = 49 + 8 + 8

  init(app: AppState, system: CommandSystem, model: LazySearchModel, sessionID: UUID?) {
    self.app = app
    self.system = system
    self.model = model
    self.sessionID = sessionID
    glass = PanelGlass(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    // The glass panel's shadow, outside the glass only, under everything.
    addSubview(panelShadow)
    clip.wantsLayer = true
    clip.layer?.masksToBounds = true
    clip.layer?.cornerCurve = .continuous
    clip.layer?.cornerRadius = 13
    addSubview(clip)
    // The bar's own glass, no solid fill under it in light, as the bar.
    glass.cornerRadius = 14
    glass.rimInset = 1
    clip.addSubview(glass)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.actions = ["path": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(outline)
    row = LazySearch.AnswerRow(owner: nil, app: app, aboveBar: .init(
      choose: { [weak self] in _ = self?.model.copyAnswerAboveBar() },
      toggleCredit: { [weak self] in
        guard let self, let option = self.shown.option else { return }
        self.model.toggleCredit(option)
      },
      openLink: { [weak self] url in self?.openCreditLink(url) }))
    clip.addSubview(row)
    // VoiceOver: the row is the button; the glass round it is no element.
    setAccessibilityElement(false)
    ViewAnchors.tag(self, "lazySearch.answerAboveBar")
    shown = read()
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      var next = self.read()
      next.revision = self.shown.revision &+ 1
      // The answer gone: what was shown is forgotten, so nothing waits to be said, the same answer coming back is said
      // again, and the next one shows unhighlighted.
      if next.option == nil { self.forgetShown() }
      self.shown = next
      self.needsLayout = true
      self.changed?()
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Stops following the model (the bar closed, or another opening took its place).
  func stop() {
    observation?.cancel()
    observation = nil
    announcement?.cancel()
    announcement = nil
  }

  /// What a shown answer leaves behind: its announcement waiting, what was said, the pointer's highlight.
  private func forgetShown() {
    announcement?.cancel()
    announcement = nil
    announced = nil
    hovering = false
  }

  /// Out of its window (the bar closed with another window's opening): nothing it waited to say is said.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { forgetShown() }
  }

  /// Whether there's an answer to show (the layer hides it otherwise).
  var hasAnswer: Bool { shown.option != nil }

  private func read() -> Shown {
    var s = Shown()
    s.option = model.answerAboveBar
    s.creditOpen = s.option.map { model.openCredit == $0.id } ?? false
    s.accent = app.palette.accent
    s.isMagic = app.palette.setting == .magic
    s.isPrivate = model.isPrivate
    return s
  }

  /// Its height at `width` (the bar's): the row, its credit open or not, 2 pt above and below. Before `layout()`.
  func prepare(width: CGFloat) -> CGFloat {
    guard let option = shown.option else { return 0 }
    let room: CGFloat? = roomAboveBar.isFinite ? max(24, roomAboveBar - Self.lineRoom) : nil
    rowHeight = row.prepareCredit(option, open: shown.creditOpen, accent: shown.accent, width: max(0, width - 4), creditRoom: room)
    return rowHeight + 4
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let size = bounds.size
    // `panelOverlay`: clipped 1 pt in (r13), the 1 pt outline on its edge 0.5 pt in; the glass r14 with its rim 1 pt in.
    clip.frame = bounds.insetBy(dx: 1, dy: 1)
    glass.frame = CGRect(x: -1, y: -1, width: size.width, height: size.height)
    glass.isHidden = plain
    outline.isHidden = plain
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 13.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    // `GlassPanelShadow(shape: r13).padding(1)`.
    panelShadow.isHidden = plain || size.width <= 0 || size.height <= 0
    if !panelShadow.isHidden {
      panelShadow.frame = bounds.insetBy(dx: 1, dy: 1)
      panelShadow.show([CardShadow.Card(rect: panelShadow.bounds, cornerRadius: 13, coverRadius: 13)], animation: nil)
    }
    guard let option = shown.option else { return }
    // The row 2 pt down and 4 pt short of the end (in the clip's coordinates, 1 pt in).
    row.frame = CGRect(x: -1, y: -1 + 2, width: max(0, size.width - 4), height: rowHeight)
    var context = LazySearch.RowContext()
    context.revision = shown.revision
    context.isPrivate = shown.isPrivate
    context.accent = shown.accent
    context.isMagic = shown.isMagic
    row.show(option, index: 0, highlighted: hovering, actionText: "Copy", context: context, cache: system.imageCache,
             appearance: appearance, scale: scale)
    announce(option)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  // MARK: VoiceOver

  /// Out of the list, the arrows never reach it: VoiceOver says it once it settles (0.7 s), and how to copy it; again when
  /// the answer or its question changes (`.task(id: announcement)`).
  private func announce(_ option: LazySearchOption) {
    let said = option.spoken ?? "\(option.title), \(option.subtitle ?? "")"
    let text = "\(said.hasSuffix(".") ? String(said.dropLast()) : said). Command C copies it."
    guard text != announced else { return }
    announced = text
    announcement?.cancel()
    announcement = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 700_000_000)
      // Said only while it's still shown in its window (a card gone with its window never speaks); whichever window is
      // in front (a key-window check lost an answer whose window lost focus).
      guard !Task.isCancelled, NSWorkspace.shared.isVoiceOverEnabled, let self, !self.isHiddenOrHasHiddenAncestor,
            let window = self.window else { return }
      NSAccessibility.post(element: window, notification: .announcementRequested,
                           userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
  }

  // MARK: The pointer

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — highlights the answer as a row is (its click is the row's, `AnswerRow.mouseUp`)
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — highlights the answer as a row is
  override func mouseEntered(with event: NSEvent) { setHovering(true) }
  // Pointer action: none — highlights the answer as a row is
  override func mouseExited(with event: NSEvent) { setHovering(false) }

  /// The glass round the row takes the clicks that miss its line: nothing under it (the backdrop's click-out) gets them.
  // Pointer action: none — a click on the glass round the answer does nothing
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a click on the glass round the answer does nothing
  override func mouseUp(with event: NSEvent) {}

  private func setHovering(_ on: Bool) {
    guard on != hovering else { return }
    hovering = on
    needsLayout = true
  }

  /// A link in the credit (a rates credit's license) opens as a Dew page, as Dew Agent's links do, and the bar closes
  /// (`CommandModalContent`'s `.dewAgentLinks`; not the default browser).
  private func openCreditLink(_ url: URL) {
    guard let web = DewAgentLinkPolicy.webURL(url) else { return }
    model.env.modals.dismiss()
    _ = app.actions.createTab(in: app.currentWorkspace, url: web, switchToTab: true, displayInSideView: false)
  }
}
