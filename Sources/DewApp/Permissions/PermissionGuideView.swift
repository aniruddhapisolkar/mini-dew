import AppKit
import DewCore
import QuartzCore

/// The guide's panel content: the strip, put in the panel the first time it shows (so its dock spring plays then, not
/// while it waits hidden for System Settings to come up), and the same view after. The guide sizes and places the panel
/// from the strip's own size (`fittingSize`, `intrinsicContentSize`, read right after it changes the strip's width);
/// AppKit never resizes the panel to it.
@MainActor
enum PermissionGuideContent {
  static func content(of panel: NSPanel, guide: PermissionGuide) -> NSView {
    if let view = panel.contentView as? PermissionGuideView { return view }
    let view = PermissionGuideView(guide: guide)
    view.frame = NSRect(origin: .zero, size: view.fittingSize)
    panel.contentView = view
    return view
  }

  /// The app whose tooltip look the strip's controls take (the guide has a palette but no app): the delegate's.
  static var app: AppState? { (NSApp.delegate as? AppDelegate)?.appState }

  /// Whether Reduce Motion is on.
  static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

  /// An entrance from a given start (`from`, to `to`): never held back by Dew's "Allow Animations" (the strip sets no
  /// policy), only by Reduce Motion where the entrance asks for it; the model value is set at once. A change from what
  /// shows now is `LayerMotion`'s, with `gated: false`.
  static func animate(_ layer: CALayer, _ keyPath: String, from: Any, to: Any, animation: Animation?) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.setValue(to, forKeyPath: keyPath)
    CATransaction.commit()
    guard let animation, let basic = animation.caAnimation(keyPath: keyPath, in: layer) as? CABasicAnimation else {
      layer.removeAnimation(forKey: "dew.guide.\(keyPath)")
      return
    }
    basic.fromValue = from
    basic.toValue = to
    layer.add(basic, forKey: "dew.guide.\(keyPath)")
  }

  /// `Text(.init(text))`'s Markdown as the strip uses it: **bold**.
  static func markdown(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor,
                       alignment: NSTextAlignment = .natural) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = alignment
    let out = NSMutableAttributedString()
    for (k, part) in text.components(separatedBy: "**").enumerated() where !part.isEmpty {
      out.append(NSAttributedString(string: part, attributes: [.font: DewType.font(size, weight: k % 2 == 1 ? .bold : weight),
                                                                 .foregroundColor: color, .paragraphStyle: paragraph]))
    }
    return out
  }

  /// A wrapping label's height at `width` (laid out 4 pt wider: the cell pads its text 2 pt either side).
  static func height(_ label: NSTextField, width: CGFloat) -> CGFloat {
    ceil(label.sizeThatFits(NSSize(width: max(0, width) + 4, height: .greatestFiniteMagnitude)).height)
  }

  /// A wrapping label's width on one line.
  static func naturalWidth(_ label: NSTextField) -> CGFloat {
    ceil(label.attributedStringValue.size().width)
  }

  static func wrapping(_ attributed: NSAttributedString) -> NSTextField {
    let label = NSTextField(wrappingLabelWithString: "")
    label.attributedStringValue = attributed
    label.isSelectable = false
    label.drawsBackground = false
    return label
  }
}

/// A piece of the strip's column: its height at a width, and how much of the width it takes.
@MainActor
protocol GuidePiece: NSView {
  func height(width: CGFloat) -> CGFloat
  func width(in available: CGFloat) -> CGFloat
}

extension GuidePiece {
  func width(in available: CGFloat) -> CGFloat { available }
}

/// The strip docked below System Settings' window (over its bottom when the screen is short of room; `PermissionGuide`
/// places it) (Permissions/PermissionGuideView.swift's `PermissionGuideView`, in AppKit; Codex's look): a ‹ back to Dew
/// (only while guiding in
/// System Settings), one line ("↑ Drag **Dew** to the list above to allow **Camera**") and under it a row like the
/// list's own, Dew's icon and name, which is what the user drags. A pane whose list only shows apps that asked (Camera,
/// Microphone, Files & Folders) has the line alone, pointing at the switch next to Dew. Follows the Mac's appearance, as
/// System Settings does; Dew's accent only on the arrow, the check and its burst, and the main button.
///
/// The strip: 14 pt in at the sides and 12 above and below, `PermissionGuide.stripWidth` wide, the ‹ 10 pt before the
/// column (its pieces 10 pt apart; the ‹ centered on Dew's row when there is one), on the window background (r16, a
/// primary 12 % edge inside it). Over the row, the line's arrow (or check) sits over the row's icon and its text on the
/// name's column, as Codex's. Motion (none of it with Reduce Motion but the fades): the strip springs up 22 pt into place
/// as it fades in (response 0.42, damping 0.72; Reduce Motion, a 0.2 s fade), the arrow and Dew's icon in the row rise
/// together every 3 s on one clock (`nudgeStart`), the row lifts under the pointer, and the grant turns the row's icon
/// into a check. Tooltips show over System Settings while Dew isn't active
/// (`DewToolTipLayer.standalone`).
///
/// Its own palette is the guide's (`PermissionGuide.palette`); the tooltips take the app delegate's app (the guide has
/// none), whose palette that is.
@MainActor
final class PermissionGuideView: NSView {
  let guide: PermissionGuide
  /// What moves as it docks (the panel's content view stays the panel's size).
  private let strip = GuideFlipped()
  /// The edge (a 1 pt border, over the content) in a layer cut to the shape, both with Core Animation's continuous
  /// corner.
  private let fill = StillLayer()
  private let edgeClip = StillLayer()
  private let edge = StillLayer()
  private let back = GuideBackButton()
  private var backTip: ToolTip?
  private var items: [GuidePiece] = []
  /// Views kept across rebuilds by their place in the view: the arrow keeps nudging, the row keeps its invitation, a
  /// check that's up doesn't pop again.
  private var kept: [String: NSView] = [:]
  private var building: [String: NSView] = [:]
  private var builtKey = ""
  private var docked = false
  private var waitedLong = false
  private var waitedFor: SystemPermission?
  private var waitTimer: DispatchWorkItem?
  private var observation: StateObservation?
  /// The strip's `.task { NudgingArrow.run }`: when its rise clock started (media time), on first ask while it shows;
  /// nil under Reduce Motion. The arrows and the row's icon all read it, so they rise as one.
  private var nudgeStarted: CFTimeInterval?

  /// The rise clock's start for the arrows and the row's icon (nil: nothing rises).
  func nudgeStart() -> CFTimeInterval? {
    guard !PermissionGuideContent.reduceMotion else { return nil }
    if let nudgeStarted { return nudgeStarted }
    let now = CACurrentMediaTime()
    nudgeStarted = now
    return now
  }

