import AppKit
import DewCore

/// Lazy Search's contextual tip (Site Search's while a site search is offered on Tab, beside the row Tab targets; else
/// Ask Hindsight's while a Hindsight row shows, beside the first) for one bar, in the view that holds the bar: the
/// floating bar's modal layer (`ModalLayer`) or a New Page's own search (`NewPageSearchHost`). One implementation for
/// both: which tip, which row, the card (`LazySearchSideTip`), its ✓ and Turn off tips, and where it goes; the holder
/// says where its bar and glass are and how much room it has (`Place`).
///
/// Beside the row when the room has space right of the glass for the whole card (10 pt from the glass, 8 to spare) and
/// its tip can reach the row's middle without being pushed past it; else over the bar with no tip. Only while the row is
/// in the list's visible part; none while the tour's line is over the bar (`HintSystem.lazySearchLine`). Its ✓ retires
/// it.
@MainActor
final class LazySearchSideTips {
  /// Where the holder's bar is, in the holder.
  struct Place {
    /// The bar's frame: the rows are measured from it (`LazySearch.tipTarget`).
    var bar: CGRect
    /// The right edge of the glass the tip goes beside (the floating bar's card, a New Page's rows' card).
    var glassEdge: CGFloat
    /// Where the tip may lie.
    var room: CGRect
    /// Over the bar, when there's no space beside it.
    var over: Over
    /// The place over the bar is taken (the on-Mac answer is there): the tip waits for it, unless it goes beside the row.
    var overTaken: Bool
  }

  enum Over {
    /// The floating bar: 92 pt over its top, never above the room's top less 8 (it may lie on the bar there).
    case floating
    /// A New Page's own search: 10 pt over the field's card (`card`), whole, under the room's top; none where it can't.
    case clear(of: CGRect)
  }

  /// What the observation last read: the tip and the option it's about.
  private struct Wanted: Equatable {
    var model: HintCardModel
    var optionID: String
  }

  private let app: AppState
  private weak var holder: NSView?
  /// Told when the tip wanted or its row moved: the holder places it again (`place(_:)`).
  private let moved: () -> Void
  private var wanted: Wanted?
  private var observation: StateObservation?
  private weak var bar: LazySearch?
  private weak var lazyModel: LazySearchModel?
  /// The card shown, if any.
  private(set) var card: LazySearchSideTip?
  /// The card last taken away, kept for the same tip coming back: a tip comes and goes as the person types ("google"
  /// has a site search on Tab, "google." none, "google.com" one again), and a card made again each time was the
  /// typing's stall.
  private var spare: LazySearchSideTip?
  /// The row the tip is about (`lazySearch.tipTargetRow`, the measured row's E2E frame).
  private let row = HintAnchorSpot()
  /// When the shown tip's row went missing or out of the list's view (nil: it's there).
  private var gapSince: CFTimeInterval?

  private static let gap: CGFloat = 10
  private static let estimatedHeight: CGFloat = 96
  private static let defaultTipY: CGFloat = 22
  private static let maxTipY: CGFloat = 54
  /// How long a shown tip stays as it is while its row is missing or out of view: the list being rebuilt (suggestions
  /// coming in, its height easing to them) takes the row away for a moment, and a card taken away and made again then
  /// loses a press on it (its ✓ acts on the release; on a New Page the press lands on the picture, a click out).
  private static let gapGrace: CFTimeInterval = 0.4

  init(app: AppState, holder: NSView, moved: @escaping () -> Void) {
    self.app = app
    self.holder = holder
    self.moved = moved
  }

  /// Follows `bar` (and its model: a kept bar reopens with another): which tip it has, read under observation. Nil: none.
  func follow(_ bar: LazySearch?) {
    guard bar !== self.bar || bar?.model !== lazyModel else { return }
    self.bar?.onListMoved = nil
    self.bar = bar
    lazyModel = bar?.model
    bar?.onListMoved = { [weak self] in self?.moved() }
    observation = bar == nil ? nil : StateObservation(value: { [weak self] in self?.read() }, changed: { [weak self] _ in
      guard let self else { return }
      self.wanted = self.read()
      self.moved()
    })
    wanted = read()
    if bar != nil { preDrawShadow() }
  }

