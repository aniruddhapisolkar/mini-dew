import AppKit
import DewCore

/// The side view on the split's panel glass: the view for `rightPanel.sideViewType` below the band, clipped to the
/// card's corners.
///
/// The panel glass itself is the root's `sidePanel` (a `PanelGlass` under this view, RootView's layout): this view
/// draws no fill on it. The extensions manager comes from `ExtensionShellSlots.sideView` (its "From folders on your Mac"
/// row fills with `palette.background.highlighted(.low)` on that glass).
@MainActor
final class SideViews: NSView {
  /// Fading out on its close (`RootView.fadeOutSidePanel`): still drawn, but the pointer goes through it and VoiceOver
  /// doesn't find it. Keys are left alone: the chat's field keeps the keyboard until the fade ends on purpose.
  var leaving = false {
    didSet { if !leaving { reshownWhileLeaving = false } }
  }
  /// The cheat sheet was put back in as a new showing during this fade (`prepare`): once per fade.
  private var reshownWhileLeaving = false
  /// The kept cheat sheet closed in place (`parkAfterCommit`): at opacity 0 from the close's first frame, under the
  /// hidden panel glass; it takes no clicks (its slot keeps it out of VoiceOver's reach and hides it a moment later).
  private(set) var parked = false
  override func hitTest(_ point: NSPoint) -> NSView? { leaving || parked ? nil : super.hitTest(point) }
  override func accessibilityChildren() -> [Any]? { leaving ? [] : super.accessibilityChildren() }
  override func accessibilityHitTest(_ point: NSPoint) -> Any? { leaving ? nil : super.accessibilityHitTest(point) }

