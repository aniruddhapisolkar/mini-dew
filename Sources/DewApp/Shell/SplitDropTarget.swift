import AppKit
import DewCore

/// Where a dragged main page opens the split screen: over the side card's place in hover mode, the panel's glass,
/// accentAlt at 10 % over it (30 % while the page is over it) and the split screen's arrow at 30 pt medium (fig while
/// targeted, secondary at 40 % otherwise), easing over 0.1 s. Each showing is a new content view (`PassiveHostingView`:
/// the E2E finds it by that name) that fades in over 0.2 s when it comes and out over 0.2 s when hover mode ends, then
/// leaves the window (`FadingDropTargetView.fade`). It takes no clicks (the drag engine hit-tests its frame,
/// `dropFrames.splitScreen`).
///
/// With the split screen open it is also a pane's card as a drop target: over the main card while a
/// side page is dragged (by its title in the top bar or its row) it sends it to Main, with the arrow to the left and
/// the main accent; over the side card a main page goes to the split screen. Those two watch the drag themselves
/// (`DragController.otherPaneTakes`), at the card the root last gave them (`place`), so a drag's start and end lay out
/// only them.
@MainActor
final class SplitDropTarget: NSView {
  /// Which drop it is, and the drag engine's frame it registers.
  enum Slot {
    /// Hover mode's drop area over a closed split screen (`dropFrames.splitScreen`).
    case splitScreen
    /// The main card, a side page dragged (`dropFrames.mainCard`, `.splitScreen(toSide: false)`).
    case mainCard
    /// The side card, a main page dragged (`dropFrames.sideCard`, `.splitScreen(toSide: true)`).
    case sideCard
    /// "Attach to <the main page>" over the main card (`dropFrames.pairCard`, `.pairWithMain`): in hover mode beside
    /// `splitScreen`, or with the split screen open (`DragController.pairTakes`); the page pairs with the main page.
    case pairCard

    var toSide: Bool { self != .mainCard && self != .pairCard }
    /// The target the drag lights over it.
    var target: SidebarDropTarget { self == .pairCard ? .pairWithMain : .splitScreen(toSide: toSide) }
  }

  private let app: AppState
  let slot: Slot
  /// A pane's target: the other pane's page is dragged and its card takes it (read under `wantObservation`).
  private var wantObservation: StateObservation?
  private var paneWanted = false
  /// The card the root last placed a pane's target at (nil: no card there).
  private var paneCard: (rect: CGRect, radius: CGFloat)?
  /// What shows now; nil while hidden (one fading out is no longer it).
  private var content: PassiveHostingView?
  /// Shown since the last `show(nil)`: the content comes just after the root's layout pass that asks for it.
  private var wanted = false
  private var observation: StateObservation?
  /// The page is over it, and the tint's color: read outside layout.
  private var shown = Shown(hovered: false, accentAlt: .clear)

  struct Shown: Equatable {
    var hovered: Bool
    var accentAlt: NSColor
    /// Its words under the icon: "Side Page" in hover mode, "Attach to <the main page>" over the main
    /// page; none on a pane's card.
    var label: String? = nil
  }

