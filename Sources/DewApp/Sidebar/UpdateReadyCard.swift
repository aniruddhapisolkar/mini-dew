import AppKit
import DewCore

/// The sidebar cards' look (Rows/Embossed.swift's `EmbossedCardBackground`): the frame's glass in the pills' corners
/// (the incognito frame's fill in a private window), else the favorite tiles' light chip (white 6 % dark / 42 % light);
/// embossed. Over the new page's frosted picture (`OverFrostedPicture`: the Agents hub's pages, a Dew Agent chat's tab)
/// it's white glass a step off the page instead (`EmbossedCardBackground.frostedWhite`), on glass
/// that draws no second backdrop over the blur under it (`overFrostedUnderlay`).
@MainActor
final class EmbossedCard: NSView {
  private let app: AppState
  private let fill = GlassFillView()
  private var glass: GlassView?
  private let chip = StillShapeLayer()
  private let emboss = Emboss()
  private let keyEdge = KeyEdge()
  var cornerRadius: CGFloat = Metrics.tabRowCornerRadius { didSet { if cornerRadius != oldValue { needsLayout = true } } }
  /// Off while pressed: a raised key goes flat, the emboss with it (`EmbossedCardBackground.embossed`).
  var embossed = true { didSet { if embossed != oldValue { needsLayout = true } } }
  /// Ask Dew's key in the sidebar's row (`EmbossedCardBackground.raisedKey`): the key's foot (`KeyEdge`, in dark too)
  /// along the face's bottom and the page rows' light, with no side under the face and no shadow, so it sits with the
  /// flat sidebar toggle and Lazy Search beside it (design rule X13).
  var raisedKey = false { didSet { if raisedKey != oldValue { needsLayout = true } } }
  /// A circle's (the restart button's): its accent wash and hover light over the glass.
  private let wash = StillShapeLayer()
  var washColor: NSColor? { didSet { if washColor != oldValue { needsLayout = true } } }
  /// A true circle (`EmbossedGlassCircle`'s `Circle()` fills), not the continuous corner: that one caps a 24 pt shape's
  /// corners at 7.9 pt, a rounded square (measured 20 Nov: the restart button).
  var isCircle = false { didSet { if isCircle != oldValue { needsLayout = true } } }
  /// Off for buttons (Dew Agent's prompt suggestions and option chips, a mini-window's header buttons, the restart circle):
  /// they keep the frame's fill; only cards step up (`EmbossedCardBackground.stepsUp`).
  var stepsUp = true { didSet { if stepsUp != oldValue { needsLayout = true } } }
  /// On a floating panel (Settings' page list on its panel), already a level up: one more level, as Lazy Search's
  /// highlighted row on its panel (design rule G13, `LazySearchRaisedRow.face`): light the theme's tint at 0.92, dark
  /// the tint lifted 10 levels. Off, a card on the frame keeps the frame's fill in dark, so on a panel of the same tint
  /// (dark, Personal) it showed only as its faint edge.
  var onPanel = false { didSet { if onPanel != oldValue { needsLayout = true } } }
  /// Live glass wherever it lies: its own backdrop frosts what's under it, over the frosted picture too (where a card
  /// otherwise draws its fill alone on the page's blur), over the frame, and where the frame isn't glass (full screen,
  /// macOS 15, a solid frame), where a card is otherwise a see-through chip. For a control that floats over a chat's
  /// words ("Jump to the latest"): the words under it blur instead of showing through. Off: as before.
  var liveGlass = false { didSet { if liveGlass != oldValue { sync(shown) } } }
  /// On another card (the composer's agent squircle, in its box): over a frosted picture it draws its emboss alone, the
  /// card under it being its surface, never a second fill stacked on it (`EmbossedCardBackground(onCard:)`).
  var onCard = false { didSet { if onCard != oldValue { sync(shown) } } }
  /// It lies on the frosted picture (`OverFrostedPicture.isOver`), read when it moves and when a mark changes.
  private var overFrostedPicture = false
  /// On a New Page's picture (its own search's backing, `NewPageSearchHost`): the glass is live over the picture
  /// under it, never clear over the desktop's.
  var overPage = false { didSet { if overPage != oldValue { sync(shown) } } }
  /// The New Page search's glass (`NewPageSearchHost`): the page's own blurred picture inside the card's shape
  /// (`frost`, laid at `frostFrame` in the card; none on a gradient), the tint over it (`NewPageSearchContrast.tint`:
  /// the palette's background at the lowest level that passes design rule C10), then the emboss. The card's glass draws
  /// only the tint there (`overFrostedUnderlay`): the frost under it is the page's. Nil: the card's own look.
  struct PageGlass {
    var frost: CGImage?
    var frostFrame: CGRect
    var tint: NSColor
    /// While the New Page's own search has something typed (`TypingFrost`, `setTyping`): the page's wash
    /// over the card's frost (the picture's color at 75 %), so the frosted page shows under it as around it, and the tint
    /// the picture's color lifted over that (`NewPageSearchContrast.typingTint`) in place of `tint`.
    var wash: NSColor?
    var typingTint: NSColor?
  }
  var pageGlass: PageGlass? {
    didSet {
      let was = oldValue
      if (was == nil) != (pageGlass == nil) { sync(shown) }
      if was?.frost !== pageGlass?.frost || was?.frostFrame != pageGlass?.frostFrame || was?.tint != pageGlass?.tint
        || was?.wash != pageGlass?.wash || was?.typingTint != pageGlass?.typingTint { needsLayout = true }
    }
  }
  /// The page glass's frost, cut to the card's shape, under its glass, and the typing frost's wash over it.
  private let frostClip = CALayer()
  private let frostImage = CALayer()
  private let frostWash = CALayer()
  /// The page glass's tints, inside its glass (the fill's layer; the chip's place without the system's glass): at rest and
  /// while typing, crossfaded by `setTyping`.
  private let restTint = CALayer()
  private let typingTint = CALayer()
  /// The very light soft shadow round the page glass while typing, in light (`TypingFrost.halo`): a shape
  /// casting it (`haloCaster`), in a clip that keeps it outside the card's shape (`haloClip`, its mask the outline's
  /// outside), so it never darkens the glass.
  private let haloClip = CALayer()
  private let haloCaster = CALayer()
  private let haloMask = CAShapeLayer()
  /// The New Page's own search has something typed (`setTyping`).
  private(set) var typing = false
  /// The typing frost's share shown (0 at rest, 1 typing).
  private var typingProgress: CGFloat = 0