  static var appName: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
      ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Dew"
  }

  private var appName: String { Self.appName }
  private var palette: Palette? { guide.palette?() }
  private var accent: NSColor { palette?.accent ?? .accentMain }

  init(guide: PermissionGuide) {
    self.guide = guide
    super.init(frame: .zero)
    wantsLayer = true
    strip.wantsLayer = true
    strip.layer?.opacity = 0
    // The strip's shell is three layers, for `RoundedRectangle(cornerRadius: 16, style: .continuous)`'s fill, border
    // and clip: the fill is a layer's background with Core Animation's continuous corner; the edge is a second such
    // layer's 1 pt border, inside a third that clips to the same corner; the content isn't clipped. Built this way the
    // shell measured 0 px off the reference capture (test harness, light, 503 × 52). The edge on the strip layer itself
    // left 174 px at the corners a few levels apart: the border not clipped a second time. A drawn path
    // (`Shapes.continuous`) was up to 73 levels off. The fill is a layer of its own under the content, not the strip
    // view's: a view's layer with a corner is clipped to it (AppKit sets masksToBounds), which cut the edge a third
    // time (an in-app layer dump).
    fill.actions = ["backgroundColor": NSNull()]
    fill.zPosition = -1
    strip.layer?.insertSublayer(fill, at: 0)
    for layer in [fill, edgeClip, edge] {
      layer.cornerRadius = 16
      layer.cornerCurve = .continuous
    }
    edgeClip.masksToBounds = true
    edge.borderWidth = 1
    edgeClip.addSublayer(edge)
    // Over the content's layers (a raw sublayer can end up under the subviews').
    edgeClip.zPosition = 1
    strip.layer?.addSublayer(edgeClip)
    addSubview(strip)
    back.action = { [weak guide] in guide?.backToDew() }
    back.setAccessibilityLabel("Back to \(Self.appName)")
    back.setAccessibilityIdentifier("permissionGuide.back")
    ViewAnchors.tag(back, "permissionGuide.backFrame")
    strip.addSubview(back)
    let name = Self.appName
    backTip = ToolTip(on: back, app: PermissionGuideContent.app, text: { "Back to \(name)" }, layer: .standalone)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier("permissionGuide")
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.guide.request?.permission
      _ = self.guide.request?.step?.index
      _ = self.guide.phase
      _ = self.guide.settingsGone
      _ = self.guide.waitingInDew
      _ = self.guide.asksForLater
      _ = self.guide.stripWidth
      _ = self.guide.palette?()?.accent
      _ = self.guide.palette?()?.background
    }, changed: { [weak self] _ in self?.stateChanged() })
    sync()
    // A Text size change: the guide's rows made again at the new size (their words are sized when made).
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      self.builtKey = ""
      self.kept = [:]
      self.stateChanged()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window != nil, !docked, let layer = strip.layer else { return }
    // `.onAppear`: springs up into place as it docks.
    docked = true
    let reduce = PermissionGuideContent.reduceMotion
    let animation: Animation = Motion.scaled(reduce ? .easeOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.72))
    PermissionGuideContent.animate(layer, "opacity", from: 0, to: 1, animation: animation)
    if !reduce {
      PermissionGuideContent.animate(layer, "transform.translation.y", from: 22, to: 0, animation: animation)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    builtKey = ""
    stateChanged()
  }

  private func stateChanged() {
    sync()
    invalidateIntrinsicContentSize()
    needsLayout = true
  }

  // MARK: Building

  /// The ‹ only while guiding in System Settings: a strip with its own "Not now" or "Later" (Settings closed, the user
  /// back in Dew, a reopen to go) would have two buttons doing the same.
  private var showsBack: Bool {
    switch guide.phase {
    case .granted: return true
    case .needsRelaunch: return false
    case .waiting: return !(guide.settingsGone || guide.waitingInDew)
    }
  }

  /// `.task(id: request.permission)`: a grant macOS may hold back until Dew restarts (Full Disk Access, now and then):
  /// after 15 s, offer it.
  private func restartWait(for permission: SystemPermission?) {
    guard permission != waitedFor else { return }
    waitedFor = permission
    waitedLong = false
    waitTimer?.cancel()
    guard permission != nil else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.waitedLong = true
      self.stateChanged()
    }
    waitTimer = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
  }

  /// The view kept under `id` from the last build, else `make()`'s.
  private func reuse<V: NSView>(_ id: String, _ make: () -> V) -> V {
    if let old = kept[id] as? V {
      building[id] = old
      return old
    }
    let view = make()
    building[id] = view
    return view
  }

  /// Builds the column again when what it shows changed (at once, also from `fittingSize`: the guide measures the strip
  /// right after a change, before the turn's updates run).
  private func sync() {
    restartWait(for: guide.request?.permission)
    guard let request = guide.request else {
      if builtKey != "none" {
        builtKey = "none"
        for item in items { item.removeFromSuperview() }
        items = []
        kept = [:]
        // The body's `if let request` ends: its `.task` with it.
        nudgeStarted = nil
      }
      strip.isHidden = true
      return
    }
    strip.isHidden = false
    back.isHidden = !showsBack
    let key = [String(describing: request.permission), String(describing: guide.phase), "\(guide.settingsGone)", "\(guide.waitingInDew)",
               "\(guide.asksForLater)", "\(request.step?.index ?? 0)/\(request.step?.count ?? 0)", "\(waitedLong)",
               accent.rgba(for: effectiveAppearance).hex, (palette?.background ?? .staticBackground).rgba(for: effectiveAppearance).hex]
      .joined(separator: "|")
    guard key != builtKey else { return }
    builtKey = key
    building = [:]
    let built = column(request)
    kept = building
    building = [:]
    for item in items where !built.contains(where: { $0 === item }) { item.removeFromSuperview() }
    for item in built where item.superview !== strip { strip.addSubview(item) }
    items = built
  }

  private func column(_ request: PermissionGuide.Request) -> [GuidePiece] {
    let permission = request.permission
    let name = permission.paneShortName
    let appName = self.appName
    let guide = self.guide
    switch guide.phase {
    case .granted:
      // macOS's own "Quit & Reopen" is up though Dew has it already: Later keeps the user where they were.
      var pieces: [GuidePiece] = [line("granted", icon: .check, text: guide.asksForLater ? "**\(name)** is on. Click **Later**." : "**\(name)** is on.",
                                           step: request.step, overRow: permission.acceptsDrop)]
      if permission.acceptsDrop {
        pieces.append(reuse("granted.row") { DewRow(appName: appName, accent: accent, state: .done) })
      }
      return pieces
    case .needsRelaunch:
      var pieces: [GuidePiece] = [line("relaunch", icon: .check, text: "**\(name)** is on. Reopen **\(appName)** to use it.", step: request.step)]
      // `relaunchActions`.
      var rows: [GuidePiece] = [actions(primary: ("Quit & Reopen", { [weak guide] in guide?.relaunch() }),
                                            secondary: ("Later", { [weak guide] in guide?.cancel() }))]
      if permission == .screenRecording {
        rows.append(GuideNote(PermissionGuideContent.markdown("If macOS asks again, click **Allow**.", size: 11.5,
                                                                      color: .secondaryLabelColor)))
      }
      pieces.append(GuideStack(rows, spacing: 8))
      return pieces
    case .waiting:
      // System Settings closed, or back in Dew without the switch. Screen Recording and Full Disk Access turned on with
      // macOS's own "Later" are seen only by a reopened Dew: "isn't on yet", and the reopen from here too.
      if guide.settingsGone || guide.waitingInDew {
        // Files & Folders names what the switch is for: reading the other browser's data.
        let stillOff = if case .filesAndFolders(let app) = permission {
          "**\(appName)** still can't read **\(app)**'s data."
        } else {
          "**\(name)** is still off for **\(appName)**."
        }
        var pieces: [GuidePiece] = [
          line("gone", icon: nil, text: permission.macOSMayRelaunch ? "**\(name)** isn't on yet." : stillOff,
               step: guide.settingsGone ? nil : request.step),
          actions(primary: ("Open System Settings", { [weak guide] in guide?.reopenSettings() }),
                  secondary: ("Not now", { [weak guide] in guide?.cancel() })),
        ]
        if permission.macOSMayRelaunch {
          let link = GuideLink(title: "Already on? Reopen \(appName)", accent: accent) { [weak guide] in guide?.relaunch() }
          ViewAnchors.tag(link, "permissionGuide.relaunchFallbackFrame")
          pieces.append(link)
        }
        return pieces
      } else if permission.acceptsDrop {
        var pieces: [GuidePiece] = [
          line("drop", icon: .arrow, text: "Drag **\(appName)** to the list above to allow **\(name)**", step: request.step, overRow: true),
          reuse("drop.row") { DewRow(appName: appName, accent: accent, state: .draggable) { [weak self] in self?.nudgeStart() } },
        ]
        // `reopenFallback`: no line under the row (as Codex has none), but a grant macOS hands over only
        // after a restart may not show here at all: after a while, the reopen, under the row on its name's column.
        if waitedLong && permission.macOSMayRelaunch {
          let link = GuideLink(title: "Already on? Reopen \(appName)", accent: accent, leading: DewRowLayout.nameLeading) { [weak guide] in
            guide?.relaunch()
          }
          link.setAccessibilityIdentifier("permissionGuide.relaunchFallback")
          pieces.append(link)
        }
        return pieces
      } else if case .filesAndFolders(let app) = permission {
        let done = GuideActionButton(title: "Done", role: .mainAction, palette: palette) { [weak guide] in guide?.returnToDew() }
        done.setAccessibilityIdentifier("permissionGuide.primary")
        return [GuideRow(line("files", icon: .arrow, text: "Turn on **\(app)** under **\(appName)** above", step: request.step), trailing: done)]
      } else {
        return [line("plain", icon: .arrow, text: "Turn on **\(appName)** in the list above to allow **\(name)**", step: request.step)]
      }
    }
  }

  private enum LineIcon { case arrow, check }

  /// The arrow's and the check's width in the line (`lineIcon`).
  private static let lineIcon: CGFloat = 22

  /// "↑ Drag **Dew** to the list above to allow **Camera**", its step ("1 of 2") at the end. `overRow`: above Dew's row,
  /// the arrow (or check) over the row's icon and the text on its name's column, as Codex's.
  private func line(_ place: String, icon: LineIcon?, text: String, step: (index: Int, count: Int)?, overRow: Bool = false) -> GuideLine {
    let accent = self.accent
    let reduce = PermissionGuideContent.reduceMotion
    let iconView: NSView?
    let iconSize: CGSize
    switch icon {
    case .arrow:
      iconView = reuse("\(place).arrow") { NudgingArrow(accent: accent, reduceMotion: reduce) { [weak self] in self?.nudgeStart() } }
      iconSize = NudgingArrow.size
    case .check:
      iconView = reuse("\(place).check") { SuccessBadge(accent: accent, reduceMotion: reduce, size: Self.lineIcon) }
      iconSize = CGSize(width: Self.lineIcon, height: Self.lineIcon)
    case nil:
      iconView = nil
      iconSize = .zero
    }
    let dots = step.map { StepDots(index: $0.index, count: $0.count, accent: accent) }
    let half = Self.lineIcon / 2
    return GuideLine(icon: iconView, iconSize: iconSize, text: PermissionGuideContent.markdown(text, size: 13.5, color: .labelColor),
                         dots: dots, leading: overRow ? DewRowLayout.iconCenter - half : 0,
                         spacing: overRow ? DewRowLayout.nameLeading - DewRowLayout.iconCenter - half : 9)
  }

  /// Dew's action buttons side by side across the column, to the line's right edge (a narrower pair left a blank band
  /// after "Not now").
  private func actions(primary: (String, () -> Void), secondary: (String, () -> Void)?) -> GuideActions {
    let main = GuideActionButton(title: primary.0, role: .mainAction, palette: palette, action: primary.1)
    main.setAccessibilityIdentifier("permissionGuide.primary")
    let quiet = secondary.map { GuideActionButton(title: $0.0, role: nil, palette: palette, action: $0.1) }
    return GuideActions(main: main, quiet: quiet)
  }

  // MARK: Layout

  private var contentWidth: CGFloat {
    max(0, guide.stripWidth - 28 - (showsBack ? 28 + 10 : 0))
  }

  private var contentHeight: CGFloat {
    var height: CGFloat = 0
    for (k, item) in items.enumerated() {
      if k > 0 { height += 10 }
      height += item.height(width: contentWidth)
    }
    return height
  }

  override var fittingSize: NSSize {
    sync()
    guard guide.request != nil else { return .zero }
    let inner = max(showsBack ? 28 : 0, contentHeight)
    return NSSize(width: guide.stripWidth, height: ceil(inner + 24))
  }

  override var intrinsicContentSize: NSSize { fittingSize }

  override func layout() {
    super.layout()
    sync()
    let size = fittingSize
    let appearance = effectiveAppearance
    let shape = CGRect(origin: .zero, size: size)
    strip.frame = shape
    fill.frame = shape
    fill.backgroundColor = NSColor.windowBackgroundColor.cgColor(in: appearance)
    // `strokeBorder`: inside the shape (a layer's border is drawn inside its bounds), over the content, as the overlay is.
    edgeClip.frame = shape
    edge.frame = edgeClip.bounds
    edge.borderColor = NSColor.labelColor.opacity(0.12).cgColor(in: appearance)
    // `HStack(alignment: .dewRowMiddle, spacing: 10)`, 14 pt in, 12 above and below: the ‹ on Dew's row's middle, else
    // on the column's (the row's middle is inside the column, so the ‹ never reaches past it).
    let inner = max(showsBack ? 28 : 0, contentHeight)
    var x: CGFloat = 14
    let width = contentWidth
    var y = 12 + (inner - contentHeight) / 2
    var middle = 12 + inner / 2
    for (k, item) in items.enumerated() {
      if k > 0 { y += 10 }
      let h = item.height(width: width)
      if item is DewRow { middle = y + h / 2 }
      y += h
    }
    if showsBack {
      back.frame = CGRect(x: x, y: middle - 14, width: 28, height: 28)
      x += 28 + 10
    }
    y = 12 + (inner - contentHeight) / 2
    for (k, item) in items.enumerated() {
      if k > 0 { y += 10 }
      let h = item.height(width: width)
      item.frame = CGRect(x: x, y: y, width: item.width(in: width), height: h)
      y += h
    }
  }
}

