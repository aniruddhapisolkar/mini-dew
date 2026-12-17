import AppKit
import DewCore

// `dew://recovery-code`: `RecoveryCodePageModel` drawn on New Page's frosted backdrop (`PageCard.showDewPage`). Hidden
// from agents (`HiddenFromAgentsProbe`), no window screenshot and no field value in `dew ui state` while it shows
// (`DewCommands.showsRecoveryCode`), macOS asked to leave the window out of other apps' captures while the code is on
// screen. Its parts, per the design rules: `PromptCard.ActionButton` (paired ones one width, design rule K3), carved
// wells (`AgentInsetCardWell`) for the code and the fields, failures in `NSColor.alert` (design rule K27), Reset
// account asking in its dialog (`AlertCatalog.resetAccount`).

/// The page: in a scroll view, a column up to 520 pt wide, 32 pt in at the sides, 56 pt down, centered.
@MainActor
final class RecoveryCodePage: NSView, NSTextFieldDelegate {
  private let app: AppState
  private let model: RecoveryCodePageModel
  private let scroll = NSScrollView()
  private let document = UnpackedFlipped()
  private let probe = HiddenFromAgentsProbe()
  private let cutMask = StillShapeLayer()
  private var observation: StateObservation?
  /// The fields keep their text and focus across rebuilds; the model holds what they say.
  private let checkField = NSTextField()
  /// The code typed on a Mac without the key: a credential, so a secure field.
  private let entryField = NSSecureTextField()
  /// The rows of the current section, top to bottom, each with the room above it.
  private var rows: [(view: NSView, gap: CGFloat, height: (CGFloat) -> CGFloat, width: CGFloat?)] = []
  /// The window whose sharing was turned off while the code shows, and what it was.
  private weak var sharingWindow: NSWindow?
  private var previousSharing: NSWindow.SharingType?
  private(set) var topInset: CGFloat = 0

  static let column: CGFloat = 520
  /// A paired button's width (design rule K3: at least 128, one width with its partner).
  static let pairedWidth: CGFloat = 128

