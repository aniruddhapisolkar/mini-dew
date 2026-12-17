import AppKit
import CoreImage
import DewCore

/// A sheet over Settings (UI/Preferences/SettingsSheet.swift's `SettingsSheet`, in AppKit). Settings stays open under
/// it, blurred, dimmed and out of reach; closing
/// the sheet leaves Settings on the same tab. It's the one way Settings shows a sub-view: Waypoints,
/// Website data, Site Search, Agent access, and every question a Settings row asks. It's Settings' own layer
/// (`PreferencesView.present(sheet:)`), not a second modal in `ModalCenter`; Esc and a click on the window's backdrop
/// reach it first through `ModalCenter.childClickOut`.
@MainActor
struct SettingsSheet {
  enum Kind {
    /// A panel of rows: a title and ✕ on top, `content` under them (it scrolls itself when it needs to), then `footer`
    /// (its height at a width).
    case panel(title: String, content: NSView, footer: (view: NSView, height: (CGFloat) -> CGFloat)?)
    /// A confirmation, in the app's alert look. Like the alert it replaces, a click outside does nothing and Esc runs its
    /// Cancel button.
    case dialog(SensitiveOperation)
    /// Dew's sign-in card (`SignInModal`, with a close), as a sheet over Settings (Import stays its own window). Esc
    /// and a click outside close it.
    case signIn
    /// A card of its own in the app's dialog look (Change Name's `CommandDialogs.nameCard`), whose buttons close the
    /// sheet. Esc and a click outside close it, unless `holdsOpen` (a save under way).
    case card(NSView, holdsOpen: @MainActor () -> Bool)
  }

  let id: String
  let kind: Kind
  /// This presentation of the sheet (another of the same `id` is another token).
  let token = UUID()
  /// A gray line under the title: what the sheet is for (it was each sub-page's intro line).
  var subtitle: String?
  /// The sub-page it shows, for `dew ui state` (`ModalCenter.shownPreferencesCategory`).
  var category: PreferencesCategory?
  /// Runs after the sheet closes, however it closes (✕, Esc, a click outside, a dialog's button).
  var onClose: (() -> Void)?
  /// The sheet it was opened from (How Tidy sorts from Page features): closing this one shows that one again in its
  /// place, Settings staying blurred under them, instead of going back to the page.
  var back: (() -> SettingsSheet)?
  /// A panel as tall as its content (its height at the content's width) instead of the one size every panel has: Change
  /// plan's cards. Nil: `SettingsSheetMetrics.panelHeight`.
  var contentHeight: ((CGFloat) -> CGFloat)?
}

extension SettingsSheet {
  /// This sheet as tall as `page`'s content (at most Settings' height less 32 pt), laid out again when the page is built
  /// again (a switch adding or taking its nested rows).
  @MainActor
  func sized(to page: SettingsPage) -> SettingsSheet {
    var sheet = self
    sheet.contentHeight = { [weak page] width in page?.contentHeight(width: width) ?? 0 }
    page.sizeChanged = { [weak page] in
      var view = page?.superview
      while let v = view {
        v.needsLayout = true
        if v is SettingsSheetLayer { break }
        view = v.superview
      }
    }
    return sheet
  }
}

/// A sheet's content with a column down its left from the sheet's top (`SettingsPanelSheet.layout`): the column's width
/// (to where what's beside it starts, its gap included; 0: no column), and how far down the sheet's header reaches over
/// the rest (the content puts what's beside the column under it).
@MainActor
protocol SettingsSheetSideColumn: AnyObject {
  var sideColumnWidth: CGFloat { get }
  var headerHeight: CGFloat { get set }
}

/// `SettingsSheetMetrics`: every panel one size (as wide as Settings' cards, as tall as the page less 14 pt); Settings
/// behind a sheet blurred 7 pt and dimmed 12 %.
enum SettingsSheetMetrics {
  static let panelWidth: CGFloat = 744
  static let panelHeight: CGFloat = 456
  /// Settings' blur behind a sheet, live (Core Animation's gaussian filter) and in a still (Core Image's, on a Mac
  /// without the filter): the same radius looks the same in both, at 1x and at 2x (`ui/settings sheet motion*`).
  static let blurRadius: CGFloat = 7
  static let dimOpacity: CGFloat = 0.12
}