  /// The New Page's typing frost came in or went (`NewPageSearchHost`): the page's wash over the card's
  /// frost and the typing tint fade in as the rest tint fades out, the tight drop shadow goes down to
  /// `TypingFrost.shadowShare` (the rim light stays) and, in light, the soft halo comes in, all on `animation`.
  func setTyping(_ on: Bool, animation: Animation?) {
    typing = on
    typingProgress = on ? 1 : 0
    applyTyping(animation: animation)
  }

  /// The typing frost's layers at `typingProgress`, for the appearance shown.
  private func applyTyping(animation: Animation?) {
    let progress = typingProgress
    let dark = ColorMath.isDark(effectiveAppearance)
    LayerMotion.set(frostWash, "opacity", to: progress, animation: animation)
    LayerMotion.set(typingTint, "opacity", to: progress, animation: animation)
    LayerMotion.set(restTint, "opacity", to: 1 - progress, animation: animation)
    LayerMotion.set(emboss.shadow, "opacity", to: 1 - progress * (1 - CGFloat(TypingFrost.shadowShare(dark: dark))), animation: animation)
    LayerMotion.set(haloClip, "opacity", to: TypingFrost.halo(dark: dark) == nil ? 0 : progress, animation: animation)
  }

  /// How much of the theme's tint fills the card's glass (`EmbossedCardBackground.fillOpacity`): in light a card on the
  /// frame's glass (0.65) fills at 0.8, a step lighter and still see-through; dark keeps the frame's, incognito its ink
  /// glass, and `--dew-glass-fill=` its own. Nil: the frame's.
  static func fillOpacity(dark: Bool, incognito: Bool, stepsUp: Bool = true) -> Double? {
    if incognito { return InkGlass.glassFillOpacity }
    if dark || !stepsUp || MaxGlass.fill != nil { return nil }
    return min(1, Palette.glassFillOpacity(dark: false) + 0.15)
  }
  /// The palette's part of the look, kept from its observation: `layout()` reads only this.
  private struct Shown: Equatable {
    var glassFrame = false
    var background = NSColor.clear
    var incognito = false
    init() {}
    @MainActor init(_ palette: Palette) {
      glassFrame = palette.glassFrame
      background = palette.background
      incognito = palette.incognito
    }
  }
  private var shown = Shown()
  private var observation: StateObservation?

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    // A background (`.background(EmbossedCardBackground())`): under everything its superview draws, the layers the
    // superview adds to itself too. AppKit orders a view's subviews' layers above the layers added to the view itself, so
    // a glyph on such a layer would sit under the glass, which veils it to about a third (the ask card's hand, the
    // queued message's clock, the setup receipt's check).
    layer?.zPosition = -1
    fill.wantsLayer = true
    for l in [chip, wash] { l.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()] }
    for l in [frostClip, frostImage] {
      l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "cornerRadius": NSNull()]
    }
    frostClip.masksToBounds = true
    frostClip.cornerCurve = .continuous
    frostClip.isHidden = true
    frostImage.contentsGravity = .resize
    frostImage.magnificationFilter = .linear
    frostImage.minificationFilter = .linear
    frostClip.addSublayer(frostImage)
    frostWash.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    frostWash.opacity = 0
    frostClip.addSublayer(frostWash)
    for l in [restTint, typingTint] {
      l.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(), "cornerRadius": NSNull()]
      l.cornerCurve = .continuous
      l.isHidden = true
    }
    typingTint.opacity = 0
    haloClip.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    haloCaster.actions = ["bounds": NSNull(), "position": NSNull(), "shadowPath": NSNull(), "shadowOpacity": NSNull(),
                          "shadowRadius": NSNull(), "shadowOffset": NSNull()]
    haloMask.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
    haloMask.fillRule = .evenOdd
    haloCaster.shadowColor = NSColor.black.cgColor
    haloCaster.shadowOffset = .zero
    haloClip.mask = haloMask
    haloClip.addSublayer(haloCaster)
    haloClip.opacity = 0
    haloClip.isHidden = true
    haloClip.zPosition = -2
    layer?.addSublayer(haloClip)
    // Under everything the card draws (its glass's layer, a subview's, sits over the layers added here).
    frostClip.zPosition = -1
    layer?.addSublayer(frostClip)
    layer?.addSublayer(emboss.shadow)
    // The key's side over the emboss's shadow and under the face; its foot over the glass, under the wash and the light.
    layer?.addSublayer(keyEdge.side)
    layer?.addSublayer(chip)
    keyEdge.foot.zPosition = 1
    layer?.addSublayer(keyEdge.foot)
    layer?.addSublayer(wash)
    layer?.addSublayer(emboss.light)
    // The wash goes over the glass (the accent's circle over the frame's glass): the glass is a subview, and its layer
    // landed above the wash, which then barely tinted the restart button (253,241,225 against the reference's
    // 255,226,190). Only the restart button sets a wash.
    wash.zPosition = 1
    // The emboss's light over both (over the card's glass and the wash): under the glass's layer it showed through at
    // about a sixth, the card's top and right rim near invisible in dark (29 against the reference's 65).
    emboss.light.zPosition = 2
    sync(Shown(app.palette))
    observation = StateObservation(value: { [weak self] in self.map { Shown($0.app.palette) } ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.sync(Shown(self.app.palette))
    })
  }

  /// Over the frosted picture, and not in a private window (`overFrostedPicture && !palette.incognito`).
  private var frostedLook: Bool { overFrostedPicture && !shown.incognito }

  /// The glass comes or goes with the palette here, not in layout.
  private func sync(_ new: Shown) {
    shown = new
    let frosted = frostedLook
    if new.glassFrame || liveGlass, !(frosted && onCard) {
      let view: GlassView
      if let made = glass {
        view = made
      } else {
        view = GlassView()
        view.contentView = fill
        addSubview(view, positioned: .below, relativeTo: nil)
        glass = view
      }
      // On the frame: clear over wallpaper glass (`maxGlassOverDesktop`); over the frosted picture: its fill alone on the
      // page's blur (`maxGlassOverFrostedUnderlay`).
      view.overDesktop = !frosted && !overPage && !liveGlass
      view.overFrostedUnderlay = (frosted || pageGlass != nil) && !liveGlass
    } else {
      glass?.removeFromSuperview()
      glass = nil
    }
    needsLayout = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    frostedMarkChanged()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    frostedMarkChanged()
  }

  /// Where it lies (`OverFrostedPicture`) read again: a move, or a mark above it answering otherwise.
  func frostedMarkChanged() {
    let over = OverFrostedPicture.isOver(self)
    if over != overFrostedPicture {
      overFrostedPicture = over
      sync(shown)
    } else {
      needsLayout = true
    }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let look = shown
    let frosted = frostedLook
    let path = isCircle ? CGPath(ellipseIn: bounds, transform: nil) : Shapes.continuous(bounds, radius: min(cornerRadius, bounds.height / 2))
    frostClip.isHidden = pageGlass?.frost == nil
    if let pageGlass, let frost = pageGlass.frost {
      frostClip.frame = bounds
      frostClip.cornerRadius = min(cornerRadius, bounds.height / 2)
      frostImage.contents = frost
      frostImage.frame = pageGlass.frostFrame
      frostImage.contentsScale = window?.backingScaleFactor ?? 2
      frostWash.frame = bounds
      frostWash.backgroundColor = pageGlass.wash?.cgColor(in: appearance)
    } else {
      frostImage.contents = nil
    }
    restTint.isHidden = pageGlass == nil
    typingTint.isHidden = pageGlass == nil
    layOutHalo(dark: dark)
    if let pageGlass {
      // The page's glass: the tint over the page's frost, the opacity in the color; the rest and
      // typing tints on layers of their own inside the glass, so they crossfade (`setTyping`).
      var host: CALayer? = layer
      if let view = glass {
        view.frame = bounds
        view.cornerRadius = min(cornerRadius, bounds.height / 2)
        fill.frame = view.bounds
        fill.layer?.backgroundColor = NSColor.clear.cgColor
        fill.alphaValue = 1
        host = fill.layer
      }
      chip.isHidden = true
      for l in [restTint, typingTint] where l.superlayer !== host {
        l.removeFromSuperlayer()
        if host === layer { layer?.insertSublayer(l, above: chip) } else { host?.addSublayer(l) }
      }
      if host === layer {
        // Over the chip's place: under the key's foot, the wash and the light.
        restTint.zPosition = 0
        typingTint.zPosition = 0
      }
      for l in [restTint, typingTint] {
        l.frame = bounds
        l.cornerRadius = min(cornerRadius, bounds.height / 2)
      }
      restTint.backgroundColor = pageGlass.tint.cgColor(in: appearance)
      typingTint.backgroundColor = (pageGlass.typingTint ?? pageGlass.tint).cgColor(in: appearance)
    } else if frosted && onCard {
      // Its emboss alone: the card under it is its surface.
      chip.isHidden = true
    } else if let view = glass {
      view.frame = bounds
      view.cornerRadius = min(cornerRadius, bounds.height / 2)
      fill.frame = view.bounds
      // The opacity in the color; white over the frosted picture.
      if frosted {
        fill.layer?.backgroundColor = NSColor.white.withAlphaComponent(EmbossedCardBackground.frostedWhite(dark: dark, stepsUp: stepsUp)).cgColor
      } else {
        if onPanel {
          let face = LazySearchRaisedRow.face(background: look.background, incognito: look.incognito, dark: dark)
          fill.layer?.backgroundColor = face.color.opacity(face.opacity).cgColor(in: appearance)
        } else {
          let fillOpacity = Self.fillOpacity(dark: dark, incognito: look.incognito, stepsUp: stepsUp) ?? Palette.glassFillOpacity(dark: dark)
          fill.layer?.backgroundColor = look.background.opacity(fillOpacity).cgColor(in: appearance)
        }
      }
      fill.alphaValue = 1
      chip.isHidden = true
    } else {
      chip.isHidden = false
      chip.frame = bounds
      chip.path = path
      let white = frosted ? EmbossedCardBackground.frostedWhite(dark: dark, stepsUp: stepsUp) : (dark ? 0.06 : 0.42)
      if onPanel, !frosted {
        let face = LazySearchRaisedRow.face(background: look.background, incognito: look.incognito, dark: dark)
        chip.fillColor = face.color.opacity(face.opacity).cgColor(in: appearance)
      } else {
        chip.fillColor = NSColor.white.withAlphaComponent(white).cgColor
      }
    }
    wash.isHidden = washColor == nil
    wash.frame = bounds
    wash.path = path
    wash.fillColor = washColor?.cgColor(in: appearance)
    let radius = min(cornerRadius, bounds.height / 2)
    // Design exception G2, G14: Ask Dew's key keeps the foot and the light only, no side and no shadow (design rule
    // X13).
    keyEdge.update(rect: bounds, cornerRadius: radius, dark: dark, isOn: raisedKey && embossed, scale: window?.backingScaleFactor ?? 2,
                   darkFoot: true, withSide: false)
    emboss.update(rect: bounds, cornerRadius: radius, dark: dark, isOn: embossed, circle: isCircle, withShadow: !raisedKey)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    // The typing recipe is per appearance (the halo in light only, the tight shadow's share).
    if pageGlass != nil { applyTyping(animation: nil) }
    needsLayout = true
  }

  /// The halo for the page glass (`TypingFrost.halo`): the card's outline casting a soft shadow `drop` down, shown only
  /// outside the outline. The path is moved rather than the shadow offset, so it lies down in this flipped view.
  private func layOutHalo(dark: Bool) {
    guard pageGlass != nil, let halo = TypingFrost.halo(dark: dark), bounds.width > 0, bounds.height > 0 else {
      haloClip.isHidden = true
      return
    }
    let room = CGFloat(halo.blur * 3 + halo.drop + 2)
    let outer = bounds.insetBy(dx: -room, dy: -room)
    let radius = min(cornerRadius, bounds.height / 2)
    let outline = Shapes.continuous(bounds, radius: radius)
    haloClip.isHidden = false
    haloClip.frame = bounds
    haloCaster.frame = haloClip.bounds
    var down = CGAffineTransform(translationX: 0, y: CGFloat(halo.drop))
    haloCaster.shadowPath = outline.copy(using: &down)
    haloCaster.shadowRadius = CGFloat(halo.blur)
    haloCaster.shadowOpacity = Float(halo.opacity)
    let mask = CGMutablePath()
    mask.addRect(outer)
    mask.addPath(outline)
    haloMask.frame = haloClip.bounds
    haloMask.path = mask
  }
}

