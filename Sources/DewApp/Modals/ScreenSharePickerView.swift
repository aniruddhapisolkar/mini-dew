import AppKit
import DewCore

/// `ScreenSharePickerView` in AppKit: the screen share picker's content inside the prompt card (`PromptCard`, wide;
/// skinny with only the page for "Share this page?"). The list (a page row's look: 36 pt, radius 10, the icon 15 in a 25 pt
/// slot, title 13, the choice the raised key in the accent at 25 %, a hovered row two thirds of that, flat), the chosen
/// page's picture or what happens next for a window or a screen, and the sound box. ↑ / ↓ move the choice.
@MainActor
final class ScreenSharePickerView: NSView {
  let picker: ScreenSharePicker
  private let app: AppState
  private(set) var choice: ScreenSharePicker.Choice?
  private var sound: [ScreenShareKind: Bool] = [:]
  private let width: CGFloat
  private let list = NSScrollView()
  private let rowsView = Flipped()
  private var rows: [Row] = []
  /// The page row under the pointer, by its place in `rows`, read again as the pages scroll under a still pointer
  /// (momentum too) and on a row's enter or exit (`ScrollHover`), while the window is key (as the rows' tracking). A
  /// window and Entire screen sit outside the scroll: they keep their own hover.
  private lazy var pageHover: ScrollHover<Int> = ScrollHover(list, row: { [weak self] sample in
    guard let self, self.window?.isKeyWindow == true,
          let row = sample.row(in: self.rows.filter { $0.superview === self.rowsView }) else { return nil }
    return self.rows.firstIndex { $0 === row }
  }, changed: { [weak self] old, new in
    guard let self else { return }
    for index in [old, new].compactMap({ $0 }) where self.rows.indices.contains(index) {
      self.rows[index].setHovered(index == new)
    }
  })
  private let section: NSTextField?
  private let divider = CALayer()
  private let listWell = CALayer()
  private let previewWell = CALayer()
  private let pictureView = NSImageView()
  private let pictureFavicon: Favicon
  private let host = WrapLabel(wrappingLabelWithString: "")
  private let nextIcon = NSImageView()
  private let nextText = WrapLabel(wrappingLabelWithString: "")
  /// The sound row (`ScreenSharePickerView.soundBox`): a speaker that says the state, the words, the kit's switch
  /// (design rule K21).
  private let soundSwitch = SettingsSwitch()
  private let soundIcon = NSImageView()
  private let soundLabel = NSTextField(labelWithString: "")
  private var monitor: Any?
  private var pictureTask: Task<Void, Never>?

  private static let bodyHeight: CGFloat = 260
  private static let thisPagePictureHeight: CGFloat = 150
  private static let listWidth: CGFloat = 250
  /// The list's width as laid out: `listWidth` beside the picture, the whole width alone.
  private var listWidth: CGFloat = ScreenSharePickerView.listWidth
  /// The picture column is hidden: the list alone (the card narrower than the wide card's room).
  private var previewHidden = false
  private static let gap: CGFloat = 12