private extension SystemPermission {
  /// The pane's name in the strip's line ("to allow **Screen Recording**").
  var paneShortName: String {
    switch self {
    case .screenRecording: return "Screen Recording"
    default: return paneName
    }
  }
}

/// Where the strip's ‹, arrow and check glyphs go: a symbol's image centered in its frame, the offset rounded to a
/// pixel, a half going down and right (`Pixel.round`). `chevron.left` at 12 pt is 13 pt tall, so centered in the ‹'s
/// 28 pt circle its frame sat on a half point and the glyph's edges came out a half pixel high at 1x: its anti-aliasing
/// mirrored top to bottom, which read as the ‹ drawn upside down (the reference's layer dump has the ‹'s
/// shape at y 9.48 in the circle; unrounded, the ink sat 0.44 px higher in the captures). The strip's pieces sit on
/// whole points.
@MainActor
enum GuideGlyph {
  static func centered(_ size: CGSize, in bounds: CGRect, scale: CGFloat) -> CGRect {
    CGRect(x: bounds.minX + Pixel.round((bounds.width - size.width) / 2, scale: scale),
           y: bounds.minY + Pixel.round((bounds.height - size.height) / 2, scale: scale),
           width: size.width, height: size.height)
  }
}

/// A flipped plain view.
final class GuideFlipped: NSView {
  override var isFlipped: Bool { true }
}

// MARK: - The column's pieces

/// `line(icon:text:step:overRow:)`: `HStack(alignment: .center, spacing:)` of the icon (the arrow 22 × 24, the check 22),
/// the text (13.5 pt, primary, wrapping), a spacer and the step's dots; `leading` in (over Dew's row: the icon over its
/// icon, the text on its name's column).
@MainActor
final class GuideLine: NSView, GuidePiece {
  private let icon: NSView?
  private let iconSize: CGSize
  private let label: NSTextField
  private let dots: StepDots?
  private let leading: CGFloat
  private let spacing: CGFloat