/// "Update ready  [↑]" under the pages (Updates/UpdateReadyCard.swift's `UpdateReadyCard`, in AppKit): 41 pt, its icon
/// and "Update ready" (13 pt, primary 80 %; 12 pt with a tighter inset in a narrower column, shrinking a little in the
/// narrowest), then the restart button 8.5 pt from the right edge: an arrow up (12 pt bold, the accent) on a 24 pt
/// embossed glass circle washed with the accent at 22 % (more light on it hovered); its tooltip says what it does. The
/// icon plays when the card comes (after its own 0.45 s entrance) and when the pointer enters it.
///
/// After Restart it answers in place (`UpdateCardState`, `ReadyUpdateFlow`), the same size: "Restarting…" while the
/// feed is read and after the quit is sent, "Downloading…" while a newer build found then downloads (Dew restarts with it
/// when it's ready), each with the accent ring that draws itself round (`WaitSpinner`) where the button was; "Couldn't
/// download" in the failure color with Try again (an arrow round, on the same circle) when that download failed.
///
/// It answers Check for updates the same way, brought into sight (`UpdateCardReveal`): "Checking…" with the spinner,
/// then "Downloading…", Update ready (its icon played again), "You're up to date" (a gray check where the button goes,
/// gone after 5 s) or "Couldn't check" in the failure color with Try again (gone after 5 s); its own answers show the
/// icon's plain window, with no badge. The pointer over the card keeps an answer that goes by itself.
@MainActor
final class UpdateReadyCard: NSView {
  private let app: AppState
  private let background: EmbossedCard
  private let icon = UpdateReadyIcon()
  private let label = Label(labelWithString: "Update ready")
  private let button: RestartButton
  private let spinner = WaitSpinner()
  private let check = UpToDateCheck()
  private var tip: ToolTip?
  private var spinnerTip: ToolTip?
  private var checkTip: ToolTip?
  private var revealObservation: StateObservation?
  private var tracking: NSTrackingArea?
  /// What it shows, kept from its observation: `layout()` reads only this.
  private(set) var state: UpdateCardState
  /// Its icon shows the update badge (E2E).
  var iconShowsBadge: Bool { icon.showsBadge }
  private var observation: StateObservation?
  private var accentObservation: StateObservation?
  static let buttonSize: CGFloat = 24
  /// One line of words in it: taller at a bigger Text size (`DewType.height`).
  static var height: CGFloat { DewType.height(41) }