  /// `width`: the card's less its padding.
  init(app: AppState, picker: ScreenSharePicker, width: CGFloat) {
    self.app = app
    self.picker = picker
    self.width = width
    choice = picker.initialChoice
    section = picker.pages.isEmpty || picker.isThisPageOnly ? nil : ScreenSharePickerView.label(ScreenSharePicker.pagesSection, size: 12,
                                                                                                weight: .semibold, color: .secondaryLabelColor)
    pictureFavicon = Favicon(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    for well in [listWell, previewWell] {
      well.cornerRadius = 12
      well.cornerCurve = .continuous
      layer?.addSublayer(well)
    }
    if !picker.isThisPageOnly {
      rowsView.wantsLayer = true
      list.documentView = rowsView
      list.drawsBackground = false
      list.hasVerticalScroller = true
      list.autohidesScrollers = true
      list.scrollerStyle = .overlay
      addSubview(list)
      if let section { rowsView.addSubview(section) }
      for page in picker.pages {
        let favicon = Favicon(app: app)
        favicon.show(app.library.tab(withID: page.id), feed: nil)
        rows.append(Row(app: app, choice: .page(page.id), title: page.title, icon: favicon, picker: self))
      }
      if picker.offersWindow {
        rows.append(Row(app: app, choice: .window, title: ScreenSharePicker.windowLabel,
                        icon: Self.symbolView(ScreenSharePicker.windowIcon, size: 13), picker: self))
      }
      if picker.offersScreen {
        rows.append(Row(app: app, choice: .screen, title: ScreenSharePicker.screenLabel,
                        icon: Self.symbolView(ScreenSharePicker.screenIcon, size: 13), picker: self))
      }
      // The pages scroll; A window and Entire screen stay under them, always in sight.
      for row in rows { if case .page = row.choice { rowsView.addSubview(row) } else { addSubview(row) } }
      // A scroll reads the page row under the pointer (`pageHover`).
      _ = pageHover
      layer?.addSublayer(divider)
    }
    pictureView.imageScaling = .scaleProportionallyDown
    pictureView.wantsLayer = true
    pictureView.layer?.cornerRadius = 8
    pictureView.layer?.cornerCurve = .continuous
    pictureView.layer?.masksToBounds = true
    addSubview(pictureView)
    addSubview(pictureFavicon)
    DewType.track(host, 12)
    host.textColor = .secondaryLabelColor
    host.isSelectable = false
    host.maximumNumberOfLines = 1
    addSubview(host)
    DewType.track(nextText, 13)
    nextText.textColor = .secondaryLabelColor
    nextText.alignment = .center
    nextText.isSelectable = false
    addSubview(nextIcon)
    addSubview(nextText)
    soundSwitch.controlSize = .small
    SettingsSwitch.tint(app.palette.accent, soundSwitch)
    soundSwitch.target = self
    soundSwitch.action = #selector(soundChanged)
    soundSwitch.setAccessibilityIdentifier("modal.screenShare.sound")
    ViewAnchors.tag(soundSwitch, "modal.screenShare.sound")
    addSubview(soundSwitch)
    soundIcon.imageScaling = .scaleNone
    soundIcon.setAccessibilityElement(false)
    addSubview(soundIcon)
    DewType.track(soundLabel, 13)
    addSubview(soundLabel)
    setAccessibilityIdentifier("modal.screenShare")
    showChoice()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The sound to share with the choice (the box, where it shows).
  var soundOn: Bool {
    guard let choice, picker.offersSound(for: choice) else { return false }
    return sound[choice.kind] ?? picker.soundOnByDefault(for: choice)
  }

  var source: ScreenShareSource? { choice.flatMap { picker.source(for: $0) } }

  override var fittingSize: NSSize {
    let body = picker.isThisPageOnly ? Self.thisPagePictureHeight + 6 + 16 : Self.bodyHeight
    // The sound row keeps its place for every choice when any offers sound (design rule S4).
    let box = picker.reservesSoundRow ? Self.gap + 18 : 0
    return NSSize(width: width, height: body + box)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    guard window != nil, !picker.isThisPageOnly else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      // ↑ / ↓ only on the card that takes the keys (not a split view's other pane's: `PageCardsLayerView.takesKeys`), and
      // never while it's out of sight.
      guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor, PageCardsLayerView.takesKeys(self),
            self.moveChoice(event) else {
        return event
      }
      return nil
    }
  }

  override func removeFromSuperview() {
    if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    pictureTask?.cancel()
    super.removeFromSuperview()
  }

  func choose(_ choice: ScreenSharePicker.Choice) {
    guard choice != self.choice else { return }
    self.choice = choice
    showChoice()
  }

  @objc private func soundChanged() {
    guard let choice else { return }
    sound[choice.kind] = soundSwitch.state == .on
    showSoundRow()
  }

  /// The switch where the choice offers sound, the note where the engine shares the Mac's sound anyway, else nothing (the
  /// row's place stays, `fittingSize`).
  private func showSoundRow() {
    let offers = choice.map { picker.offersSound(for: $0) } ?? false
    let note = choice.flatMap { picker.soundNote(for: $0) }
    soundSwitch.isHidden = !offers
    if let choice, offers {
      soundSwitch.state = soundOn ? .on : .off
      soundSwitch.setAccessibilityLabel(ScreenSharePicker.soundLabel(for: choice.kind))
    }
    soundLabel.stringValue = offers ? choice.map { ScreenSharePicker.soundLabel(for: $0.kind) } ?? "" : note ?? ""
    soundLabel.textColor = offers ? .labelColor : .secondaryLabelColor
    soundLabel.isHidden = !offers && note == nil
    soundIcon.image = Self.symbol(ScreenSharePicker.soundIcon(on: offers ? soundOn : true), size: 13)
    soundIcon.isHidden = soundLabel.isHidden
    needsLayout = true
  }

  /// ↑ / ↓ (plain, not in a text field) move the choice.
  private func moveChoice(_ event: NSEvent) -> Bool {
    guard event.keyCode == 125 || event.keyCode == 126,
          event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
          !(event.window?.firstResponder is NSText) else { return false }
    let all = picker.choices
    guard !all.isEmpty else { return false }
    let down = event.keyCode == 125
    let index = choice.flatMap { all.firstIndex(of: $0) }
    choose(all[index.map { min(max($0 + (down ? 1 : -1), 0), all.count - 1) } ?? (down ? 0 : all.count - 1)])
    return true
  }

  private func showChoice() {
    rows.forEach { $0.needsLayout = true }
    showSoundRow()
    pictureTask?.cancel()
    pictureView.image = nil
    let page: ScreenSharePicker.Page? = switch choice {
    case .page(let id): picker.page(id)
    default: picker.isThisPageOnly ? picker.pages.first : nil
    }
    host.stringValue = page?.host ?? ""
    pictureFavicon.show(page.flatMap { app.library.tab(withID: $0.id) }, feed: nil)
    pictureFavicon.isHidden = page == nil
    if let page {
      let app = self.app
      pictureTask = Task { @MainActor [weak self] in
        guard let image = await ScreenSharePictures.picture(of: page, app: app) else { return }
        guard let self, !Task.isCancelled else { return }
        self.pictureView.image = image
        self.pictureFavicon.isHidden = true
      }
    }
    let kind = choice?.kind
    let next = kind.flatMap { ScreenSharePicker.nextStep(for: $0) }
    nextText.stringValue = next ?? ""
    nextText.isHidden = next == nil
    nextIcon.image = kind == .window ? Self.symbol(ScreenSharePicker.windowIcon, size: 30)
      : kind == .screen ? Self.symbol(ScreenSharePicker.screenIcon, size: 30) : nil
    nextIcon.isHidden = next == nil
    needsLayout = true
    // The card's height follows the box.
    superview?.needsLayout = true
  }

  override func layout() {
    super.layout()
    let wellColor = NSColor.labelColor.opacity(0.035).cgColor(in: effectiveAppearance)
    listWell.backgroundColor = wellColor
    previewWell.backgroundColor = wellColor
    let bodyHeight = picker.isThisPageOnly ? Self.thisPagePictureHeight + 6 + 16 : Self.bodyHeight
    // The card's width less its padding, as laid out: narrower than the wide card's where its room is (a pane that can't
    // grow to it), then the list alone (`ScreenSharePickerView.showsPicture`).
    let width = bounds.width > 0 ? bounds.width : self.width
    let showsPicture = width >= Metrics.modalWidthWide - 40
    let hidesPreview = !picker.isThisPageOnly && !showsPicture
    if hidesPreview != previewHidden {
      previewHidden = hidesPreview
      if hidesPreview {
        for view in [pictureView, host, pictureFavicon, nextIcon, nextText] as [NSView] { view.isHidden = true }
      } else {
        pictureView.isHidden = false
        host.isHidden = false
        showChoice()
      }
    }
    previewWell.isHidden = hidesPreview
    listWidth = showsPicture || picker.isThisPageOnly ? Self.listWidth : width
    let previewRect: CGRect
    if picker.isThisPageOnly {
      listWell.isHidden = true
      previewWell.frame = CGRect(x: 0, y: 0, width: width, height: Self.thisPagePictureHeight)
      previewRect = previewWell.frame
      pictureView.frame = previewRect
      host.frame = CGRect(x: 0, y: previewRect.maxY + 6, width: width, height: 16)
    } else {
      let listRect = CGRect(x: 0, y: 0, width: listWidth, height: bodyHeight)
      listWell.frame = listRect
      previewWell.frame = CGRect(x: listRect.maxX + Self.gap, y: 0, width: width - listRect.maxX - Self.gap, height: bodyHeight)
      let inner = previewWell.frame.insetBy(dx: 10, dy: 10)
      let hostHeight: CGFloat = choice?.kind == .page ? 16 : 0
      previewRect = CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: inner.height - (hostHeight > 0 ? hostHeight + 8 : 0))
      pictureView.frame = previewRect
      host.frame = CGRect(x: inner.minX, y: previewRect.maxY + 8, width: inner.width, height: hostHeight)
      layoutRows()
    }
    pictureFavicon.frame = CGRect(x: previewRect.midX - 15, y: previewRect.midY - 15, width: 30, height: 30)
    nextIcon.frame = CGRect(x: previewRect.midX - 20, y: previewRect.midY - 40, width: 40, height: 40)
    nextText.preferredMaxLayoutWidth = previewRect.width - 20
    let textHeight = ceil(nextText.intrinsicContentSize.height)
    nextText.frame = CGRect(x: previewRect.minX + 10, y: previewRect.midY + 8, width: previewRect.width - 20, height: textHeight)
    // The sound row: the speaker in an 18 pt column 4 in, the words 8 after it, the switch at the row's end.
    let rowY = bodyHeight + Self.gap
    soundSwitch.sizeToFit()
    soundSwitch.frame.origin = CGPoint(x: width - 4 - soundSwitch.frame.width, y: rowY + (18 - soundSwitch.frame.height) / 2)
    soundIcon.frame = CGRect(x: 4, y: rowY, width: 18, height: 18)
    soundLabel.sizeToFit()
    soundLabel.frame = CGRect(x: 4 + 18 + 8, y: rowY + (18 - soundLabel.frame.height) / 2,
                              width: min(soundLabel.frame.width, soundSwitch.frame.minX - 8 - 30), height: soundLabel.frame.height)
  }