  init(icon: NSView?, iconSize: CGSize, text: NSAttributedString, dots: StepDots?, leading: CGFloat = 0, spacing: CGFloat = 9) {
    self.icon = icon
    self.iconSize = icon == nil ? .zero : iconSize
    label = PermissionGuideContent.wrapping(text)
    self.dots = dots
    self.leading = leading
    self.spacing = spacing
    super.init(frame: .zero)
    if let icon { addSubview(icon) }
    AccessibilityFixes.setIdentifier("permissionGuide.line", on: label)
    addSubview(label)
    if let dots { addSubview(dots) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func textWidth(_ width: CGFloat) -> CGFloat {
    // The spacer takes the spacing on both its sides (after the text, before the dots).
    let ideal = PermissionGuideContent.naturalWidth(label)
    let room = width - leading - (icon != nil ? iconSize.width + spacing : 0) - spacing - (dots.map { $0.fittingSize.width + spacing } ?? 0)
    return max(0, min(ideal, room))
  }

  func height(width: CGFloat) -> CGFloat {
    let th = PermissionGuideContent.height(label, width: textWidth(width))
    return max(iconSize.height, th, dots?.fittingSize.height ?? 0)
  }

  override func layout() {
    super.layout()
    let h = bounds.height
    var x = leading
    if let icon {
      icon.frame = CGRect(x: x, y: (h - iconSize.height) / 2, width: iconSize.width, height: iconSize.height)
      x += iconSize.width + spacing
    }
    let tw = textWidth(bounds.width)
    let th = PermissionGuideContent.height(label, width: tw)
    label.frame = CGRect(x: x - 2, y: (h - th) / 2, width: tw + 4, height: th)
    if let dots {
      let ds = dots.fittingSize
      dots.frame = CGRect(x: bounds.width - ds.width, y: (h - ds.height) / 2, width: ds.width, height: ds.height)
    }
  }
}

/// A line with a button after it (`HStack(spacing: 10)`, the button at its own size: Files & Folders' Done).
@MainActor
final class GuideRow: NSView, GuidePiece {
  private let line: GuideLine
  private let trailing: GuideActionButton

  init(_ line: GuideLine, trailing: GuideActionButton) {
    self.line = line
    self.trailing = trailing
    super.init(frame: .zero)
    addSubview(line)
    addSubview(trailing)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    let bs = trailing.naturalSize
    return max(line.height(width: width - 10 - bs.width), bs.height)
  }

  override func layout() {
    super.layout()
    let bs = trailing.naturalSize
    let lw = bounds.width - 10 - bs.width
    let lh = line.height(width: lw)
    line.frame = CGRect(x: 0, y: (bounds.height - lh) / 2, width: lw, height: lh)
    trailing.frame = CGRect(x: bounds.width - bs.width, y: (bounds.height - bs.height) / 2, width: bs.width, height: bs.height)
  }
}

/// A `VStack(alignment: .leading, spacing:)` of pieces.
@MainActor
final class GuideStack: NSView, GuidePiece {
  private let pieces: [GuidePiece]
  private let spacing: CGFloat

  init(_ pieces: [GuidePiece], spacing: CGFloat) {
    self.pieces = pieces
    self.spacing = spacing
    super.init(frame: .zero)
    for piece in pieces { addSubview(piece) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    pieces.enumerated().reduce(CGFloat(0)) { $0 + ($1.offset > 0 ? spacing : 0) + $1.element.height(width: width) }
  }

  override func layout() {
    super.layout()
    var y: CGFloat = 0
    for (k, piece) in pieces.enumerated() {
      if k > 0 { y += spacing }
      let h = piece.height(width: bounds.width)
      piece.frame = CGRect(x: 0, y: y, width: piece.width(in: bounds.width), height: h)
      y += h
    }
  }
}

/// Gray small print (11.5 pt, secondary, wrapping).
@MainActor
final class GuideNote: NSView, GuidePiece {
  private let label: NSTextField

  init(_ text: NSAttributedString) {
    label = PermissionGuideContent.wrapping(text)
    super.init(frame: .zero)
    addSubview(label)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat { PermissionGuideContent.height(label, width: width) }

  override func layout() {
    super.layout()
    label.frame = CGRect(x: -2, y: 0, width: bounds.width + 4, height: bounds.height)
  }
}

/// "Already on? Reopen Dew" (`Button(...).buttonStyle(.plain)`, 11.5 pt semibold in the accent), at its own size,
/// `leading` in (under Dew's row: on its name's column).
@MainActor
final class GuideLink: NSView, GuidePiece {
  private let label: NSTextField
  private let action: () -> Void
  private let leading: CGFloat

  init(title: String, accent: NSColor, leading: CGFloat = 0, action: @escaping () -> Void) {
    label = Label(labelWithString: title)
    self.action = action
    self.leading = leading
    super.init(frame: .zero)
    DewType.track(label, 11.5, weight: .semibold)
    label.textColor = accent
    addSubview(label)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(title)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat { ceil(label.intrinsicContentSize.height) }
  func width(in available: CGFloat) -> CGFloat { min(available, leading + ceil(label.intrinsicContentSize.width) - 4) }

  override func layout() {
    super.layout()
    label.frame = CGRect(x: leading - 2, y: 0, width: bounds.width - leading + 4, height: bounds.height)
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { label.alphaValue = 0.5 }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    label.alphaValue = 1
    if label.frame.contains(convert(event.locationInWindow, from: nil)) { action() }
  }

  // The padding isn't the button's (`.padding(.leading)` outside it).
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let hit = super.hitTest(point) else { return nil }
    return convert(point, from: superview).x < leading ? nil : hit
  }
}

/// Two buttons side by side, as wide as each other (`HStack(spacing: 8)`, each label `.frame(maxWidth: .infinity)`).
@MainActor
final class GuideActions: NSView, GuidePiece {
  private let main: GuideActionButton
  private let quiet: GuideActionButton?

  init(main: GuideActionButton, quiet: GuideActionButton?) {
    self.main = main
    self.quiet = quiet
    super.init(frame: .zero)
    addSubview(main)
    if let quiet { addSubview(quiet) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat { max(main.naturalSize.height, quiet?.naturalSize.height ?? 0) }

  override func layout() {
    super.layout()
    let h = bounds.height
    guard let quiet else {
      main.frame = bounds
      return
    }
    let w = (bounds.width - 8) / 2
    main.frame = CGRect(x: 0, y: 0, width: w, height: h)
    quiet.frame = CGRect(x: w + 8, y: 0, width: w, height: h)
  }
}

/// Dew's action buttons (the role's colors (`ActionColors`), a step lighter hovered, r8, 13 pt semibold, 15 × 12 pt
/// in, held at 98 %, both on Dew's springs, whatever Dew's "Allow Animations" says: the strip sets no policy), or, with
/// no role, the quiet one beside the main one (the same size and type in secondary, on primary at 7 %, 10 % hovered, 14
/// % held, tinted from the Mac's appearance like the strip, not from Dew's theme; its hover and press change at once).
/// One line, its label centered in the width it's given; `naturalSize` is its label's (the button doesn't stretch). An
/// icon (`symbol`, 12 pt, in a 20 × 15 box) goes before the title, as a modal's action button has it.
@MainActor
final class GuideActionButton: NSView {
  private let label = Label(labelWithString: "")
  private let glyph = StillLayer()
  private let role: ActionButtonRole?
  private let symbol: String?
  private let palette: Palette?
  private let action: () -> Void
  private var hovering = false
  private var pressed = false
  /// The curve the next fill change runs on: the press's after a press change, else the hover's. At the app's length
  /// (`Motion`), never gated: the strip sets no policy.
  private var fillMotion: Animation = Motion.scaled(.interactiveSpring())
  private var tracking: NSTrackingArea?
  private var quiet: Bool { role == nil }
  /// The keys that press it, shown after the title (`ModalActionButtonView`'s hints): on a main or cancel button always,
  /// on others while hovered. A skinny button (`skinny: true`) fills the width it's given, at least 200 pt, its hints at
  /// the trailing edge and an invisible copy of them before the icon, so the title stays centered; any other lays out
  /// icon, title, 5 pt, hints from 15 pt in, as one group centered in its width.
  private let keys: [String]
  private let skinny: Bool
  private let caps = ActionKeyCaps()

  init(title: String, role: ActionButtonRole?, symbol: String? = nil, keys: [String] = [], skinny: Bool = false, palette: Palette?,
       action: @escaping () -> Void) {
    self.role = role
    self.symbol = symbol
    self.keys = keys
    self.skinny = skinny
    self.palette = palette
    self.action = action
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 8
    layer?.cornerCurve = .continuous
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    label.stringValue = title
    DewType.track(label, 13, weight: .semibold)
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    label.alignment = .center
    addSubview(label)
    addSubview(caps)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(title)
    Pointer.button(self)
  }

  private var shownKeys: [String] { (hovering || role == .mainAction || role == .cancelAction) ? keys : [] }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  private var glyphWidth: CGFloat { symbol == nil ? 0 : 20 }

  /// The label's size (and its icon's), 15 pt in at the sides and 12 above and below.
  var naturalSize: CGSize {
    let s = label.intrinsicContentSize
    let capsWidth = caps.measure(shownKeys, appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2)
    let width = glyphWidth + ceil(s.width - 4) + 30 + (capsWidth > 0 ? (skinny ? 2 : 1) * (capsWidth + 5) : 0)
    return CGSize(width: skinny ? max(200, width) : width, height: ceil(s.height) + 24)
  }

  private var colors: (fill: NSColor, ink: NSColor) {
    guard let role else {
      return (NSColor.labelColor.opacity(pressed ? 0.14 : hovering ? 0.1 : 0.07), .secondaryLabelColor)
    }
    let c = ActionColors.colors(for: role, background: palette?.background ?? .staticBackground, accent: palette?.accent ?? .accentMain,
                                onAccent: palette.map { HintInk.onAccentFill($0) })
    // `StandardButtonStyle.currentColor(pressed:hovered:)`.
    return (pressed ? c.hovered.highlighted(.low) : hovering ? c.hovered : c.fill, hovering ? c.hoveredInk : c.ink)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let c = colors
    // Hover on `.interactiveSpring()`, a press change on the press curve. Not held back by Dew's "Allow Animations":
    // the strip sets no policy, so animations are on there. Only a changed fill moves (a layout that changes nothing
    // leaves a motion running), and the first fill is just set (nothing showed before it).
    if let layer {
      LayerMotion.replace(layer, "backgroundColor", to: c.fill.cgColor(in: appearance), animation: quiet ? nil : fillMotion,
                              gated: false)
    }
    fillMotion = Motion.scaled(.interactiveSpring())
    label.textColor = c.ink
    let s = label.intrinsicContentSize
    let capsWidth = caps.update(shownKeys, hovering: hovering, ink: c.ink, appearance: appearance, scale: window?.backingScaleFactor ?? 2)
    let capsRoom = capsWidth > 0 ? (skinny ? 2 : 1) * (capsWidth + 5) : 0
    let textWidth = min(ceil(s.width - 4), max(0, bounds.width - 30 - glyphWidth - capsRoom))
    // Skinny: the icon and title centered in the whole width (the hints' invisible copy balances them), the hints 15 pt
    // from the trailing edge. Else icon, title and hints as one group, centered.
    let x = skinny ? (bounds.width - glyphWidth - textWidth) / 2 : (bounds.width - glyphWidth - textWidth - capsRoom) / 2
    let capsX = skinny ? bounds.width - 15 - capsWidth : x + glyphWidth + textWidth + 5
    caps.frame.origin = CGPoint(x: capsX, y: (bounds.height - ActionKeyCaps.height) / 2)
    if let symbol, let g = IconGlyph.draw(.symbol(symbol), .init(color: c.ink, fontSize: 12, size: 15, height: 15), cache: nil, offline: true,
                                               appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      g.apply(to: glyph)
      glyph.contentsScale = window?.backingScaleFactor ?? 2
      glyph.frame = g.frame.offsetBy(dx: x + 2.5, dy: (bounds.height - 15) / 2)
    }
    label.frame = CGRect(x: x + glyphWidth - 2, y: (bounds.height - s.height) / 2, width: textWidth + 4, height: s.height)
  }

  private func setPressed(_ on: Bool) {
    guard on != pressed, let layer else { return }
    pressed = on
    let scale: CGFloat = on ? 0.98 : 1
    let c = CGPoint(x: bounds.width * (0.5 - layer.anchorPoint.x), y: bounds.height * (0.5 - layer.anchorPoint.y))
    var t = CATransform3DMakeTranslation(c.x, c.y, 0)
    t = CATransform3DScale(t, scale, scale, 1)
    t = CATransform3DTranslate(t, -c.x, -c.y, 0)
    let press: Animation = Motion.scaled(on ? .interactiveSpring() : .spring(response: 0.2, dampingFraction: 0.3))
    LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: t), animation: quiet ? nil : press, gated: false)
    fillMotion = press
    needsLayout = true
  }

  /// Presses it from the keyboard (⏎ / ⎋).
  func perform() { action() }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { setPressed(true) }
  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) { setPressed(bounds.contains(convert(event.locationInWindow, from: nil))) }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    setPressed(false)
    if inside { action() }
  }
}

/// Codex's ‹, back to Dew (`backButton`): `chevron.left`, 12 pt semibold, secondary, in a 28 pt circle of primary at 7 %.
@MainActor
final class GuideBackButton: NSView {
  var action: (() -> Void)?
  private let circle = StillShapeLayer()
  private let glyph = StillLayer()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    circle.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
    layer?.addSublayer(circle)
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    circle.frame = bounds
    circle.path = CGPath(ellipseIn: bounds, transform: nil)
    circle.fillColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
    let scale = window?.backingScaleFactor ?? 2
    if let image = SymbolImages.image("chevron.left", pointSize: 12, weight: .semibold, color: .secondaryLabelColor,
                                     appearance: appearance, scale: scale) {
      image.apply(to: glyph)
      glyph.frame = GuideGlyph.centered(image.size, in: bounds, scale: scale)
    }
  }

  /// In a window (its scale known), laid out again: the glyph's pixel.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    needsLayout = true
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  /// The circle takes the click (`.contentShape(Circle())`).
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let superview else { return nil }
    let local = convert(point, from: superview)
    let r = bounds.width / 2
    return hypot(local.x - bounds.midX, local.y - bounds.midY) <= r ? self : nil
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { layer?.opacity = 0.6 }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    layer?.opacity = 1
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }
}