  init(app: AppState) {
    self.app = app
    state = app.updateCardState
    background = EmbossedCard(app: app)
    button = RestartButton(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    for view in [background, icon, label, button, spinner, check] as [NSView] { addSubview(view) }
    label.lineBreakMode = .byClipping
    label.maximumNumberOfLines = 1
    button.action = { [weak self] in self?.pressed() }
    // Dew Agent's chats with a run going stop with the restart (`dewAgentChats`): the tooltip says so, read as it shows.
    tip = ToolTip(on: button, app: app, text: { [weak self] in self?.buttonTip() ?? "" }, side: .above)
    spinnerTip = ToolTip(on: spinner, app: app, text: { [weak self] in
      guard case let .downloading(version) = self?.state else { return "" }
      return "Downloading version \(version)."
    }, side: .above)
    checkTip = ToolTip(on: check, app: app, text: { [weak self] in
      guard case let .upToDate(version) = self?.state else { return "" }
      return "Dew \(version) is the newest version."
    }, side: .above)
    // `.dewToolTipLane()`: above the whole card.
    tip?.lane = self
    spinnerTip?.lane = self
    checkTip?.lane = self
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("sidebar.updateReady")
    ViewAnchors.tag(self, "sidebar.updateReady")
    show(state)
    spinner.accent = app.palette.accent
    accentObservation = StateObservation(value: { [weak app] in app?.palette.accent }, changed: { [weak self] _ in
      guard let self else { return }
      self.spinner.accent = self.app.palette.accent
    })
    observation = StateObservation(value: { [weak app] in app?.updateCardState ?? .ready }, changed: { [weak self] _ in
      guard let self else { return }
      self.show(self.app.updateCardState)
    })
    // Brought into sight for Check for updates: Update ready's icon plays again.
    revealObservation = StateObservation(value: { [weak app] in app?.services.updateCardReveals ?? 0 }, changed: { [weak self] _ in
      guard let self, self.state == .ready else { return }
      self.icon.play(lead: 0.3)
    })
  }

  /// Try again: after a download or a check that failed.
  private var retries: Bool {
    switch state {
    case .failed, .checkFailed: true
    default: false
    }
  }

  private func pressed() {
    if retries { app.updater?.tryAgain() } else { app.updater?.restartToUpdate() }
  }

  private func buttonTip() -> String {
    if retries { return "Try again" }
    let version = app.readyUpdateVersion ?? ""
    // With "Continue agents after restarts" on: what becomes of each agent working; off, Dew Agent's chats stop.
    let agents = app.agentsAtRestart.map { AlertCatalog.agentsAfter($0, restart: true) }
      ?? AlertCatalog.dewAgentStops(app.library.dewAgentRunningThreadCount)
    return ["Restart to get version \(version).", agents].compactMap { $0 }.joined(separator: " ")
  }

  /// The words and the button (or the spinner in its place) for `new`, set once per change (design rule M6).
  private func show(_ new: UpdateCardState) {
    let old = state
    state = new
    icon.showsBadge = new.showsUpdateBadge
    // Update ready as Check for updates' answer, or once a download is done: its icon plays.
    if new == .ready, window != nil {
      switch old {
      case .checking, .downloading: icon.play(lead: 0.1)
      default: break
      }
    }
    let words: String
    let waiting: Bool
    var upToDate = false
    switch new {
    case .ready: words = "Update ready"; waiting = false
    case .restarting: words = "Restarting…"; waiting = true
    case .downloading: words = "Downloading…"; waiting = true
    case .failed: words = "Couldn’t download"; waiting = false
    case .checking: words = "Checking…"; waiting = true
    case .upToDate: words = "You’re up to date"; waiting = false; upToDate = true
    case .checkFailed: words = "Couldn’t check"; waiting = false
    }
    if label.stringValue != words { label.stringValue = words }
    let retry = retries
    button.symbol = retry ? "arrow.clockwise" : "arrow.up"
    button.setAccessibilityLabel(retry ? "Try again" : "Restart now")
    button.setAccessibilityIdentifier(retry ? "sidebar.updateReady.tryAgain" : "sidebar.updateReady.restart")
    button.isHidden = waiting || upToDate
    spinner.waiting = waiting
    spinner.setAccessibilityLabel(waiting ? words : nil)
    check.isHidden = !upToDate
    // One place, one tag: the spinner, the check or the button.
    for view in [button, spinner, check] as [NSView] { ViewAnchors.untag(view) }
    if waiting {
      ViewAnchors.tag(spinner, "sidebar.updateReady.spinner")
    } else if upToDate {
      ViewAnchors.tag(check, "sidebar.updateReady.upToDate")
    } else {
      ViewAnchors.tag(button, retry ? "sidebar.updateReady.tryAgain" : "sidebar.updateReady.restart")
    }
    tip?.textChanged()
    spinnerTip?.textChanged()
    checkTip?.textChanged()
    needsLayout = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // After the card's own entrance (about 0.3 s). Check for updates' own answers show the plain window, at rest.
    if window != nil, state.showsUpdateBadge { icon.play(lead: 0.45) }
  }

  override func layout() {
    super.layout()
    background.frame = bounds
    // `ViewThatFits`: 13 pt inset 12, else 12 pt inset 9, else 12 pt inset 9 with the words shrinking to 80 %.
    let trailing = (Self.height - Self.buttonSize) / 2
    var chosen: (size: CGFloat, inset: CGFloat, scale: CGFloat) = (12, 9, 1)
    for (size, inset) in [(CGFloat(13), CGFloat(12)), (12, 9)] {
      let words = (label.stringValue as NSString).size(withAttributes: [.font: DewType.font(size)]).width
      if inset + UpdateReadyIcon.size.width + 6 + words + 6 + Self.buttonSize + trailing <= bounds.width {
        chosen = (size, inset, 1)
        break
      }
      chosen = (12, 9, 0.8)
    }
    DewType.track(label, chosen.size)
    // Couldn't download or check: the failure color (design rule K27).
    label.textColor = retries ? .alert : NSColor.labelColor.opacity(0.8)
    let ls = label.intrinsicContentSize
    icon.frame = CGRect(x: chosen.inset, y: UpdateReadyIcon.sketchTop(inRowOf: bounds.height, scale: window?.backingScaleFactor ?? 2),
                        width: UpdateReadyIcon.size.width, height: UpdateReadyIcon.size.height)
    let room = max(0, bounds.width - icon.frame.maxX - 6 - 6 - Self.buttonSize - trailing)
    let shown = min(ls.width - 4, room)
    let shrink = chosen.scale < 1 && shown < ls.width - 4 ? max(0.8, shown / (ls.width - 4)) : 1
    label.frame = CGRect(x: icon.frame.maxX + 6 - 2, y: (bounds.height - ls.height) / 2, width: (ls.width - 4) * shrink + 4, height: ls.height)
    if shrink < 1 {
      DewType.track(label, chosen.size * shrink)
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: icon.frame.maxX + 6 - 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
    }
    // On whole pixels, a half going right and down: 8.5 pt from the right and from the top (the
    // reference E2E frame: x 275, y 18; unrounded, 274.5, 18.5).
    let scale = window?.backingScaleFactor ?? 2
    button.frame = CGRect(x: Pixel.round(bounds.width - trailing - Self.buttonSize, scale: scale),
                          y: Pixel.round((bounds.height - Self.buttonSize) / 2, scale: scale), width: Self.buttonSize, height: Self.buttonSize)
    spinner.frame = button.frame
    check.frame = button.frame
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look; an answer that goes by itself stays while the pointer is on it
  override func mouseEntered(with event: NSEvent) {
    app.services.updateCardHovered = true
    if state.showsUpdateBadge { icon.play(lead: 0) }
  }

  // Pointer action: none — an answer that goes by itself may go again
  override func mouseExited(with event: NSEvent) { app.services.updateCardHovered = false }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil { app.services.updateCardHovered = false }
  }

  /// "You're up to date"'s mark in the button's place: a check, 12 pt bold, in the secondary color, not a button.
  final class UpToDateCheck: NSView {
    private let mark = StillLayer()

    init() {
      super.init(frame: .zero)
      wantsLayer = true
      mark.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(mark)
      isHidden = true
      setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      if let image = SymbolImages.image("checkmark", pointSize: 12, weight: .bold, color: .secondaryLabelColor,
                                       appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: mark)
        mark.bounds = CGRect(origin: .zero, size: image.size)
        mark.position = CGPoint(x: bounds.midX, y: bounds.midY)
      }
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }
  }