  init(app: AppState) {
    self.app = app
    model = RecoveryCodePageModel(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = false
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    scroll.documentView = document
    addSubview(scroll)
    addSubview(probe)
    for (field, placeholder) in [(checkField, RecoveryCodePageModel.groupPlaceholder), (entryField, RecoveryCodePageModel.entryPlaceholder)] {
      field.placeholderString = placeholder
      field.isBordered = false
      field.drawsBackground = false
      field.focusRingType = .none
      DewType.track(field, 15, design: .monospaced)
      field.delegate = self
    }
    ViewAnchors.tag(scroll, "recovery.page")
    observation = StateObservation(value: { [weak self] in self?.reads() ?? Reads() }, changed: { [weak self] _ in self?.rebuild() })
    rebuild()
    // A Text size change: the rows made again at the new size (a button row keeps the size it was made at).
    DewType.observe(self) { [weak self] in self?.rebuild() }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func removeFromSuperview() {
    observation?.cancel()
    setSharing(hidden: false)
    super.removeFromSuperview()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    updateSharing()
  }

  /// What the page draws from: the model and the account's key state.
  private struct Reads: Equatable {
    var section: RecoveryCodePageModel.Section = .off(syncOn: false)
    var code: String?
    var hadCode = false
    var checkFailed = false
    var canCheck = false
    var canUse = false
    var entryError: String?
    var accent: NSColor = .accentMain
    /// The join section (2b): its line, the digits (or their place), waiting, and Ask / Ask again.
    var joinLine = ""
    var joinDigits: String?
    var showsJoinDigits = false
    var joinWaiting = false
    var askTitle: String?
  }

  private func reads() -> Reads {
    Reads(section: model.section, code: model.code?.display, hadCode: model.hadCode, checkFailed: model.checkFailed,
          canCheck: model.canCheck, canUse: model.canUse, entryError: model.entryError,
          accent: app.palette.accent, joinLine: model.joinLine, joinDigits: model.joinDigits, showsJoinDigits: model.showsJoinDigits,
          joinWaiting: model.joinWaiting, askTitle: KeyAskText.canAskAgain(model.ask) ? KeyAskText.askTitle(model.ask) : nil)
  }

  // MARK: Band and Peek (`DewPageView`)

  func setTopInset(_ inset: CGFloat, animation: Animation?) {
    guard inset != topInset else { return }
    topInset = inset
    let frame = CGRect(x: 0, y: inset, width: bounds.width, height: max(0, bounds.height - inset))
    if animation == nil || scroll.frame == .zero { scroll.frame = frame } else { LayerMotion.set(scroll, frame: frame, animation: animation) }
    needsLayout = true
  }

  func cut(inset: CGFloat, radius: CGFloat, animation: Animation?) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    cutMask.frame = bounds
    cutMask.fillColor = NSColor.black.cgColor
    if layer?.mask !== cutMask { layer?.mask = cutMask }
    CATransaction.commit()
    let rect = bounds.insetBy(dx: inset, dy: inset)
    LayerMotion.set(cutMask, path: Shapes.roundedRect(rect, radius: min(radius, rect.width / 2, rect.height / 2)),
                        animation: animation)
  }

  // MARK: Rows

  private func text(_ string: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor,
                    mono: Bool = false) -> NSTextField {
    let label = UnpackedText.wrapping(string, size: size, weight: weight, color: color)
    if mono { DewType.track(label, size, weight: weight, design: .monospaced) }
    return label
  }

  private func add(_ view: NSView, gap: CGFloat, width: CGFloat? = nil, height: ((CGFloat) -> CGFloat)? = nil) {
    rows.append((view, gap, height ?? { w in Self.height(of: view, width: w) }, width))
  }

  private static func height(of view: NSView, width: CGFloat) -> CGFloat {
    if let label = view as? NSTextField, let cell = label.cell {
      return ceil(cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height)
    }
    // A row made at its size (a button row): that size. A row outside its container's bounds would draw but take no
    // click (AppKit's hit test stops at the container).
    return view.frame.height > 0 ? view.frame.height : view.fittingSize.height
  }

  private func button(_ title: String, role: ActionButtonRole, id: String, enabled: Bool = true,
                      action: @escaping () -> Void) -> PromptCard.ActionButton {
    let b = PromptCard.ActionButton(app: app, raised: true, spec: .init(title: title, role: role, testID: id, shortcutEnabled: false, action: action))
    b.isEnabled = enabled
    b.partsOpacity = enabled ? 1 : 0.5
    ViewAnchors.tag(b, id)
    return b
  }

  /// Buttons side by side, 8 apart; `paired` ones one width (design rule K3).
  private func buttonRow(_ buttons: [PromptCard.ActionButton], paired: Bool) -> NSView {
    let row = UnpackedFlipped()
    var x: CGFloat = 0
    for b in buttons {
      let w = paired ? Self.pairedWidth : b.idealWidth
      b.frame = CGRect(x: x, y: 0, width: w, height: PromptCard.ActionButton.height)
      row.addSubview(b)
      x += w + 8
    }
    row.frame.size = CGSize(width: max(0, x - 8), height: PromptCard.ActionButton.height)
    return row
  }

  /// A carved well with `content` in it (design rule K23, the code's and the fields'), `height` tall.
  private func well(_ content: NSView, height: CGFloat, inset: CGFloat = 12) -> NSView {
    let box = WellBox(app: app, content: content, inset: inset)
    box.frame.size.height = height
    return box
  }

  private func step(_ number: String, _ title: String, done: Bool = false) -> NSTextField {
    text("\(number)  \(title)", size: 15, weight: .semibold, color: done ? .secondaryLabelColor : .labelColor)
  }

  private func failure(_ string: String, id: String? = nil) -> NSTextField {
    let label = text(string, color: .alert)
    if let id { ViewAnchors.tag(label, id) }
    return label
  }

  private func rebuild() {
    let r = reads()
    // The field being typed in keeps the keyboard and its caret across the rebuild.
    let typing = [checkField, entryField].first { $0.currentEditor() != nil && window?.firstResponder === $0.currentEditor() }
    for row in rows { row.view.removeFromSuperview() }
    rows = []
    lineLayouts = [:]
    joinRows = nil
    // While this Mac waits for the key, the page leads with letting it in (the lock and its title); the recovery code's
    // header and words are for a Mac that has the key.
    let waits = r.section == .entry
    let icon = SymbolGlyph(name: waits ? "lock.fill" : "key.fill", pointSize: 30, color: r.accent)
    add(icon, gap: 0, width: 36, height: { _ in 36 })
    let heading = text(waits ? KeyAskText.title : RecoveryCodePageModel.title, size: 20, weight: .semibold)
    add(heading, gap: 12)
    // Not over "isn't encrypted yet" or "Sync is off".
    if waits {} else if case .off = r.section {} else { add(text(RecoveryCodePageModel.intro, color: .secondaryLabelColor), gap: 12) }
    // The model's text in the fields: a new code clears the check, a used code the entry.
    // Read at each rebuild (a new code, a section), not observed: typing doesn't rebuild the page.
    if checkField.stringValue != model.check { checkField.stringValue = model.check }
    if entryField.stringValue != model.entry { entryField.stringValue = model.entry }
    switch r.section {
    case .off(let syncOn):
      let line = text(syncOn ? RecoveryCodePageModel.notSealed : RecoveryCodePageModel.syncOff, color: .secondaryLabelColor)
      ViewAnchors.tag(line, "recovery.off")
      add(line, gap: 24)
    case .notReady:
      let line = text(RecoveryCodePageModel.notReady, color: .secondaryLabelColor)
      ViewAnchors.tag(line, "recovery.notReady")
      add(line, gap: 24)
    case .make: addMake(r)
    case .saving:
      let head = UnpackedFlipped()
      let label = step("③", RecoveryCodePageModel.savingStep)
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.startAnimation(nil)
      head.addSubview(label)
      head.addSubview(spinner)
      let size = label.cell?.cellSize ?? .zero
      label.frame = CGRect(x: 0, y: 0, width: ceil(size.width), height: ceil(size.height))
      spinner.frame = CGRect(x: ceil(size.width) + 8, y: (ceil(size.height) - 16) / 2, width: 16, height: 16)
      add(head, gap: 24, height: { _ in ceil(size.height) })
      let line = text(RecoveryCodePageModel.savingLine, color: .secondaryLabelColor)
      ViewAnchors.tag(line, "recovery.saving")
      add(line, gap: 12)
    case .done(let made):
      add(step("③", RecoveryCodePageModel.doneStep), gap: 24)
      // `Label(…, systemImage: "checkmark.circle.fill")`: the glyph, then the words.
      let line = UnpackedFlipped()
      let mark = SymbolGlyph(name: "checkmark.circle.fill", pointSize: 13, color: .secondaryLabelColor)
      let words = text(RecoveryCodePageModel.saved(made), color: .secondaryLabelColor)
      line.addSubview(mark)
      line.addSubview(words)
      ViewAnchors.tag(line, "recovery.done")
      add(line, gap: 12, height: { w in Self.height(of: words, width: w - 22) })
      lineLayouts[ObjectIdentifier(line)] = { width in
        let h = Self.height(of: words, width: width - 22)
        mark.frame = CGRect(x: 0, y: 1, width: 16, height: 16)
        words.frame = CGRect(x: 22, y: 0, width: width - 22, height: h)
      }
      let again = button(RecoveryCodePageModel.makeNew, role: .cancelAction, id: "recovery.makeNew") { [weak self] in self?.model.makeCode() }
      add(buttonRow([again], paired: false), gap: 12)
    case .entry: addEntry(r, heading: heading)
    }
    for row in rows { document.addSubview(row.view) }
    if let typing, typing.superview != nil, window?.makeFirstResponder(typing) == true {
      typing.currentEditor()?.selectedRange = NSRange(location: typing.stringValue.utf16.count, length: 0)
    }
    updateSharing()
    needsLayout = true
  }

  private func addMake(_ r: Reads) {
    add(step("①", RecoveryCodePageModel.makeStep, done: r.code != nil), gap: 24)
    if let code = r.code {
      let shown = text(code, size: 20, weight: .medium, mono: true)
      shown.alignment = .center
      shown.isSelectable = true
      shown.setAccessibilityLabel("Recovery code: \(code.split(separator: "-").joined(separator: ", "))")
      let box = well(shown, height: 48)
      ViewAnchors.tag(box, "recovery.code")
      add(box, gap: 12, height: { _ in 48 })
      let print = button(RecoveryCodePageModel.printTitle, role: .cancelAction, id: "recovery.print") { [weak self] in self?.model.print() }
      let copy = button(RecoveryCodePageModel.copyTitle, role: .cancelAction, id: "recovery.copy") { [weak self] in self?.model.copy() }
      add(buttonRow([print, copy], paired: true), gap: 12)
      add(text(RecoveryCodePageModel.keepIt, color: .secondaryLabelColor), gap: 12)
      // ② Check you kept it.
      add(step("②", RecoveryCodePageModel.checkStep), gap: 24)
      let line = UnpackedFlipped()
      let label = text(RecoveryCodePageModel.typeGroup)
      let labelSize = label.cell?.cellSize ?? .zero
      label.frame = CGRect(x: 0, y: (40 - ceil(labelSize.height)) / 2, width: ceil(labelSize.width) + 2, height: ceil(labelSize.height))
      let field = well(checkField, height: 40)
      field.frame = CGRect(x: label.frame.maxX + 10, y: 0, width: 96, height: 40)
      ViewAnchors.tag(field, "recovery.check")
      let done = button(RecoveryCodePageModel.doneTitle, role: .mainAction, id: "recovery.checkDone", enabled: r.canCheck) { [weak self] in
        guard let self else { return }
        Task { await self.model.keep() }
      }
      done.frame = CGRect(x: field.frame.maxX + 10, y: 0, width: done.idealWidth, height: PromptCard.ActionButton.height)
      for v in [label, field, done] as [NSView] { line.addSubview(v) }
      add(line, gap: 12, height: { _ in 40 })
      if r.checkFailed { add(failure(RecoveryCodePageModel.notThatGroup), gap: 12) }
    } else {
      if r.hadCode { add(text(RecoveryCodePageModel.replaces, color: .secondaryLabelColor), gap: 12) }
      let make = button(RecoveryCodePageModel.make, role: .mainAction, id: "recovery.make") { [weak self] in self?.model.makeCode() }
      add(buttonRow([make], paired: false), gap: 12)
    }
  }

  /// Another Mac's Allow: the join section, under the page's heading (`title`), which says what it's for.
  private func addJoin(_ r: Reads, title: NSView) {
    let line = text(r.joinLine, color: .secondaryLabelColor)
    ViewAnchors.tag(line, "recovery.joinLine")
    add(line, gap: 12)
    if r.showsJoinDigits {
      let digits = text(r.joinDigits ?? KeyAskText.noDigits, size: 20, weight: .medium,
                        color: r.joinDigits == nil ? .secondaryLabelColor : .labelColor, mono: true)
      digits.alignment = .center
      digits.setAccessibilityLabel(r.joinDigits.map { "Numbers: \($0)" } ?? "No numbers yet")
      let box = well(digits, height: 48)
      ViewAnchors.tag(box, "recovery.joinDigits")
      add(box, gap: 12, width: 200, height: { _ in 48 })
    }
    if r.joinWaiting {
      let row = UnpackedFlipped()
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.startAnimation(nil)
      let words = text(KeyAskText.waitingForMac, color: .secondaryLabelColor)
      row.addSubview(spinner)
      row.addSubview(words)
      add(row, gap: 12, height: { _ in 18 })
      lineLayouts[ObjectIdentifier(row)] = { width in
        spinner.frame = CGRect(x: 0, y: 1, width: 16, height: 16)
        words.frame = CGRect(x: 24, y: 0, width: width - 24, height: 18)
      }
    }
    if let askTitle = r.askTitle {
      let again = button(askTitle, role: .mainAction, id: "recovery.askAgain") { [weak self] in self?.model.askAgain() }
      add(buttonRow([again], paired: false), gap: 12)
    }
    // The join section's whole frame (`.e2eFrame("recovery.join")`): from its title to its last row.
    joinRows = (title, rows.last?.view)
  }

  /// The join section's first and last rows, for its e2e frame (`recovery.join`).
  private var joinRows: (first: NSView, last: NSView?)?
  private let joinFrame = FrameMark()

  private func addEntry(_ r: Reads, heading: NSView) {
    addJoin(r, title: heading)
    add(text(RecoveryCodePageModel.entryTitle, size: 15, weight: .semibold), gap: 32)
    add(text(RecoveryCodePageModel.entryLine, color: .secondaryLabelColor), gap: 12)
    let line = UnpackedFlipped()
    let use = button(RecoveryCodePageModel.useCode, role: .mainAction, id: "recovery.use", enabled: r.canUse) { [weak self] in
      guard let self else { return }
      Task { await self.model.use() }
    }
    let field = well(entryField, height: 40)
    ViewAnchors.tag(field, "recovery.entry")
    line.addSubview(field)
    line.addSubview(use)
    add(line, gap: 12, height: { _ in 40 })
    // The field takes the row but the button (laid out with the column's width).
    lineLayouts[ObjectIdentifier(line)] = { width in
      let w = use.idealWidth
      field.frame = CGRect(x: 0, y: 0, width: max(0, width - w - 10), height: 40)
      use.frame = CGRect(x: width - w, y: 0, width: w, height: PromptCard.ActionButton.height)
    }
    if let error = r.entryError { add(failure(error, id: "recovery.entryError"), gap: 12) }
    add(text(RecoveryCodePageModel.lostIt, weight: .semibold), gap: 24)
    add(text(RecoveryCodePageModel.resetLine, color: .secondaryLabelColor), gap: 12)
    let reset = button(RecoveryCodePageModel.resetTitle, role: .cancelAction, id: "recovery.reset", enabled: true) { [weak self] in
      self?.model.askReset()
    }
    add(buttonRow([reset], paired: false), gap: 12)
  }

  /// Rows that lay out their parts for the column's width.
  private var lineLayouts: [ObjectIdentifier: (CGFloat) -> Void] = [:]

  override func layout() {
    super.layout()
    if scroll.frame.size != CGSize(width: bounds.width, height: max(0, bounds.height - topInset)) {
      scroll.frame = CGRect(x: 0, y: topInset, width: bounds.width, height: max(0, bounds.height - topInset))
    }
    probe.frame = bounds
    let width = min(Self.column, max(0, scroll.contentSize.width - 64))
    let x = max(32, (scroll.contentSize.width - width) / 2)
    var y: CGFloat = 32
    for row in rows {
      y += row.gap
      let h = row.height(width)
      // Text, wells and rows laid out for the column take its width; a row made at its size (a button row) keeps it. A row
      // with none (zero wide) would draw its parts but take no click.
      let made = row.view.frame.width
      let w = row.width ?? (row.view is NSTextField || row.view is WellBox || lineLayouts[ObjectIdentifier(row.view)] != nil || made <= 0
        ? width : made)
      row.view.frame = CGRect(x: x, y: y, width: w, height: h)
      lineLayouts[ObjectIdentifier(row.view)]?(width)
      y += h
    }
    document.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: max(scroll.contentSize.height, y + 32))
    // The join section's frame for the E2E (an empty view over it: nothing drawn, no clicks).
    if let join = joinRows, let last = join.last {
      if joinFrame.superview !== document {
        document.addSubview(joinFrame, positioned: .below, relativeTo: nil)
        ViewAnchors.tag(joinFrame, "recovery.join")
      }
      joinFrame.frame = join.first.frame.union(last.frame)
    } else {
      joinFrame.removeFromSuperview()
    }
  }