  private func layoutRows() {
    let inner = listWidth - 12
    let pageRows = rows.filter { if case .page = $0.choice { true } else { false } }
    let systemRows = rows.filter { if case .page = $0.choice { false } else { true } }
    // From the well's bottom up: the system rows (6 in), then a divider 4 above them, then the pages' scroll.
    // A row: 36 pt, grown with Text size, 2 apart.
    let rowHeight = DewType.height(36), pitch = rowHeight + 2
    var y = Self.bodyHeight - 6 - CGFloat(systemRows.count) * pitch + 2
    for row in systemRows {
      row.frame = CGRect(x: 6, y: y, width: inner, height: rowHeight)
      y += pitch
    }
    let systemTop = Self.bodyHeight - 6 - CGFloat(systemRows.count) * pitch + 2
    divider.isHidden = pageRows.isEmpty || systemRows.isEmpty
    divider.backgroundColor = NSColor.separatorColor.cgColor(in: effectiveAppearance)
    divider.frame = CGRect(x: 14, y: systemTop - 5, width: inner - 16, height: 1)
    let listHeight = pageRows.isEmpty ? 0 : (systemRows.isEmpty ? Self.bodyHeight : systemTop - 9)
    list.frame = CGRect(x: 0, y: 0, width: listWidth, height: listHeight)
    list.isHidden = pageRows.isEmpty
    var py: CGFloat = 6
    if let section {
      section.sizeToFit()
      section.frame = CGRect(x: 6 + 8, y: py, width: inner - 16, height: section.frame.height)
      py += section.frame.height + 2
    }
    for row in pageRows {
      row.frame = CGRect(x: 6, y: py, width: inner, height: rowHeight)
      py += pitch
    }
    rowsView.frame = CGRect(x: 0, y: 0, width: listWidth, height: max(py + 2, listHeight))
  }

