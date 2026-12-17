import AppKit
import DewCore

/// A stuck or crashed page: only this page frosts over (the frame's glass; its last picture under it when there is one)
/// with its card, fading in and out on a 0.18 s ease-out: "This page isn’t responding" with Reload and Wait, or "This
/// page crashed" / "It crashed again" with Reload (and Go Back); crashed with no picture, on the plain background, the
/// big 😵 instead.
///
/// Nothing of it is there while the page works: the frost (a Liquid Glass view over the whole page), the card and its
/// shadow are made when trouble comes and taken away once it has faded out, and the view itself is hidden at rest.
@MainActor
final class PageTroubleOverlay: NSView {
  private let app: AppState
  let tab: BrowserTab
  private let picture = StillLayer()
  private var frost: PanelGlass?
  private let plainFill = StillLayer()
  private var card: NSView?
  private var cardShadow: CardShadow?
  private var shown: PageTrouble?
  /// Bumped on every refresh: a fade-out's end only takes the cover away if no trouble came back meanwhile.
  private var fadeGeneration = 0
  private var observation: StateObservation?
  /// The page's trouble and its last picture, and the palette's background, read in its observation: `layout()` reads
  /// only these.
  private var trouble: PageTrouble?
  private var troublePicture: CGImage?
  private var background: NSColor = .windowBackgroundColor
  var topInset: CGFloat = 0 { didSet { if topInset != oldValue { needsLayout = true } } }

  init(app: AppState, tab: BrowserTab) {
    self.app = app
    self.tab = tab
    super.init(frame: .zero)
    wantsLayer = true
    picture.contentsGravity = .resizeAspectFill
    picture.masksToBounds = true
    picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(picture)
    layer?.addSublayer(plainFill)
    setAccessibilityIdentifier("content.pageTrouble")
    ViewAnchors.tag(self, "content.pageTrouble.\(tab.id.uuidString)")
    take()
    layer?.opacity = trouble == nil ? 0 : 1
    observation = StateObservation(value: { [weak self] in self?.read() ?? Reads() }, changed: { [weak self] _ in
      self?.take()
      self?.refresh(animated: true)
    })
    refresh(animated: false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// `content.pageTrouble` is set on a container that isn't an element: each element in it carries the id
  /// (`AccessibilityFixes.identified`).
  override func accessibilityChildren() -> [Any]? {
    AccessibilityFixes.identified(accessibilityIdentifier(), super.accessibilityChildren() ?? [])
  }

  override var isFlipped: Bool { true }

  /// A page that works never has anything of this in its way, even while the cover fades out.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard tab.liveState.trouble != nil else { return nil }
    return super.hitTest(point) ?? self
  }

  override func removeFromSuperview() {
    observation?.cancel()
    super.removeFromSuperview()
  }

  private func read() -> Reads {
    var r = Reads()
    r.add(tab.liveState.trouble)
    r.same(tab.liveState.troublePicture)
    r.add(app.palette.background)
    return r
  }

  private func take() {
    trouble = tab.liveState.trouble
    troublePicture = tab.liveState.troublePicture
    background = app.palette.background
    (card as? CrashedPageFallback)?.background = background
  }

  private var plain: Bool { troublePicture == nil && trouble != .notResponding }

  private func refresh(animated: Bool) {
    let trouble = trouble
    let motion = animated ? AnimationPolicy.app(.easeOut(duration: 0.18)) : nil
    fadeGeneration &+= 1
    if trouble != nil { makeCover() }
    LayerMotion.set(layer!, "opacity", to: trouble == nil ? 0 : 1, animation: motion)
    if trouble == nil {
      // Keep what it showed while it fades out, then take it all away.
      if let motion {
        let generation = fadeGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration) { [weak self] in
          guard let self, self.fadeGeneration == generation, self.trouble == nil else { return }
          self.takeCoverAway()
        }
      } else {
        takeCoverAway()
      }
    }
    guard let trouble, trouble != shown || card == nil else { return needsLayout = true }
    shown = trouble
    card?.removeFromSuperview()
    card = makeCard(trouble)
    (card as? CrashedPageFallback)?.background = background
    if let card { addSubview(card) }
    needsLayout = true
  }