// MARK: - The arrow, the check, the dots

/// The arrow pointing up at the list (down: at what's below it) (PermissionGuideView.swift's `NudgingArrow`, in AppKit;
/// also on Safari's folder panel): a filled block arrow in Dew's accent (`arrowshape.up.fill`, 19 pt semibold, no
/// circle) in a 22 × 24 frame. Every 3 s it rises 4 pt toward what it points at and back, eased in and out with no bounce
/// (each way 0.45 s at the app's length, then a 2.3 s rest), on a clock it can share with what rises with it (the strip:
/// Dew's icon in the row, `PermissionGuideView.nudgeStart`); else its own, from when it appears. Not with Reduce Motion.
/// Hidden from VoiceOver (the line beside it says what to do).
@MainActor
final class NudgingArrow: NSView {
  /// How far it rises, how long each way and the rest between (`NudgingArrow.rise`, `.stroke`, `.rest`).
  static let rise: CGFloat = 4
  static let stroke: Double = 0.45
  static let rest: Double = 2.3
  static let size = CGSize(width: 22, height: 24)

  private let accent: NSColor
  private let reduceMotion: Bool
  private let pointsDown: Bool
  /// The shared clock's start (media time), nil: its own.
  private let clock: (() -> CFTimeInterval?)?
  private let glyph = StillLayer()

  init(accent: NSColor, reduceMotion: Bool, pointsDown: Bool = false, clock: (() -> CFTimeInterval?)? = nil) {
    self.accent = accent
    self.reduceMotion = reduceMotion
    self.pointsDown = pointsDown
    self.clock = clock
    super.init(frame: .zero)
    wantsLayer = true
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window != nil else { glyph.removeAnimation(forKey: Self.nudgeKey); return }
    // In a window (its scale known): the arrow's pixel (`GuideGlyph`).
    needsLayout = true
    guard !reduceMotion, glyph.animation(forKey: Self.nudgeKey) == nil else { return }
    let start = clock.map { $0() } ?? CACurrentMediaTime()
    if let start { Self.nudge(glyph, from: start, toward: pointsDown ? Self.rise : -Self.rise) }
  }