  init(app: AppState, slot: Slot = .splitScreen) {
    self.app = app
    self.slot = slot
    super.init(frame: .zero)
    wantsLayer = true
    isHidden = true
    observation = StateObservation(value: { [weak self] in self?.readShown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = self.readShown()
      self.content?.needsLayout = true
    })
    shown = readShown()
    if slot != .splitScreen {
      wantObservation = StateObservation(value: { [weak self] in self?.readWanted() ?? false }, changed: { [weak self] _ in
        guard let self else { return }
        self.paneWanted = self.readWanted()
        self.showPane()
      })
      paneWanted = readWanted()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func readShown() -> Shown {
    let label: String? = switch slot {
      case .splitScreen: "Side Page"
      case .pairCard: app.mainPaneTab.map { "Attach to \($0.titleForTabRow)" } ?? "Attach"
      case .sideCard: "Side Page"
      case .mainCard: nil
    }
    // The pair's tint is the main accent, as its ink (the side page's, the alternate accent).
    let tint = slot == .pairCard ? app.palette.accent : app.palette.accentAlt
    return Shown(hovered: app.sidebar.tabDrag?.hoveredTarget == slot.target, accentAlt: tint, label: label)
  }

  /// `PaneDropTarget`'s `if`: a page of the other pane dragged (no favorite), and that pane's card takes it; the pair's:
  /// `DragController.pairTakes`. Observes `app.sidebar.stripMounted` so a newly mounted strip binds local lift before
  /// the first strip drag (design rule R5), while ordinary left-column Main/Side cards skip `roots` and layout-drag observation (2026-12-07).
  private func readWanted() -> Bool {
    let tab: BrowserTab
    if let session = app.sidebar.tabDrag {
      guard !session.movesGroup, app.sidebar.favoriteDrag == nil, let dragged = session.draggingTab else { return false }
      tab = dragged
      if slot == .pairCard { return DragController.pairTakes(tab, rootsCount: session.roots.count, app: app) }
    } else if app.sidebar.stripMounted {
      _ = app.layout.isDraggingSidebarItem
      guard let stripDrag = app.dragController.strip?.row.drag,
            let lifted = stripDrag.lifted, !lifted.favorite,
            case .page(let page) = lifted.dragged else { return false }
      tab = page
      if slot == .pairCard {
        let count = stripDrag.carriedSession?.roots.count ?? TabDragSession(draggingTab: page).roots.count
        return DragController.pairTakes(tab, rootsCount: count, app: app)
      }
    } else {
      return false
    }
    // A side page picked out of its pair: the side card takes it too, to stay there unpaired.
    guard tab.displayInSideView != slot.toSide || (slot == .sideCard && tab.attachedToID != nil) else { return false }
    return DragController.otherPaneTakes(tab, app: app)
  }

  /// A pane's target over `card` (nil: that card isn't there), from the root's layout pass; shown while it's wanted.
  /// `contentWidth`: the pair's glyph and words in the part left of hover mode's side drop area.
  func place(_ card: CGRect?, cornerRadius: CGFloat, contentWidth: CGFloat? = nil) {
    paneCard = card.map { ($0, cornerRadius) }
    paneContentWidth = contentWidth
    showPane()
  }

  private var paneContentWidth: CGFloat?

  private func showPane() {
    if paneWanted, let paneCard {
      show(paneCard.rect, cornerRadius: paneCard.radius, contentWidth: paneContentWidth)
    } else {
      show(nil, cornerRadius: 0)
    }
  }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// Shows it over `card` (or fades it out), registering its frame for the drag engine. In the root's layout pass.
  func show(_ card: CGRect?, cornerRadius: CGFloat, contentWidth: CGFloat? = nil) {
    if let card {
      isHidden = false
      frame = card
      self.contentWidth = contentWidth
      content?.contentWidth = contentWidth
      content?.needsLayout = true
      content?.radius = cornerRadius
      if let window, let host = window.contentView {
        let r = convert(bounds, to: nil)
        let dropFrame = CGRect(x: r.minX, y: host.bounds.height - r.maxY, width: r.width, height: r.height)
        if !wanted || content == nil || dropFrame != registered { appear(dropFrame: dropFrame, cornerRadius: cornerRadius) }
      }
      wanted = true
    } else if wanted {
      wanted = false
      registered = nil
      registerDropFrame(nil)
      // The content fades out and goes.
      if let old = content {
        content = nil
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
          MainActor.assumeIsolated {
            old.removeFromSuperview()
            if let self, !self.wanted, self.subviews.isEmpty { self.isHidden = true }
          }
        }
        FadingDropTargetView.fade(old.layer, from: 1, to: 0)
        CATransaction.commit()
      } else if subviews.isEmpty {
        isHidden = true
      }
    } else if subviews.isEmpty {
      isHidden = true
    }
  }

  /// The drop frame last registered.
  private var registered: CGRect?
  /// `PassiveHostingView.contentWidth`, as last shown.
  private var contentWidth: CGFloat?

  /// The drag engine's frame for the split's drop, and the content's arrival, just after the root's layout pass that
  /// calls `show` (a write there reads the drop frames too, and the root's layout would then follow every drop frame a
  /// drag registers); together, so the drop target is on screen once its frame is known.
  private func appear(dropFrame: CGRect, cornerRadius: CGFloat) {
    registered = dropFrame
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.wanted, self.registered == dropFrame else { return }
        self.registerDropFrame(dropFrame)
        guard self.content == nil else { return }
        let view = PassiveHostingView(app: self.app)
        view.radius = cornerRadius
        view.frame = self.bounds
        view.autoresizingMask = [.width, .height]
        view.toSide = self.slot.toSide
        view.pairs = self.slot == .pairCard
        view.contentWidth = self.contentWidth
        view.shown = { [weak self] in self?.shown ?? Shown(hovered: false, accentAlt: .clear) }
        self.addSubview(view)
        self.content = view
        // In, once.
        FadingDropTargetView.fade(view.layer, from: 0, to: 1)
      }
    }
  }

  private func registerDropFrame(_ frame: CGRect?) {
    let app = self.app, key: WritableKeyPath<SidebarDropFrames, CGRect?> = switch slot {
      case .splitScreen: \.splitScreen
      case .mainCard: \.mainCard
      case .sideCard: \.sideCard
      case .pairCard: \.pairCard
    }
    if frame == nil {
      DispatchQueue.main.async { [weak app] in
        MainActor.assumeIsolated { if let app, app.sidebar.dropFrames[keyPath: key] != nil { app.sidebar.dropFrames[keyPath: key] = nil } }
      }
    } else if app.sidebar.dropFrames[keyPath: key] != frame {
      // Already just after the layout pass (`appear`).
      app.sidebar.dropFrames[keyPath: key] = frame
    }
  }

  override func layout() {
    super.layout()
    content?.frame = bounds
  }
}