  // MARK: Fields

  func controlTextDidChange(_ note: Notification) {
    guard let field = note.object as? NSTextField else { return }
    if field === checkField { model.check = field.stringValue }
    if field === entryField { model.entry = field.stringValue }
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
    if control === checkField { Task { await model.keep() } }
    if control === entryField { Task { await model.use() } }
    return true
  }

  // MARK: Other apps' captures

  /// While the code is on screen (an automated run keeps its captures).
  private func updateSharing() {
    // And while the code is typed on a Mac without the key.
    setSharing(hidden: (model.code != nil || model.section == .entry) && !AppDelegate.isAutomatedRun)
  }

  private func setSharing(hidden: Bool) {
    if hidden, let window {
      if previousSharing == nil {
        previousSharing = window.sharingType
        sharingWindow = window
      }
      window.sharingType = .none
    } else if let previous = previousSharing {
      sharingWindow?.sharingType = previous
      previousSharing = nil
      sharingWindow = nil
    }
  }
}

extension RecoveryCodePage: DewPageView {}

/// A carved well (`AgentInsetCardWell`) with a view in it, `inset` in from its sides and centered down it.
@MainActor
final class WellBox: NSView {
  private let well: AgentInsetCardWell
  private let content: NSView
  private let inset: CGFloat