  /// The frost and the card's shadow, under the card (made when trouble comes).
  private func makeCover() {
    isHidden = false
    if frost == nil {
      let frost = PanelGlass(app: app)
      frost.cornerRadius = 0
      frost.showsRim = false
      if let card { addSubview(frost, positioned: .below, relativeTo: card) } else { addSubview(frost) }
      self.frost = frost
    }
    if cardShadow == nil, let frost {
      // The card's `glassPanelShadow()`: a floating panel's (design rule G9), not the page cards' levitation.
      let shadow = CardShadow(style: .glassPanel)
      addSubview(shadow, positioned: .above, relativeTo: frost)
      cardShadow = shadow
    }
  }

  /// Nothing left over the page once the cover is out.
  private func takeCoverAway() {
    frost?.removeFromSuperview()
    frost = nil
    cardShadow?.removeFromSuperview()
    cardShadow = nil
    card?.removeFromSuperview()
    card = nil
    shown = nil
    picture.contents = nil
    isHidden = true
  }

  private func makeCard(_ trouble: PageTrouble) -> NSView? {
    let runtime = app.runtime, tab = self.tab
    switch trouble {
    case .notResponding:
      return PageTroubleCard(app: app, tabID: tab.id, title: "This page isn’t responding", text: nil, secondary: "Wait",
                                 reload: { runtime.reloadUnresponsivePage(tab) }, other: { runtime.waitForUnresponsivePage(tab) })
    case .crashed(let again):
      let goBack = again && runtime.canGoBack(tab)
      let title = again ? "It crashed again" : "This page crashed"
      let text = again ? "Reloading didn’t help this time." : "Reload to bring it back."
      if plain {
        return CrashedPageFallback(app: app, tab: tab, again: again, title: title, text: text, goBack: goBack)
      }
      return PageTroubleCard(app: app, tabID: tab.id, title: title, text: text, secondary: goBack ? "Go Back" : nil,
                                 reload: { runtime.reload(tab) }, other: { runtime.goBack(tab) })
    case .reloading:
      return nil
    }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let area = CGRect(x: 0, y: topInset, width: bounds.width, height: max(0, bounds.height - topInset))
    if let image = troublePicture, trouble != .notResponding {
      picture.isHidden = false
      picture.contents = image
      picture.frame = bounds
      // Filled from the top (`.aspectRatio(.fill)` at the top).
      picture.contentsGravity = .resizeAspectFill
    } else {
      picture.isHidden = true
    }
    plainFill.isHidden = !plain
    frost?.isHidden = plain
    plainFill.frame = area
    plainFill.backgroundColor = background.cgColor(in: appearance)
    frost?.frame = area
    guard let card else {
      cardShadow?.isHidden = true
      return
    }
    if let c = card as? PageTroubleCard {
      let h = c.height
      // A little above the middle, as on the design page.
      let rect = CGRect(x: area.midX - 132, y: area.midY - h / 2 - 20, width: 264, height: h)
      c.frame = rect
      if let cardShadow {
        cardShadow.isHidden = false
        cardShadow.frame = bounds
        cardShadow.show([CardShadow.Card(rect: rect, cornerRadius: 14, coverRadius: 14)], animation: nil)
      }
    } else if let f = card as? CrashedPageFallback {
      cardShadow?.isHidden = true
      let s = f.size(width: area.width)
      f.frame = CGRect(x: area.midX - s.width / 2, y: area.midY - s.height / 2, width: s.width, height: s.height)
    }
  }
}

/// The trouble card (`PageTroubleCard`): the title (15 pt semibold), its line (13 pt, gray, 5 pt under), Reload (↻, the
/// main action) and Wait or Go Back (cancel) 16 pt under, 8 apart; 264 pt wide, 20 pt in at the top, 18 elsewhere, on a
/// panel's glass (r14).
@MainActor
final class PageTroubleCard: NSView {
  private let glass: PanelGlass
  private let title = WrapLabel(wrappingLabelWithString: "")
  private let text = WrapLabel(wrappingLabelWithString: "")
  private let reload: PromptCard.ActionButton
  private let other: PromptCard.ActionButton?
  private let hasText: Bool

