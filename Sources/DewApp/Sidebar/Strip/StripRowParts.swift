import AppKit
import DewCore

/// A subpage row's mark in the strip's lists (the drawer, ☰'s list): the column's own dots (`SubpageDots`) in the icon
/// slot before the row, as they stand before the column's pill, the row one column indent in from its parent
/// (2026-12-07). A view of its own beside the row (the list lays it on the row's line, ending where the row starts):
/// the row is its pill, and draws nothing outside it. The row says how it looks (`show`).
///
/// The dots are part of their row's line, as in the column, where the row's view runs under them (2026-12-07): a press
/// on them is the row's (`row`: it's picked up and opened by them), and the pointer on them is on the row (`pointer`).
@MainActor
final class StripSubpageDots: NSView {
  private let dots = StillShapeLayer()
  /// The row the dots stand before: it takes their presses.
  weak var row: NSView?
  /// The pointer came onto the dots or left them: the row reads its hover again.
  var pointer: (() -> Void)?
  private var tracking: NSTrackingArea?
  private struct Look: Equatable {
    var active = false
    var hovered = false
    var accent = NSColor.clear
  }
  private var look = Look()

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(dots)
    isHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }
  /// A mark of its row's: the press on it goes to the row (with no row, to what's under it).
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let row, !isHidden, alphaValue > 0, !row.isHidden, frame.contains(point) else { return nil }
    return row
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the row's hover look, with the pointer on its dots
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the row's hover look, with the pointer on its dots
  override func mouseEntered(with event: NSEvent) { pointer?() }
  // Pointer action: none — the row's hover look, with the pointer off its dots
  override func mouseExited(with event: NSEvent) { pointer?() }

  /// The slot before a row at `row` (in the list's own coordinates): a column icon slot wide, the row's height.
  static func slot(before row: CGRect) -> CGRect {
    CGRect(x: row.minX - RowSize.iconSlot, y: row.minY, width: RowSize.iconSlot, height: row.height)
  }

  /// `active`: the row is the shown one (its accent, and the third dot); `hovered`: the pointer is on it.
  func show(active: Bool, hovered: Bool, accent: NSColor) {
    let new = Look(active: active, hovered: hovered, accent: accent)
    guard new != look else { return }
    look = new
    needsLayout = true
  }

  /// Whether the dots are drawn now (the strip's E2E).
  var drawnForTesting: Bool { !isHiddenOrHasHiddenAncestor && alphaValue > 0 && dots.path != nil && bounds.height > 0 }
  /// Whether they're drawn as the active row's: the accent, and the third dot (the strip's E2E).
  var activeForTesting: Bool { look.active }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let scale = window?.backingScaleFactor ?? 2
    dots.frame = bounds
    dots.path = SubpageDots.path(at: SubpageDots.origin(slotStart: 0, rowHeight: bounds.height, scale: scale), active: look.active)
    dots.fillColor = SubpageDots.color(active: look.active, accent: look.accent).cgColor(in: effectiveAppearance)
    dots.opacity = Float(SubpageDots.opacity(active: look.active, hovered: look.hovered))
  }
}

/// Mark as done on a row of the strip's drawer: the column row's own ✓ (`TabRow`'s and `FolderRow`'s: the same
/// `TabActionButton`, its 13 pt bold checkmark in a column icon slot's box, the same action, toast and Undo, the same
/// tooltip), so a page or a folder is marked done from the bar's drawer as from the column (2026-12-07).
@MainActor
enum StripRowDone {
  /// A page's ✓: marks `page()` done as the column's row does (`AppState.markDoneByPointer`: a pinned page too, its
  /// subpages with it, one Undo), its tooltip naming Mark as done's keys.
  static func page(app: AppState, page: @escaping () -> BrowserTab?, onHover: @escaping (Bool) -> Void) -> (button: TabActionButton, tip: ToolTip) {
    let button = TabActionButton(symbol: "checkmark")
    button.setAccessibilityLabel("Mark as done")
    button.setAccessibilityIdentifier("tabRow.done")
    button.action = { [weak app] in
      onHover(false)
      guard let app, let tab = page() else { return }
      app.markDoneByPointer([tab])
    }
    button.onHover = onHover
    let tip = ToolTip(on: button, app: app, side: .trailing) { [weak app] in
      guard let app, let tab = page() else { return [] }
      // A pinned page's keys still ask first ("It's pinned"): its ✓ doesn't, so it shows none.
      let keys = tab.displayInSideView ? app.keycaps(.doneSidePage) : app.keycaps(.doneMainPage)
      return [DewToolTip("Mark as done", shortcut: tab.pinned ? [] : keys)]
    }
    return (button, tip)
  }

  /// A folder's ✓: marks its pages done as the column's folder row does (`BrowserActions.requestMarkFolderAsDone`: it
  /// asks first, pinned pages stay, one Undo).
  static func folder(app: AppState, folder: @escaping () -> PageFolder?, onHover: @escaping (Bool) -> Void) -> (button: TabActionButton, tip: ToolTip) {
    let button = TabActionButton(symbol: "checkmark")
    button.setAccessibilityLabel("Mark as done")
    button.setAccessibilityIdentifier("folderRow.done")
    button.action = { [weak app] in
      onHover(false)
      guard let app, let folder = folder() else { return }
      app.actions.requestMarkFolderAsDone(folder)
    }
    button.onHover = onHover
    let tip = ToolTip(on: button, app: app, text: { "Mark as done" }, side: .trailing)
    return (button, tip)
  }

