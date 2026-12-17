import AppKit
import DewCore

// A page's preview card (`PageHoverCardBubble`, `PageHoverCardBody` and `measure`, in AppKit). The controller (when it
// shows, where, the glide and the window's fade) is in PageHoverCardController.swift.
//
// The bubble fills the card's window 8 pt in (`PageHoverCardMetrics.pad`), at a floating card's corner (11 pt on macOS
// 26's 16 pt window): the tooltips' background (`DewToolTipBackground`, as `ToolTipBubble` draws it): on the glass
// frame, Apple's glass with the frame color at the glass fill (the Ink fill in a private window); else the frame
// color with a 0.5 pt primary 30 % hairline; the page rows' emboss on both. The body, clipped to the card's shape, 240
// pt wide: the picture from the page's top, 6 pt in, 228 pt wide, at most 142 pt tall, its corners concentric with the
// card's (the card's less 6, at least 2), the page's background (else primary 6 %) until it's decoded, then the picture
// filling it from its top, a 0.5 pt primary 10 % line inside its edge; then 10 pt in (8 under a picture), 2 pt apart:
// the title (13 pt, primary, up to 3 lines, cut at the end), "site · when" (11 pt, secondary, the dot primary 35 %, one
// line cut in the middle), and the state's symbol (12 pt) 5 pt before its word (11 pt), secondary, 2 pt further down.
// The next row's content fades in (ease-out 0.12 s) as the card moves over and the last row's goes at once; the picture
// fades in once decoded.

extension PageHoverCardController {
  /// The card's view for its window; `resized` hears its content's size as it changes.
  func makeCardContent(resized: @escaping @MainActor (CGSize) -> Void) -> NSView {
    PageHoverCardView(controller: self, resized: resized)
  }

  /// A change to the card's content that fades in (the next row's content as the card moves over, the picture once it's
  /// decoded): made under the fade's animation, the app's transaction (`AnimationTransaction`), which the card's
  /// observation hands its next update.
  func fadeCardContent(_ change: () -> Void) {
    AnimationTransaction.with(Animation.easeOut(duration: PageHoverCardTiming.fadeIn)) { change() }
  }

  /// The card's size for `info`, as it's drawn (the picture's slot is the same with or without the picture decoded).
  func measureCard(_ info: PageHoverCardInfo, cornerRadius: CGFloat) -> CGSize {
    PageHoverCardBody.measure(info, cornerRadius: cornerRadius)
  }
}

/// The card in its window (`PageHoverCardBubble`): the background filling the window less the shadow's room, the body on
/// it from its top, clipped to the card's shape. Hidden from accessibility: it's information, not a control.
@MainActor
final class PageHoverCardView: NSView {
  private typealias M = PageHoverCardMetrics
  private weak var controller: PageHoverCardController?
  private let resized: @MainActor (CGSize) -> Void
  private let background = PageHoverCardBackground()
  private let clip = Flipped()
  private var shownBody: PageHoverCardBody?
  /// The body's size as last reported (`onGeometryChange`).
  private var reported: CGSize?
  private var radius = M.cornerRadius(windowCornerRadius: ShellGeometry.defaultWindowCornerRadius)
  private var look = NSAppearance(named: .aqua)!
  /// The palette's part of the background, kept by `update` (from the observation): `layout()` reads only this.
  private var ground = PageHoverCardBackground.Look()
  private var observation: StateObservation?