  /// Site Search's tip may show in this bar: its shadow is drawn now, off the main thread, so the keystroke that first
  /// brings it up doesn't draw it (`HintArt.preDrawSideTipShadows`). Beside a row with its tip at the usual height, and
  /// over the bar; a tip held lower by the room's bottom draws its own. After the opening turn, so the bar shows first.
  private func preDrawShadow() {
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.bar != nil, let holder = self.holder, let tip = self.app.hints?.siteSearchTipToCome() else { return }
        let scale = holder.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        HintArt.preDrawSideTipShadows([
          (LazySearchSideTip.size(tip, side: .leading), HintCardShape(side: .leading, tip: .centered(Self.defaultTipY))),
          (LazySearchSideTip.size(tip, side: nil), HintCardShape(side: nil, tip: nil)),
        ], scale: scale)
      }
    }
  }

  private func read() -> Wanted? {
    guard let bar, let hints = app.hints, hints.lazySearchLine == nil else { return nil }
    let model = bar.model
    guard let tip = hints.lazySearchSideTip(for: model) else { return nil }
    let optionID: String?
    switch tip.hint {
    case .siteSearch:
      optionID = model.tabTargetIndex.flatMap { i in model.flatOptions.indices.contains(i) ? model.flatOptions[i].id : nil }
    case .hindsight:
      optionID = model.flatOptions.first(where: \.fromHindsight)?.id
    default:
      optionID = nil
    }
    return optionID.map { Wanted(model: tip, optionID: $0) }
  }

  /// Shows the tip for the bar followed at `place`, or takes it away (nil: the bar isn't shown).
  func place(_ place: Place?) {
    guard let place, let holder, let bar, let wanted, let hints = app.hints else {
      remove()
      return
    }
    guard let target = bar.tipTarget(optionID: wanted.optionID), !target.row.isEmpty, !target.viewport.isEmpty,
          target.row.midY >= target.viewport.minY, target.row.midY <= target.viewport.maxY else {
      holdThroughGap(wanted)
      return
    }
    gapSince = nil
    let rowFrame = target.row
    let barFrame = place.bar
    let fitsWidth = place.room.maxX - place.glassEdge >= LazySearchSideTip.sideWidth + Self.gap + 8
    var side: (cardY: CGFloat, tipY: CGFloat)?
    if fitsWidth {
      let maxCardY = max(0, place.room.maxY - barFrame.minY - Self.estimatedHeight - 12)
      let cardY = max(0, min(rowFrame.midY - Self.defaultTipY, maxCardY))
      let ideal = rowFrame.midY - cardY
      if ideal >= Self.defaultTipY - 1, ideal <= Self.maxTipY + 1 {
        side = (cardY, min(max(ideal, Self.defaultTipY), Self.maxTipY))
      }
    }
    // Over the bar, unless the answer is there: it waits for the answer to go.
    if side == nil, place.overTaken {
      remove()
      return
    }
    let card: LazySearchSideTip
    if let shown = self.card ?? spare, shown.model == wanted.model {
      shown.set(side: side == nil ? nil : .leading, tipY: side?.tipY ?? Self.defaultTipY)
      card = shown
      self.card = shown
      spare = nil
    } else {
      self.card?.removeFromSuperview()
      spare = nil
      let hint = wanted.model.hint
      card = LazySearchSideTip(app: app, model: wanted.model, side: side == nil ? nil : .leading,
                               tipY: side?.tipY ?? Self.defaultTipY, gotIt: { [weak hints] in
        hints?.retireContextualTip(hint, mastered: false)
      }, turnOffTips: { [weak hints, weak app] in hints?.turnOffTips(in: app) })
      self.card = card
    }
    let size = card.size
    let frame: CGRect
    if let side {
      frame = CGRect(x: place.glassEdge + Self.gap, y: barFrame.minY + side.cardY, width: size.width, height: size.height)
    } else {
      let x = (barFrame.midX - size.width / 2).rounded()
      switch place.over {
      case .floating:
        frame = CGRect(x: x, y: barFrame.minY + max(-92, place.room.minY - barFrame.minY + 8), width: size.width, height: size.height)
      case .clear(let fieldCard):
        // Whole, over the field's card and under the room's top, inside the pane's width: else none (the field never
        // moves for it).
        let y = fieldCard.minY - Self.gap - size.height
        let fits = y >= place.room.minY + 8 && x >= place.room.minX + 8 && x + size.width <= place.room.maxX - 8
        guard fits else {
          remove()
          return
        }
        frame = CGRect(x: x, y: y, width: size.width, height: size.height)
      }
    }
    if card.superview !== holder { holder.addSubview(card, positioned: .above, relativeTo: nil) }
    card.frame = frame
    // The measured row, for the E2E suites.
    if row.superview !== holder { holder.addSubview(row) }
    row.frame = rowFrame.offsetBy(dx: barFrame.minX, dy: barFrame.minY)
    ViewAnchors.tag(row, "lazySearch.tipTargetRow")
  }

  /// The row went missing or out of view: the same tip's card stays where it is for `gapGrace`, then goes if the row
  /// hasn't come back (scrolled away, gone from the list). Another tip wanted, or none shown: nothing to hold.
  private func holdThroughGap(_ wanted: Wanted) {
    guard let card, card.model == wanted.model else { return remove() }
    let now = CACurrentMediaTime()
    guard let since = gapSince else {
      gapSince = now
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.gapGrace) { [weak self] in
        MainActor.assumeIsolated { if self?.gapSince != nil { self?.moved() } }
      }
      return
    }
    // (Checked again by the timer set as the gap began, a hair early or late.)
    if now - since >= Self.gapGrace - 0.05 { remove() }
  }

  /// The tip goes (it comes back with the next `place` that has one, in the same card when it's the same tip).
  func remove() {
    gapSince = nil
    if let card {
      card.removeFromSuperview()
      spare = card
    }
    card = nil
    if row.superview != nil {
      ViewAnchors.untag(row)
      row.removeFromSuperview()
    }
  }

  /// Keeps the card over the holder's other parts (they're re-added over it in its layout).
  func bringToFront() {
    guard let card, let holder, card.superview === holder else { return }
    holder.addSubview(card, positioned: .above, relativeTo: nil)
  }
}