/// `PreferencesModalView`'s statics that shared code asks (DewCommands+Screen's `personsReading`): the tab a sub-page's
/// sheet opens over.
@MainActor
enum PreferencesModalView {
  /// The tab a sub-page's sheet opens over; nil, `category` is a tab of its own.
  static func sheetHost(_ category: PreferencesCategory) -> PreferencesCategory? {
    switch category {
    case .siteSearch: return .general
    case .websiteSettings(.manageWebsiteData): return .websiteSettings(.settings)
    case .agentAccess: return PreferencesCategory.agentAccessHost
    default: return nil
    }
  }
}

/// Waypoints' words (LinkRulesSection.swift's `LinkRulesCopy`): link rules are called waypoints.
enum LinkRulesCopy {
  static let title = "Waypoints"
  static let subtitle = "Send matching links from other apps to the workspace you pick."
  static let empty = "No waypoints yet. Add one below, or switch on “Remember” in a link’s mini-window."

  /// "None yet", "1 waypoint", "3 waypoints · 1 paused".
  static func summary(count: Int, paused: Int) -> String {
    guard count > 0 else { return "None yet" }
    let rules = count == 1 ? "1 waypoint" : "\(count) waypoints"
    return paused > 0 ? "\(rules) · \(paused) paused" : rules
  }

  @MainActor static func summary(_ context: any CommandContext) -> String {
    let archived = Set(context.archivedWorkspaces.map(\.id))
    return summary(count: context.linkRules.count, paused: context.linkRules.filter { archived.contains($0.workspaceID) }.count)
  }
}

/// A panel sheet (`SettingsPanelSheet`): the title (15 pt semibold) and its gray subtitle (12 pt), ✕ on the cards' right
/// edge, the content 20 pt in, the footer at the bottom 12 pt under it, 20 pt from the sheet's edge; on Settings' glass
/// with its outline, a primary 12 % edge and a soft shadow (black 25 %, 24 pt, 10 pt down).
@MainActor
final class SettingsPanelSheet: NSView {
  private let shadowLayer = StillShapeLayer()
  private let glass: PanelGlass
  /// `panelOverlay`'s clip, 1 pt in, as Settings' own (`PreferencesView.glassClip`).
  private let glassClip = NSView()
  private let edge = StillShapeLayer()
  private let title = Label(labelWithString: "")
  private let subtitle = WrapLabel(wrappingLabelWithString: "")
  private let close = CloseX(identifier: "preferences.sheet.close", plate: false)
  private let content: NSView
  private let footer: (view: NSView, height: (CGFloat) -> CGFloat)?
  private let contentHeight: ((CGFloat) -> CGFloat)?