  init(controller: PageHoverCardController, resized: @escaping @MainActor (CGSize) -> Void) {
    self.controller = controller
    self.resized = resized
    super.init(frame: .zero)
    wantsLayer = true
    layerUsesCoreImageFilters = true
    addSubview(background)
    clip.wantsLayer = true
    clip.clipsToBounds = true
    clip.layer?.masksToBounds = true
    clip.layer?.cornerCurve = .continuous
    addSubview(clip)
    setAccessibilityElement(false)
    observation = StateObservation(read: { [weak self] in self?.readState() }, changed: { [weak self] motion in self?.update(motion: motion) })
    update(motion: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  // `.accessibilityHidden(true)`.
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { [] }

  /// What the card shows: the model's page and picture, the page's own state (its title, address, sound…), the palette
  /// and the window's corner.
  private func readState() {
    guard let controller else { return }
    let app = controller.app
    let palette = app.palette
    _ = palette.resolvedColorScheme
    _ = palette.glassFrame
    _ = palette.background
    _ = palette.incognito
    _ = app.layout.windowCornerRadius
    _ = controller.model.image
    _ = controller.model.sideImage
    if let tab = controller.model.tab {
      _ = Self.info(tab, side: controller.model.side, app: app)
    }
  }

  /// The card's facts (`PageHoverCardBubble`): a pair's row's card has its side page's too.
  private static func info(_ tab: BrowserTab, side: BrowserTab?, app: AppState) -> PageHoverCardInfo {
    PageHoverCardInfo(tab: tab, app: app, picture: PageHoverCardController.cardPicture(of: tab, app: app), side: side,
                      sidePicture: side.flatMap { PageHoverCardController.cardPicture(of: $0, app: app) })
  }

  /// `motion`: the animation the change was made under (`fadeCardContent`'s fade), nil for none.
  private func update(motion: Animation?) {
    guard let controller else { return }
    let app = controller.app
    let dark = app.palette.resolvedColorScheme == .dark
    look = NSAppearance(named: dark ? .darkAqua : .aqua)!
    if appearance?.name != look.name { appearance = look }
    ground = PageHoverCardBackground.Look(app.palette)
    radius = M.cornerRadius(windowCornerRadius: app.layout.windowCornerRadius)
    layOutCard()
    guard let tab = controller.model.tab else {
      // The view goes at once (`removal: .identity`).
      shownBody?.removeFromSuperview()
      shownBody = nil
      reported = nil
      return
    }
    let side = controller.model.side
    let info = Self.info(tab, side: side, app: app)
    let scale = window?.backingScaleFactor ?? 2
    let pages = side.map { (main: tab, side: $0) }
    let body: PageHoverCardBody
    if let shown = shownBody, shown.tabID == tab.id {
      body = shown
      body.show(info, image: controller.model.image, sideImage: controller.model.sideImage, pages: pages, app: app,
                cornerRadius: radius, appearance: look, scale: scale, fade: motion)
    } else {
      // `.id(tab.id)`: another page's content is a new view; the last one's goes at once, this one fades in under the
      // change's animation (`insertion: .opacity`), its picture with it.
      shownBody?.removeFromSuperview()
      body = PageHoverCardBody(tabID: tab.id)
      body.show(info, image: controller.model.image, sideImage: controller.model.sideImage, pages: pages, app: app,
                cornerRadius: radius, appearance: look, scale: scale, fade: nil)
      clip.addSubview(body)
      shownBody = body
      reported = nil
      if let motion, let layer = body.layer {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        CATransaction.commit()
        LayerMotion.set(layer, "opacity", to: 1, animation: motion, gated: false)
      }
    }
    body.frame.origin = .zero
    let size = CGSize(width: M.width, height: body.height)
    if size != reported {
      reported = size
      resized(size)
    }
  }

  override func layout() {
    super.layout()
    layOutCard()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    // The state's symbol at this screen's scale.
    update(motion: nil)
  }

  /// The card in the window, the room for the emboss's shadow around it.
  private func layOutCard() {
    let card = CGRect(x: M.pad, y: M.pad, width: max(0, bounds.width - 2 * M.pad), height: max(0, bounds.height - 2 * M.pad))
    background.frame = bounds
    background.show(card: card, radius: radius, look: ground, appearance: look)
    clip.frame = card
    clip.layer?.cornerRadius = radius
  }

  private final class Flipped: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }
}

/// The bubble's background (`DewToolTipBackground(cornerRadius:)`, as `ToolTipBubble` draws it): on the glass frame,
/// the frame's glass with the frame color at the glass fill (the Ink fill in a private window); else the frame color
/// with a 0.5 pt primary 30 % hairline inside its edge; the page rows' emboss on both.
@MainActor
final class PageHoverCardBackground: NSView {
  private var glass: GlassView?
  /// Apple's thin edge line over the glass's fill (`maxGlassRim`); our glass only.
  private var rim: MaxGlassRimView?
  private let fill = StillLayer()
  private let hairline = StillShapeLayer()
  private let emboss = Emboss()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layerUsesCoreImageFilters = true
    hairline.fillColor = nil
    hairline.lineWidth = 0.5
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// The palette's part of it: kept by its card from the card's observation, so a layout reads no app state.
  struct Look: Equatable {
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