  /// Restarting… and Downloading…'s wait in the button's place: a ring in the accent (2 pt, 6.25 pt round, in a 16 pt
  /// box) that draws itself round from the top, clockwise, then lets go from where it started, every 1.6 s, each half
  /// on an ease in and out. With Reduce Motion or animations off it holds still, three quarters drawn (design rule M7).
  // Design exception K26: one wait for the whole wait, not a bar for the download: Sparkle's extraction and its
  // installer's preparing follow the download with no known length, so a spinner. Drawn by Dew in the accent, not the
  // system's gray spinner, which reads as stalled.
  final class WaitSpinner: NSView {
    static let box: CGFloat = 16
    static let radius: CGFloat = 6.25
    static let lineWidth: CGFloat = 2
    /// One lap: drawn round in the first half, let go in the second.
    static let period: CFTimeInterval = 1.6
    private let ring = StillShapeLayer()
    /// The accent, set by the card from its observation.
    var accent: NSColor = .controlAccentColor { didSet { if accent != oldValue { needsLayout = true } } }

    var waiting = false {
      didSet {
        guard waiting != oldValue else { return }
        isHidden = !waiting
        if waiting { run() } else { ring.removeAllAnimations() }
      }
    }

    init() {
      super.init(frame: .zero)
      wantsLayer = true
      ring.fillColor = nil
      ring.lineWidth = Self.lineWidth
      ring.lineCap = .round
      layer?.addSublayer(ring)
      isHidden = true
      setAccessibilityElement(true)
      setAccessibilityRole(.progressIndicator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Not flipped: the ring's layer has y going up, so its path runs clockwise from the top as drawn here.
    override var isFlipped: Bool { false }

    override func layout() {
      super.layout()
      let s = Self.box
      let scale = window?.backingScaleFactor ?? 2
      ring.frame = CGRect(x: Pixel.round((bounds.width - s) / 2, scale: scale), y: Pixel.round((bounds.height - s) / 2, scale: scale),
                          width: s, height: s)
      let path = CGMutablePath()
      path.addArc(center: CGPoint(x: s / 2, y: s / 2), radius: Self.radius, startAngle: .pi / 2, endAngle: .pi / 2 - 2 * .pi,
                  clockwise: true)
      ring.path = path
      ring.strokeColor = accent.cgColor(in: effectiveAppearance)
      ring.contentsScale = scale
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      // Started again when it's back in a window; nothing runs while it has none.
      if waiting, window != nil { run() } else { ring.removeAllAnimations() }
    }

    private func run() {
      ring.removeAllAnimations()
      guard !Motion.reduceMotion, Motion.animationsAllowed else {
        ring.strokeStart = 0
        ring.strokeEnd = 0.75
        return
      }
      ring.strokeStart = 0
      ring.strokeEnd = 0
      let ease = CAMediaTimingFunction(controlPoints: 0.65, 0, 0.35, 1)
      let still = CAMediaTimingFunction(name: .linear)
      for (key, values, curves) in [("strokeEnd", [0.0, 1, 1], [ease, still]), ("strokeStart", [0.0, 0, 1], [still, ease])] {
        let lap = CAKeyframeAnimation(keyPath: key)
        lap.values = values
        lap.keyTimes = [0, 0.5, 1]
        lap.timingFunctions = curves
        // motion: a wait loop plays at its designed period (design rule M1: loop periods kept)
        lap.duration = Self.period
        lap.repeatCount = .infinity
        ring.add(lap, forKey: key)
      }
    }
  }

  /// The arrow on its embossed, accent-washed glass circle.
  final class RestartButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    /// The arrow up to restart, or the arrow round for Try again.
    var symbol = "arrow.up" { didSet { if symbol != oldValue { needsLayout = true } } }
    private let app: AppState
    private let circle: EmbossedCard
    private let arrow = StillLayer()
    private var hovering = false
    private var tracking: NSTrackingArea?
    /// The accent, kept from its observation: `layout()` reads only this.
    private var accent = NSColor.clear
    private var observation: StateObservation?

    init(app: AppState) {
      self.app = app
      circle = EmbossedCard(app: app)
      // `EmbossedGlassCircle`'s own `FrameGlass` keeps the frame's fill (only `EmbossedCardBackground` cards step up).
      circle.stepsUp = false
      super.init(frame: .zero)
      wantsLayer = true
      addSubview(circle)
      arrow.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(arrow)
      // Over the circle: the circle is a subview, and its glass's layer covered the arrow (the arrow 255,215,165
      // through it, the reference's 255,143,0).
      arrow.zPosition = 1
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityLabel("Restart now")
      setAccessibilityIdentifier("sidebar.updateReady.restart")
      Pointer.button(self)
      accent = app.palette.accent
      observation = StateObservation(value: { [weak self] in self?.app.palette.accent }, changed: { [weak self] _ in
        guard let self else { return }
        self.accent = self.app.palette.accent
        self.needsLayout = true
      })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let dark = ColorMath.isDark(appearance)
      circle.frame = bounds
      circle.cornerRadius = bounds.height / 2
      circle.isCircle = true
      // The accent's wash, and hovered a little more light: one layer of their sum (white over the wash).
      let wash = self.accent.opacity(0.22)
      circle.washColor = hovering ? NSColor.white.opacity(dark ? 0.08 : 0.3).flattened(over: wash) : wash
      if let image = SymbolImages.image(symbol, pointSize: 12, weight: .bold, color: self.accent, appearance: appearance,
                                       scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: arrow)
        arrow.bounds = CGRect(origin: .zero, size: image.size)
        arrow.position = CGPoint(x: bounds.midX, y: bounds.midY)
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

/// The Update ready card's icon (Updates/UpdateReadyIcon.swift's `UpdateReadyIcon`, in Core Animation): a Fig browser
/// window with a Mandarin page behind it and a Mandarin badge with a white arrow on its corner, drawn from the same
/// 64-point sketch at 19 / 52 (a 19 × 14.6 pt box; the badge reaches past its top-right corner). Played: after `lead`,
/// the page tilts out from behind the window (0.6 s, snappy and bouncy springs), then the badge pops onto the corner
/// (to 1.2 and back, 0.75–1.2 s), then the arrow hops up in it and shows (1.15–1.6 s). Reduce Motion shows it at rest.
@MainActor
final class UpdateReadyIcon: NSView {
  private static let scale: CGFloat = 19 / 52
  static let size = CGSize(width: 52 * scale, height: 40 * scale)

  /// Where its box's top goes in a row `height` tall: the box (19 × 14.6 pt) centered in the row on a whole pixel, and
  /// the canvas it draws in (the box and the badge's room, 54 sketch points tall) put on the box's bottom and on a
  /// pixel of its own; the sketch's y 12 is then 14 sketch points under the canvas's top. (Centered unrounded, the
  /// drawing sat 0.08 pt low, every edge blended; measured 20 Nov.)
  static func sketchTop(inRowOf height: CGFloat, scale pixels: CGFloat) -> CGFloat {
    let boxTop = Pixel.round((height - size.height) / 2, scale: pixels)
    let canvasTop = Pixel.round(boxTop + size.height - 54 * scale, scale: pixels)
    return canvasTop + 14 * scale
  }
  private let page = StillShapeLayer()
  private let windowShape = StillShapeLayer()
  private let dots = StillShapeLayer()
  private let pane = StillShapeLayer()
  private let badge = StillLayer()
  private let circle = StillShapeLayer()
  private let arrowLayer = StillShapeLayer()

  // The catalog's mandarin and fig, their light values, blended unclamped (Display P3).
  private static let mandarin = NSColor.composable(BrandColor.mandarin.nsColor(dark: false).cgColor)
  private static let fig = NSColor.composable(BrandColor.fig.nsColor(dark: false).cgColor)
  private static let paper = CGColor(gray: 0.984, alpha: 1)

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = false
    // Sketch points, y down, from the box's top left (sketch 6.5, 12).
    let s = Self.scale
    layer?.sublayerTransform = CATransform3DScale(CATransform3DMakeTranslation(-6.5 * s, -12 * s, 0), s, s, 1)
    for l in [page, windowShape, dots, pane, circle, arrowLayer] as [CAShapeLayer] {
      l.actions = ["path": NSNull(), "transform": NSNull(), "opacity": NSNull(), "position": NSNull(), "bounds": NSNull()]
      l.anchorPoint = .zero
      l.frame = CGRect(x: 0, y: 0, width: 64, height: 64)
    }
    badge.actions = ["transform": NSNull(), "position": NSNull(), "bounds": NSNull()]
    badge.anchorPoint = .zero
    badge.frame = CGRect(x: 0, y: 0, width: 64, height: 64)
    page.path = Self.pagePath
    page.fillColor = Self.mandarin
    windowShape.path = Self.windowPath
    windowShape.fillColor = Self.fig
    let dotsPath = CGMutablePath()
    for (x, y) in [(14.29, 22.07), (19.76, 21.56), (25.28, 20.97)] {
      dotsPath.addEllipse(in: CGRect(x: x - 1.875, y: y - 1.875, width: 3.75, height: 3.75))
    }
    dots.path = dotsPath
    dots.fillColor = Self.paper
    pane.path = Self.panePath
    pane.fillColor = Self.paper
    circle.path = CGPath(ellipseIn: CGRect(x: 36.5, y: 2.5, width: 27, height: 27), transform: nil)
    circle.fillColor = Self.mandarin
    circle.strokeColor = Self.paper
    circle.lineWidth = 3
    let arrow = CGMutablePath()
    arrow.move(to: CGPoint(x: 50, y: 22.5))
    arrow.addLine(to: CGPoint(x: 50, y: 10))
    arrow.move(to: CGPoint(x: 44.6, y: 15.2))
    arrow.addLine(to: CGPoint(x: 50, y: 9.8))
    arrow.addLine(to: CGPoint(x: 55.4, y: 15.2))
    arrowLayer.path = arrow
    arrowLayer.fillColor = nil
    arrowLayer.strokeColor = NSColor.white.cgColor
    arrowLayer.lineWidth = 4.2
    arrowLayer.lineCap = .round
    arrowLayer.lineJoin = .round
    for l in [page, windowShape, dots, pane] { layer?.addSublayer(l) }
    badge.addSublayer(circle)
    badge.addSublayer(arrowLayer)
    layer?.addSublayer(badge)
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// The Mandarin badge with its arrow: off for Check for updates' own answers (Checking…, You're up to date, Couldn't
  /// check), which show the plain window (`UpdateCardState.showsUpdateBadge`).
  var showsBadge = true {
    didSet {
      guard showsBadge != oldValue else { return }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      badge.isHidden = !showsBadge
      if !showsBadge { for l in [page, badge, arrowLayer] as [CALayer] { l.removeAllAnimations() } }
      CATransaction.commit()
    }
  }

  /// Plays it once, the page moving `lead` seconds from now.
  func play(lead: Double) {
    guard showsBadge, AnimationPolicy.app.enabled, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
    let wait = max(lead, 0.001)
    let total = wait + 1.6
    let fps = 120.0
    let count = Int((total * fps).rounded(.up)) + 1
    let times = (0..<count).map { min(1, Double($0) / fps / total) }
    func at(_ k: Int) -> Double { Double(k) / fps }
    // The page: −12 → 0 and −16° → 0 from `wait`, on snappy (+0.12) and bouncy (+0.1) springs over 0.6 s.
    let pageValues: [NSValue] = (0..<count).map { k in
      let t = at(k) - wait
      let offset = t <= 0 ? -12 : Self.spring(from: -12, t: min(t, 0.6), response: 0.5, damping: 1 - 0.27)
      let tilt = t <= 0 ? -16 : Self.spring(from: -16, t: min(t, 0.6), response: 0.5, damping: 1 - 0.4)
      var m = CATransform3DMakeTranslation(offset + 42.3, 49, 0)
      m = CATransform3DRotate(m, tilt * .pi / 180, 0, 0, 1)
      m = CATransform3DTranslate(m, -42.3, -49, 0)
      return NSValue(caTransform3D: m)
    }
    // The badge: 0.01 until wait + 0.75, a cubic up to 1.2 (0.28 s) and back to 1 (0.17 s), about its center (50, 16).
    let badgeValues: [NSValue] = (0..<count).map { k in
      let scale = Self.cubic(at(k), [(0, 0.01), (wait + 0.75, 0.01), (wait + 1.03, 1.2), (wait + 1.2, 1)])
      var m = CATransform3DMakeTranslation(50, 16, 0)
      m = CATransform3DScale(m, scale, scale, 1)
      m = CATransform3DTranslate(m, -50, -16, 0)
      return NSValue(caTransform3D: m)
    }
    // The arrow: 7 below until wait + 1.15, up past its place (−2.5, 0.3 s) and back (0.15 s); in over 0.18 s.
    let arrowValues: [NSValue] = (0..<count).map { k in
      NSValue(caTransform3D: CATransform3DMakeTranslation(0, Self.cubic(at(k), [(0, 7), (wait + 1.15, 7), (wait + 1.45, -2.5), (wait + 1.6, 0)]), 0))
    }
    let opacityValues: [Double] = (0..<count).map { k in
      let t = at(k) - (wait + 1.15)
      return t <= 0 ? 0 : min(1, t / 0.18)
    }
    func run(_ layer: CALayer, _ keyPath: String, _ values: [Any]) {
      let animation = CAKeyframeAnimation(keyPath: keyPath)
      animation.values = values
      animation.keyTimes = times.map { NSNumber(value: $0) }
      // Built in the designed seconds, played at the app's length (`Motion`): the lead, the springs (their response and
      // their keyframe) and every mark shorter by the same share.
      animation.duration = Motion.duration(total)
      animation.calculationMode = .linear
      layer.add(animation, forKey: "dew.play.\(keyPath)")
    }
    run(page, "transform", pageValues)
    run(badge, "transform", badgeValues)
    run(arrowLayer, "transform", arrowValues)
    run(arrowLayer, "opacity", opacityValues)
  }

  /// A spring from `from` to 0 at rest, `t` seconds in (SwiftUI's response and damping fraction).
  private static func spring(from: Double, t: Double, response: Double, damping: Double) -> Double {
    let w0 = 2 * .pi / response
    let zeta = damping
    let wd = w0 * (1 - zeta * zeta).squareRoot()
    return from * exp(-zeta * w0 * t) * (cos(wd * t) + zeta * w0 / wd * sin(wd * t))
  }

  /// Through `points` (time, value): held flat before the first move, Catmull-Rom between the moving ones. That is
  /// SwiftUI's own rule (`CubicKeyframe`'s documentation): adjacent cubic keyframes make a Catmull-Rom spline, and one after
  /// a linear keyframe starts at that segment's end velocity (0 here, a hold); each key's velocity is its neighbors'
  /// difference over their time apart. The last key's end velocity, which SwiftUI doesn't document, is 0 here.
  private static func cubic(_ t: Double, _ points: [(Double, Double)]) -> Double {
    guard let first = points.first, let last = points.last else { return 0 }
    if t <= points[1].0 { return first.1 }
    if t >= last.0 { return last.1 }
    var i = 1
    while i < points.count - 1, t > points[i + 1].0 { i += 1 }
    let p0 = points[max(1, i - 1)], p1 = points[i], p2 = points[min(points.count - 1, i + 1)], p3 = points[min(points.count - 1, i + 2)]
    let u = (t - p1.0) / max(1e-9, p2.0 - p1.0)
    // Tangents scaled to the segment (a non-uniform Catmull-Rom), flat at the hold and the end.
    let m1 = i == 1 ? 0 : (p2.1 - p0.1) / max(1e-9, p2.0 - p0.0) * (p2.0 - p1.0)
    let m2 = i + 1 >= points.count - 1 ? 0 : (p3.1 - p1.1) / max(1e-9, p3.0 - p1.0) * (p2.0 - p1.0)
    let u2 = u * u, u3 = u2 * u
    return (2 * u3 - 3 * u2 + 1) * p1.1 + (u3 - 2 * u2 + u) * m1 + (-2 * u3 + 3 * u2) * p2.1 + (u3 - u2) * m2
  }

  private enum Segment {
    case line(CGFloat, CGFloat)
    case curve(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)
  }

  private static func sketch(start: (CGFloat, CGFloat), _ segments: [Segment]) -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: start.0, y: start.1))
    for segment in segments {
      switch segment {
      case let .line(x, y): p.addLine(to: CGPoint(x: x, y: y))
      case let .curve(x, y, x1, y1, x2, y2):
        p.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: x1, y: y1), control2: CGPoint(x: x2, y: y2))
      }
    }
    p.closeSubpath()
    return p
  }

  private static let pagePath = sketch(start: (57.01, 26.42), [
    .curve(55.522, 39.71, 56.882, 29.068, 56.242, 33.164), .curve(54.634, 44.158, 55.322, 41.422, 55.066, 42.982),
    .curve(47.138, 49.214, 53.338, 47.606, 50.49, 49.278), .line(42.33, 49.054), .line(49.066, 17.674),
    .curve(57.01, 26.426, 54.538, 17.898, 57.218, 21.714),
  ])

  private static let windowPath = sketch(start: (52.34, 37.39), [
    .curve(51.908, 42.766, 52.476, 39.454, 52.38, 41.246), .curve(43.076, 49.03, 50.74, 46.63, 47.284, 48.934),
    .curve(17.966, 50.038, 34.636, 49.246, 25.566, 49.67), .curve(8.486, 41.478, 12.942, 50.286, 9.102, 47.15),
    .curve(7.558, 28.948, 8.15, 38.406, 7.838, 33.134), .curve(7.918, 22.924, 7.406, 26.596, 7.502, 24.604),
    .curve(15.982, 15.82, 8.974, 18.676, 11.878, 16.196), .curve(40.602, 13.916, 23.638, 15.1, 34.232, 14.244),
    .curve(45.954, 14.74, 42.794, 13.804, 44.554, 14.06), .curve(50.866, 21.796, 48.626, 16.012, 50.234, 18.524),
    .curve(51.738, 29.972, 51.282, 23.948, 51.482, 26.756), .curve(52.346, 37.388, 51.938, 32.54, 52.202, 35.26),
  ])

  private static let panePath = sketch(start: (48.98, 39.06), [
    .curve(43.356, 45.452, 49.236, 42.78, 46.62, 45.34), .curve(17.496, 46.676, 34.772, 45.82, 23.626, 46.556),
    .curve(11.848, 41.332, 14.496, 46.748, 12.12, 44.46), .curve(11.016, 31.132, 11.584, 38.004, 11.232, 33.692),
    .curve(14.8, 27.156, 10.8, 28.516, 11.936, 27.412), .curve(43.59, 24.9, 23.688, 26.38, 37.44, 25.268),
    .curve(48.166, 28.556, 46.734, 24.7, 47.982, 25.676), .curve(48.974, 39.056, 48.374, 32.204, 48.75, 36.124),
  ])
}