  init(app: AppState, id: String, title: String, subtitle: String?, content: NSView,
       footer: (view: NSView, height: (CGFloat) -> CGFloat)?, contentHeight: ((CGFloat) -> CGFloat)? = nil, close: @escaping () -> Void) {
    glass = PanelGlass(app: app)
    self.content = content
    self.footer = footer
    self.contentHeight = contentHeight
    super.init(frame: CGRect(x: 0, y: 0, width: SettingsSheetMetrics.panelWidth, height: SettingsSheetMetrics.panelHeight))
    wantsLayer = true
    layer?.masksToBounds = false
    for l in [shadowLayer, edge] { l.actions = ["path": NSNull(), "shadowPath": NSNull(), "strokeColor": NSNull()] }
    layer?.addSublayer(shadowLayer)
    glass.cornerRadius = SettingsMetrics.sheetRadius
    glass.rimInset = 1
    glassClip.wantsLayer = true
    glassClip.layer?.masksToBounds = true
    glassClip.layer?.cornerCurve = .continuous
    glassClip.addSubview(glass)
    addSubview(glassClip)
    self.title.stringValue = title
    DewType.track(self.title, 15, weight: .semibold)
    self.title.setAccessibilityRole(.staticText)
    addSubview(self.title)
    self.subtitle.stringValue = subtitle ?? ""
    DewType.track(self.subtitle, 12)
    self.subtitle.isSelectable = false
    self.subtitle.isHidden = subtitle == nil
    addSubview(self.subtitle)
    self.close.action = close
    addSubview(content)
    // Over the content: a content with a side column (`SettingsSheetSideColumn`) runs from the sheet's top, under ✕.
    addSubview(self.close)
    if let footer { addSubview(footer.view) }
    edge.fillColor = nil
    edge.lineWidth = 1
    edge.zPosition = 6
    layer?.addSublayer(edge)
    ViewAnchors.tag(self, "preferences.sheet")
    ViewAnchors.tag(self, "preferences.sheet.\(id)")
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  /// The title's and subtitle's words from the content's left edge: a row's words' 14 pt.
  static let textInset: CGFloat = 14
  override var fittingSize: NSSize {
    let width = SettingsSheetMetrics.panelWidth
    guard let contentHeight else { return NSSize(width: width, height: SettingsSheetMetrics.panelHeight) }
    // The header as `layout()` places it, the content, then 20 pt to the edge (the footer's room when there is one).
    let inner = width - 40
    let footerHeight = footer.map { $0.height(inner) + 12 } ?? 0
    return NSSize(width: width, height: ceil(headerHeight(textWidth: inner - 24 - 10 - Self.textInset) + contentHeight(inner) + footerHeight + 20))
  }

  /// Where the content starts: the title over its subtitle, 16 pt down, at least the ✕'s 24 pt, then 12 pt.
  private func headerHeight(textWidth: CGFloat) -> CGFloat {
    var y = 16 + ceil(title.intrinsicContentSize.height)
    if !subtitle.isHidden {
      y += 3 + ceil(subtitle.sizeThatFits(NSSize(width: textWidth + 4, height: .greatestFiniteMagnitude)).height)
    }
    return max(y, 16 + 24) + 12
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let shape = Shapes.continuous(bounds, radius: SettingsMetrics.sheetRadius)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shadowLayer.frame = bounds
    shadowLayer.path = nil
    shadowLayer.shadowPath = shape
    shadowLayer.shadowColor = NSColor.black.cgColor
    shadowLayer.shadowOpacity = 0.25
    shadowLayer.shadowRadius = 24
    // 10 pt DOWN: this view is flipped, so its layer's y runs down (−10 drew it up).
    shadowLayer.shadowOffset = Shadow.offset(down: 10, for: shadowLayer)
    // Only outside the sheet, as the reference capture has it: a `shadowPath` shadow is drawn under the whole shape,
    // and the glass over it lets it through (light sheets read 242,239,237 for the reference's 251,248,245; dark hid
    // it).
    let outside = CAShapeLayer()
    let around = CGMutablePath()
    around.addRect(bounds.insetBy(dx: -80, dy: -80))
    around.addPath(shape)
    outside.path = around
    outside.fillRule = .evenOdd
    shadowLayer.mask = outside
    edge.frame = bounds
    edge.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: SettingsMetrics.sheetRadius - 0.5)
    edge.strokeColor = NSColor.labelColor.opacity(0.12).cgColor(in: appearance)
    CATransaction.commit()
    glassClip.frame = bounds.insetBy(dx: 1, dy: 1)
    glassClip.layer?.cornerRadius = SettingsMetrics.sheetRadius - 1
    glass.frame = CGRect(x: -1, y: -1, width: bounds.width, height: bounds.height)
    let inner = bounds.insetBy(dx: 20, dy: 0)
    // A content with a column down its left (Site settings' sites, `SettingsSheetSideColumn`), as Settings' own page
    // list: the content from the sheet's top, 10 pt in as that list is, and the header over the rest, its words on the
    // words of what's beside the column.
    let side = (content as? SettingsSheetSideColumn).flatMap { $0.sideColumnWidth > 0 ? $0 : nil }
    // The header: the title over its subtitle, ✕ (24 pt) at the top right, 10 pt from the text. The words start on the
    // rows' words, 14 pt into the cards (as a page's name over its page; a label's frame 2 pt before its words).
    let closeSize: CGFloat = 24
    close.frame = CGRect(x: inner.maxX - closeSize, y: 16, width: closeSize, height: closeSize)
    let textX = side.map { 10 + $0.sideColumnWidth + Self.textInset } ?? inner.minX + Self.textInset
    let textWidth = inner.maxX - textX - closeSize - 10
    let ts = title.intrinsicContentSize
    title.frame = CGRect(x: textX - 2, y: 16, width: min(ts.width, textWidth + 4), height: ceil(ts.height))
    var y = 16 + ceil(ts.height)
    subtitle.textColor = Settings.secondaryText
    if !subtitle.isHidden {
      let sh = ceil(subtitle.sizeThatFits(NSSize(width: textWidth + 4, height: .greatestFiniteMagnitude)).height)
      subtitle.frame = CGRect(x: textX - 2, y: y + 3, width: textWidth + 4, height: sh)
      y += 3 + sh
    }
    y = max(y, 16 + closeSize) + 12
    // The footer at the bottom (20 pt in), the content filling what's between.
    var bottom = bounds.height - 20
    if let footer {
      let fh = footer.height(inner.width)
      footer.view.frame = CGRect(x: inner.minX, y: bottom - fh, width: inner.width, height: fh)
      bottom -= fh + 12
    }
    if let side {
      content.frame = CGRect(x: 10, y: 10, width: max(0, inner.maxX - 10), height: max(0, bounds.height - 20))
      side.headerHeight = y - 10
      return
    }
    content.frame = CGRect(x: inner.minX, y: y, width: inner.width, height: max(0, bottom - y))
  }