  static let nudgeKey = "dew.nudge"

  /// `NudgingArrow.run` as one Core Animation loop on `layer`, its first turn from `start` (media time): the rest, then
  /// the rise and the fall, eased. The rest is the loop's (as designed); each stroke at the app's length
  /// (`Motion.duration`). Animations off: no stroke to play, nothing moves.
  static func nudge(_ layer: CALayer, from start: CFTimeInterval, toward reach: CGFloat) {
    let stroke = Motion.duration(Self.stroke)
    guard stroke > 0 else { return }
    // motion: a loop: the rest as designed, each stroke at the app's length
    let period = rest + 2 * stroke
    let loop = CAKeyframeAnimation(keyPath: "transform.translation.y")
    loop.values = [0, 0, reach, 0]
    loop.keyTimes = [0, NSNumber(value: rest / period), NSNumber(value: (rest + stroke) / period), 1]
    let eased = CAMediaTimingFunction(name: .easeInEaseOut)
    loop.timingFunctions = [CAMediaTimingFunction(name: .linear), eased, eased]
    loop.duration = period  // motion: the loop's period: its rest as designed, each stroke through Motion.duration above
    loop.repeatCount = .infinity
    loop.beginTime = layer.convertTime(start, from: nil)  // motion: the caller's start (media time), not a length
    loop.isRemovedOnCompletion = false
    layer.add(loop, forKey: nudgeKey)
  }

  override func layout() {
    super.layout()
    let scale = window?.backingScaleFactor ?? 2
    if let image = SymbolImages.image(pointsDown ? "arrowshape.down.fill" : "arrowshape.up.fill", pointSize: 19, weight: .semibold,
                                     color: accent, appearance: effectiveAppearance, scale: scale) {
      image.apply(to: glyph)
      glyph.frame = GuideGlyph.centered(image.size, in: bounds, scale: scale)
    }
  }
}

/// The check in Dew's accent, popping in with a small burst around it (`SuccessBadge`): `checkmark` at half the size,
/// heavy, white, on a circle in the accent, growing from 30 % and fading in on a spring (response 0.34, damping 0.55;
/// Reduce Motion: a 0.15 s fade, no growth). Ten dots (4 and 3 pt, the accent and it at 60 %) run out from 0.3 to 1.05
/// × the size (ease out, 0.65 s, after 0.06 s); their opacity is `burst ? 0 : (shown ? 1 : 0)`, which is 0 before and
/// after (both flags change in the same update), so they don't show. Hidden from VoiceOver but its identifier.
@MainActor
final class SuccessBadge: NSView {
  private let accent: NSColor
  private let reduceMotion: Bool
  private let size: CGFloat
  private let check = StillLayer()
  /// The accent circle: a layer's background under a circular corner.
  private let circle = StillLayer()
  private let glyph = StillLayer()
  private var dots: [CAShapeLayer] = []
  private var popped = false

  init(accent: NSColor, reduceMotion: Bool, size: CGFloat = 22) {
    self.accent = accent
    self.reduceMotion = reduceMotion
    self.size = size
    super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
    wantsLayer = true
    layer?.masksToBounds = false
    check.actions = ["bounds": NSNull(), "position": NSNull()]
    circle.actions = ["backgroundColor": NSNull(), "cornerRadius": NSNull(), "bounds": NSNull(), "position": NSNull()]
    circle.cornerCurve = .circular
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    if !reduceMotion {
      for i in 0..<10 {
        let dot = StillShapeLayer()
        let d: CGFloat = i.isMultiple(of: 2) ? 4 : 3
        dot.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        dot.path = CGPath(ellipseIn: dot.bounds, transform: nil)
        dot.opacity = 0
        dot.actions = ["position": NSNull(), "opacity": NSNull(), "fillColor": NSNull()]
        layer?.addSublayer(dot)
        dots.append(dot)
      }
    }
    check.addSublayer(circle)
    check.addSublayer(glyph)
    check.opacity = 0
    layer?.addSublayer(check)
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityIdentifier("permissionGuide.check")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func dotPosition(_ i: Int, reach: CGFloat) -> CGPoint {
    let angle = Double(i) / 10 * 2 * .pi
    return CGPoint(x: size / 2 + cos(angle) * reach, y: size / 2 + sin(angle) * reach)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // In a window (its scale known): the check's pixel (`GuideGlyph`).
    if window != nil { needsLayout = true }
    guard window != nil, !popped else { return }
    // `.onAppear`.
    popped = true
    layoutSubtreeIfNeeded()
    let show: Animation = Motion.scaled(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 0.55))
    PermissionGuideContent.animate(check, "opacity", from: 0, to: 1, animation: show)
    if !reduceMotion {
      PermissionGuideContent.animate(check, "transform.scale", from: 0.3, to: 1, animation: show)
      let burst = Motion.scaled(Animation.easeOut(duration: 0.65).delay(0.06))
      for (i, dot) in dots.enumerated() {
        PermissionGuideContent.animate(dot, "position", from: NSValue(point: dotPosition(i, reach: size * 0.3)),
                                           to: NSValue(point: dotPosition(i, reach: size * 1.05)), animation: burst)
      }
    }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let box = CGRect(x: 0, y: 0, width: size, height: size)
    check.bounds = box
    check.position = CGPoint(x: size / 2, y: size / 2)
    circle.frame = box
    circle.cornerRadius = size / 2
    circle.backgroundColor = accent.cgColor(in: appearance)
    let scale = window?.backingScaleFactor ?? 2
    if let image = SymbolImages.image("checkmark", pointSize: size * 0.5, weight: .heavy, color: .white, appearance: appearance,
                                     scale: scale) {
      image.apply(to: glyph)
      // The centered image rounded to a pixel (`GuideGlyph.centered`; unrounded, the check sat 0.24 px left at 1x).
      glyph.frame = GuideGlyph.centered(image.size, in: box, scale: scale)
    }
    for (i, dot) in dots.enumerated() {
      dot.fillColor = (i.isMultiple(of: 2) ? accent : accent.opacity(0.6)).cgColor(in: appearance)
      if dot.animation(forKey: "dew.guide.position") == nil { dot.position = dotPosition(i, reach: popped ? size * 1.05 : size * 0.3) }
    }
  }
}

/// "1 of 2", HeyClicky's notch card's way (PermissionGuideView.swift's `StepDots`, in AppKit): the count (11.5 pt medium,
/// secondary, even digits), 6 pt, and a 5 pt capsule per step, 3 pt apart, the current one 12 pt long; done and current
/// in the accent, the rest primary at 15 %. At its own size.
@MainActor
final class StepDots: NSView {
  private let index: Int
  private let count: Int
  private let accent: NSColor
  private let label = Label(labelWithString: "")
  private var capsules: [CALayer] = []