  /// The background on `card` (in this view's top-down coordinates).
  func show(card: CGRect, radius: CGFloat, look palette: Look, appearance: NSAppearance) {
    let empty = card.width <= 0 || card.height <= 0
    isHidden = empty
    guard !empty else { return }
    let dark = ColorMath.isDark(appearance)
    let color = palette.background
    if palette.glassFrame {
      let glassView = glass ?? {
        let view = GlassView()
        let fillView = GlassFillView()
        fillView.wantsLayer = true
        fillView.autoresizingMask = [.width, .height]
        view.contentView = fillView
        addSubview(view, positioned: .below, relativeTo: nil)
        glass = view
        return view
      }()
      glassView.frame = card
      glassView.cornerRadius = radius
      if let fillView = glassView.contentView {
        fillView.frame = glassView.bounds
        // The opacity in the color.
        let fillOpacity = palette.incognito ? InkGlass.glassFillOpacity : Palette.glassFillOpacity(dark: dark)
        fillView.layer?.backgroundColor = color.opacity(fillOpacity).cgColor(in: appearance)
        fillView.alphaValue = 1
      }
      fill.removeFromSuperlayer()
      hairline.removeFromSuperlayer()
      let rimView = rim ?? MaxGlassRimView()
      if rim == nil { addSubview(rimView, positioned: .above, relativeTo: glassView); rim = rimView }
      rimView.frame = card
      rimView.shape = { Shapes.continuous($0, radius: radius) }
    } else {
      glass?.removeFromSuperview()
      glass = nil
      rim?.removeFromSuperview()
      rim = nil
      fill.frame = card
      fill.cornerRadius = radius
      fill.cornerCurve = .continuous
      fill.backgroundColor = color.cgColor(in: appearance)
      hairline.frame = bounds
      hairline.path = Shapes.continuous(card.insetBy(dx: 0.25, dy: 0.25), radius: radius - 0.25)
      hairline.strokeColor = NSColor.labelColor.opacity(0.3).cgColor(in: appearance)
      if fill.superlayer == nil { layer?.insertSublayer(fill, at: 0) }
      if hairline.superlayer == nil { layer?.addSublayer(hairline) }
    }
    if emboss.shadow.superlayer == nil { layer?.insertSublayer(emboss.shadow, at: 0) }
    if emboss.light.superlayer == nil { layer?.addSublayer(emboss.light) }
    // Over the glass's own layer (still under the body, a view after this one).
    emboss.light.zPosition = 5
    emboss.update(rect: card, cornerRadius: radius, dark: dark, isOn: true)
  }
}

/// The card's content (`PageHoverCardBody`): the picture, then the title, "site · when" and the state's word, at the
/// card's width; its height is what it lays out (`height`), the same as `measure` gives.
@MainActor
final class PageHoverCardBody: NSView {
  private typealias M = PageHoverCardMetrics
  /// The page it shows (`.id(tab.id)`).
  let tabID: UUID
  private(set) var height: CGFloat = 0
  /// The picture's slot (a pair's card: the main page's), and the side page's beside it.
  private let tile = PictureTile()
  private var sideTile: PictureTile?
  private let title = WrapLabel(wrappingLabelWithString: "")
  /// A pair's card: the side page's title and site under its picture (the main page's are `title` and `subtitle`).
  private var sideTitle: WrapLabel?
  private var sideSubtitle: Label?
  private let subtitle = Label(labelWithString: "")
  private let stateIcon = StillLayer()
  private let stateText = Label(labelWithString: "")
  /// "In Work" (`PageHoverCardInfo.profile`), a line like the state's, before it.
  private let profileIcon = StillLayer()
  private let profileText = Label(labelWithString: "")