  /// The ✓'s box at a row's end: a column icon slot wide in the pill's vertical padding, as the column's row lays its
  /// actions (`TabRow.layoutActions`); `end`: where the row's content ends; `width`: a pair's half's narrower box.
  static func box(in pill: CGRect, end: CGFloat, width: CGFloat = RowSize.iconSlot) -> CGRect {
    CGRect(x: end - width, y: pill.minY + RowSize.pillPadding, width: width, height: pill.height - 2 * RowSize.pillPadding)
  }

  /// Shows or hides a ✓ at once, as the column's comes and goes on its own (no pin changing with it): hidden, it takes
  /// no pointer and isn't in the accessibility tree.
  static func set(_ button: TabActionButton, shown: Bool) {
    button.isEnabled = shown
    guard button.isHidden == shown else { return }
    button.isHidden = !shown
    if !shown { button.resetHover() }
  }
}

/// The fold caret of a page with subpages on a row of the strip's drawer: the column row's own (`TabRow.makeCaret`,
/// `layoutSlot`: the same `TabActionButton`, ▸ at half its width, 13 pt bold, primary at 60 %, turned down on the
/// interactive spring while the subpages show, with the button's own hover), in the icon slot's box in the favicon's
/// place only while it shows, the two turning as the column's slot's faces do (`TabRow.flipSlot`, `PivotY`: the face
/// before turns away, then the next turns in). A click on it folds or unfolds (`fold`); the rest of the row stays the
/// row's. (the drawer drew a chevron of its own beside the favicon at all times, in a column before every
/// row's icon; the column shows its caret on hover, in the favicon's place.)
@MainActor
final class StripRowCaret {
  let button: TabActionButton
  /// Turned down (the subpages show), as last laid out; nil before the first layout.
  private(set) var open: Bool?
  /// The slot shows the caret, not the row's icon, as last laid out (or, made after the row drew its icon there, as
  /// the row last drew it: `init`); nil while the slot has shown no face yet.
  private var shows: Bool?
  /// The face turning away, still drawn until it's edge-on.
  private weak var leaving: NSView?
  private var leavingWork: DispatchWorkItem?

  /// `iconDrawn`: the row has already drawn its icon in the slot. The caret is made the first time it shows, so the
  /// face before it is the row's to tell: its first turn then starts from that icon, as the column's slot remembers the
  /// face it showed at rest (`TabRow.shownFace`). Made in the row's first layout (a blank page's), it's the slot's first
  /// face and stands at once. (made with no face before it on the row's first hover, the caret stood in the
  /// favicon's place at once, and only later hovers turned.)
  init(iconDrawn: Bool, fold: @escaping () -> Void) {
    button = TabActionButton(symbol: "arrowtriangle.right.fill", managesTransform: false)
    button.isHidden = true
    button.isEnabled = false
    button.action = fold
    if iconDrawn { shows = false }
  }

  /// The caret holds the slot now (shown, and not on its way out): it takes the pointer.
  var holdsSlot: Bool { shows == true && !button.isHidden }

  /// Lays the caret in `box`, turned for `open`, and turns the slot to it (`shows`) or back to `icon`; `relayout` once
  /// the face before has turned away. Returns whether `icon` gives its place (it's hidden then).
  func show(_ shows: Bool, open: Bool, in box: CGRect, over icon: NSView, relayout: @escaping () -> Void) -> Bool {
    button.frame = box
    // `arrowtriangle.right.fill` at half its width, turned down while the subpages show (interactive spring).
    let turn = CATransform3DConcat(CATransform3DMakeScale(0.5, 1, 1), CATransform3DMakeRotation(open ? .pi / 2 : 0, 0, 0, 1))
    let animation = self.open != nil && self.open != open ? AnimationPolicy.app(.interactiveSpring()) : nil
    self.open = open
    LayerMotion.replace(button.glyphLayer, "transform", to: NSValue(caTransform3D: turn), animation: animation)
    button.setAccessibilityLabel(open ? "Hide sub-pages" : "Show sub-pages")
    flip(to: shows, icon: icon, relayout: relayout)
    // Hidden, or turning away, it takes no pointer and isn't in the accessibility tree.
    button.isEnabled = shows
    let drawn = shows || leaving === button
    if button.isHidden == drawn {
      button.isHidden = !drawn
      if !drawn { button.resetHover() }
    }
    return shows && leaving !== icon
  }

  /// None on the slot's first face or with animations off, as the column's.
  private func flip(to caret: Bool, icon: NSView, relayout: @escaping () -> Void) {
    guard caret != shows else { return }
    let old = shows
    shows = caret
    stop()
    guard old != nil, AnimationPolicy.app.enabled else { return }
    let out: NSView = caret ? icon : button, into: NSView = caret ? button : icon
    if let layer = out.layer {
      leaving = out
      PivotY.goOut(layer, reversed: false)
      let work = DispatchWorkItem { [weak self] in
        self?.stop()
        relayout()
      }
      leavingWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + Motion.duration(PivotY.time), execute: work)
    }
    if let layer = into.layer { PivotY.comeIn(layer, reversed: false) }
  }

  /// The turn over (or its row gone): nothing is left turning away.
  func stop() {
    leavingWork?.cancel()
    leavingWork = nil
    if let layer = leaving?.layer { PivotY.stop(layer) }
    leaving = nil
  }
}