  init(index: Int, count: Int, accent: NSColor) {
    self.index = index
    self.count = count
    self.accent = accent
    super.init(frame: .zero)
    wantsLayer = true
    label.stringValue = "\(index) of \(count)"
    DewType.track(label, 11.5, weight: .medium, design: .monospacedDigit)
    label.textColor = .secondaryLabelColor
    addSubview(label)
    for _ in 1...max(count, 1) {
      let capsule = StillLayer()
      capsule.cornerRadius = 2.5
      capsule.cornerCurve = .continuous  // a capsule: Core Animation's continuous corner (Shapes.fill)
      capsule.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
      layer?.addSublayer(capsule)
      capsules.append(capsule)
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel("\(index) of \(count)")
    setAccessibilityIdentifier("permissionGuide.step")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var capsulesWidth: CGFloat {
    (1...max(count, 1)).reduce(CGFloat(0)) { $0 + ($1 == index ? CGFloat(12) : CGFloat(5)) } + CGFloat(max(count, 1) - 1) * 3
  }

  override var fittingSize: NSSize {
    let s = label.intrinsicContentSize
    return NSSize(width: ceil(s.width - 4) + 6 + capsulesWidth, height: max(ceil(s.height), 5))
  }

  override var intrinsicContentSize: NSSize { fittingSize }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let s = label.intrinsicContentSize
    label.frame = CGRect(x: -2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
    var x = ceil(s.width - 4) + 6
    for (k, capsule) in capsules.enumerated() {
      let i = k + 1
      let w: CGFloat = i == index ? 12 : 5
      // Centered on a pixel (a half going down): on the half point it sat 0.5 px high, blurred over six rows (the line
      // is 14 pt tall, so 4.5 pt in).
      capsule.frame = CGRect(x: x, y: Pixel.round((bounds.height - 5) / 2, scale: window?.backingScaleFactor ?? 2), width: w, height: 5)
      capsule.backgroundColor = (i <= index ? accent : NSColor.labelColor.opacity(0.15)).cgColor(in: appearance)
      x += w + 3
    }
  }
}

// MARK: - Dew's row

/// `DewRowLayout`: the row's layout, which the strip's line (and the reopen under the row) follow. Codex's proportions:
/// a 32 pt icon 6 pt in, 10 pt before the name, in the 42 pt row.
enum DewRowLayout {
  static let padding: CGFloat = 6
  static let iconSize: CGFloat = 32
  static let iconSpacing: CGFloat = 10
  static let height: CGFloat = 42
  /// The icon's center and the name's leading edge, from the row's.
  static var iconCenter: CGFloat { padding + iconSize / 2 }
  static var nameLeading: CGFloat { padding + iconSize + iconSpacing }
}

/// A row like System Settings' list rows, Dew's icon and name, which the user drags into the list above (Finder's drag
/// of the app) (PermissionGuideView.swift's `DewRow`, in AppKit): the bundle's icon (32 pt, 6 pt in, read once), 10 pt,
/// the name (13.5 pt medium), 12 pt from the right, 42 pt tall (`DewRowLayout`, Codex's proportions), on the control
/// background (r10, a primary 9 % edge inside it). Its icon rises with the strip's arrow, on the strip's clock (`clock`;
/// not when done). Under the pointer it lifts to invite the drag: the edge at 16 %, a black 16 % shadow (8 pt, 3 down),
/// 101.2 % and 1.5 pt up (a spring, response 0.3, damping 0.7; with Reduce Motion it doesn't grow or move); dragged, it
/// fades to 45 % (0.15 s). With the grant its icon gets the check (14 pt, 4 pt past its bottom right corner). Tooltip:
/// "Drag into the list in System Settings".
@MainActor
final class DewRow: NSView, GuidePiece {
  enum Mode { case draggable, done }
  private let appName: String
  private let accent: NSColor
  let state: Mode
  private let reduceMotion = PermissionGuideContent.reduceMotion
  private let card = StillLayer()
  /// The edge: a layer's 1 pt border under Core Animation's continuous corner (as the strip's edge); the path stroke
  /// was up to 33-54 levels off at the corners.
  private let edge = StillLayer()
  private let icon = StillLayer()
  private let name = Label(labelWithString: "")
  /// The strip's rise clock (`PermissionGuideView.nudgeStart`).
  private let clock: (() -> CFTimeInterval?)?
  private var badge: SuccessBadge?
  private var drag: AppDragView?
  private var tip: ToolTip?
  private var tracking: NSTrackingArea?
  private var hovering = false
  private var dragging = false
  private var shownLifted = false
  /// The scale the icon was read at (`DewRow.appIcon`: once, a fixed bitmap).
  private var iconScale: CGFloat = 0

  private var lifted: Bool { state == .draggable && !dragging && hovering }

  init(appName: String, accent: NSColor, state: Mode, clock: (() -> CFTimeInterval?)? = nil) {
    self.appName = appName
    self.accent = accent
    self.state = state
    self.clock = clock
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = false
    card.cornerRadius = 10
    card.cornerCurve = .continuous
    card.shadowColor = NSColor.black.cgColor
    card.shadowOpacity = 0
    card.shadowRadius = 0
    card.shadowOffset = .zero
    card.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "shadowPath": NSNull()]
    edge.cornerRadius = 10
    edge.cornerCurve = .continuous
    edge.borderWidth = 1
    edge.actions = ["bounds": NSNull(), "position": NSNull(), "borderColor": NSNull()]
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(card)
    layer?.addSublayer(edge)
    layer?.addSublayer(icon)
    name.stringValue = appName
    DewType.track(name, 13.5, weight: .medium)
    name.lineBreakMode = .byTruncatingTail
    addSubview(name)
    if state == .done {
      let badge = SuccessBadge(accent: accent, reduceMotion: reduceMotion, size: 14)
      addSubview(badge)
      self.badge = badge
    } else {
      let drag = AppDragView()
      drag.onDragging = { [weak self] on in self?.setDragging(on) }
      drag.setAccessibilityIdentifier("permissionGuide.dragIcon")
      addSubview(drag)
      self.drag = drag
    }
    tip = ToolTip(on: self, app: PermissionGuideContent.app, text: { "Drag into the list in System Settings" }, layer: .standalone)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat { DewRowLayout.height }

  /// `.offset(y: nudged && state == .draggable ? -NudgingArrow.rise : 0)`: the icon rises with the strip's arrow.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window != nil else { icon.removeAnimation(forKey: NudgingArrow.nudgeKey); return }
    guard state == .draggable, !reduceMotion, icon.animation(forKey: NudgingArrow.nudgeKey) == nil, let start = clock?() else { return }
    NudgingArrow.nudge(icon, from: start, toward: -NudgingArrow.rise)
  }

  private func setDragging(_ on: Bool) {
    guard on != dragging, let layer else { return }
    dragging = on
    // `.animation(.easeOut(duration: 0.15), value: dragging)`; when `lifted` changes with it (a drag from under the
    // pointer), the inner `.animation(_, value: lifted)` takes the whole change, the fade too.
    let fade: Animation = Motion.scaled(lifted != shownLifted ? .spring(response: 0.3, dampingFraction: 0.7) : .easeOut(duration: 0.15))
    LayerMotion.set(layer, "opacity", to: on ? 0.45 : 1, animation: fade, gated: false)
    updateLift()
  }

  /// `.animation(.spring(response: 0.3, dampingFraction: 0.7), value: lifted)`.
  private func updateLift() {
    let on = lifted
    guard on != shownLifted, let layer else { return }
    shownLifted = on
    let spring = Motion.scaled(Animation.spring(response: 0.3, dampingFraction: 0.7))
    let appearance = effectiveAppearance
    LayerMotion.replace(edge, "borderColor", to: NSColor.labelColor.opacity(on ? 0.16 : 0.09).cgColor(in: appearance), animation: spring,
                            gated: false)
    LayerMotion.set(card, "shadowOpacity", to: on ? 0.16 : 0, animation: spring, gated: false)
    LayerMotion.set(card, "shadowRadius", to: on ? 8 : 0, animation: spring, gated: false)
    LayerMotion.replace(card, "shadowOffset", to: NSValue(size: Shadow.offset(down: on ? 3 : 0, for: card)), animation: spring, gated: false)
    guard !reduceMotion else { return }
    // 101.2 % about the center, 1.5 pt up.
    let s: CGFloat = on ? 1.012 : 1
    let c = CGPoint(x: bounds.width * (0.5 - layer.anchorPoint.x), y: bounds.height * (0.5 - layer.anchorPoint.y))
    var t = CATransform3DMakeTranslation(c.x, c.y + (on ? -1.5 : 0) * (isFlippedUp ? -1 : 1), 0)
    t = CATransform3DScale(t, s, s, 1)
    t = CATransform3DTranslate(t, -c.x, -c.y, 0)
    LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: t), animation: spring, gated: false)
  }

  /// The row's own layer sits in its superview's coordinates: up is −y there only when that superview is flipped.
  private var isFlippedUp: Bool { !(superview?.isFlipped ?? true) }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    card.frame = bounds
    card.backgroundColor = NSColor.controlBackgroundColor.cgColor(in: appearance)
    card.shadowPath = Shapes.continuous(bounds, radius: 10)
    edge.frame = bounds
    // Not under the lift's spring (LayerMotion's key): that runs to the color itself.
    if edge.animation(forKey: "dew.borderColor") == nil {
      edge.borderColor = NSColor.labelColor.opacity(shownLifted ? 0.16 : 0.09).cgColor(in: appearance)
    }
    // The bundle's icon, as System Settings' list shows Dew (not an App icon alternate on the Dock), read once into a
    // fixed bitmap (`DewRow.appIcon`), again only for another screen's scale.
    let size = DewRowLayout.iconSize
    if scale != iconScale {
      iconScale = scale
      let image = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
      var rect = NSRect(x: 0, y: 0, width: size * scale, height: size * scale)
      icon.contents = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) ?? image.layerContents(forContentsScale: scale)
      icon.contentsScale = scale
      icon.contentsGravity = .resizeAspect
      icon.minificationFilter = .trilinear
    }
    let iconFrame = CGRect(x: DewRowLayout.padding, y: (bounds.height - size) / 2, width: size, height: size)
    icon.frame = iconFrame
    badge?.frame = CGRect(x: iconFrame.maxX - 14 + 4, y: iconFrame.maxY - 14 + 4, width: 14, height: 14)
    let right = bounds.width - 12
    let ns = name.intrinsicContentSize
    let nameX = DewRowLayout.nameLeading
    name.frame = CGRect(x: nameX - 2, y: (bounds.height - ns.height) / 2, width: max(0, min(ns.width, right - nameX + 4)), height: ns.height)
    drag?.frame = bounds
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
  override func mouseEntered(with event: NSEvent) { hovering = true; updateLift() }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; updateLift() }
}