  private let app: AppState
  private var current: (type: String, view: NSView)?
  /// Where `place` last put the side view (below the band, the card's size): a view made for a new type starts there.
  private var placedContent: CGRect?
  /// A release asked for in the root's layout pass, run right after its commit (`releaseAfterCommit`).
  private var pendingRelease: ScheduledWork?
  /// A park asked for in the root's layout pass, run right after its commit (`parkAfterCommit`).
  private var pendingPark: ScheduledWork?
  private static let cheatSheetType = String(describing: SideViewType.cheatSheet)
  /// The band's hairline over the view (`ToolbarBandDivider`): primary at 5 %, one pixel, at the band's edge (and the
  /// card's outline inset) as it opens or closes, never fading.
  private let divider = StillLayer()

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    layer?.cornerCurve = .continuous
    divider.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "hidden": NSNull()]
    divider.zPosition = 10
    layer?.addSublayer(divider)
  }

  /// Makes the view for the panel's type (outside layout: the root asks on each change of its state while the panel
  /// shows a side view; a view made in a layout pass starts its observations inside it).
  func prepare() {
    pendingRelease?.cancel()
    pendingRelease = nil
    // The cheat sheet asked for again while the closing panel still fades out: the same panel fades back in, so its
    // sheet is let go and put back in as a new showing, starting afresh (no search, Side Page off, at the top, its rows
    // worked out again).
    if leaving, !reshownWhileLeaving, current?.type == Self.cheatSheetType {
      reshownWhileLeaving = true
      releaseCurrent()
    }
    // The chat asked for again while the closing panel still fades out: its preferences and tips close, as on a new
    // Ask Dew panel (`SidePanelExtrasHolder`).
    if leaving { (current?.view as? any SidePanelExtrasHolder)?.closeExtras() }
    let type = String(describing: app.rightPanel.sideViewType)
    // The kept cheat sheet held while `DEW_RIGHT_PANEL_OPEN_OLD` was flipped on (a test, between presses), or a new one
    // held while it's flipped off: made again the way the switch says now.
    if type == Self.cheatSheetType, let held = current, held.type == type,
       (held.view is KeptCheatSheetSlotView) == RightPanelOpen.old {
      releaseCurrent()
    }
    // The same side view again: the kept cheat sheet closed in place shows again.
    guard current?.type != type else {
      unpark()
      return
    }
    releaseCurrent()
    let view: NSView
    if app.rightPanel.sideViewType == .cheatSheet, let commands = app.commandSystem {
      // Kept built after its first showing (`KeptCheatSheet`), its rows worked out again for this showing;
      // `DEW_RIGHT_PANEL_OPEN_OLD=1` (read at every showing): a new one each time.
      if RightPanelOpen.old {
        view = CheatSheet(env: commands.env, palette: app.palette)
      } else {
        let kept = KeptCheatSheet.kept(in: app, commands: commands)
        // A sheet of its own while the kept one is still in another view (a reopen during the close's fade): only this
        // view holds the kept one and lets go of it first, so this is a safeguard.
        let sheet = kept.host.superview == nil ? kept : KeptCheatSheet(commands: commands, palette: app.palette)
        // In its slot, which keeps it in the window while the panel is closed and counts this showing.
        view = KeptCheatSheetSlotView(sheet: sheet)
      }
    } else if app.rightPanel.sideViewType == .downloadManager {
      view = DownloadsSide(app: app)
    } else if app.rightPanel.sideViewType == .home {
      view = SplitHome(app: app)
    } else if app.rightPanel.sideViewType == .assistant {
      // Ask Dew: Dew Agent's chat (`ShellExtras.askDewPanel`), or, in a build without it, the panel with only its
      // composer (`AskDewPanel`).
      view = AppExtras.shell?.askDewPanel(app: app) ?? AskDewPanel(app: app)
    } else if let built = ExtensionShellSlots.sideView(app: app) {
      view = built
    } else {
      // `default: SplitScreenHomeView()` (tags, a side page's slot without one, other side modals).
      view = SplitHome(app: app)
    }
    addSubview(view)
    // At once where the one before it was (`place`), laid out now: a new side view while the panel shows (Extensions
    // after a docked popup's ‹ Back) otherwise sat 0 pt wide, or unlaid out when the change came after this turn's layout
    // pass, until the root's next layout reached it: an empty card committed for a frame or two between the old view's
    // going and the new one's first frame.
    if let placedContent {
      view.frame = placedContent
      view.layoutSubtreeIfNeeded()
    }
    current = (type, view)
  }

  /// The panel has gone (its fade ended, or it hid at once): the cheat sheet leaves it, after the card's own removal
  /// (`KeptCheatSheetSlotView.release`): the kept one goes back to the window, put back as a new one starts, and with
  /// `DEW_RIGHT_PANEL_OPEN_OLD=1` the next showing makes a new one. Other side views stay as they were (made again only
  /// for another type, as before); the Dew Agent chat closes its preferences and tips.
  func release() {
    pendingRelease?.cancel()
    pendingRelease = nil
    pendingPark?.cancel()
    pendingPark = nil
    // The chat stays made, but what Ask Dew's panel keeps for one showing (its preferences and tips,
    // `SidePanelExtrasHolder`) starts over, as with a new one.
    (current?.view as? any SidePanelExtrasHolder)?.closeExtras()
    guard current?.type == Self.cheatSheetType else { return }
    releaseCurrent()
  }

  /// `release()` from the root's layout pass (the panel hidden at once): right after the commit that hides it, so the
  /// layout pass reads and writes no state. Nothing to do (the usual case: every layout while the panel is shut) costs no
  /// observer.
  func releaseAfterCommit() {
    guard current?.type == Self.cheatSheetType || (current?.view as? any SidePanelExtrasHolder)?.showsExtras == true,
          pendingRelease == nil else { return }
    pendingRelease = ScheduledWork.afterCommit { [weak self] in
      guard let self else { return }
      self.pendingRelease = nil
      self.release()
    }
    // The after-commit observer runs on the run loop's next pass: wake it, or with nothing else to do the release would
    // wait for the next event.
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  /// Takes the current view out; a held kept sheet is put back as a new one starts (`KeptCheatSheetSlotView.release`).
  private func releaseCurrent() {
    pendingPark?.cancel()
    pendingPark = nil
    parked = false
    guard let current else { return }
    self.current = nil
    current.view.removeFromSuperview()
    (current.view as? KeptCheatSheetSlotView)?.release()
  }

  /// The panel holds the kept cheat sheet in its slot: a close keeps it in the window (`parkAfterCommit`). Stored
  /// state only (the root's layout pass reads it).
  var holdsKeptSheet: Bool { current?.view is KeptCheatSheetSlotView }

  /// The panel closed on the kept cheat sheet, from the root's layout pass: it stays in the window where it is,
  /// at opacity 0 at once (no fade) and taking no clicks; right after this commit its slot lets go of the keyboard and
  /// leaves VoiceOver's reach, and hides the sheet a moment later (`KeptCheatSheetSlotView.park`). Shown again by the
  /// next `prepare`. Each layout while it stays closed costs nothing.
  func parkAfterCommit() {
    guard !parked, let slot = current?.view as? KeptCheatSheetSlotView else { return }
    parked = true
    pendingRelease?.cancel()
    pendingRelease = nil
    layer.map { LayerMotion.set($0, "opacity", to: 0, animation: nil) }
    pendingPark = ScheduledWork.afterCommit { [weak self, weak slot] in
      guard let self else { return }
      self.pendingPark = nil
      guard self.parked, let slot, self.current?.view === slot else { return }
      slot.park(true)
    }
    // As `releaseAfterCommit`: wake the run loop, or the park waits for the next event.
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  /// Opening again on the kept cheat sheet (in `prepare`, outside layout): the same sheet shows (its opacity comes back
  /// with the panel's fade in, `RootView.fadeIn`).
  private func unpark() {
    pendingPark?.cancel()
    pendingPark = nil
    guard parked else { return }
    parked = false
    (current?.view as? KeptCheatSheetSlotView)?.park(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Shows the side view `prepare` made in `card`, `band` below its top (in the root's layout pass: stored state only).
  func place(card: CGRect, band: CGFloat, cornerRadius: CGFloat, motion: Animation?) {
    layer?.cornerRadius = cornerRadius
    LayerMotion.set(self, frame: card, animation: motion)
    let content = CGRect(x: 0, y: band, width: card.width, height: max(0, card.height - band))
    placedContent = content
    current?.view.frame = content
    let pixel = 1 / max(1, window?.backingScaleFactor ?? 2)
    let edge = band > 0.5 ? (band + (cornerRadius > 0 ? ShellGeometry.cardOutlineInset : 0)).rounded(.up) : 0
    divider.isHidden = edge == 0
    divider.backgroundColor = NSColor.labelColor.opacity(0.05).cgColor(in: effectiveAppearance)
    LayerMotion.set(divider, frame: CGRect(x: 0, y: edge - pixel, width: card.width, height: pixel), animation: motion)
  }
}

extension NSView {
  /// In a side card fading out on its close (`SideViews.leaving`, `PageCard.leaving`): a hover that starts now is
  /// ignored, as a leaving card takes no hover. For `mouseEntered` of views whose tracking areas are `.activeAlways`
  /// (they get the event whatever `hitTest` says): `guard !isInLeavingSideCard else { return }`. Walks up the
  /// superviews, on entry only.
  var isInLeavingSideCard: Bool {
    var view: NSView? = self
    while let current = view {
      if let side = current as? SideViews, side.leaving { return true }
      if let card = current as? PageCard, card.leaving { return true }
      view = current.superview
    }
    return false
  }
}