  init(tabID: UUID) {
    self.tabID = tabID
    super.init(frame: CGRect(x: 0, y: 0, width: M.width, height: 0))
    wantsLayer = true
    tile.add(to: self)
    layer?.addSublayer(stateIcon)
    layer?.addSublayer(profileIcon)
    DewType.track(title, 13)
    title.textColor = .labelColor
    title.isSelectable = false
    title.maximumNumberOfLines = M.titleLines
    title.lineBreakMode = .byWordWrapping
    title.cell?.truncatesLastVisibleLine = true
    title.preferredMaxLayoutWidth = M.width - 2 * M.textInset
    DewType.track(subtitle, 11)
    subtitle.maximumNumberOfLines = 1
    subtitle.lineBreakMode = .byTruncatingMiddle
    for label in [stateText, profileText] {
      DewType.track(label, 11)
      label.textColor = .secondaryLabelColor
      label.maximumNumberOfLines = 1
      label.lineBreakMode = .byTruncatingTail
    }
    for label in [title, subtitle, stateText, profileText] as [NSTextField] { addSubview(label) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// The card's size for `info`, as it's drawn (`PageHoverCardBody.measure`): its laid-out height, rounded up.
  static func measure(_ info: PageHoverCardInfo, cornerRadius: CGFloat) -> CGSize {
    let body = PageHoverCardBody(tabID: UUID())
    body.show(info, image: nil, sideImage: nil, pages: nil, app: nil, cornerRadius: cornerRadius,
              appearance: NSAppearance(named: .aqua)!, scale: 2, fade: nil)
    return CGSize(width: M.width, height: body.height.rounded(.up))
  }

  /// Lays out `info` (and `image` in the picture's slot once decoded; a pair's card, `sideImage` in the side page's);
  /// `fade`: a picture that comes now fades in on it. `pages`: a pair's two pages, for the icon of one without a picture
  /// (none when measuring).
  func show(_ info: PageHoverCardInfo, image: CGImage?, sideImage: CGImage?, pages: (main: BrowserTab, side: BrowserTab)?,
            app: AppState?, cornerRadius: CGFloat, appearance: NSAppearance, scale: CGFloat, fade: Animation?) {
    if let side = info.side {
      showSplit(info, side: side, image: image, sideImage: sideImage, pages: pages, app: app, cornerRadius: cornerRadius,
                appearance: appearance, scale: scale, fade: fade)
      return
    }
    sideTile?.hide()
    sideTitle?.isHidden = true
    sideSubtitle?.isHidden = true
    DewType.track(title, 13)
    title.maximumNumberOfLines = M.titleLines
    let textWidth = M.width - 2 * M.textInset
    title.preferredMaxLayoutWidth = textWidth
    var y: CGFloat
    // The picture first, then the title under it.
    if let pictureHeight = info.pictureHeight {
      let rect = CGRect(x: M.pictureInset, y: M.pictureInset, width: M.pictureWidth, height: pictureHeight)
      tile.show(rect, picture: true, background: info.pictureBackground, image: image, page: nil, app: app,
                radius: M.pictureCornerRadius(cardCornerRadius: cornerRadius), appearance: appearance, fade: fade)
      y = rect.maxY + M.textInset - 2
    } else {
      tile.hide()
      y = M.textInset
    }
    // The title: up to three lines, cut at the end of the last.
    title.stringValue = info.title
    let titleHeight = ceil(title.sizeThatFits(NSSize(width: textWidth + 4, height: .greatestFiniteMagnitude)).height)
    title.frame = CGRect(x: M.textInset - 2, y: y, width: textWidth + 4, height: titleHeight)
    y += titleHeight
    // "site · when": one line, cut in the middle.
    if let text = Self.subtitle(info) {
      subtitle.isHidden = false
      subtitle.attributedStringValue = text
      let subtitleHeight = ceil(subtitle.intrinsicContentSize.height)
      y += 2
      subtitle.frame = CGRect(x: M.textInset - 2, y: y, width: textWidth + 4, height: subtitleHeight)
      y += subtitleHeight
    } else {
      subtitle.isHidden = true
    }
    // The page's own profile, then its state: a symbol and words each, 2 pt further down (`HStack(spacing: 5)`, centered
    // on each other).
    y = line(info.profile.map { ("person.crop.circle", $0) }, icon: profileIcon, text: profileText, y: y, appearance: appearance, scale: scale)
    y = line(info.state.map { ($0.symbol, $0.text) }, icon: stateIcon, text: stateText, y: y, appearance: appearance, scale: scale)
    y += M.textInset
    height = y
    setFrameSize(CGSize(width: M.width, height: y))
  }

  /// One line under the subtitle, 4 pt below what's above: `shown`'s symbol (12 pt) and words (11 pt), secondary; hidden
  /// without one. Returns where the next one starts.
  private func line(_ shown: (symbol: String, text: String)?, icon: StillLayer, text: Label, y: CGFloat, appearance: NSAppearance,
                    scale: CGFloat) -> CGFloat {
    guard let shown else {
      text.isHidden = true
      icon.isHidden = true
      icon.contents = nil
      return y
    }
    var y = y
    text.isHidden = false
    text.stringValue = shown.text
    let image = SymbolImages.image(shown.symbol, pointSize: DewType.icon(12), color: .secondaryLabelColor, appearance: appearance, scale: scale)
    let iconSize = image?.size ?? .zero
    let textSize = text.intrinsicContentSize
    let rowHeight = max(ceil(textSize.height), iconSize.height)
    y += 2 + 2
    icon.isHidden = image == nil
    icon.contents = image?.image
    icon.contentsScale = image?.scale ?? scale
    icon.frame = CGRect(x: M.textInset, y: y + (rowHeight - iconSize.height) / 2, width: iconSize.width, height: iconSize.height)
    let textX = M.textInset + iconSize.width + (image == nil ? 0 : 5)
    text.frame = CGRect(x: textX - 2, y: y + (rowHeight - textSize.height) / 2,
                        width: max(0, min(textSize.width, M.width - M.textInset - textX + 4)), height: textSize.height)
    return y + rowHeight
  }

  /// A pair's card (`PageHoverCardBody.split`): the two pictures side by side (one without a picture shows its icon,
  /// 32 pt, on the card's faint tile), each page's title (12 pt, two lines) and site (11 pt, secondary, cut in the middle)
  /// under its own, as the split screen shows them. No "when" and no state line.
  private func showSplit(_ info: PageHoverCardInfo, side: PageHoverCardInfo.Side, image: CGImage?, sideImage: CGImage?,
                         pages: (main: BrowserTab, side: BrowserTab)?, app: AppState?, cornerRadius: CGFloat,
                         appearance: NSAppearance, scale: CGFloat, fade: Animation?) {
    subtitle.isHidden = true
    stateText.isHidden = true
    stateIcon.isHidden = true
    stateIcon.contents = nil
    profileText.isHidden = true
    profileIcon.isHidden = true
    profileIcon.contents = nil
    let radius = M.pictureCornerRadius(cardCornerRadius: cornerRadius)
    var y = M.textInset
    let right = sideTile ?? {
      let made = PictureTile()
      made.add(to: self)
      sideTile = made
      return made
    }()
    if let height = info.splitPictureHeight {
      let w = M.splitPictureWidth
      tile.show(CGRect(x: M.pictureInset, y: M.pictureInset, width: w, height: height), picture: info.mainHasPicture || pages == nil,
                background: info.pictureBackground, image: image, page: pages?.main, app: app, radius: radius,
                appearance: appearance, fade: fade)
      right.show(CGRect(x: M.pictureInset + w + M.splitGap, y: M.pictureInset, width: w, height: height),
                 picture: info.sideHasPicture || pages == nil, background: side.pictureBackground, image: sideImage,
                 page: pages?.side, app: app, radius: radius, appearance: appearance, fade: fade)
      y = M.pictureInset + height + M.textInset - 2
    } else {
      tile.hide()
      right.hide()
    }
    // Two columns, `M.splitGap + 2 × (textInset − pictureInset)` apart: each under its picture.
    let spacing = M.splitGap + 2 * (M.textInset - M.pictureInset)
    let column = (M.width - 2 * M.textInset - spacing) / 2
    let sideTitle = self.sideTitle ?? {
      let label = WrapLabel(wrappingLabelWithString: "")
      label.isSelectable = false
      label.lineBreakMode = .byWordWrapping
      label.cell?.truncatesLastVisibleLine = true
      label.textColor = .labelColor
      addSubview(label)
      self.sideTitle = label
      return label
    }()
    let sideSubtitle = self.sideSubtitle ?? {
      let label = Label(labelWithString: "")
      DewType.track(label, 11)
      label.textColor = .secondaryLabelColor
      label.maximumNumberOfLines = 1
      label.lineBreakMode = .byTruncatingMiddle
      addSubview(label)
      self.sideSubtitle = label
      return label
    }()
    var bottom = y
    for (x, label, site, text, siteText) in [(M.textInset, title, subtitle, info.title, info.site),
                                             (M.textInset + column + spacing, sideTitle, sideSubtitle as Label, side.title, side.site)] {
      label.isHidden = false
      DewType.track(label, 12)
      label.maximumNumberOfLines = 2
      label.preferredMaxLayoutWidth = column
      label.stringValue = text
      let th = ceil(label.sizeThatFits(NSSize(width: column + 4, height: .greatestFiniteMagnitude)).height)
      label.frame = CGRect(x: x - 2, y: y, width: column + 4, height: th)
      var columnBottom = y + th
      if let siteText {
        site.isHidden = false
        site.attributedStringValue = NSAttributedString(string: siteText, attributes: [
          .font: DewType.font(11), .foregroundColor: NSColor.secondaryLabelColor,
        ])
        site.lineBreakMode = .byTruncatingMiddle
        let sh = ceil(site.intrinsicContentSize.height)
        site.frame = CGRect(x: x - 2, y: columnBottom + 2, width: column + 4, height: sh)
        columnBottom += 2 + sh
      } else {
        site.isHidden = true
      }
      bottom = max(bottom, columnBottom)
    }
    height = bottom + M.textInset
    setFrameSize(CGSize(width: M.width, height: height))
  }

  /// One picture's slot (`PageHoverCardBody.picture` / `.tile`): clipped to its shape, the page's background (else
  /// primary 6 %) until its picture is decoded, the picture filling it from its top left once it is, a 0.5 pt primary
  /// 10 % line inside its edge; in a pair's card, a page without a picture shows its icon, large, on the faint tile.
  @MainActor
  private final class PictureTile {
    let slot = StillLayer()
    let picture = StillLayer()
    let edge = StillShapeLayer()
    private var icon: Favicon?
    private weak var host: NSView?
    private var shownImage: CGImage?

    init() {
      slot.masksToBounds = true
      slot.cornerCurve = .continuous
      slot.addSublayer(picture)
      picture.contentsGravity = .resize
      picture.minificationFilter = .trilinear
      picture.magnificationFilter = .linear
      picture.isHidden = true
      edge.fillColor = nil
      edge.lineWidth = 0.5
    }

    func add(to view: NSView) {
      host = view
      view.layer?.addSublayer(slot)
      view.layer?.addSublayer(edge)
    }

    func hide() {
      slot.isHidden = true
      edge.isHidden = true
      icon?.isHidden = true
      show(nil, in: .zero, fade: nil)
    }

    /// In `rect`: the picture (`picture`) or, without one, `page`'s icon.
    func show(_ rect: CGRect, picture showsPicture: Bool, background: RGBA?, image: CGImage?, page: BrowserTab?, app: AppState?,
              radius: CGFloat, appearance: NSAppearance, fade: Animation?) {
      slot.isHidden = false
      edge.isHidden = false
      slot.frame = rect
      slot.cornerRadius = radius
      let backdrop = showsPicture
        ? background.map { NSColor(red: $0.r, green: $0.g, blue: $0.b, alpha: $0.a) } ?? NSColor.labelColor.opacity(0.06)
        : NSColor.labelColor.opacity(0.06)
      slot.backgroundColor = backdrop.cgColor(in: appearance)
      edge.frame = rect
      edge.path = Shapes.continuous(CGRect(origin: .zero, size: rect.size).insetBy(dx: 0.25, dy: 0.25), radius: radius - 0.25)
      edge.strokeColor = NSColor.labelColor.opacity(0.1).cgColor(in: appearance)
      if showsPicture {
        icon?.isHidden = true
        show(image, in: rect.size, fade: fade)
      } else {
        show(nil, in: .zero, fade: nil)
        if let page, let app, let host {
          let favicon = icon ?? {
            let made = Favicon(app: app)
            made.size = M.splitIconSize
            made.cornerRadius = 7
            host.addSubview(made)
            icon = made
            return made
          }()
          favicon.isHidden = false
          favicon.show(page, feed: nil)
          favicon.frame = CGRect(x: rect.midX - M.splitIconSize / 2, y: rect.midY - M.splitIconSize / 2,
                                 width: M.splitIconSize, height: M.splitIconSize)
        }
      }
    }

    /// The decoded picture filling its slot from its top left (`.aspectRatio(contentMode: .fill)`, `alignment:
    /// .topLeading`): as wide as the slot or as tall, whichever covers it; half a pair's card shows a page's left side,
    /// where its text starts. One that comes under `fade` fades in on it.
    private func show(_ image: CGImage?, in size: CGSize, fade: Animation?) {
      if let image, image.width > 0, image.height > 0 {
        let iw = CGFloat(image.width), ih = CGFloat(image.height)
        let s = max(size.width / iw, size.height / ih)
        picture.frame = CGRect(x: 0, y: 0, width: iw * s, height: ih * s)
      }
      guard image !== shownImage else { return }
      let appearing = shownImage == nil && image != nil
      shownImage = image
      picture.contents = image
      picture.isHidden = image == nil
      if appearing, let fade {
        picture.opacity = 0
        LayerMotion.set(picture, "opacity", to: 1, animation: fade, gated: false)
      } else {
        LayerMotion.stop(picture, "opacity")
        picture.opacity = 1
      }
    }
  }

  /// "site · when", the dot quieter than the two facts it splits (the folder peek's); nil without either.
  private static func subtitle(_ info: PageHoverCardInfo) -> NSAttributedString? {
    guard info.site != nil || info.when != nil else { return nil }
    let font = DewType.font(11)
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = .byTruncatingMiddle
    let fact: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph]
    let dot: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor.opacity(0.35), .paragraphStyle: paragraph]
    let text = NSMutableAttributedString()
    if let site = info.site { text.append(NSAttributedString(string: site, attributes: fact)) }
    if info.site != nil, info.when != nil { text.append(NSAttributedString(string: " · ", attributes: dot)) }
    if let when = info.when { text.append(NSAttributedString(string: when, attributes: fact)) }
    return text
  }
}