  // MARK: Pieces

  private static func label(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    DewType.track(label, size, weight: weight)
    label.textColor = color
    return label
  }

  private static func symbol(_ name: String, size: CGFloat) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: size, weight: .regular).applying(.init(hierarchicalColor: .secondaryLabelColor)))
  }

  private static func symbolView(_ name: String, size: CGFloat) -> NSView {
    let view = NSImageView()
    view.image = symbol(name, size: size)
    view.imageScaling = .scaleNone
    return view
  }

  private final class Flipped: NSView {
    override var isFlipped: Bool { true }
  }

  /// A row's enter or exit at `windowPoint`: a page row's hover is read from there (`pageHover`), an exit lighting no
  /// row; a row outside the scroll takes its own.
  private func pointerCrossed(_ row: Row, at windowPoint: NSPoint, entered: Bool) {
    guard row.superview === rowsView else { return row.setHovered(entered) }
    if entered { pageHover.sync(at: windowPoint) } else { pageHover.left(at: windowPoint) }
  }

  /// One row: the icon in its 25 pt slot, the title; the pill, emboss and key edge as the sidebar's page row draws them.
  private final class Row: NSView {
    let choice: ScreenSharePicker.Choice
    private let app: AppState
    private weak var picker: ScreenSharePickerView?
    private let icon: NSView
    private let title: NSTextField
    private let fill = CALayer()
    private let emboss = Emboss()
    private let keyEdge = KeyEdge()
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(app: AppState, choice: ScreenSharePicker.Choice, title: String, icon: NSView, picker: ScreenSharePickerView) {
      self.app = app
      self.choice = choice
      self.icon = icon
      self.picker = picker
      self.title = NSTextField(labelWithString: title)
      super.init(frame: .zero)
      wantsLayer = true
      fill.cornerRadius = Metrics.tabRowCornerRadius
      fill.cornerCurve = .continuous
      fill.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(emboss.shadow)
      layer?.addSublayer(keyEdge.side)
      layer?.addSublayer(fill)
      layer?.addSublayer(keyEdge.foot)
      layer?.addSublayer(emboss.light)
      DewType.track(self.title, 13)
      self.title.lineBreakMode = .byTruncatingTail
      addSubview(icon)
      addSubview(self.title)
      setAccessibilityRole(.button)
      setAccessibilityLabel(title)
      setAccessibilityIdentifier(Self.identifier(for: choice, picker: picker.picker))
      ViewAnchors.tag(self, Self.identifier(for: choice, picker: picker.picker))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    static func identifier(for choice: ScreenSharePicker.Choice, picker: ScreenSharePicker) -> String {
      switch choice {
      case .page(let id): return "modal.screenShare.page.\(picker.pages.firstIndex { $0.id == id } ?? -1)"
      case .window: return "modal.screenShare.window"
      case .screen: return "modal.screenShare.screen"
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — highlights the row
      let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    /// The pointer is on the row: its fill shows (a page row's set by the picker's `pageHover` alone).
    func setHovered(_ on: Bool) {
      guard on != hovered else { return }
      hovered = on
      needsLayout = true
    }

    // The picker reads a page row's hover from the pointer: an enter or exit can come late or out of order as the pages
    // scroll.
    // Pointer action: none — highlights the row
    override func mouseEntered(with event: NSEvent) { picker?.pointerCrossed(self, at: event.locationInWindow, entered: true) }
    // Pointer action: none — highlights the row
    override func mouseExited(with event: NSEvent) { picker?.pointerCrossed(self, at: event.locationInWindow, entered: false) }
    // A row takes the click that brings the window forward (as the card's buttons do), and keeps its release: a click on a
    // row never reaches the backdrop behind the card.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Pointer action: none — a button (chooses what to share)
    override func mouseDown(with event: NSEvent) { picker?.choose(choice) }
    // Pointer action: none — keeps the release from the backdrop
    override func mouseUp(with event: NSEvent) {}
    override func accessibilityPerformPress() -> Bool { picker?.choose(choice); return true }

    override func layout() {
      super.layout()
      let chosen = picker?.choice == choice
      setAccessibilitySelected(chosen)
      let appearance = effectiveAppearance
      let palette = app.palette
      let tint: NSColor = chosen ? palette.neutralSelection?.page ?? palette.accent.opacity(0.25)
        : hovered ? (palette.neutralSelection != nil ? palette.frameHighlight : palette.accent.opacity(0.25 * 2 / 3)) : .clear
      fill.backgroundColor = tint.cgColor(in: appearance)
      fill.frame = bounds
      let scale = window?.backingScaleFactor ?? 2
      keyEdge.update(rect: bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: ColorMath.isDark(appearance), isOn: chosen, scale: scale)
      emboss.update(rect: bounds, cornerRadius: Metrics.tabRowCornerRadius, dark: ColorMath.isDark(appearance), isOn: chosen, scale: scale)
      icon.frame = CGRect(x: 5, y: (bounds.height - 15) / 2, width: 15, height: 15)
      title.sizeToFit()
      let titleX: CGFloat = 25 + 4
      title.frame = CGRect(x: titleX, y: (bounds.height - title.frame.height) / 2, width: bounds.width - titleX - 8,
                           height: title.frame.height)
    }
  }
}