/// The row's drag: Dew itself (its bundle's file URL), the way Finder drags an app into a privacy list
/// (PermissionGuideView.swift's `AppDragSource` and `AppDragView`, in AppKit). Over the whole row; the open hand.
@MainActor
final class AppDragView: NSView, NSDraggingSource {
  var onDragging: ((Bool) -> Void)?

  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
  // Pointer action: permission-drag
  override func mouseDown(with event: NSEvent) {}

  // Pointer action: permission-drag
  override func mouseDragged(with event: NSEvent) {
    // As Finder writes an app it drags: the file URL, the old filenames list and the path (System Settings' lists take
    // a Finder-like drag most reliably, PermissionFlow, MIT).
    let url = Bundle.main.bundleURL
    let pasteboardItem = NSPasteboardItem()
    pasteboardItem.setString(url.absoluteString, forType: .fileURL)
    pasteboardItem.setPropertyList([url.path], forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))
    pasteboardItem.setString(url.path, forType: .string)
    let item = NSDraggingItem(pasteboardWriter: pasteboardItem)
    let point = convert(event.locationInWindow, from: nil)
    let side: CGFloat = 40
    item.setDraggingFrame(NSRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side),
                          contents: NSWorkspace.shared.icon(forFile: url.path))
    onDragging?(true)
    // Pointer action: permission-drag
    beginDraggingSession(with: [item], event: event, source: self)
  }

  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    context == .outsideApplication ? [.copy, .link, .generic] : []
  }

  func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
    onDragging?(false)
  }
}


/// A button's key hints (Modals/Design/ModalActionButton.swift's `KeycapView(token:highlighted:size: 17, style:
/// .actionButton(role))`, as the app's prompt buttons draw them, PromptCard's `layoutCaps`): no cap, the key in the
/// button's ink at 50 % (all of it hovered), 13 pt: a letter upper-cased rounded medium kerned −0.75, a word (esc,
/// space…) rounded medium, a symbol (↩) rounded bold; 2 pt either side, 17 pt tall.
@MainActor
final class ActionKeyCaps: NSView {
  static let height: CGFloat = 17
  private var shown: (keys: [String], color: NSColor, appearance: NSAppearance.Name, scale: CGFloat)?

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// Their width for `keys`, without drawing them.
  func measure(_ keys: [String], appearance: NSAppearance, scale: CGFloat) -> CGFloat {
    var x: CGFloat = 0
    for key in ShortcutModifiers.menuOrdered(keys) { x += 4 + Self.piece(key, color: .labelColor, appearance: appearance, scale: scale).width }
    return x
  }

  /// Draws `keys` (when they or their color changed) and returns their width; hidden when there are none.
  @discardableResult
  func update(_ keys: [String], hovering: Bool, ink: NSColor, appearance: NSAppearance, scale: CGFloat) -> CGFloat {
    let color = ink.withAlphaComponent(ink.alphaComponent * (hovering ? 1 : 0.5))
    if shown?.keys != keys || shown?.color != color || shown?.appearance != appearance.name || shown?.scale != scale {
      shown = (keys, color, appearance.name, scale)
      subviews.forEach { $0.removeFromSuperview() }
      layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
      var x: CGFloat = 0
      // `ModalActionButton`'s keys: in macOS's order (⌥⌘←).
      for key in ShortcutModifiers.menuOrdered(keys) {
        x += 2
        let piece = Self.piece(key, color: color, appearance: appearance, scale: scale)
        switch piece.content {
        case .image(let image):
          let l = StillLayer()
          l.contents = image.image
          l.contentsScale = image.scale
          l.frame = CGRect(x: x, y: (Self.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
          layer?.addSublayer(l)
        case .text(let field):
          let fs = field.intrinsicContentSize
          field.frame = CGRect(x: x - 2, y: (Self.height - fs.height) / 2, width: fs.width, height: fs.height)
          addSubview(field)
        case let .slash(l, size):
          l.position = CGPoint(x: x + size.width / 2, y: Self.height / 2)
          layer?.addSublayer(l)
        }
        x += piece.width + 2
      }
      frame.size = CGSize(width: x, height: Self.height)
    }
    isHidden = frame.width == 0
    return frame.width
  }

  private enum Content {
    case image(SymbolImages.Rendered)
    case text(NSTextField)
    /// `/`: the minus turned 120° (`Keycap.slashLayer`), the size of the unturned symbol.
    case slash(CALayer, CGSize)
  }

  private static func rounded(_ weight: NSFont.Weight) -> NSFont {
    // text-size: a keycap's letters (keycaps keep their size).
    let base = NSFont.systemFont(ofSize: 13, weight: weight)
    // text-size: the keycap's rounded face, at its fixed size.
    return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 13) } ?? base
  }

  /// One key: an SF Symbol for ↩ and the like, else its letters.
  private static func piece(_ key: String, color: NSColor, appearance: NSAppearance, scale: CGFloat) -> (content: Content, width: CGFloat) {
    let symbol = Keycap.symbol(key)
    // The shared key table's kind (`KeyGlyph`, as KeycapView's `kind`).
    let kind = Keycap.kind(symbol)
    if kind == .symbol,
       let image = SymbolImages.image(symbol, pointSize: 13, weight: .bold, color: color, appearance: appearance, scale: scale) {
      return (.image(image), image.size.width)
    }
    if kind == .slash, let slash = Keycap.slashLayer(pointSize: 13, color: color, appearance: appearance, scale: scale, flipped: true) {
      return (.slash(slash.layer, slash.size), slash.size.width)
    }
    let single = kind != .special
    let field = Label(labelWithAttributedString: NSAttributedString(string: single ? symbol.uppercased() : symbol, attributes: [
      .font: rounded(.medium), .foregroundColor: color, .kern: single ? -0.75 : 0,
    ]))
    return (.text(field), field.intrinsicContentSize.width - 4)
  }
}