  /// The sheet's ✕ (`preferences.sheet.close`): the shared close button (`DewCloseButton`), here without its plate.
  typealias CloseX = DewCloseButton
}

/// Settings' layer while a sheet is up (`PreferencesModalView.sheetLayer`): Settings under it as a still, blurred
/// `blurRadius` and dimmed 12 %, clipped to Settings' corners; a click on the dim goes to the sheet (`sheetClickOut`);
/// the sheet centered. The still is sharp, and Core Animation blurs it (`filters.blur.inputRadius`), so the blur comes
/// in and goes on the same curve as the dim and the sheet: one motion, never a sharp and a blurred copy of Settings
/// at once. Without Core Animation's filters, the still is blurred once (Core Image) and fades in and out instead.
///
/// A still never draws Settings' words exactly as AppKit's text layers do (a little heavier), so each sharp end of the
/// motion is a cross-fade rather than a swap: an open fades the still in over Settings' own views as its blur starts,
/// then the views out under it (`open(over:)`); a close fades the views in under the still as its blur nears sharp,
/// then the still off them (`handBack`).
@MainActor
final class SettingsSheetLayer: NSView {
  let sheet: SettingsSheet
  let sheetView: NSView
  private let frost = StillLayer()
  private let dim = Dim()
  /// Whether `frost` blurs its still itself (`filters`), or holds one blurred already (which fades over Settings).
  let blursLive: Bool

  /// The curve the sheet, its dim and Settings' blur come in and go on, together.
  static var motion: Animation? { AnimationPolicy.app(.easeOut(duration: length)) }
  private static let length = 0.18

  /// The part of `motion` from `start` to `end` (fractions of it), linear: a cross-fade at one of its sharp ends.
  private static func part(_ start: Double, _ end: Double) -> Animation? {
    AnimationPolicy.app(.linear(duration: length * (end - start)).delay(length * start))
  }