/// The drop target's fades (`FadingDropTargetView`: its E2E reads `fadeCount` and `lastFade`): opacity over 0.2 s at
/// the app's length (`Motion.duration`), ease in and out, not gated (it fades with Allow Animations off).
@MainActor
enum FadingDropTargetView {
  private static let duration: CFTimeInterval = 0.2
  /// Fades started so far and the last one (tests check them load-independently).
  private(set) static var fadeCount = 0
  private(set) static var lastFade: (from: Float, to: Float, duration: CFTimeInterval)?

  static func fade(_ layer: CALayer?, from: Float, to: Float) {
    guard let layer else { return }
    fadeCount += 1
    let duration = Motion.duration(duration)  // at the app's length
    lastFade = (from, to, duration)
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = from
    fade.toValue = to
    fade.duration = duration  // motion: Motion.duration above
    fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    layer.opacity = to
    layer.add(fade, forKey: "dew.fade")
  }
}

/// The drop target's content (`PassiveHostingView`: the E2E finds it by its class name): the glass, the tint and the
/// arrow, clipped to the card's corners. Never takes clicks or hover.
@MainActor
final class PassiveHostingView: NSView {
  private let glass: PanelGlass
  private let tint = StillLayer()
  private let arrow = StillLayer()
  private var shownTarget: Bool?
  /// Its drop target's stored state (`SplitDropTarget.Shown`).
  var shown: () -> SplitDropTarget.Shown = { .init(hovered: false, accentAlt: .clear) }
  /// The arrow toward the split screen (and the side accent), or toward Main (the main accent): `SplitScreenDropTargets.toSide`.
  var toSide = true
  /// Hover mode's pair target: the link glyph in the main accent.
  var pairs = false
  /// The width from the left its glyph and words center in (the pair target runs on under the side target); nil: all.
  var contentWidth: CGFloat?
  /// The words under the glyph (`SplitDropTarget.Shown.label`).
  private let label = Label(labelWithString: "")
  var radius: CGFloat = 0 {
    didSet {
      guard radius != oldValue else { return }
      layer?.cornerRadius = radius
      glass.cornerRadius = radius
    }
  }

  init(app: AppState) {
    glass = PanelGlass(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    layer?.cornerCurve = WindowCorners.layerCurve
    addSubview(glass)
    tint.actions = ["bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(tint)
    tint.zPosition = 10
    arrow.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
    layer?.addSublayer(arrow)
    arrow.zPosition = 10
    DewType.track(label, 15, weight: .semibold)
    label.alignment = .center
    label.lineBreakMode = .byTruncatingTail
    label.wantsLayer = true
    label.layer?.zPosition = 10
    addSubview(label)
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let shown = shown()
    let hovered = shown.hovered
    glass.frame = bounds
    tint.frame = bounds
    let ease = shownTarget == nil || shownTarget == hovered ? nil : AnimationPolicy.app(.easeInOut(duration: 0.1))
    shownTarget = hovered
    LayerMotion.replace(tint, "backgroundColor", to: shown.accentAlt.opacity(hovered ? 0.3 : 0.1).cgColor(in: appearance), animation: ease)
    let ink: NSColor = hovered ? (toSide ? .accentSide : .accentMain) : NSColor.secondaryLabelColor.opacity(0.4)
    let symbol = pairs ? "link" : toSide ? "rectangle.righthalf.inset.fill.arrow.right" : "rectangle.lefthalf.inset.fill.arrow.left"
    if let image = SymbolImages.image(symbol, pointSize: 30, weight: .medium, color: ink,
                                     appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      // `foregroundStyle` eases with the tint (`animationWrapper(.easeInOut(duration: 0.1), value: hovered)`): a crossfade.
      LayerMotion.replace(arrow, "contents", to: image.image, animation: ease)
      arrow.contentsScale = image.scale
      arrow.bounds = CGRect(origin: .zero, size: image.size)
      // With words, the glyph and the words together centered, 10 pt apart.
      let words = shown.label ?? ""
      label.isHidden = words.isEmpty
      label.stringValue = words
      label.textColor = hovered ? (toSide ? .accentSide : .accentMain) : NSColor.secondaryLabelColor
      let lh = words.isEmpty ? 0 : label.intrinsicContentSize.height
      let block = image.size.height + (words.isEmpty ? 0 : 10 + lh)
      let midX = contentWidth.map { min($0, bounds.width) / 2 } ?? bounds.midX
      let room = contentWidth.map { min($0, bounds.width) } ?? bounds.width
      arrow.position = CGPoint(x: midX, y: bounds.midY - block / 2 + image.size.height / 2)
      let lw = min(room - 40, label.intrinsicContentSize.width)
      label.frame = CGRect(x: midX - lw / 2, y: bounds.midY - block / 2 + image.size.height + 10, width: max(0, lw), height: lh)
    }
  }
}