  init(app: AppState, tabID: UUID, title: String, text: String?, secondary: String?, reload: @escaping () -> Void, other: @escaping () -> Void) {
    glass = PanelGlass(app: app)
    hasText = text != nil
    self.reload = PromptCard.ActionButton(app: app, raised: true, spec: .init(title: "Reload", role: .mainAction, testID: "pageTrouble.reload",
                                                                      shortcutEnabled: false, symbol: "arrow.clockwise", action: reload))
    let name = secondary == "Wait" ? "wait" : "goBack"
    self.other = secondary.map { PromptCard.ActionButton(app: app, raised: true, spec: .init(title: $0, role: .cancelAction, testID: "pageTrouble.\(name)",
                                                                                     shortcutEnabled: false, action: other)) }
    super.init(frame: .zero)
    glass.cornerRadius = 14
    addSubview(glass)
    DewType.track(self.title, 15, weight: .semibold)
    self.title.alignment = .center
    self.title.maximumNumberOfLines = 2
    self.title.stringValue = title
    addSubview(self.title)
    DewType.track(self.text, 13)
    self.text.alignment = .center
    self.text.maximumNumberOfLines = 2
    self.text.stringValue = text ?? ""
    self.text.isHidden = text == nil
    addSubview(self.text)
    ViewAnchors.tag(self.reload, "pageTrouble.reload.\(tabID.uuidString)")
    addSubview(self.reload)
    if let o = self.other {
      ViewAnchors.tag(o, "pageTrouble.\(name).\(tabID.uuidString)")
      addSubview(o)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var inner: CGFloat { 264 - 36 }

  var height: CGFloat {
    var h = 20 + ceil(title.sizeThatFits(NSSize(width: inner + 4, height: .greatestFiniteMagnitude)).height)
    if hasText { h += 5 + ceil(text.sizeThatFits(NSSize(width: inner + 4, height: .greatestFiniteMagnitude)).height) }
    return h + 16 + PromptCard.ActionButton.height + 18
  }

  private func buttonWidth(_ title: String, symbol: Bool) -> CGFloat {
    let l = Label(labelWithString: title)
    DewType.track(l, 13, weight: .semibold)
    return l.intrinsicContentSize.width - 4 + 30 + (symbol ? 17 : 0)
  }

  override func layout() {
    super.layout()
    glass.frame = bounds
    title.textColor = .labelColor
    text.textColor = .secondaryLabelColor
    var y: CGFloat = 20
    let th = ceil(title.sizeThatFits(NSSize(width: inner + 4, height: .greatestFiniteMagnitude)).height)
    title.frame = CGRect(x: 18 - 2, y: y, width: inner + 4, height: th)
    y += th
    if hasText {
      let xh = ceil(text.sizeThatFits(NSSize(width: inner + 4, height: .greatestFiniteMagnitude)).height)
      text.frame = CGRect(x: 18 - 2, y: y + 5, width: inner + 4, height: xh)
      y += 5 + xh
    }
    y += 16
    let rw = buttonWidth("Reload", symbol: true)
    let ow = other.map { buttonWidth($0.accessibilityLabel() ?? "", symbol: false) } ?? 0
    let row = rw + (other == nil ? 0 : 8 + ow)
    var x = (bounds.width - row) / 2
    reload.frame = CGRect(x: x, y: y, width: rw, height: PromptCard.ActionButton.height)
    x += rw + 8
    other?.frame = CGRect(x: x, y: y, width: ow, height: PromptCard.ActionButton.height)
  }
}

/// A crashed page with nothing to show (`CrashedPageFallback`): 😵 (😵‍💫 again; 50 pt bold in 55), the title (28 pt bold)
/// and its line (title 3 light, gray) 10 apart, then Reload (the accent, or accentAlt in the side view: 12 pt medium, 8
/// in, r7, the background's color) and a quiet Go Back, 25 pt apart, 10 more above the buttons.
@MainActor
final class CrashedPageFallback: NSView {
  private let app: AppState
  private let emoji = Label(labelWithString: "")
  private let title = WrapLabel(wrappingLabelWithString: "")
  private let text = WrapLabel(wrappingLabelWithString: "")
  /// Reload (`ContentNavigationButton(style: .main / .mainAlt, fillSpace: false)`).
  private let reload: ContentNavigationButton
  private let back: StandardButton?
  private let backLabel = Label(labelWithString: "Go Back")
  /// The palette's background (its overlay's observation reads it): Go Back's chip.
  var background: NSColor = .windowBackgroundColor { didSet { if background != oldValue { needsLayout = true } } }

  init(app: AppState, tab: BrowserTab, again: Bool, title: String, text: String, goBack: Bool) {
    self.app = app
    reload = ContentNavigationButton(app: app, title: "Reload", style: tab.displayInSideView ? .mainAlt : .main)
    back = goBack ? StandardButton() : nil
    super.init(frame: .zero)
    DewType.track(emoji, 50, weight: .bold)
    emoji.stringValue = again ? "😵‍💫" : "😵"
    emoji.alignment = .center
    addSubview(emoji)
    DewType.track(self.title, 28, weight: .bold)
    self.title.alignment = .center
    self.title.stringValue = title
    addSubview(self.title)
    DewType.track(self.text, 15, weight: .light)
    self.text.alignment = .center
    self.text.stringValue = text
    addSubview(self.text)
    let runtime = app.runtime
    reload.action = { runtime.reload(tab) }
    reload.setAccessibilityIdentifier("pageTrouble.reload")
    ViewAnchors.tag(reload, "pageTrouble.reload.\(tab.id.uuidString)")
    addSubview(reload)
    if let back {
      DewType.track(backLabel, 12, weight: .medium)
      back.content.addSubview(backLabel)
      back.radius = 7
      back.scaleAmount = 0.98
      back.action = { runtime.goBack(tab) }
      back.setAccessibilityLabel("Go Back")
      back.setAccessibilityIdentifier("pageTrouble.goBack")
      ViewAnchors.tag(back, "pageTrouble.goBack.\(tab.id.uuidString)")
      addSubview(back)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func buttonSize(_ label: NSTextField) -> CGSize {
    let s = label.intrinsicContentSize
    return CGSize(width: s.width - 4 + 16, height: s.height + 16)
  }

  func size(width: CGFloat) -> CGSize {
    let w = min(width - 20, 520)
    let th = ceil(title.sizeThatFits(NSSize(width: w + 4, height: .greatestFiniteMagnitude)).height)
    let xh = ceil(text.sizeThatFits(NSSize(width: w + 4, height: .greatestFiniteMagnitude)).height)
    let h = 10 + 55 + 25 + th + 10 + xh + 25 + 10 + reload.fittingSize.height + 10
    return CGSize(width: w + 20, height: h)
  }

  override func layout() {
    super.layout()
    let w = bounds.width - 20
    var y: CGFloat = 10
    let es = emoji.intrinsicContentSize
    emoji.frame = CGRect(x: (bounds.width - es.width) / 2, y: y + (55 - es.height) / 2, width: es.width, height: es.height)
    y += 55 + 25
    title.textColor = .labelColor
    let th = ceil(title.sizeThatFits(NSSize(width: w + 4, height: .greatestFiniteMagnitude)).height)
    title.frame = CGRect(x: 10 - 2, y: y, width: w + 4, height: th)
    y += th + 10
    text.textColor = .secondaryLabelColor
    let xh = ceil(text.sizeThatFits(NSSize(width: w + 4, height: .greatestFiniteMagnitude)).height)
    text.frame = CGRect(x: 10 - 2, y: y, width: w + 4, height: xh)
    y += xh + 25 + 10
    let rs = reload.fittingSize
    let bs = back.map { _ in buttonSize(backLabel) } ?? .zero
    let row = rs.width + (back == nil ? 0 : 8 + bs.width)
    var x = (bounds.width - row) / 2
    reload.frame = CGRect(x: x, y: y, width: rs.width, height: rs.height)
    x += rs.width + 8
    if let back {
      back.frame = CGRect(x: x, y: y, width: bs.width, height: bs.height)
      back.color = background.highlighted(.low)
      back.hoveredColor = background.highlighted(.mild)
      backLabel.textColor = NSColor.secondaryLabelColor.opacity(0.7)
      backLabel.frame = CGRect(x: 8 - 2, y: 8, width: bs.width - 16 + 4, height: bs.height - 16)
    }
  }
}