  init(app: AppState, content: NSView, inset: CGFloat) {
    well = AgentInsetCardWell(app: app)
    self.content = content
    self.inset = inset
    super.init(frame: .zero)
    addSubview(well)
    addSubview(content)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    well.frame = bounds
    let h = ceil(content.fittingSize.height)
    content.frame = CGRect(x: inset, y: (bounds.height - h) / 2, width: max(0, bounds.width - inset * 2), height: h)
  }
}

/// An SF Symbol drawn as today's `Image(systemName:)` draws it (`SymbolImages.image`), centered in its frame.
@MainActor
final class SymbolGlyph: NSView {
  private let name: String
  private let pointSize: CGFloat
  private let color: NSColor
  private let glyph = StillLayer()

  init(name: String, pointSize: CGFloat, color: NSColor) {
    self.name = name
    self.pointSize = pointSize
    self.color = color
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(glyph)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    guard let image = SymbolImages.image(name, pointSize: pointSize, color: color, appearance: effectiveAppearance,
                                        scale: window?.backingScaleFactor ?? 2) else { return }
    image.apply(to: glyph)
    glyph.bounds = CGRect(origin: .zero, size: image.size)
    glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
  }
}

/// A frame for the E2E only: nothing drawn, no clicks.
final class FrameMark: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