  /// Where the cross-fades run, as fractions of `motion`, while the blur is under about two and a half points. Opening:
  /// the still fades in over Settings' views as its blur goes to 1.6 pt, then the views fade out under it. Closing: the
  /// views fade in under the still as its blur eases from 2.6 to 1.2 pt, then the still fades off them by 0.3 pt, before
  /// its heavier words would show sharp.
  private static let stillIn = (0.0, 0.15)
  private static let viewsOut = (0.15, 0.3)
  private static let viewsIn = (0.45, 0.65)
  private static let stillOut = (0.65, 0.85)

  /// `settingsStill`: Settings as it shows, sharp (`still(of:hiding:)`), at `scale` pixels a point; blurred here.
  init(sheet: SettingsSheet, sheetView: NSView, settingsStill: CGImage?, scale: CGFloat, tap: @escaping () -> Void) {
    self.sheet = sheet
    self.sheetView = sheetView
    let blur = MaxGlass.blurFilter(named: "blur", radius: SettingsSheetMetrics.blurRadius)
    blursLive = blur != nil
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = false
    frost.actions = ["contents": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
    if let blur {
      frost.contents = settingsStill
      frost.filters = [blur]
    } else {
      frost.contents = settingsStill.flatMap { Self.blurred($0, scale: scale) }
    }
    frost.contentsGravity = .resize
    layer?.addSublayer(frost)
    dim.tap = tap
    dim.wantsLayer = true
    sheetView.wantsLayer = true
    addSubview(dim)
    addSubview(sheetView)
    ViewAnchors.tag(dim, "preferences.sheet.dim")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Only the dim and the sheet take clicks, never the layer itself. A closing layer (the sheet, the dim and the blur
  /// easing off together) lets a click through to Settings, which must take the next click (ui/settings "Keep locked
  /// pages on top…": the switch clicked right after Esc canceled the question asked nothing).
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !closing else { return nil }
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  /// Going: the dim takes no click (`hitTest`), and the sheet is out of the window, only its picture fading (`close`).
  private(set) var closing = false
  /// When the close started (`CACurrentMediaTime`), for a view of Settings made while it goes (`handBack(late:)`).
  private var closeStart: CFTimeInterval?

  /// Comes in over Settings' own `views` (shown): the sheet, the dim and the blur on one curve, the still crossing over
  /// the views at the start; `completion` once it's in, for the views to be hidden under it.
  func open(over views: [NSView], completion: @escaping () -> Void) {
    startHidden()
    show(true, completion: completion)
    guard blursLive, Self.motion != nil else { return }
    CATransaction.begin()
    for v in views {
      if let layer = v.layer {
        LayerMotion.stop(layer, "opacity")
        LayerMotion.set(layer, "opacity", to: 0, animation: Self.part(Self.viewsOut.0, Self.viewsOut.1))
      }
      v.alphaValue = 0
    }
    CATransaction.commit()
  }

  /// Starts going: the sheet, the dim and the blur easing off together, and Settings' own `views` (under it, clear)
  /// handed back at the end; `completion` once they're gone.
  ///
  /// The sheet leaves the window at once, as it did when it went in one step: its key monitors (Return and Esc on a
  /// question's buttons, the sign-in card's), its field's keyboard, VoiceOver and its `disappeared` end now, so a quick
  /// second Esc reaches Settings and a second Return presses nothing. Its layer stays here as it's drawn, glass included
  /// (a still of it would draw no glass), and fades with the dim and the blur.
  func close(handingBackTo views: [NSView], completion: @escaping () -> Void) {
    closing = true
    closeStart = CACurrentMediaTime()
    if let card = sheetView.layer {
      sheetView.removeFromSuperview()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer?.addSublayer(card)
      CATransaction.commit()
    } else {
      sheetView.removeFromSuperview()
    }
    show(false, completion: completion)
    handBack(views)
  }

  /// Settings' `views` shown again under the closing layer: with the blur on Core Animation, they fade in once it's
  /// nearly sharp and the still then fades off them (`viewsIn`, `stillOut`); otherwise, or without a motion, at once.
  private func handBack(_ views: [NSView]) {
    guard blursLive, Self.motion != nil else {
      for v in views { v.alphaValue = 1 }
      return
    }
    CATransaction.begin()
    for v in views {
      // From clear (`alphaValue` 0 may not have reached the layer yet, and an open's fade out may still run), up to the
      // view's own 1.
      if let layer = v.layer {
        LayerMotion.stop(layer, "opacity")
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        CATransaction.setDisableActions(false)
        LayerMotion.set(layer, "opacity", to: 1, animation: Self.part(Self.viewsIn.0, Self.viewsIn.1))
      }
      v.alphaValue = 1
    }
    LayerMotion.set(frost, "opacity", to: 0, animation: Self.part(Self.stillOut.0, Self.stillOut.1))
    CATransaction.commit()
  }

  /// A view of Settings' made while the close runs (a page a click on the list opened): clear, then in on what's left of
  /// the views' fade in (`viewsIn`), or at once once that's over. It popped in when the close ended, after the still
  /// had gone.
  func handBack(late view: NSView) {
    guard blursLive, let motion = Self.motion, let closeStart, let layer = view.layer, motion.duration > 0 else {
      view.alphaValue = 1
      return
    }
    // Where the close is on the curve, in its unscaled seconds (the app's Motion factor scales `motion`).
    let elapsed = (CACurrentMediaTime() - closeStart) * Self.length / motion.duration
    let start = max(elapsed, Self.length * Self.viewsIn.0), end = Self.length * Self.viewsIn.1
    guard start < end else {
      view.alphaValue = 1
      return
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.opacity = 0
    CATransaction.setDisableActions(false)
    LayerMotion.set(layer, "opacity", to: 1, animation: AnimationPolicy.app(.linear(duration: end - start).delay(start - elapsed)))
    view.alphaValue = 1
    CATransaction.commit()
  }

  /// Settings' views at their own opacity at once, a cross-fade of theirs stopped: hidden once a sheet is in, or shown
  /// when a close is cut short (a sheet opening over Settings again) or ends.
  static func settle(_ views: [NSView]) {
    for v in views {
      v.alphaValue = 1
      if let layer = v.layer { LayerMotion.stop(layer, "opacity") }
    }
  }

  /// As it shows before it comes in: Settings sharp (its still unblurred, or the blurred one clear), no dim, no sheet.
  func startHidden() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if blursLive { frost.setValue(0, forKeyPath: Self.radiusKey) }
    frost.opacity = 0
    dim.layer?.opacity = 0
    sheetView.layer?.opacity = 0
    CATransaction.commit()
  }

  /// The sheet, its dim and Settings' blur coming in (`shown`) or going, on one curve (`motion`); `completion` once
  /// they've arrived, at once without a motion.
  func show(_ shown: Bool, completion: (() -> Void)? = nil) {
    let motion = Self.motion
    CATransaction.begin()
    if blursLive {
      LayerMotion.replace(frost, Self.radiusKey, to: shown ? SettingsSheetMetrics.blurRadius : 0, animation: motion)
      // In over Settings' views at the start (`open(over:)`); a close takes it off at the end (`handBack`).
      if shown { LayerMotion.set(frost, "opacity", to: 1, animation: Self.part(Self.stillIn.0, Self.stillIn.1)) }
    } else {
      LayerMotion.set(frost, "opacity", to: shown ? 1 : 0, animation: motion)
    }
    for l in [dim.layer, sheetView.layer].compactMap({ $0 }) {
      LayerMotion.set(l, "opacity", to: shown ? 1 : 0, animation: motion)
    }
    CATransaction.commit()
    // Not rasterized at rest: a rasterized frost drew its blur a little sharper, a step as the motion ended.
    guard let completion else { return }
    if let motion {
      DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration, execute: completion)
    } else {
      completion()
    }
  }

  private static let radiusKey = "filters.blur.inputRadius"

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    frost.frame = bounds
    CATransaction.commit()
    dim.frame = bounds
    // Going: the sheet is out of the window, its picture where it was.
    guard !closing else { return }
    // A panel as tall as its content stays 16 pt clear of Settings' edges; its content scrolls past that.
    var s = sheetView.fittingSize
    s.height = min(s.height, max(0, bounds.height - 32))
    sheetView.frame = CGRect(x: ((bounds.width - s.width) / 2).rounded(), y: ((bounds.height - s.height) / 2).rounded(), width: s.width, height: s.height)
  }

  /// Black at 12 %, clipped to Settings' shape; a click on it is a click outside the sheet.
  final class Dim: NSView {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    // No first mouse: the click that makes the window key doesn't tap it (the first-click spec's tap areas).
    var tap: (() -> Void)?
    private let fill = StillShapeLayer()
    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      fill.actions = ["path": NSNull(), "fillColor": NSNull()]
      layer?.addSublayer(fill)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func layout() {
      super.layout()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      fill.frame = bounds
      fill.path = Shapes.continuous(bounds, radius: SettingsMetrics.sheetRadius)
      fill.fillColor = NSColor.black.withAlphaComponent(SettingsSheetMetrics.dimOpacity).cgColor
      CATransaction.commit()
    }
    /// A tap is a press and its release both on the dim itself (`ClickOut`): a release alone, from a press that went
    /// to the sheet's field, closed the sheet under it, and so did a click on the sheet's own background (its header, a
    /// card's body), which nothing on the sheet takes and AppKit sends on up to the dim.
    private var clickOut = ClickOut()

    // Pointer action: none — a click outside the sheet
    override func mouseDown(with event: NSEvent) { clickOut.down(event, on: self) }
    // Pointer action: none — a click outside the sheet
    override func mouseUp(with event: NSEvent) { if clickOut.up(event, on: self) { tap?() } }
  }

  /// Settings' own views as a still, sharp, as they show: their layers as drawn (`render(in:)`, as
  /// `LayerMotion`'s crossfades take theirs), made once as the sheet opens. Not `cacheDisplay`, which draws every view
  /// again: its words came out heavier than Settings' own, so the close ended on a step as the views came back, and it
  /// took longer.
  static func still(of view: NSView, hiding hidden: [NSView], scale: CGFloat) -> CGImage? {
    guard let layer = view.layer, view.bounds.width >= 1, view.bounds.height >= 1 else { return nil }
    view.displayIfNeeded()
    let was = hidden.map(\.isHidden)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for v in hidden { v.isHidden = true }
    defer {
      for (v, w) in zip(hidden, was) { v.isHidden = w }
      CATransaction.commit()
    }
    let (wd, ht) = (Int(ceil(view.bounds.width * scale)), Int(ceil(view.bounds.height * scale)))
    let space = view.window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(data: nil, width: wd, height: ht, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
    // Core Animation draws a layer from its top left when the view is flipped, from its bottom left otherwise.
    if layer.contentsAreFlipped() {
      context.translateBy(x: 0, y: CGFloat(ht))
      context.scaleBy(x: scale, y: -scale)
    } else {
      context.scaleBy(x: scale, y: scale)
    }
    layer.render(in: context)
    return context.makeImage()
  }

  /// `still` blurred `blurRadius` (Core Image), for a Mac without Core Animation's filters.
  private static func blurred(_ still: CGImage, scale: CGFloat) -> CGImage? {
    let extent = CGRect(x: 0, y: 0, width: still.width, height: still.height)
    let out = CIImage(cgImage: still).applyingGaussianBlur(sigma: Double(SettingsSheetMetrics.blurRadius * scale))
    return blurContext.createCGImage(out.cropped(to: extent), from: extent)
  }

  /// Core Image in sRGB (as the layers composite), for the still.
  private static let blurContext: CIContext = {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    return CIContext(options: [.workingColorSpace: srgb, .outputColorSpace: srgb])
  }()
}
