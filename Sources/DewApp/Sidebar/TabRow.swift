import AppKit
import CoreImage
import DewCore

/// A page's row in the sidebar's list: a 36 pt pill in a 40 pt row, its fill by `TabRowPill` (the tint: the accent, at
/// 25 % unless opaque; hovered: two thirds of that; gray: the frame's highlight), embossed while selected or hovered
/// (`Emboss`) with a key's bottom under the emboss (`KeyEdge`; pressed, flat with it), the favicon in a
/// 25 pt slot, then the title. A sub-page sits 30 pt in. The list works out the hover from the pointer
/// (`TabListController.reconcileHover`, shared); the row reads it. A click goes to `AppState.clickTabRow`.
///
/// The row at rest and hovered, the click, rename (with Dew's suggestion), the context menu, the sub-page indicator,
/// the faded icon of a page that isn't loaded, the drag. Hovered: ✓ (Mark as done; its hover strikes the title through
/// and previews the sub-pages'), and after 0.3 s ⋯ (the page's menu) and the pin (always on a pinned page but one
/// above its list's line, where it comes with the pointer; at half on a row that isn't active); a sound's speaker and a
/// popped-out page's way back after them. A middle click closes it. ⋯, the pin and ✓ go in the order the person set, or
/// hide (`ButtonLayout.Place.pageRow`), and the person's own commands come with ⋯, run on this row's page
/// (`PageRowButtons`); on a narrow row or a pair's, they're at the top of the page's menu.
///
/// Pressed, the pill goes down like a key (0.5 × 1 pt, flat, gray where it had no fill) for at least 0.09 s and springs
/// back up. The shown page's fill grows with its loading ((x² + 0.3) / 1.3, from 23 %).
///
/// The icon slot: select mode's box; a page with sub-pages' caret, only while hovered (its favicon turns into it, as it
/// turns into a folder's when a page is held on it); hovered on a pinned page that moved, the way back; on the grip, its
/// dots; a report's emoji; the favicon. A page whose sub-pages are hidden says how many after its title.
///
/// Renaming, Save (or Cancel while nothing changed) at the end. On the active row, resting on a page without its own
/// name: "double-click to rename" under the title (caption, the accent), shimmering four times.
///
/// The slot's faces change as a card turning (`PivotY`): the face before turns away about its vertical middle, then the
/// next turns in (select mode's box the other way, as the rename's and the grip's faces); the caret turns in the same
/// way. The pin cross-fades between its outline and filled faces and stands up as it's pinned (`PinToggle`).
@MainActor
final class TabRow: NSView {
  /// The pointing hand (`Pointer`).
  private var pointer: Pointer?
  /// The open hand over the icon slot's face (`SlotHand`).
  private var slotHand: SlotHand?
  /// `TabRowIcon`'s `.dewPointerStyle(.grabIdle)`: where the slot's face is drawn (the favicon, a report's emoji, the
  /// rename's icon at 15 pt; the grip's dots the slot's height inside its padding), nil while select mode's box or the
  /// caret holds the slot or the row is dragged. Set in layout.
  private var openHandRect: CGRect?
  private let app: AppState
  private(set) var tab: BrowserTab
  private var section: TabListSection
  private var isSubTab: Bool
  /// The page's title, address, favicon and load as the list's feed last took them, once per display frame at most
  /// (`RowShownFields`, `SidebarRowFeed`): the row reads these instead of the page's own, so a page sending its
  /// address, title, favicon and load start in one frame lays the row out once. Nil (with `DEW_ROW_UPDATES_EACH=1`,
  /// outside the list, in a swipe's preview): the row reads its page, as before.
  private var feed: RowShownFields?
  /// `feed` when it's this page's (by its `tabID`).
  private var fed: RowShownFields? { feed.flatMap { $0.tabID == tab.id ? $0 : nil } }
  /// `fed` unless the page's own name changed since the feed took it (`TabRowTitle`'s): a rename shows at once, and the
  /// next frame's reading has it too.
  private var titleFed: RowShownFields? { fed.flatMap { $0.overriddenTitle == tab.overriddenTitle ? $0 : nil } }
  /// The window's current workspace as the list's cell last gave it (`RowCellCurrentWorkspace`): a cell waiting for
  /// reuse keeps the one it was shown with, so a switch doesn't draw its row again. Nil outside the list's cells and
  /// with `DEW_ROWS_AFTER_SWITCH_OLD=1`: the row reads the window's.
  private var cellCurrent: RowCellCurrentWorkspace?
  /// The window's inputs as the list watches them once for all its rows (`RowInputs`: the favorite and split, the
  /// palette, the preferences, the rename, the drag, Clean up's hover): the row tracks two to four properties of it, not
  /// about 16 on six objects. Nil outside the list's cells and with `DEW_ROW_INPUTS_EACH=1`: the row reads the window's.
  private var inputs: RowInputs?
  /// The pill's fill: a plain rounded layer (its continuous corners Core Animation's own), whose width grows with the
  /// loading from its leading edge; no path is built or sprung per step.
  private let fill = StillLayer()
  private let emboss = Emboss()
  /// A key's bottom under the emboss, as Lazy Search's highlighted row (`.keyEdge(pill.isEmbossed && !pressed, darkFoot: true)`).
  private let keyEdge = KeyEdge()
  private let favicon: Favicon
  private let title = Label(labelWithString: "")
  private var observation: StateObservation?
  /// The load fill's own watch: the shown page's loading moves only the fill, never the row's layout.
  private var progressObservation: StateObservation?
  /// Rename (TabRow's `SidebarTextField`): the field over the title, and what's typed.
  private var renameField: SidebarNSTextField?
  /// The rename field holds Dew Agent's suggestion (`renameWithDew`: the Dew Agent mark replaces the highlighter); deleting
  /// from it makes it the person's text.
  private var renameWithDew = false
  private var dewAgentSuggestion = ""
  /// While renaming, in the favicon's place: the highlighter (13 pt bold, primary at 70 %), or Dew Agent's mark (13 pt, the
  /// accent) while the field holds its suggestion (`TabRowIcon`).
  private let renameIcon = StillLayer()
  /// The dragged page's place in the list (TabRowCell): a dashed outline, lit where it lands.
  private let dropOutline = StillShapeLayer()
  private var mouseDownPoint: CGPoint?
  private var renameText = ""
  /// `SubTabIndicator`: a sub-page's L of 2 pt dots in the 25 pt slot before its pill.
  private let subTabDots = StillShapeLayer()
  /// `PinToggle` on a pinned page (closed, filled): bold 13 pt, primary at 60 %, the box at 85 %, half that on a row
  /// that isn't active.
  private let pin = StillLayer()
  // MARK: The hover's actions (`TabRow.actions`): ⋯, the pin, ✓, the speaker, the way back from a mini-window.
  // Each is made the first time it shows, with its tooltip, and kept from then on (hidden once gone), so
  // hovering in and out makes nothing again. `DEW_ROW_CONTROLS_EAGER=1`: all made with the row, as before.
  private var moreButton: TabActionButton?
  private var pinButton: PinToggle?
  private var doneButton: TabActionButton?
  private var audioButton: TabActionButton?
  /// An extension controlling the page (`ExtensionDebuggers`): its icon, at rest, where a playing page shows its speaker.
  /// Only a mark: the row takes its clicks and shows the page, with the marker and its Stop.
  private var controlledButton: TabActionButton?
  private var controlledIcon: ExtensionIcon?
  /// The mark's frame id as last tagged (`tabRow.extension.<page>.<extension>`).
  private var controlledTag: String?
  /// The screen share's mark, which stops it, or "Share this page instead" under the pointer (`ScreenShareRowButtons`).
  private var shareButton: TabActionButton?
  private var miniButton: TabActionButton?
  /// A kept-loaded page's mug (`BrowserTab.keepLoaded`, `KeepMarkGlyph`), which lets it unload.
  private var keepButton: TabActionButton?
  /// The person's own buttons (`PageRowButtons`), by command, each made the first time it shows and kept.
  private var ownButtons: [CommandID: TabActionButton] = [:]
  private var actionTips: [ToolTip] = []
  private var titleTip: ToolTip?
  /// Hover-intent waits (one shared row clock so moving left ↔ right never restarts a timer): short pause
  /// (`HoverIntentTiming.reaction`) before icon flips (caret, back arrow, drag grip) and paired `⋯`; longer pause
  /// (`HoverIntentTiming.secondary`) before normal-row `⋯`, unpinned pin, custom buttons, and the rename nudge.
  /// Mark as done (`✓`), `shareInstead`, and a pinned page's pin stay immediate.
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private let longHoverIntent = HoverIntent(delay: HoverIntentTiming.secondary)
  private var mainHovered: Bool { pairHalves ? hovered && !(shown.pair?.hoveringSide ?? false) : hovered }
  /// A draw-only copy (`drawOnly`) runs no hover timer: it draws the list's hover as the list's row shows it once settled.
  private var rowHoverSettled: Bool { (drawOnly || hoverIntent.isActive) && hovered }
  private var rowLongHovered: Bool { longHoverIntent.isActive && hovered }
  private var hoverSettled: Bool { rowHoverSettled && mainHovered }
  private var gripSettled: Bool { rowHoverSettled && shown.gripHovered && mainHovered }
  private var isLongHovered: Bool { rowLongHovered && mainHovered }
  private var wasHovered = false
  private var lastIconSlot: CGRect = .zero
  private var lastBackAfterSlot: CGRect = .zero
  private enum FastClickSlot { case caret, backInSlot, backAfter }
  private var fastClickSlot: FastClickSlot?
  private var hoveringDone = false
  private var pinHovered = false
  private var miniHovered = false
  private var shareHovered = false
  private var shownActions: [ObjectIdentifier: Bool] = [:]
  private var lastProgress: Double?
  /// Whether the fill showed the loading when last laid out (`fillShows` then): a row becoming or leaving the shown
  /// page takes its new width at once, as the fill's spring is keyed on the progress, not on whether it shows it.
  private var lastFillShows: Bool?
  /// The fill took a loading step on its spring since the last layout (`moveLoadFill`).
  private var fillMovedSinceLayout = false
  // MARK: The icon slot's other faces and the collapsed count (each made the first time it shows)
  private var caretButton: TabActionButton?
  private var backButton: TabActionButton?
  private var selectButton: TabActionButton?
  private let slotGlyph = StillLayer()
  private var count: Label?
  private var slotTips: [ToolTip] = []
  private var caretOpen: Bool?
  /// The face the slot shows, and the one turning away from it (`flipSlot`).
  private var shownFace: SlotFace?
  private var leavingFace: SlotFace?
  private var leavingWork: DispatchWorkItem?
  /// The grip's place (`e2eFrame("tabRow.grip.<id>")`): its dots are a layer. Made the first time the grip shows.
  private var gripProbe: ClickThroughView?
  /// Gone actions hide once faded (they're out of E2E's frames and the accessibility tree then).
  private var actionHides: [ObjectIdentifier: DispatchWorkItem] = [:]
  // MARK: Rename's Save / Cancel and the nudge (each made the first time it shows)
  private var save: RenameButton?
  private var nudge: Label?
  /// Still: its frame and points move only by the sweep (a bounds change from zero would play as a stretch).
  private let nudgeShimmer = StillGradientLayer()
  private var nudgeShown = false
  private var titleBrightness: CGFloat?
  private var lastPill: CGRect?
  /// The title struck through: ✓ hovered, the parent's ✓ hovered, or Clean up hovered.
  private let strike = Strikethrough()
  /// A thread's chat in Agents: its ✋ or unread dot at the title's end (`ThreadRowMark`), made the first time it shows.
  private var threadMark: (any ThreadRowMark)?
  // MARK: The press (`pressed`, `press(_:)`)
  private var pressed = false
  private var pressStart = Date.distantPast
  private var pressRelease: DispatchWorkItem?
  private static let minPress: TimeInterval = 0.09
  private static let pressTravel = CGSize(width: 0.5, height: 1)
  private var faviconActive: Bool?
  /// The icon's look last changed while Dew was unseen and not in front (`UnseenRowFade`): its next layout takes it at once.
  private var faviconChangedUnseen = false
  /// Takes the title's hover filter off once it has eased back to zero.
  private var titleFilterOff: DispatchWorkItem?
  // MARK: A pair's row (`TabRowPair.swift`), each made the first time a pair shows
  /// The faint outer pill on a plain row, and the two halves' tiles.
  private var pairPill: StillLayer?
  private var mainTile: StillLayer?
  private var sideTile: StillLayer?
  /// The side page's half (`PairedSideHalf`).
  private var pairHalf: PairSideHalf?
  /// The lit dashed outline while a held page would pair with this one (`AttachDropOutline`), and its E2E frame.
  private var attachOutline: StillShapeLayer?
  private var attachProbe: ClickThroughView?
  /// The slot's folder face while a page held on this row would make a folder with it (`SlotFace.folder`): the new
  /// folder's glyph (`FolderIcon`), made the first time it shows.
  private var folderFace: FolderIcon?

  /// `DEW_ROW_CONTROLS_EAGER=1`: a row makes every control it may show (the hover's five, the slot's three, the grip's
  /// place, "(N pages)", Save and the rename nudge) with their pointers and tooltips as it's made, hidden until they show,
  /// as rows used to. Off (the default): each is made the first time it shows, and kept.
  static let controlsEager = ProcessInfo.processInfo.environment["DEW_ROW_CONTROLS_EAGER"] == "1"

  /// `DEW_PREVIEW_ROWS_FULL=1`: a swipe preview's page rows are full rows (pointers, tooltips, their own observations),
  /// their tracking areas stripped on every preview layout, as they used to be. Off (the default): they're draw-only
  /// rows (`drawOnly`).
  static let previewRowsFull = ProcessInfo.processInfo.environment["DEW_PREVIEW_ROWS_FULL"] == "1"

  /// A swipe preview's copy, drawn only: no pointer, open hand, tooltips or hover areas, and controls made
  /// draw-only. It reads what it shows as it's made, and observes its page only while its preview is on screen
  /// (`setPreviewLive`): a swipe under way, or standing in for the column.
  let drawOnly: Bool
  /// Its preview is on screen (`setPreviewLive`); always false for a list row.
  private var previewLive = false

  init(app: AppState, tab: BrowserTab, section: TabListSection, isSubTab: Bool, feed: RowShownFields? = nil,
       cellCurrent: RowCellCurrentWorkspace? = nil, inputs: RowInputs? = nil, drawOnly: Bool = false) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabRow.init", launchTally) }
    self.app = app
    self.tab = tab
    self.section = section
    self.isSubTab = isSubTab
    self.feed = feed
    self.cellCurrent = cellCurrent
    self.inputs = inputs
    self.drawOnly = drawOnly
    favicon = Favicon(app: app)
    super.init(frame: .zero)
    if !drawOnly {
      ToolTipLane.mark(self)  // `TabRow`'s `.dewToolTipLane()`: its controls' tooltips keep clear of the whole row.
      pointer = Pointer(on: self)
      slotHand = SlotHand(on: self)
      for intent in [hoverIntent, longHoverIntent] {
        intent.onChange = { [weak self] active in if active { self?.needsLayout = true } }
      }
    }
    wantsLayer = true
    fill.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    fill.anchorPoint = CGPoint(x: 0, y: 0.5)
    fill.cornerRadius = Metrics.tabRowCornerRadius
    fill.cornerCurve = .continuous
    // `.keyEdge` inside `.embossed`: the emboss's shadow, the key's side, the fill, the pressed foot, the emboss's light.
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(keyEdge.side)
    layer?.addSublayer(fill)
    layer?.addSublayer(keyEdge.foot)
    layer?.addSublayer(emboss.light)
    dropOutline.lineWidth = 2
    dropOutline.lineCap = .round
    dropOutline.lineDashPattern = [4, 6]
    dropOutline.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "hidden": NSNull()]
    layer?.addSublayer(dropOutline)
    title.lineBreakMode = .byTruncatingTail
    title.maximumNumberOfLines = 1
    addSubview(favicon)
    addSubview(title)
    subTabDots.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
    layer?.addSublayer(subTabDots)
    pin.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
    layer?.addSublayer(pin)
    favicon.wantsLayer = true
    favicon.countsRenders = true
    // A draw-only row's favicon reads its page as it's given it, and observes only while the row does.
    if drawOnly { favicon.observes = false }
    favicon.show(tab, feed: feed)
    setAccessibilityIdentifier("tabRow.\(tab.id.uuidString)")
    setUpActions()
    tagActions()
    observe()
  }

  private func setUpActions() {
    // `DEW_ROW_CONTROLS_EAGER=1`: every control made now, in the order (and between the same layers) the row made them in
    // when it made them all up front. A draw-only row never makes them up front.
    let eager = Self.controlsEager && !drawOnly
    if eager { for kind in Action.allCases { _ = makeAction(kind, gone: false) } }
    layer?.addSublayer(strike.bar)
    if eager {
      _ = makeCaret()
      _ = makeBack()
      _ = makeSelect()
    }
    slotGlyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    slotGlyph.isHidden = true
    layer?.addSublayer(slotGlyph)
    if eager {
      _ = makeGripProbe()
      _ = makeCount()
      _ = makeSave()
      _ = makeNudge()
    }
    // No tooltips on a draw-only row: nothing of it takes the pointer.
    guard !drawOnly else { return }
    // `TabRowTitle`'s `dewToolTipReveal(revealsTitle ? tab.title ?? tab.urlString : "", shown: report title ?? drawnRowTitle,
    // side: .trailing)`: the page's title while the row cuts it off or shows another name; not beside the rename nudge,
    // nor for a page off screen while page previews are on (its card shows the whole title).
    titleTip = ToolTip.reveal(on: title, app: app, text: { [weak self] in
      guard let self, !self.nudgeShown,
            !(self.app.preferences.pagePreviews && !self.app.runtime.visibleTabIDs.contains(self.tab.id)) else { return "" }
      // A hub chat: the agent and its name ("Claude Code, Fix login"), as its row drops "<Agent> · ".
      if let row = self.shown.hubChat { return AgentHub.rowLabel(self.tab.drawnRowTitle, agentName: row.agentName) }
      return self.titleFed?.fullTitle ?? self.tab.title ?? self.tab.urlString
    }, shown: { [weak self] in
      self.map { row in
        if let chat = row.shown.hubChat { return AgentHub.rowTitle(row.tab.drawnRowTitle, agentName: chat.agentName) }
        return row.tab.liveState.takenByRaccoon ? TabRow.raccoonTrash(row.tab)
          : row.tab.liveState.pageReport?.title ?? row.titleFed?.title ?? row.tab.drawnRowTitle
      } ?? ""
    },
       font: { [weak self] in self?.title.font }, side: .trailing)
    titleTip?.rowHovered = { [weak self] in self?.hovered }
  }

  /// The trash a raccoon left where a stolen page's name was (`RaccoonTrash`'s bits after the first, two spaces apart).
  static func raccoonTrash(_ tab: BrowserTab) -> String { RaccoonTrash.bits(for: tab.id).dropFirst().joined(separator: "  ") }

  // MARK: Controls made on first need

  /// The hover's actions, in the order they sit at the pill's end.
  private enum Action: CaseIterable { case more, pin, done, controlled, audio, share, mini, keep }

  private func action(_ kind: Action) -> TabActionButton? {
    switch kind {
    case .more: return moreButton
    case .pin: return pinButton
    case .done: return doneButton
    case .controlled: return controlledButton
    case .audio: return audioButton
    case .share: return shareButton
    case .mini: return miniButton
    case .keep: return keepButton
    }
  }

  /// The made ones of the hover's actions, the person's own included.
  private var madeActions: [TabActionButton] { Action.allCases.compactMap { action($0) } + Array(ownButtons.values) }

  /// `pageRowButtonHover`: the pointer on one of the row's buttons keeps the page's preview card away (the button's
  /// tooltip has that place).
  private func wrapPageButtonHover(_ button: TabActionButton) {
    let own = button.onHover
    button.onHover = { [weak self] on in
      own?(on)
      self?.pageButtonHovered(on)
    }
  }

  /// The hover's action `kind`, made now if it isn't yet, set up as the row set it up when it made them all up front,
  /// hidden at zero opacity.
  /// `gone`: the row was laid out for this page already, so it starts as that layout left an action that didn't show
  /// (faded and 10 pt along, or scaled to nothing) and its first showing moves as it did then.
  private func makeAction(_ kind: Action, gone: Bool) -> TabActionButton {
    if let made = action(kind) { return made }
    let button: TabActionButton
    var tip: (@MainActor () -> ToolTip)?
    switch kind {
    case .more:
      button = TabActionButton(symbol: "ellipsis", rotation: -.pi / 2, drawOnly: drawOnly)
      moreButton = button
      button.setAccessibilityLabel("Page options")
      button.setAccessibilityIdentifier("tabRow.options")
      // A pop-up button: its whole box opens the menu on the press and on a right-click.
      button.opensMenuOnMouseDown = true
      button.action = { [weak self] in
        guard let self, let more = self.moreButton else { return }
        Menus.menu(TabRowMenu.items(for: self.tab, app: self.app, own: self.menuOwn))
          .popUp(positioning: nil, at: CGPoint(x: 0, y: more.bounds.maxY + 2), in: more)
      }
      // `.opensMenu`: with Dew in the background `dew ui click` lists the menu and `dew ui pick` runs an item.
      button.opensMenu { [weak self] in self.map { TabRowMenu.items(for: $0.tab, app: $0.app, own: $0.menuOwn) } ?? [] }
    case .pin:
      let pin = PinToggle(drawOnly: drawOnly)
      button = pin
      pinButton = pin
      pin.setAccessibilityIdentifier("tabRow.lock")
      pin.action = { [weak self] in
        guard let self else { return }
        // `hovered = false`: the pin shows its rest until the pointer leaves it and comes back.
        self.pinButton?.resetHover()
        self.pinHovered = false
        self.app.actions.togglePin(self.tab)
      }
      pin.onHover = { [weak self] on in self?.pinHovered = on; self?.needsLayout = true }
      tip = { [unowned pin, unowned self] in
        ToolTip(on: pin, app: self.app, side: .trailing) { [weak self] in
          guard let self else { return [] }
          // Its key pins or unpins the page in front, as ✓'s names Mark as done's (`togglePinPage`).
          return [DewToolTip(self.tab.pinned ? "Unpin page" : "Pin page", shortcut: self.app.keycaps(.togglePinPage))] }
      }
    case .done:
      button = TabActionButton(symbol: "checkmark", drawOnly: drawOnly)
      doneButton = button
      button.setAccessibilityLabel("Mark as done")
      button.setAccessibilityIdentifier("tabRow.done")
      button.action = { [weak self] in
        guard let self else { return }
        self.setHoveringDone(false)
        // (Tips hear a page marked done by the pointer: `markDoneByPointer`.)
        self.app.markDoneByPointer([self.tab])
      }
      button.onHover = { [weak self] on in self?.setHoveringDone(on) }
      tip = { [unowned button, unowned self] in
        ToolTip(on: button, app: self.app, side: .trailing) { [weak self] in
          guard let self else { return [] }
          // A pinned page's keys still ask first ("It's pinned"): its ✓ doesn't, so it shows none.
          let keys = self.tab.displayInSideView ? self.app.keycaps(.doneSidePage) : self.app.keycaps(.doneMainPage)
          return [DewToolTip("Mark as done", shortcut: self.tab.pinned ? [] : keys)]
        }
      }
    case .controlled:
      button = TabActionButton(symbol: "puzzlepiece.extension.fill", drawOnly: drawOnly)
      controlledButton = button
      button.passesClicks = true
      button.pointSize = 12
      if let system = app.extensions {
        // The extension's own icon at the favicon's size, in place of the puzzle piece.
        let icon = ExtensionIcon(system: system, id: shown.controlledBy?.extensionID ?? "", size: 15)
        button.addSubview(icon)
        button.glyph.isHidden = true
        controlledIcon = icon
      }
      tip = { [unowned button, unowned self] in
        ToolTip(on: button, app: self.app, side: .trailing) { [weak self] in
          guard let mark = self?.shown.controlledBy else { return [] }
          return [DewToolTip(ExtensionMarkerLabel.spoken(mark.name))]
        }
      }
    case .audio:
      button = TabActionButton(symbol: "speaker.wave.2.fill", drawOnly: drawOnly)
      audioButton = button
      button.action = { [weak self] in
        guard let self else { return }
        self.app.runtime.browser(for: self.tab)?.setAudioMuted(!self.tab.liveState.isMuted)
      }
    case .share:
      button = TabActionButton(symbol: ScreenSharePicker.sharingIcon, drawOnly: drawOnly)
      shareButton = button
      button.action = { [weak self] in
        guard let self else { return }
        if self.shown.sharing { self.app.runtime.stopScreenShare(involving: self.tab) } else { self.app.runtime.shareInstead(self.tab) }
      }
      button.onHover = { [weak self] on in self?.shareHovered = on; self?.needsLayout = true }
      tip = { [unowned button, unowned self] in
        ToolTip(on: button, app: self.app, side: .trailing) { [weak self] in
          [DewToolTip(self?.shown.sharing == false ? ScreenSharePicker.shareInsteadTitle : ScreenSharePicker.stopTitle)]
        }
      }
    case .mini:
      button = TabActionButton(symbol: "pip", drawOnly: drawOnly)
      miniButton = button
      button.mirrored = true
      button.setAccessibilityLabel("Back to the main window")
      button.action = { [weak self] in if let self { self.app.effects.returnFromMiniWindow(self.tab) } }
      button.onHover = { [weak self] on in self?.miniHovered = on; self?.needsLayout = true }
      tip = { [unowned button, unowned self] in
        ToolTip(on: button, app: self.app, side: .trailing) { [weak self] in
          guard let self else { return [] }
          return [DewToolTip("Back to the main window",
                             shortcut: self.tab.displayInSideView ? self.app.keycaps(.toggleSidePagePopOut) : self.app.keycaps(.toggleMainPagePopOut))]
        }
      }
    case .keep:
      // Kept loaded: the mug stays at rest (its steam rises under the pointer); a click lets the page unload, with Undo (`BrowserActions.setKeepLoaded`).
      button = TabActionButton(symbol: BrowserActions.KeepLoadedCopy.icon, drawOnly: drawOnly)
      keepButton = button
      button.movingGlyph = KeepMarkGlyph()
      button.setAccessibilityLabel(BrowserActions.KeepLoadedCopy.rowMark)
      button.setAccessibilityIdentifier("tabRow.keepLoaded")
      button.action = { [weak self] in
        guard let self else { return }
        self.app.actions.setKeepLoaded(false, for: self.tab)
      }
      tip = { [unowned button, unowned self] in
        ToolTip(on: button, app: self.app, side: .trailing) { [DewToolTip(BrowserActions.KeepLoadedCopy.rowMark)] }
      }
    }
    button.layer?.opacity = 0
    button.isHidden = true
    insertControl(button)
    wrapPageButtonHover(button)
    if let tip { addTip(slot: false, tip) }
    if gone, let layer = button.layer {
      shownActions[ObjectIdentifier(button)] = false
      if kind == .controlled || kind == .audio || kind == .share || kind == .mini || kind == .keep {
        scale(button, in: false, animation: nil)
      } else {
        LayerMotion.set(layer, "opacity", to: 0, animation: nil)
        LayerMotion.replace(layer, "transform.translation.x", to: 10, animation: nil)
      }
    }
    // Made on the row in front or under the pointer: its anchor too (`anchorActions`).
    if actionsAnchored {
      switch kind {
      case .more: anchorAction(button, "options", shows: true)
      case .pin: anchorAction(button, "lock", shows: true)
      case .done: anchorAction(button, "done", shows: true)
      case .controlled, .audio, .share, .mini, .keep: break
      }
    }
    return button
  }

  /// The slot's caret (a page with sub-pages, or a hub chat with pages), made the first time it shows. On a hub chat it
  /// folds or unfolds the thread's pages (`toggleHubChatPages`), else the page's sub-pages.
  private func makeCaret() -> TabActionButton {
    if let caretButton { return caretButton }
    let button = TabActionButton(symbol: "arrowtriangle.right.fill", managesTransform: false, drawOnly: drawOnly)
    caretButton = button
    button.isHidden = true
    button.action = { [weak self] in
      guard let self else { return }
      if let row = self.shown.hubChat {
        if let thread = self.app.library.agentThread(row.threadID) { self.app.actions.toggleHubChatPages(thread) }
      } else {
        self.app.actions.toggleCollapse(self.tab)
      }
    }
    insertControl(button)
    wrapPageButtonHover(button)
    return button
  }

  /// The slot's way back to the pinned page (hovered on a pinned page that moved), made the first time it shows.
  private func makeBack() -> TabActionButton {
    if let backButton { return backButton }
    let button = TabActionButton(symbol: "arrow.left", drawOnly: drawOnly)
    backButton = button
    button.isHidden = true
    button.action = { [weak self] in
      guard let self else { return }
      if let url = self.app.actions.resetToPinnedURL(self.tab) { self.app.runtime.navigate(self.tab, to: url) }
    }
    button.setAccessibilityLabel("Go back to pinned page")
    insertControl(button)
    wrapPageButtonHover(button)
    addTip(slot: true) { [unowned button, unowned self] in
      ToolTip(on: button, app: self.app, side: .trailing) { [weak self] in
        guard let self else { return [] }
        return [DewToolTip("Go back to pinned page",
                           shortcut: self.tab.displayInSideView ? self.app.keycaps(.goBackToSidePinnedUrl) : self.app.keycaps(.goBackToMainPinnedUrl))]
      }
    }
    return button
  }

  /// Tooltips of controls made in the row's layout, waiting to be made (`addTip`).
  private var pendingTips: [(slot: Bool, make: @MainActor () -> ToolTip)] = []
  private let tipsLater = ObserveLater()
  /// The row is in its `layout()`.
  private var layingOut = false

  /// A control's tooltip (none on a draw-only row). Made at once outside the row's layout (in `init`, with
  /// `DEW_ROW_CONTROLS_EAGER=1`); a control made as it first shows is made inside the row's layout, where a tooltip's
  /// observation would start inside AppKit's layout tracking (the row would then be laid out again on the tooltip's
  /// changes; `ObserveLater`'s note), so its tooltip is made at the app's next update flush, out of that layout,
  /// before the pointer's rest on it could show one.
  private func addTip(slot: Bool, _ make: @escaping @MainActor () -> ToolTip) {
    guard !drawOnly else { return }
    pendingTips.append((slot, make))
    if layingOut {
      tipsLater.startSoon { [weak self] in self?.makePendingTips() }
    } else {
      makePendingTips()
    }
  }

  private func makePendingTips() {
    let waiting = pendingTips
    pendingTips = []
    for (slot, make) in waiting {
      let tip = make()
      // `dewToolTipRowHovered(hovered)`: only while the list has the row under the pointer.
      tip.rowHovered = { [weak self] in self?.hovered }
      if slot { slotTips.append(tip) } else { actionTips.append(tip) }
    }
  }

  /// Select mode's box in the slot, made the first time it shows.
  private func makeSelect() -> TabActionButton {
    if let selectButton { return selectButton }
    let button = TabActionButton(symbol: "square", drawOnly: drawOnly)
    selectButton = button
    button.isHidden = true
    button.action = { [weak self] in if let self { self.app.actions.toggleSelection(self.tab) } }
    insertControl(button)
    return button
  }

  /// The grip's place, made (and tagged) the first time the grip shows.
  private func makeGripProbe() -> ClickThroughView {
    if let gripProbe { return gripProbe }
    let probe = ClickThroughView()
    gripProbe = probe
    probe.isHidden = true
    insertControl(probe)
    tagGrip()
    return probe
  }

  /// "(N pages)", made the first time it shows.
  private func makeCount() -> Label {
    if let count { return count }
    let label = Label(labelWithString: "")
    count = label
    DewType.track(label, 12)
    label.textColor = .secondaryLabelColor
    label.isHidden = true
    insertControl(label)
    return label
  }

  /// Rename's Save / Cancel, made the first time a rename starts.
  private func makeSave() -> RenameButton {
    if let save { return save }
    let button = RenameButton()
    save = button
    button.isHidden = true
    button.action = { [weak self] in self?.commitRenameFromButton() }
    insertControl(button)
    return button
  }

  /// "double-click to rename", made the first time it shows.
  private func makeNudge() -> Label {
    if let nudge { return nudge }
    let label = Label(labelWithString: "double-click to rename")
    nudge = label
    DewType.track(label, 10)  // caption1
    label.isHidden = true
    label.wantsLayer = true
    insertControl(label)
    return label
  }

  /// A control made after the row goes where the row made it, when it made them all up front, among its subviews: above
  /// the ones before it in that order, below the ones after it (and below the rename field and the slot's ←, made after
  /// them all), so drawing, hit testing and the accessibility order are as they were.
  private func insertControl(_ view: NSView) {
    let order: [NSView?] = [favicon, title, moreButton, pinButton, doneButton, audioButton, miniButton, keepButton, caretButton, backButton,
                            selectButton, gripProbe, count, save, nudge]
    guard let index = order.firstIndex(where: { $0 === view }) else { addSubview(view); return }
    let after = order[(index + 1)...].compactMap { $0 }.first { $0.superview === self }
    let later = after ?? subviews.first { $0 === renameField || $0 === backAfter }
    if let later { addSubview(view, positioned: .below, relativeTo: later) } else { addSubview(view) }
  }

  /// Tests: the row's controls that are made (`tabRow.options`, `.pin`, `.done` by their ids; the others by kind),
  /// and the tooltips and tracking areas on them.
  struct ControlsForTesting {
    var made: [String]
    /// Each made control's view, by its name in `made` (a control kept is the same view).
    var views: [String: ObjectIdentifier]
    var subviews: Int
    var tooltips: Int
    var trackingAreas: Int
  }
  var controlsForTesting: ControlsForTesting {
    let named: [(String, NSView?)] = [("more", moreButton), ("lock", pinButton), ("done", doneButton), ("audio", audioButton),
                                      ("mini", miniButton), ("keep", keepButton), ("caret", caretButton), ("back", backButton), ("select", selectButton),
                                      ("grip", gripProbe), ("count", count), ("save", save), ("nudge", nudge),
                                      ("backAfter", backAfter)]
    var views: [String: ObjectIdentifier] = [:]
    for (name, view) in named { if let view { views[name] = ObjectIdentifier(view) } }
    func areas(_ view: NSView) -> Int { view.trackingAreas.count + view.subviews.reduce(0) { $0 + areas($1) } }
    return ControlsForTesting(made: named.filter { $0.1 != nil }.map(\.0), views: views, subviews: subviews.count,
                              tooltips: actionTips.count + slotTips.count + (backAfterTip == nil ? 0 : 1), trackingAreas: areas(self))
  }

  /// Tests: what the row draws now. `motions`: the motions running on its layers (and their masks), by layer
  /// class and key; `fillCurrent`: the load fill at the width its page's loading gives now, in the pill it was laid out
  /// in; `face`: the icon slot's face; `pill`: its pill's fill, and whether it's embossed.
  struct DrawnForTesting {
    var motions: [String]
    var fillCurrent: Bool
    var face: String
    var pill: String
  }
  var drawnForTesting: DrawnForTesting {
    var motions: [String] = []
    func walk(_ layer: CALayer) {
      motions += (layer.animationKeys() ?? []).map { "\(type(of: layer)).\($0)" }
      if let mask = layer.mask { walk(mask) }
      for sublayer in layer.sublayers ?? [] { walk(sublayer) }
    }
    if let layer { walk(layer) }
    let reading = loadFill
    var fillCurrent = false
    if let pill = lastPill, reading == LoadFill(progress: fillProgress, shows: fillShows) {
      let want = Self.loadFillRect(reading.progress, in: pill), have = fill.frame
      fillCurrent = abs(want.minX - have.minX) < 0.01 && abs(want.width - have.width) < 0.01 && abs(want.height - have.height) < 0.01
    }
    return DrawnForTesting(motions: motions, fillCurrent: fillCurrent, face: shownFace.map { "\($0)" } ?? "none",
                           pill: "\(shown.pill.fill)\(shown.pill.isEmbossed ? " embossed" : "")")
  }

  /// `previewsDone` (✓ hovered while it shows): the title struck through, and the sub-pages' too (`setDonePreview`).
  private func setHoveringDone(_ on: Bool) {
    hoveringDone = on
    app.sidebar.hover.setDonePreview(on && showsDone, for: tab)
    needsLayout = true
  }

  /// ✓ shows on a hovered row not being renamed, a pinned one's too (it marks it done at once, `markDoneByPointer`);
  /// and, without the pointer, on the page row the tour's Done step or the Mark pages done tip points at
  /// (`HintSystem.showsDoneForRow`).
  private var showsDone: Bool {
    // Hidden by the person (`ButtonLayout.BuiltIn.pageDone`): ⌘W and a middle click still close.
    guard shown.pageRow.shows(.pageDone) else { return false }
    // A pair's row: on its main page's half only (`PairHalfActions`).
    if pairHalves { return hovered && !(shown.pair?.hoveringSide ?? false) }
    return (hovered || shown.tourDone) && !shown.renaming
  }

  /// The row draws a pair's two halves: a side page attached, the main page not being renamed or dragged.
  private var pairHalves: Bool { shown.pair != nil && !shown.renaming && !shown.dragged }

  /// The pin shows on a row hovered a moment (to pin it; not a side page's, which can't be, `PinnedSection.canPin`),
  /// and on a pinned one: always where nothing else says it's pinned (a page not yet in its place), but above the
  /// hairline only with the pointer, at once: the place says they're pinned (`TabRow.showsPin`).
  private var showsPin: Bool {
    // Hidden by the person (`ButtonLayout.BuiltIn.pagePin`): gone from the row altogether, a pinned page's mark at rest
    // too; its place above the line, and its menu's Unpin, still say it's pinned.
    guard shown.pageRow.shows(.pagePin) else { return false }
    // Unpinned under the pointer, the row having come pinned (`orderPinned`): it stays where it was, drawn unpinned, so
    // ✓ doesn't slide into its place to be clicked next.
    if hovered, orderPinned?.page == tab.id, orderPinned?.pinned == true, shown.pinned || shown.pinnable { return true }
    if isLongHovered && hovered, shown.pinned || shown.pinnable { return true }
    guard shown.pinned else { return false }
    return hovered || shown.pinAtRest
  }

  /// Drives whole-row hover-intent timers: quick mouseover passes keep icons and secondary actions calm; moving left ↔ right
  /// on the same row shares one clock, and leaving clears immediately.
  private func trackHover() {
    guard !drawOnly else { return }
    let on = hovered && window != nil && !isHiddenOrHasHiddenAncestor
    let main = on && mainHovered
    if main {
      if !wasHovered || orderPinned?.page != tab.id { orderPinned = (tab.id, shown.pinned) }
    } else {
      if hoveringDone { setHoveringDone(false) }
      pinHovered = false
      miniHovered = false
      shareHovered = false
    }
    wasHovered = main
    hoverIntent.setHovering(on)
    longHoverIntent.setHovering(on)
  }

  /// The actions at the pill's end (each a 25 pt box: ⋯, the pin, ✓ and the person's own sliding in 10 pt and fading on
  /// an interactive spring, the speaker and the mini-window button growing in, `scale(_:in:animation:)`), ⋯, the pin, ✓
  /// and the person's own in the order the person set (`PageRowLayout`), the page's state buttons after them. Returns
  /// the room they take. `titleStart`: where the title starts, for the person's own that fold when it'd be narrow.
  private func layoutActions(pillRect: CGRect, end: CGFloat, titleStart: CGFloat) -> CGFloat {
    let shown = self.shown
    let renaming = shown.renaming
    let long = isLongHovered
    // A pair's row: the main page's half's own (`PairHalfActions`); ✓ and pinned pin stay immediate, ⋯ waits for row hover intent.
    let pair = pairHalves
    let mine = hovered && !(shown.pair?.hoveringSide ?? false)
    let layout = shown.pageRow
    // The person's own come with ⋯ (checked only then: each acts on one page and can run here), as many as leave the
    // title `PageRowButtons.titleRoom` beside Dew's own as they show on hover; the rest, the last-placed first, are in
    // the page's menu (`menuOwn`). A pair's row has no room: all of them are.
    let fit = ownFit(end: end, titleStart: titleStart)
    // The mug (kept loaded): as the speaker, on a pair's main half even while renaming, on a row not then.
    let keepShows = shown.keepLoaded && (pair || !renaming)
    ownFitCount = fit
    let ownShows = long && !renaming && !pair && !layout.commands.isEmpty
    let runnable = ownShows ? PageRowButtons.runnable(layout.commands, app: app) : []
    let drawnOwn = Set(runnable.prefix(fit))
    var wanted: [(Slot, Bool)] = []
    // A pinned page's pin just after its ✓ (`PageRowLayout.items(pinned:)`), the order the row had as the pointer came:
    // the pin clicked there doesn't swap the pin and ✓ under it. A pair's row: the pointer on the main page's half.
    if orderPinned?.page != tab.id || !mainHovered { orderPinned = (tab.id, shown.pinned) }
    for item in layout.items(pinned: orderPinned?.pinned ?? shown.pinned) {
      switch item {
      case .builtIn(.pageMenu): wanted.append((.action(.more), pair ? (hoverSettled && !renaming) : (long && !renaming)))
      case .builtIn(.pagePin): wanted.append((.action(.pin), pair ? mine && (shown.pinned || orderPinned?.pinned == true) : showsPin && !renaming))
      case .builtIn(.pageDone): wanted.append((.action(.done), showsDone))
      case .command(let id) where drawnOwn.contains(id): wanted.append((.own(id), true))
      default: break
      }
    }
    // Made ones that don't show now (hidden since, or folded): they go.
    for kind in [Action.more, .pin, .done] where !wanted.contains(where: { $0.0 == .action(kind) }) { wanted.append((.action(kind), false)) }
    for id in ownButtons.keys where !drawnOwn.contains(id) { wanted.append((.own(id), false)) }
    wanted += pair ? [
      (.action(.controlled), shown.controlledBy != nil),
      (.action(.audio), shown.audible || shown.muted),
      (.action(.share), shown.sharing || shown.shareInstead),
      (.action(.mini), shown.inMiniWindow),
      (.action(.keep), keepShows),
    ] : [
      (.action(.controlled), shown.controlledBy != nil && !renaming),
      (.action(.audio), (shown.audible || shown.muted) && !renaming),
      (.action(.share), (shown.sharing || shown.shareInstead) && !renaming),
      (.action(.mini), shown.inMiniWindow && !renaming),
      (.action(.keep), keepShows),
    ]
    let width = wanted.filter(\.1).reduce(0) { $0 + boxWidth($1.0) }
    var x = end - width
    let motion = AnimationPolicy.app(.interactiveSpring())
    // An action's transition runs on the interactive spring only when it changes with the pin coming or going; on its
    // own (✓ on the hover's start, ✓ gone after a short hover, a rename, the page starting or stopping sound, popping
    // out or back) it's at once.
    let pinShows = showsPin
    // The row's first layout for this page: an action made now starts from nothing, as every action did then.
    let firstLayout = laidOutShowsPin == nil
    let pinChanged = !firstLayout && laidOutShowsPin != pinShows
    laidOutShowsPin = pinShows
    // An action that shows is made now if it isn't yet; one never shown isn't made, and has nothing to lay out.
    let items: [(TabActionButton, Bool, CGFloat)] = wanted.compactMap { slot, shows in
      if shows { return (make(slot, gone: !firstLayout), true, boxWidth(slot)) }
      return button(slot).map { ($0, false, boxWidth(slot)) }
    }
    pinButton?.isOn = shown.pinned
    // The tour's Done step rings this ✓ itself (`.hintAnchor(.practiceDoneButton, of: tab.id)`).
    if let doneButton {
      if showsDone { HintAnchors.tag(doneButton, .practiceDoneButton, of: tab.id) } else { HintAnchors.untag(doneButton) }
    }
    audioButton?.shownSymbol = shown.muted ? "speaker.slash.fill" : "speaker.wave.2.fill"
    // `e2eFrame("tabRow.extension.<page>.<extension>")` while an extension controls the page.
    if let controlledButton {
      let mark = shown.controlledBy
      if let mark { controlledIcon?.id = mark.extensionID }
      controlledButton.setAccessibilityLabel(mark.map { ExtensionMarkerLabel.spoken($0.name) })
      let tag = mark.map { "tabRow.extension.\(tab.id.uuidString).\($0.extensionID)" }
      if tag != controlledTag {
        if let old = controlledTag { ViewAnchors.untag(controlledButton, id: old) }
        if let tag { ViewAnchors.tag(controlledButton, tag) }
        controlledTag = tag
      }
    }
    audioButton?.setAccessibilityLabel(shown.muted ? "Unmute page" : "Mute page")
    miniButton?.shownSymbol = miniHovered ? "pip.exit" : "pip"
    // The mark turns into the stop glyph under the pointer (`ScreenShareRowButtons`, as the mini-window button does).
    let stopShows = shareHovered || ScreenSharePicker.scenarioStopHover == tab.id
    shareButton?.shownSymbol = shown.sharing ? (stopShows ? ScreenSharePicker.stopIcon : ScreenSharePicker.sharingIcon)
      : ScreenSharePicker.shareInsteadIcon
    if let shareButton {
      // `e2eFrame("tabRow.screenShare.stop.<page>")` / `("…instead.<page>")` (`ScreenShareRowButtons`).
      let id = tab.id.uuidString
      ViewAnchors.untag(shareButton, id: "tabRow.screenShare.\(shown.sharing ? "instead" : "stop").\(id)")
      ViewAnchors.tag(shareButton, "tabRow.screenShare.\(shown.sharing ? "stop" : "instead").\(id)")
    }
    shareButton?.setAccessibilityLabel(shown.sharing ? ScreenSharePicker.stopTitle : ScreenSharePicker.shareInsteadTitle)
    shareButton?.setAccessibilityIdentifier(shown.sharing ? "tabRow.screenShare.stop" : "tabRow.screenShare.instead")
    if let keepButton {
      // `e2eFrame("tabRow.keepLoaded.<page>")`, for the page the row shows now.
      ViewAnchors.untag(keepButton)
      if keepShows { ViewAnchors.tag(keepButton, "tabRow.keepLoaded.\(tab.id.uuidString)") }
    }
    pinButton?.setAccessibilityLabel(shown.pinned ? "Unpin page" : "Pin page")
    // The person's own that show: their icon and name as they are now (one they chose or renamed since), and
    // `e2eFrame("tabRow.own.<command>.<page>")`.
    for (id, button) in ownButtons {
      let frameID = "tabRow.own.\(id.rawValue).\(tab.id.uuidString)"
      if drawnOwn.contains(id) {
        button.iconSpec = PageRowButtons.glyph(id, app: app)
        button.setAccessibilityLabel(PageRowButtons.title(id, app: app))
        ViewAnchors.tag(button, frameID)
      } else {
        ViewAnchors.untag(button, id: frameID)
      }
    }
    // The pin at half on a row that isn't active (`PinToggle`'s opacity), easing 0.1 s. A pin that comes on starts at
    // it: shown at full first, the pins a switch brings back to rows went from dark to half over its first frames.
    let pinOpacity: CGFloat = shown.activeInList || hovered ? 1 : 0.5
    for (button, shown, w) in items {
      let id = ObjectIdentifier(button)
      let was = shownActions[id]
      if shown {
        button.frame = CGRect(x: x, y: pillRect.minY + RowSize.pillPadding, width: w, height: pillRect.height - 2 * RowSize.pillPadding)
        x += w
      }
      button.isEnabled = shown
      if was != shown {
        shownActions[id] = shown
        actionHides[id]?.cancel()
        actionHides[id] = nil
        button.isHidden = false
        let animation = was == nil || !pinChanged || pair ? nil : motion
        if button === controlledButton || button === audioButton || button === shareButton || button === miniButton
          || button === keepButton {
          scale(button, in: shown, animation: animation)
        } else {
          LayerMotion.set(button.layer!, "opacity", to: shown ? (button === pinButton ? pinOpacity : 1) : 0, animation: animation)
          LayerMotion.replace(button.layer!, "transform.translation.x", to: shown ? 0 : 10, animation: animation)
        }
        if !shown {
          // Gone once faded.
          let hide = DispatchWorkItem { [weak self, weak button] in
            guard let self, let button, self.shownActions[id] == false else { return }
            button.isHidden = true
            self.actionHides[id] = nil
          }
          actionHides[id] = hide
          DispatchQueue.main.asyncAfter(deadline: .now() + (AnimationPolicy.app(animation)?.duration ?? 0), execute: hide)
        }
      }
    }
    if let controlledButton, let controlledIcon {
      let b = controlledButton.bounds
      controlledIcon.frame = CGRect(x: ((b.width - 15) / 2).rounded(), y: ((b.height - 15) / 2).rounded(), width: 15, height: 15)
    }
    // A pair's half: `e2eFrame("tabRow.pairOptions.<page>")` and `("tabRow.pairDone.<page>")` while they show.
    for (button, id) in [(moreButton, "tabRow.pairOptions.\(tab.id.uuidString)"), (doneButton, "tabRow.pairDone.\(tab.id.uuidString)")] {
      guard let button else { continue }
      if pair, shownActions[ObjectIdentifier(button)] == true { ViewAnchors.tag(button, id) } else { ViewAnchors.untag(button, id: id) }
    }
    if let pinButton, shownActions[ObjectIdentifier(pinButton)] == true {
      LayerMotion.set(pinButton.layer!, "opacity", to: pinOpacity, animation: AnimationPolicy.app(.easeInOut(duration: 0.1)))
    }
    return width
  }

  /// One of the row's buttons: one of Dew's (`Action`) or one of the person's commands.
  private enum Slot: Equatable {
    case action(Action)
    case own(CommandID)
  }

  private func button(_ slot: Slot) -> TabActionButton? {
    switch slot {
    case .action(let kind): return action(kind)
    case .own(let id): return ownButtons[id]
    }
  }

  private func make(_ slot: Slot, gone: Bool) -> TabActionButton {
    switch slot {
    case .action(let kind): return makeAction(kind, gone: gone)
    case .own(let id): return makeOwn(id, gone: gone)
    }
  }

  /// A button's box: 25 pt on a row; a pair's are their glyphs' own width (`PairHalfActions`' `fixedSize`).
  private func boxWidth(_ slot: Slot) -> CGFloat {
    guard pairHalves, case .action(let kind) = slot else { return RowSize.iconSlot }
    let shown = self.shown
    switch kind {
    case .more: return Self.pairButtonWidth("ellipsis")
    case .pin: return Self.pairButtonWidth("dew.pin.fill")
    case .done: return Self.pairButtonWidth("checkmark")
    case .controlled: return 15
    case .audio: return Self.pairButtonWidth(shown.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
    case .share: return Self.pairButtonWidth(shown.sharing ? ScreenSharePicker.sharingIcon : ScreenSharePicker.shareInsteadIcon)
    case .mini: return Self.pairButtonWidth("pip")
    case .keep: return RowSize.symbol(KeepMarkGlyph.rowSide)
    }
  }

  /// How many of the person's own fit beside Dew's own as they show on hover (⋯; the pin on a page that is or can be
  /// pinned; ✓ on one that isn't pinned) and the page's state buttons, leaving the title `PageRowButtons.titleRoom`.
  /// Worked out from the row's width alone, hovered or not, so the page's menu (a right-click too) lists the same
  /// folded ones the hover leaves out. A pair's row: none.
  private func ownFit(end: CGFloat, titleStart: CGFloat) -> Int {
    let shown = self.shown
    guard !pairHalves else { return 0 }
    let layout = shown.pageRow
    var dew = 0
    if layout.shows(.pageMenu) { dew += 1 }
    if layout.shows(.pagePin), shown.pinned || shown.pinnable { dew += 1 }
    if layout.shows(.pageDone) { dew += 1 }
    if shown.controlledBy != nil { dew += 1 }
    if shown.audible || shown.muted { dew += 1 }
    if shown.sharing || shown.shareInstead { dew += 1 }
    if shown.inMiniWindow { dew += 1 }
    if shown.keepLoaded { dew += 1 }
    let room = end - titleStart - 7 - PageRowButtons.titleRoom - CGFloat(dew) * RowSize.iconSlot
    return max(0, Int((room / RowSize.iconSlot).rounded(.down)))
  }

  /// The person's own that fit at the last layout (`ownFit`).
  private var ownFitCount = Int.max

  /// The person's own that the page's menu lists first: those that don't fit the row (all of them on a pair's row),
  /// checked as the menu opens.
  private var menuOwn: [CommandID] {
    let commands = shown.pageRow.commands
    guard !commands.isEmpty else { return [] }
    return PageRowButtons.notListed(Array(PageRowButtons.runnable(commands, app: app).dropFirst(pairHalves ? 0 : ownFitCount)))
  }

  /// Tests: the person's own the page's menu lists first now (`menuOwn`).
  var ownInMenuForTesting: [CommandID] { menuOwn }

  /// The person's command `id` as a button on the row, made the first time it shows, as Dew's own are (`makeAction`).
  private func makeOwn(_ id: CommandID, gone: Bool) -> TabActionButton {
    if let made = ownButtons[id] { return made }
    let button = TabActionButton(symbol: "command", drawOnly: drawOnly)
    button.iconSpec = PageRowButtons.glyph(id, app: app)
    ownButtons[id] = button
    button.setAccessibilityLabel(PageRowButtons.title(id, app: app))
    button.setAccessibilityIdentifier("tabRow.own.\(id.rawValue)")
    button.action = { [weak self] in
      guard let self else { return }
      self.ownButtons[id]?.resetHover()
      PageRowButtons.run(id, on: self.tab, app: self.app)
    }
    button.layer?.opacity = 0
    button.isHidden = true
    insertControl(button)
    wrapPageButtonHover(button)
    if !drawOnly {
      addTip(slot: false) { [unowned button, unowned self] in
        ToolTip(on: button, app: self.app, side: .trailing) { [weak self] in self.map { [PageRowButtons.toolTip(id, app: $0.app)] } ?? [] }
      }
    }
    if gone, let layer = button.layer {
      shownActions[ObjectIdentifier(button)] = false
      LayerMotion.set(layer, "opacity", to: 0, animation: nil)
      LayerMotion.replace(layer, "transform.translation.x", to: 10, animation: nil)
    }
    return button
  }

  /// The pin's showing at the last layout (`showsPin`, the actions' animation key).
  private var laidOutShowsPin: Bool?

  /// Whether the buttons are in a pinned page's order (`PageRowLayout.items(pinned:)`): the page's pin as the pointer
  /// came onto the row, kept while it stays.
  private var orderPinned: (page: UUID, pinned: Bool)?

  /// `.transition(.scale)`: in from nothing to its size about its middle, out back to nothing (it hides once that has run),
  /// with no fade; at once without an animation.
  private func scale(_ button: NSView, in shows: Bool, animation: Animation?) {
    guard let layer = button.layer else { return }
    let s: CGFloat = shows ? 1 : 0.001
    // About the box's middle, whatever the layer's anchor (a view's is its corner).
    let dx = (1 - s) * (0.5 - layer.anchorPoint.x) * layer.bounds.width
    let dy = (1 - s) * (0.5 - layer.anchorPoint.y) * layer.bounds.height
    LayerMotion.set(layer, "opacity", to: shows || animation != nil ? 1 : 0, animation: nil)
    LayerMotion.replace(layer, "transform.scale", to: s, animation: animation)
    LayerMotion.replace(layer, "transform.translation.x", to: dx, animation: animation)
    LayerMotion.replace(layer, "transform.translation.y", to: dy, animation: animation)
  }

  /// `press(_:)`: down at once (easeOut 0.06), up on release once it has been down `minPress` (spring 0.22, 0.82): the
  /// pill and what's on it travel onto their shadow and back.
  private func press(_ down: Bool) {
    pressRelease?.cancel()
    pressRelease = nil
    if down {
      pressStart = Date()
      setPressed(true, animation: AnimationPolicy.app(.easeOut(duration: 0.06)))
    } else if pressed {
      let wait = Self.minPress - Date().timeIntervalSince(pressStart)
      let work = DispatchWorkItem { [weak self] in self?.setPressed(false, animation: AnimationPolicy.app(.spring(response: 0.22, dampingFraction: 0.82))) }
      pressRelease = work
      DispatchQueue.main.asyncAfter(deadline: .now() + max(0, wait), execute: work)
    }
  }

  private func setPressed(_ on: Bool, animation: Animation?) {
    pressed = on
    if on, shown.pill.fill == .none {
      inputs?.refreshIfStale()
      shown.frameHighlight = inputs?.frameHighlight ?? app.palette.frameHighlight
    }
    guard let layer else { return }
    let t = on ? CATransform3DMakeTranslation(Self.pressTravel.width, Self.pressTravel.height, 0) : CATransform3DIdentity
    LayerMotion.replace(layer, "sublayerTransform", to: NSValue(caTransform3D: t), animation: animation)
    needsLayout = true
  }

  // A middle click closes the page (`MiddleClickView`).
  // Pointer action: page-middle-click
  override func otherMouseDown(with event: NSEvent) { if event.buttonNumber != 2 { super.otherMouseDown(with: event) } }
  // Pointer action: page-middle-click
  override func otherMouseUp(with event: NSEvent) {
    guard event.buttonNumber == 2, bounds.contains(convert(event.locationInWindow, from: nil)) else { super.otherMouseUp(with: event); return }
    app.markDoneByPointer([tab])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// A press on the pair's right half presses the whole row (one pill, `PairSideHalf`).
  func pairPress(_ down: Bool) { press(down) }

  /// The last click that ended on a page row's half, app-wide (a row's own memory went stale across rows, drags and
  /// cell reuse): its page and its half. AppKit's `clickCount` already holds the double-click time.
  private static var lastClick: (pageID: UUID, half: PairShown.Half)?

  /// A click ended on `half` of this row. True when it may finish a double-click there: a single click, or a second
  /// (third…) whose click before it ended on the same half of the same page. AppKit's `clickCount` runs across views,
  /// so a click on one half and a quick one on the other read as a double-click; here both clicks must land on one
  /// half.
  func pairClickEnded(on half: PairShown.Half, page: UUID, clicks: Int) -> Bool {
    let last = Self.lastClick
    Self.lastClick = (page, half)
    guard clicks >= 2 else { return true }
    guard let last else { return false }
    return last.pageID == page && last.half == half
  }

  /// A drag or the window's activating press ends a click sequence: its next click starts a new one.
  static func pairClickForgotten() { lastClick = nil }
  /// A button of the pair's right half under the pointer keeps the pair's card away (`pageRowButtonHover(row)`).
  func pairButtonHovered(_ on: Bool) { pageButtonHovered(on) }

  /// A recycled cell hands the row another page.
  private func pageButtonHovered(_ on: Bool) {
    if on {
      app.sidebar.pageButtonHoverID = tab.id
    } else if app.sidebar.pageButtonHoverID == tab.id {
      app.sidebar.pageButtonHoverID = nil
    }
  }

  func show(_ tab: BrowserTab, section: TabListSection, isSubTab: Bool, feed: RowShownFields? = nil,
            cellCurrent: RowCellCurrentWorkspace? = nil, inputs: RowInputs? = nil) {
    guard tab !== self.tab || section != self.section || isSubTab != self.isSubTab else {
      // The same row, its page's fields now in another feed's (the cell left its table and came back), or the cell's
      // current workspace a new one (its cell was given the row in another current workspace, `current(for:)`): read
      // from them.
      guard feed !== self.feed || cellCurrent !== self.cellCurrent || inputs !== self.inputs else {
        // `TabRow.pillPressTracking` changed since (a test's switch, which rows take when given a cell): draw again.
        if shown.pillPressTracking != (TabRow.pillPressTracking || FullKeyboardAccess.shared.isOn) {
          shown = Shown(self)
          observation?.resync()
          needsLayout = true
        }
        return
      }
      if feed !== self.feed {
        self.feed = feed
        favicon.show(tab, feed: feed)
      }
      self.cellCurrent = cellCurrent
      self.inputs = inputs
      observe()
      return
    }
    if tab !== self.tab, app.sidebar.pageButtonHoverID == self.tab.id { app.sidebar.pageButtonHoverID = nil }
    // Another page in a reused cell takes its new row with animations off (`.transaction(value: row.id)`): nothing it shows
    // may move from the last page's look (its actions, load fill, caret, title's brightness, press) to this one's.
    if tab !== self.tab {
      // The page it showed loses its ✓ preview if it's still the hovered one: its ✓ moved out from under the pointer
      // with the row.
      app.sidebar.hover.dropDonePreview(ofTabID: self.tab.id)
      forgetShownState()
      if ViewCounts.isOn { ViewCounts.fires["TabRow.reused", default: 0] += 1 }
    }
    self.tab = tab
    self.section = section
    self.isSubTab = isSubTab
    self.feed = feed
    self.cellCurrent = cellCurrent
    self.inputs = inputs
    favicon.show(tab, feed: feed)
    faviconActive = nil
    setAccessibilityIdentifier("tabRow.\(tab.id.uuidString)")
    // Another page in the cell: the hover's leftovers go (`onChange(of: tab.id)`).
    hoverIntent.reset()
    longHoverIntent.reset()
    wasHovered = false
    fastClickSlot = nil
    hoveringDone = false
    pinHovered = false
    miniHovered = false
    shareHovered = false
    keepButton?.resetHover()
    // Another page: its slot shows its face at once (the last page's incoming face stops mid-turn too).
    endLeaving()
    if let face = shownFace, let layer = faceLayer(face) { PivotY.stop(layer) }
    shownFace = nil
    tagActions()
    observe()
  }

  /// What the row last drew, which its next layout animates from: gone, so the next one is drawn as it is, at once.
  private func forgetShownState() {
    stopSlides()
    laidOutDepth = nil
    laidOutShowsPin = nil
    dotsHide?.cancel()
    dotsHide = nil
    shownActions = [:]
    for work in actionHides.values { work.cancel() }
    actionHides = [:]
    lastProgress = nil
    lastFillShows = nil
    lastPill = nil
    caretOpen = nil
    titleBrightness = nil
    forgetTitleHighlight()
    backAfterShown = nil
    if titleShimmering, let mask = titleShimmer {
      titleShimmering = false
      mask.removeAllAnimations()
      if title.layer?.mask === mask { title.layer?.mask = nil }
    }
    pressRelease?.cancel()
    pressRelease = nil
    slotHand?.setActive(false)
    if pressed { setPressed(false, animation: nil) }
  }

  /// The grip's E2E frame (`tabRow.grip.<id>`) and anchors for the hover's actions.
  private func tagActions() {
    // The mug's frame named the page before (`layoutActions` tags it again for this one while it shows).
    for view in [moreButton, pinButton, doneButton, gripProbe, keepButton] as [NSView?] + ownButtons.values.map({ $0 as NSView? }) {
      if let view { ViewAnchors.untag(view) }
    }
    actionsAnchored = false
    tagGrip()
    anchorActions()
  }

  /// The grip's E2E frame, once its place is made (`makeGripProbe`): one place tags it, for this page.
  private func tagGrip() {
    guard let gripProbe else { return }
    ViewAnchors.tag(gripProbe, "tabRow.grip.\(tab.id.uuidString)")
  }

  /// The hover's actions carry their anchors (`anchorActions`): set when it placed them, cleared when it took them off
  /// or `tagActions` untagged the buttons.
  private var actionsAnchored = false

  /// `.uiAnchor("tabRow.<action>.<id>", when: isActiveRow || hovered)` on ⋯, the pin and Done: only on the row in front
  /// or under the pointer, in every build. A row neither in front nor hovered that carries none (every other row, on
  /// init and on reuse) makes no ids: there's nothing to place or take off.
  /// The hover's actions carry their anchors on the row in front or under the pointer; a pair's halves carry their own
  /// (`PairHalfActions`), not these.
  private static func anchorsActions(_ shown: Shown) -> Bool {
    (shown.activeInList || shown.hovered) && (shown.pair == nil || shown.renaming || shown.dragged)
  }

  private func anchorActions() {
    let shows = Self.anchorsActions(shown)
    guard shows || actionsAnchored else { return }
    // Only the ones made: one not made yet isn't drawn, as a hidden one carries no frame; it's anchored as it's
    // made on this row (`makeAction`).
    for (view, name) in [(moreButton, "options"), (pinButton, "lock"), (doneButton, "done")] as [(NSView?, String)] {
      if let view { anchorAction(view, name, shows: shows) }
    }
    actionsAnchored = shows && UIAnchors.enabled
  }

  /// One action's anchor (`.uiAnchor("tabRow.<name>.<id>", when:)`), placed or taken off from this one place.
  private func anchorAction(_ view: NSView, _ name: String, shows: Bool) {
    ViewAnchors.anchor(view, "tabRow.\(name).\(tab.id.uuidString)", when: shows)
  }

  private func observe() {
    observation?.cancel()
    progressObservation?.cancel()
    // Laid out again only when what it shows changed: an observation fires on every write, the same value too, and
    // while a page runs the row's inputs are written over and over (counted with DEW_COUNTS: the rows' cells laid out
    // about 23 times a second on Speedometer). What it shows is read here and kept (`shown`): `layout()` and what it
    // calls read only that, so a write AppKit's own tracking would see in a layout (the loading's every
    // step) never lays the row out.
    let shownBefore = ViewCounts.isOn ? ViewCounts.fires["TabRow.shown", default: 0] : 0
    shown = Shown(self)
    if ViewCounts.isOn {
      // `DEW_COUNTS=1`: the readings of what it shows per page handed over (here and in `startObserving`).
      ViewCounts.fires["TabRow.handover", default: 0] += 1
      ViewCounts.fires["TabRow.shown@handover", default: 0] += ViewCounts.fires["TabRow.shown", default: 0] - shownBefore
    }
    takeLoadFill(loadFill)
    syncRename()
    needsLayout = true
    // A draw-only row whose preview isn't on screen: drawn from this reading, no observation; it reads again and
    // observes once its preview shows (`setPreviewLive`).
    if drawOnly, !previewLive {
      observeLater.cancel()
      observingPaused = true
      return
    }
    // Just read: a row given its page out of the window (a cell from the reuse queue) doesn't read it again as it joins
    // (`resumeObserving`); its observations start on the next turn, or once it's back if it isn't by then.
    observingPaused = false
    // The observations themselves on the next turn: a reused cell gets its page inside the table's layout
    // (`ObserveLater`).
    observeLater.start { [weak self] in self?.startObserving() }
    needsLayout = true
  }

  private let observeLater = ObserveLater()

  private func startObserving() {
    // Left the window before its turn came: it observes once back (`resumeObserving`). A draw-only row whose preview left
    // the screen before then: once it shows again.
    if (window == nil && !Self.observesOutOfWindow) || (drawOnly && !previewLive) {
      observingPaused = true
      return
    }
    let shownBefore = ViewCounts.isOn ? ViewCounts.fires["TabRow.shown", default: 0] : 0
    defer {
      if ViewCounts.isOn {
        ViewCounts.fires["TabRow.shown@handover", default: 0] += ViewCounts.fires["TabRow.shown", default: 0] - shownBefore
      }
    }
    observation?.cancel()
    progressObservation?.cancel()
    let onChange: @MainActor (Shown?, Animation?) -> Void = { [weak self] next, _ in
      guard let self, let now = next else { return }
      if ViewCounts.isOn { Self.countChanges(from: self.shown, to: now) }
      // Only the title changed (a running page renames itself over and over): the title alone is set and measured again,
      // the row's pill, emboss, slot and actions are left as they are.
      var titleOnly = self.shown
      titleOnly.title = now.title
      let onlyTitle = titleOnly == now && now.title != self.shown.title
      self.shown = now
      self.syncRename()
      if onlyTitle, !self.needsLayout, self.layoutTitleOnly() { return }
      self.needsLayout = true
    }
    // The window's inputs as they are now: the reading below is tracked, so it reads them from `inputs` as last read.
    inputs?.refreshIfStale()
    // What it shows now, read once: the observation's first reading, the one it tracks, is also the value
    // it compares the next change with and what's compared with `shown` below. `DEW_ROW_INPUTS_EACH=1`: read twice more
    // (the observation's own comparison value, then once again for that).
    var first: Shown?
    if inputs != nil {
      observation = StateObservation(value: { [weak self] in self.map { Shown($0) } }, first: { first = $0 }, onChange: onChange)
    } else {
      observation = StateObservation(value: { [weak self] in self.map { Shown($0) } }, onChange: onChange)
    }
    // While a page runs its loading is written about 24 times a second (a DEW_COUNTS run on Speedometer):
    // each step moves the fill on its spring, as the row's layout did, without laying the row out.
    // `DEW_LOADING_SPRING_EVERY_TICK=1`: each step lays the row out, as before.
    var firstFill: LoadFill?
    progressObservation = StateObservation(value: { [weak self] in self?.loadFill }, first: { firstFill = $0 }, onChange: { [weak self] fill, _ in
      guard let self, let fill else { return }
      self.takeLoadFill(fill)
      if TabRow.loadingSpringEveryTick {
        self.needsLayout = true
      } else {
        self.moveLoadFill()
      }
    })
    // Anything that changed since the row read it (in the turn it was handed its page).
    let now = first ?? Shown(self)
    if now != shown {
      shown = now
      syncRename()
      needsLayout = true
    }
    let fill = firstFill ?? loadFill
    if fill != LoadFill(progress: fillProgress, shows: fillShows) {
      takeLoadFill(fill)
      moveLoadFill()
    }
  }

  /// `DEW_COUNTS=1`: which of the row's values changed, counted with the fires (`TabRow.watch.<value>`).
  private static func countChanges(from old: Shown, to new: Shown) {
    for (a, b) in zip(Mirror(reflecting: old).children, Mirror(reflecting: new).children) {
      guard let label = a.label, String(describing: a.value) != String(describing: b.value) else { continue }
      ViewCounts.fires["TabRow.watch.\(label)", default: 0] += 1
    }
  }

  /// How far the load fill reaches: the shown page's `displayedLoadProgress`, all the way for any other row or a dew://
  /// page; and whether it shows the loading (`showsProgress`). Read in its observation only; layout reads
  /// `fillProgress` / `fillShows`. A row that isn't the shown page doesn't read the loading: its fill is full whatever
  /// the step.
  private struct LoadFill: Equatable {
    var progress: Double
    var shows: Bool
  }
  private var loadFill: LoadFill {
    inputs?.refreshIfStale()
    let shows = isHighlighted && !tab.isNativePage
    return LoadFill(progress: shows ? tab.liveState.displayedLoadProgress : 1, shows: shows)
  }
  private func takeLoadFill(_ fill: LoadFill) {
    fillProgress = fill.progress
    fillShows = fill.shows
  }
  /// `loadFill` as last read (its observation keeps it).
  private var fillProgress: Double = 1
  private var fillShows = false

  /// The fill's frame for `progress` in `pillRect` ((x² + 0.3) / 1.3): from 23 % of the pill, always wider than its two
  /// corners, so the rounded layer stays a rounded rect.
  private static func loadFillRect(_ progress: Double, in pillRect: CGRect) -> CGRect {
    CGRect(x: pillRect.minX, y: pillRect.minY, width: pillRect.width * (progress * progress + 0.3) / 1.3, height: pillRect.height)
  }

  /// The loading moved: the fill grows to it on an interactive spring, in the pill it was last laid out in. A row not
  /// laid out yet, or with a layout to come (another change, a new size), takes it in that layout, by the same rule.
  /// The row becoming or leaving the shown page lays it out (its new width at once: the spring is keyed on the
  /// progress, which didn't change).
  private func moveLoadFill() {
    guard !needsLayout, let pillRect = lastPill, let last = lastProgress else { return }
    guard fillShows == lastFillShows else {
      needsLayout = true
      return
    }
    let progress = fillProgress
    guard progress != last else { return }
    TabRowCounters.noteFill(tab.id)
    // Its width alone springs (additively, anchored at the leading edge).
    LayerMotion.set(fill, frame: Self.loadFillRect(progress, in: pillRect), animation: AnimationPolicy.app(.interactiveSpring()))
    lastProgress = progress
    fillMovedSinceLayout = true
  }

  /// What the row shows, read from the page and the app in the row's observation and kept: `layout()` and its parts
  /// read only this (TabRow's inputs, worked out as it uses them). The loading's progress is apart (`fillProgress`):
  /// only whether it has loaded at all is here.
  private struct Shown: Equatable {
    var pill = TabRowPill(isActive: false, isPrimary: false, isSecondary: false, inCurrentWorkspace: false, favoriteOpen: false,
                          sideShown: false, hovered: false, isDragPlaceholder: false)
    /// The list has the row under the pointer and nothing is dragged (`hovered`).
    var hovered = false
    /// On the pill's left third (the grip).
    var gripHovered = false
    /// The shown page (the title's dim, the hover's brightness, the icon's look); its pill doesn't always change with it.
    var highlighted = false
    /// The active one in this window's list (`isActiveInTabList`).
    var activeInList = false
    /// The palette's colors as read (a color made from one, `opacity`, is a new color each time and never equal).
    var accent = NSColor.clear
    var accentAlt = NSColor.clear
    var frameHighlight = NSColor.clear
    var neutralPage: NSColor?
    var neutral = false
    var magicScheme = false
    /// The row is in the Side section (its color is the alternate accent's, but in Magic).
    var sideSection = false
    /// Dragged in the list (never shown as a page, its place a dashed outline), and lit where it lands.
    var dragged = false
    var dragLit = false
    /// Its slot while a row is held (`RowInputs.Drag.held`): the place kept, nothing drawn in it.
    var dragHeld = false
    /// The dragged row in a slot: the slot's depth (`draggedIsSubTab`), nil otherwise (the list's).
    var slotSubTab: Bool?
    /// `TabRowIcon.showActive`.
    var faviconActive = true
    var renaming = false
    /// The tour's Done step or the Mark pages done tip points at this page's ✓ (`HintSystem.showsDoneForRow`).
    var tourDone = false
    var selectMode = false
    var selected = false
    var parentSelected = false
    var collapsed = false
    /// Its sub-pages on its own side that aren't going away (the caret, "(N pages)").
    var visibleChildren = 0
    var blankPage = false
    var backToPinned = false
    var emoji: String?
    /// The report's title, else `drawnRowTitle` (a dev template's title drawn as its project's).
    var title = ""
    /// Loaded once (or a dew:// page): the title at full color.
    var loaded = false
    /// A page that closes by itself or a new page, unpinned.
    var italic = false
    var pinned = false
    /// It can be pinned (`PinnedSection.canPin`): not a side page.
    var pinnable = true
    /// Pinned, and its pin shows without the pointer: Classic sidebar (no line), a page not above its list's line.
    var pinAtRest = false
    var audible = false
    var muted = false
    /// It runs a screen share or is shown in one (`TabLiveState.screenShare`, `sharedBy`): its mark, which stops it.
    var sharing = false
    /// Under the pointer, another page shares a page that can switch: "Share this page instead".
    var shareInstead = false
    var inMiniWindow = false
    /// The first extension controlling the page (`ExtensionDebuggers`; a stopped one isn't): its mark at the row's end.
    var controlledBy: ExtensionDebuggers.Mark?
    /// Kept loaded (`BrowserTab.keepLoaded`): its mug at the end, at rest too.
    var keepLoaded = false
    var overriddenTitle: String?
    var sideView = false
    /// Its parent's ✓ hovered, or Clean up hovered over a page Clear closes (the title struck through).
    var parentDonePreview = false
    var cleanUpStrikes = false
    /// Dew Agent just named the page (`TabLiveState.dewAgentNameShimmer`, a flag on the page: only its row reads it): the title
    /// shimmers once.
    var dewAgentShimmer = false
    /// The pill counts as a press-tracking button (`TabRow.pillButton`) with `TabRow.pillPressTracking` (a
    /// plain static, read when the row is given its cell) or keyboard navigation on (`FullKeyboardAccess`, observed:
    /// the rows in view follow it). Nothing drawn changes with it; the row's layout counts it
    /// (`TabRow.pillStylesDrawn`), and the row is a keyboard stop by `FullKeyboardAccess` itself.
    var pillPressTracking = false
    /// A thread's chat in Agents (`dew://agent-thread/<id>`): its agent's name ("Dew Agent · " drawn quiet before its words),
    /// nil for any other page; "Chat" on its folder's card (the folder's row has the name and the marks); an archived
    /// thread's row quieter.
    var threadAgentName: String?
    var isThread = false
    var archivedThread = false
    /// The profile its page loads in instead of its workspace's (`BrowserLibrary.shownOwnProfile`): the row's name to
    /// VoiceOver ("Notion, in Work"); the row draws nothing for it (the top bar's `PageProfileTag` shows it). Nil while
    /// Settings › Advanced › Experimental "Per-page profiles" is off (then no row reads a page's profile), or the page
    /// follows its workspace.
    var ownProfile: BrowserProfile?
    /// A thread's chat in the hub: its row is the thread, its pages on the card
    /// under it, its caret the thread's (on hover, in the icon's slot), "· N pages" while folded.
    var hubChat: AgentHub.ChatRow?
    /// The side page attached to this main page (`Workspace.attachedSide`), drawn in the row's right half
    /// (`PairSideHalf`): nil without one, in Agents, for a side page's row, and while that page is dragged out of it
    /// (the row draws as the main page's alone until the drop).
    var pair: PairShown?
    /// A page held over this main page's row's middle would pair with it (`TabDragSession.attachTarget`): the lit dashed
    /// outline (`AttachDropOutline`).
    var attachTarget = false
    /// The row's buttons as the person set them (`PageRowLayout`); a thread's chat in Agents keeps Dew's own (a chat, not
    /// a page).
    var pageRow = PageRowLayout()

    /// `tabColor(opaqueAccent: false)` / `(opaqueAccent: true)`: Incognito's pill is neutral white (Ink glass), the
    /// sub-page indicator keeps the accent; hovered, two thirds of the tint (Incognito's stays gray).
    func tabColor(opaque: Bool) -> NSColor {
      let base = magicScheme ? accent : (sideSection ? accentAlt : accent)
      switch pill.fill {
      case .tint: return opaque ? base : neutralPage ?? base.opacity(0.25)
      case .hover: return neutral ? frameHighlight : base.opacity(0.25 * 2 / 3)
      case .gray: return frameHighlight
      case .none: return .clear
      }
    }

    init() {}

    @MainActor init(_ row: TabRow) {
      if ViewCounts.isOn { ViewCounts.fires["TabRow.shown", default: 0] += 1 }
      // A reading in an observation (a write woke the row, or its observation started), by row view, while a test counts.
      if TabRow.shownWakes != nil, StateObservation.trackingDepth > 0 { Wake.count(row) }
      // Read outside a tracking: the window's inputs as they are now (inside one, as last read; their change tells it).
      row.inputs?.refreshIfStale()
      let tab = row.tab, app = row.app
      // The window's inputs from the list's `RowInputs` (each part read where its source was), else the window's.
      let inputs = row.inputs
      let common = inputs?.common
      let hovered = tab.liveState.sidebarHover != .none && !(inputs?.isDragging ?? app.sidebar.isDragging)
      let dragged: Bool
      if let inputs { dragged = tab.liveState.isDraggedInSidebar && inputs.drag != nil } else {
        dragged = tab.liveState.isDraggedInSidebar && app.sidebar.tabDrag != nil
      }
      self.hovered = hovered
      gripHovered = hovered && tab.liveState.sidebarHover == .grip
      // A swipe's preview shows its workspace as it will look once current (`inCurrentWorkspace`, `sideShown`), without
      // reading the window's switch state; a list row reads it from its cell (`cellCurrent`).
      let preview = row.isPreview
      let workspace = tab.workspace
      // Its workspace's focused pane and select mode, watched once for all its rows (`RowSpace`); nil: read
      // on the workspace.
      let space = inputs?.space(for: workspace)
      if RowSpace.off {
        let favoriteOpen = row.favoriteOpen
        pill = TabRowPill(tab: tab, inCurrentWorkspace: row.inCurrentWorkspace,
                          favoriteOpen: !preview && row.windowFavoriteOpen,
                          sideShown: preview ? row.previewSplitShowsSide : row.windowSplitShowsSide, hovered: hovered,
                          isDragPlaceholder: dragged)
        activeInList = tab.isActiveInTabList(favoriteOpen: favoriteOpen)
      } else {
        // `TabRowPill(tab:…)` and `isActiveInTabList`, worked out once with the same answers, reading less: the favorite
        // only for a row of the current workspace, the focused pane only for a page in a pane (`activeInList`).
        let inCurrent = row.inCurrentWorkspace
        let favorite = inCurrent && !preview && row.windowFavoriteOpen
        let isPrimary = tab.isPrimary
        let isSecondary = row.isSecondaryForDisplay
        let active = TabRow.activeInList(tab, isPrimary: isPrimary, isSecondary: isSecondary, favoriteOpen: favorite, space: space,
                                         previewLook: preview ? row.previewLook : nil)
        // `TabRowPill(tab:…)`'s pair rule: a main page with a side page attached is one row for both, active while either
        // is, so the side page in front keeps the row's pill as it is (never the other pane's gray).
        let pillActive = active || (isPrimary && TabRow.pairSideHasKeys(tab, space: space, previewLook: preview ? row.previewLook : nil))
        pill = TabRowPill(isActive: pillActive, isPrimary: isPrimary, isSecondary: isSecondary, inCurrentWorkspace: inCurrent,
                          favoriteOpen: favorite,
                          sideShown: preview ? row.previewSplitShowsSide : row.windowSplitShowsSide, hovered: hovered,
                          isDragPlaceholder: dragged, agentsHub: workspace?.isAgents == true)
        activeInList = active
      }
      highlighted = row.isHighlighted
      sideSection = row.section == .side
      self.dragged = dragged
      if let inputs {
        let drag = dragged ? inputs.drag : nil
        dragLit = drag?.lit == true
        dragHeld = drag?.held == true
        slotSubTab = dragLit || dragHeld ? drag?.subTab : nil
      } else {
        // The slot isn't drawn while a row is held, as `RowInputs.Drag`.
        let session = dragged ? app.sidebar.tabDrag : nil
        dragLit = session?.showsSlot ?? false
        dragHeld = session.map { ($0.draggedPosition != nil && $0.holdsRow) || $0.hoveredTarget == .pinnedSection } ?? false
        slotSubTab = dragLit || dragHeld ? app.sidebar.tabDrag?.draggedIsSubTab : nil
      }
      // The page's title, address, favicon and load as the list's feed took them (`TabRow.feed`; observed there, not
      // on the page), else the page's own.
      let fed = row.fed, titleFed = row.titleFed
      let notLoaded = fed?.notLoaded ?? tab.liveState.isNotLoaded
      faviconActive = !(common?.onlyColorLoadedTabIcons ?? app.preferences.onlyColorLoadedTabIcons) || highlighted || (!notLoaded && !(fed?.isNativePage ?? tab.isNativePage))
      // Only the list's own row renames its page (TabRow's `!preview`): a swipe preview's copy (the current
      // workspace's own, parked hidden behind the real column) would take the keys from the row's field as it opened.
      renaming = !row.drawOnly && (common.map(\.renamingTabID) ?? app.sidebar.renamingTabID) == tab.id
      tourDone = app.hints?.showsDoneForRow(tab.id) == true
      if let space {
        let chosen = space.selection
        selectMode = !chosen.isEmpty
        if selectMode {
          selected = chosen.contains(ObjectIdentifier(tab))
          parentSelected = tab.parent.map { chosen.contains(ObjectIdentifier($0)) } ?? false
        }
      } else {
        selectMode = workspace?.isSelectMode == true
        if selectMode, let chosen = workspace?.liveState.selection {
          selected = chosen.contains(tab)
          parentSelected = tab.parent.map { chosen.contains($0) } ?? false
        }
      }
      collapsed = tab.collapseChildren
      visibleChildren = tab.childTabs.filter { !$0.liveState.pendingDeletion && $0.displayInSideView == tab.displayInSideView }.count
      let report = tab.liveState.pageReport
      blankPage = fed?.isBlank ?? (tab.urlString == "about:blank")
      // Only while hovered, its only use: a row at rest doesn't read the page's address.
      backToPinned = hovered && tab.canGoBackToPinnedURL
      emoji = (report?.emoji).map { "\($0)" }
      // Catch the Raccoon: a raccoon has this page's tab: trash where its name was (`TabRowTitle`'s `shownTitle`). The row
      // still opens its page on a click, and its tooltip keeps the page's name.
      title = tab.liveState.takenByRaccoon ? TabRow.raccoonTrash(tab)
        : (report?.title).map { "\($0)" } ?? titleFed?.title ?? tab.drawnRowTitle
      loaded = titleFed.map { $0.isNativePage || !$0.notLoaded } ?? (tab.isNativePage || !tab.liveState.isNotLoaded)
      pinned = tab.pinned
      pinnable = PinnedSection.canPin(tab)
      italic = !tab.pinned && (titleFed?.isNewPage ?? tab.isNewPage)
      // The switch is read from the preferences too, which the row observes (`TabRow.showsPin`): Classic sidebar's
      // flip keeps the rows' cells (`RowUpdate.keep`, no new page handed to the row), so the row draws again for it by
      // itself, value-compared (`PinnedSection.isEnabled` is a plain static, and the same by the time this reads it).
      // Read on every row, pinned or not, before Clean up's hover below: whether Clear closes the page goes by
      // the switch too (`PinnedSection.isClearTarget`), and its flip may keep the rows rather than make them again. An
      // unpinned subpage of a pinned page becomes a target with nothing of its own changed, and reads the hover from
      // there.
      let pinnedSectionOn = common?.pinnedSectionEnabled ?? app.preferences.pinnedSectionEnabled
      pinAtRest = tab.pinned && (!pinnedSectionOn || !PinnedSection.contains(tab))
      audible = tab.liveState.isAudible
      muted = tab.liveState.isMuted
      sharing = tab.liveState.screenShare != nil || tab.liveState.sharedBy != nil
      // Read here (observed) only under the pointer: another page's share starting or ending updates the button.
      shareInstead = self.hovered && !sharing && app.runtime.shareInsteadOwner(for: tab) != nil
      inMiniWindow = tab.liveState.miniWindowID != nil
      controlledBy = ExtensionDebuggers.shared.marks(on: tab.id).first { !$0.stopped }
      keepLoaded = tab.keepLoaded
      overriddenTitle = tab.overriddenTitle
      sideView = tab.displayInSideView
      // A pinned subpage isn't closed with its page (it's let go, `BrowserActions.removingTab`): not struck through.
      parentDonePreview = tab.parent?.liveState.sidebarDonePreview == true && !tab.pinned
      // Only a row Clear would close reads Clean up's hover: its pin and place first, so hovering Clear leaves the
      // pinned rows' observations alone. A row that becomes a target is read again from those, and then reads the
      // hover. `DEW_CLEANUP_HOVER_ALL_ROWS=1`: every row reads the hover first, as before. The pages open in the panes, which
      // Clear keeps (`PinnedSection.closedByClear`), are asked last, only while Clear is hovered.
      let hoveringCleanUp = { inputs?.hoveringCleanUp ?? app.sidebar.hoveringCleanUp }
      cleanUpStrikes = TabRow.cleanUpHoverAllRows
        ? hoveringCleanUp() && PinnedSection.closedByClear(tab)
        : PinnedSection.isClearTarget(tab) && hoveringCleanUp() && PinnedSection.closedByClear(tab)
      // The page's own flag, never a set every row reads: only this row redraws as it starts and ends.
      dewAgentShimmer = tab.liveState.dewAgentNameShimmer
      if tab.dewPage == .agentThread {
        isThread = true
        let thread = app.library.agentThread(tab: tab.id)
        threadAgentName = thread?.agentName
        archivedThread = thread?.archivedAt != nil
        hubChat = AgentHub.chatRow(tab)
        // An agent thread's icon carries its own state (gray at rest, the accent working or waiting).
        faviconActive = true
      }
      // The switch first (one flag every row reads, which flips rarely): only with it on does a row read its page's profile.
      ownProfile = app.library.shownOwnProfile(of: tab)
      pillPressTracking = TabRow.pillPressTracking || (common?.keyboardNavigation ?? FullKeyboardAccess.shared.isOn)
      if !isThread { pageRow = common?.pageRow ?? PageRowLayout(app.preferences.buttonLayout) }
      attachTarget = inputs.map { $0.isAttachTarget(tab.id) } ?? (app.sidebar.tabDrag?.attachTarget === tab)
      pair = PairShown(tab: tab, app: app, drawOnly: row.drawOnly, pill: pill, hovered: hovered, space: space,
                           renamingTabID: common.map(\.renamingTabID), pageRow: pageRow,
                           splitShowsSide: { preview ? row.previewSplitShowsSide : row.windowSplitShowsSide },
                           previewLook: preview ? row.previewLook : nil)
      // Only subscribe to palette accents / highlight when this row actually renders with them; inactive, unhovered
      // rows with `.none` pill fill draw no palette color, so Magic color flips never wake them.
      let needsAccent = pill.fill == .tint || pill.fill == .hover || activeInList || highlighted || dragged || renaming
        || attachTarget || pair != nil
      let needsHighlight = pill.fill == .hover || pill.fill == .gray || row.pressed || pair != nil
      magicScheme = common?.magicScheme ?? (app.effectiveTheme.setting == .magic)
      if needsAccent {
        if let inputs {
          let pal = inputs.palette
          accent = pal.accent
          accentAlt = pal.accentAlt
          neutral = pal.neutralPage != nil
          neutralPage = pal.neutralPage
        } else {
          let palette = app.palette
          accent = palette.accent
          accentAlt = palette.accentAlt
          let selection = palette.neutralSelection
          neutral = selection != nil
          neutralPage = selection?.page
        }
      }
      if needsHighlight {
        frameHighlight = inputs?.frameHighlight ?? app.palette.frameHighlight
      }
    }
  }

  /// `BrowserTab.isActiveInTabList(favoriteOpen:)`, the same answer, reading the workspace's focused pane only for a page in
  /// a pane: for any other page it's false whichever pane has the keyboard, so a write of the focused pane (⌘T and
  /// a page shown write it as it already is) doesn't wake every row. `isPrimary` / `isSecondary` read the workspace's
  /// pane pages only for the page in them (`primaryOf`). The focused pane from `space` (written only when it changes),
  /// else the workspace's.
  private static func activeInList(_ tab: BrowserTab, isPrimary: Bool, isSecondary: Bool, favoriteOpen: Bool,
                                   space: RowSpace?, previewLook: PreviewLook? = nil) -> Bool {
    guard isPrimary || isSecondary else { return false }
    let focusSecondary = focusSecondary(tab.workspace, space: space, previewLook: previewLook)
    if focusSecondary { return isSecondary }
    return !favoriteOpen && isPrimary
  }

  /// The pane with the keyboard is the side one and its page is the one attached to `tab` (a main page in its pane):
  /// `TabRowPill(tab:…)`'s pair rule, reading the pane's page only for a main page in its pane.
  private static func pairSideHasKeys(_ tab: BrowserTab, space: RowSpace?, previewLook: PreviewLook? = nil) -> Bool {
    guard let workspace = tab.workspace, !tab.displayInSideView, !workspace.isAgents,
          focusSecondary(workspace, space: space, previewLook: previewLook) else { return false }
    if let look = previewLook {
      return workspace.attachedSide(of: tab).map { $0.id == look.secondaryTabID && !$0.liveState.pendingDeletion } == true
    }
    return workspace.secondaryTab.map { $0.attachedToID == tab.id && !$0.liveState.pendingDeletion } == true
  }

  /// The side pane has the keyboard: as a swipe's preview has it (`PreviewLook`), else as `space` has it, else the
  /// workspace's.
  static func focusSecondary(_ workspace: Workspace?, space: RowSpace?, previewLook: PreviewLook?) -> Bool {
    if let focus = previewLook?.focus { return focus == .secondary }
    return space?.focusSecondary ?? (workspace?.liveState.focusedOn == .secondary)
  }

  /// Readings of what a row shows made in an observation (a write woke it, or its observation started), by row view,
  /// while a test counts (nil: not counting; `UIRowWakeTests.swift`). A list row and a swipe's preview copy of the
  /// same page are two entries.
  static var shownWakes: [ObjectIdentifier: Wake]?

  /// One row view's readings while a test counts (`shownWakes`): the view (gone if freed since) and its readings by
  /// where it was as it read (taken then, so a view that wakes and then leaves its window, or is given another
  /// page, is still counted where it woke).
  struct Wake {
    weak var row: TabRow?
    var readings: [Scope: Int] = [:]

    /// Where a row view was as it read: the page it showed, whether it's a preview copy, its window and its page's
    /// workspace (`tab.workspace`, which `Shown` reads there anyway).
    struct Scope: Hashable {
      var page: UUID
      var preview: Bool
      var window: ObjectIdentifier?
      var workspace: UUID?
    }

    var total: Int { readings.values.reduce(0, +) }

    /// Counted from `Shown(_:)` only while a test counts (`shownWakes != nil`), never otherwise.
    @MainActor static func count(_ row: TabRow) {
      let scope = Scope(page: row.tab.id, preview: row.isPreview, window: row.window.map { ObjectIdentifier($0) },
                        workspace: row.tab.workspace?.id)
      TabRow.shownWakes![ObjectIdentifier(row), default: Wake(row: row)].readings[scope, default: 0] += 1
    }
  }

  private var shown = Shown() {
    // Its tooltips' `rowHovered` reads `shown.hovered`, which their own observations can't follow: told here as it
    // changes, the title's whole-title reveal and the controls' hints go with the row's hover and come back with it.
    didSet {
      // The icon's fade is decided as its look changes: a page freed while Dew is unseen takes its new look at once
      // even when the row is laid out only once Dew shows again.
      if shown.faviconActive != oldValue.faviconActive { faviconChangedUnseen = !UnseenRowFade.plays }
      if Self.anchorsActions(shown) != Self.anchorsActions(oldValue) { anchorActions() }
      // Always sync SlotHand with the current row's hover state (reuse clears SlotHand before a hovered->hovered handoff).
      slotHand?.setActive(shown.hovered)
      guard shown.hovered != oldValue.hovered else { return }
      for tip in slotTips + actionTips + [titleTip, backAfterTip].compactMap({ $0 }) { tip.rowHoveredChanged() }
    }
  }
  /// The depth it draws at: a dragged row in a slot, the slot's (`TabRowCell`'s `isSub`); else the list's.
  private var shownIsSubTab: Bool { shown.slotSubTab ?? isSubTab }
  /// Its page is a subpage and the row was given it as a page, or the other way (`TabListController.refreshDepths`). The
  /// depth it should draw is the drawn one: a hub chat's own sub-page on its card draws at the card's one depth
  /// (`AgentHub.drawsAsSubTab`), so it isn't stale for that.
  func drawsStaleDepth(card: SidebarRow.CardEdges?) -> Bool { AgentHub.drawsAsSubTab(tab, card: card) != isSubTab }
  /// E2E: whether the row draws its page as a subpage (indented, with the connector).
  var drawnAsSubpageForTesting: Bool { shownIsSubTab }
  var subpageDotsDrawnForTesting: Bool { !subTabDots.isHidden && subTabDots.opacity > 0 }

  // MARK: State (TabRow's)

  private var favoriteOpen: Bool { !isPreview && windowFavoriteOpen && inCurrentWorkspace }
  /// The window's favorite and split, from the list's `inputs` (`RowInputs.pane`), else the window's.
  private var windowFavoriteOpen: Bool {
    inputs?.refreshIfStale()
    return inputs?.pane.favoriteOpen ?? (app.activeFavorite != nil)
  }
  private var windowSplitShowsSide: Bool {
    inputs?.refreshIfStale()
    return inputs?.pane.splitShowsSide ?? app.splitScreenWillShowSideTab
  }
  /// Its page's workspace is the window's current one: a swipe's preview's always is; a list row's as its cell gives it
  /// (`cellCurrent`, value-compared in `Shown`: a parked cell's row isn't told of a switch); else the window's
  /// (`DEW_ROWS_AFTER_SWITCH_OLD=1`, outside the list).
  private var inCurrentWorkspace: Bool {
    if isPreview { return true }
    if let cellCurrent { return tab.workspace?.id == cellCurrent.id }
    return tab.workspace === app.currentWorkspace
  }
  private var isSecondaryForDisplay: Bool {
    isPreview ? (previewLook.map { $0.secondaryTabID == tab.id } ?? tab.isSecondary) : tab.isSecondary
  }
  private var isHighlighted: Bool {
    (tab.isPrimary && !favoriteOpen) || (isSecondaryForDisplay && (isPreview ? previewSplitShowsSide : windowSplitShowsSide))
  }

  /// A swipe preview row's split and pane with the keyboard, as they will be once its workspace is current.
  var previewLook: PreviewLook? {
    didSet {
      guard isPreview, previewLook != oldValue else { return }
      shown = Shown(self)
      observation?.resync()
      needsLayout = true
    }
  }
  private var previewSplitShowsSide: Bool { previewLook?.splitShowsSide == true }

  /// A swipe neighbor's preview row (`\.sidebarPreview`): drawn as it will look once its workspace is current.
  var isPreview = false {
    didSet {
      guard isPreview != oldValue else { return }
      shown = Shown(self)
      observation?.resync()
      needsLayout = true
    }
  }
  /// The list has the row under the pointer (`shown`'s).
  private var hovered: Bool { shown.hovered }

  // MARK: Layout

  /// Another screen's scale: the emboss and the key's bottom are drawn again for it.
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  // Launch tally: the row joining the window (its layers, the pointer's and tooltips' tracking).
  override func viewDidMoveToWindow() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabRow.moveToWindow", launchTally) }
    super.viewDidMoveToWindow()
    if window == nil { pauseObserving() } else if observingPaused, !drawOnly || previewLive { resumeObserving(asIs: drawOnly) }
  }

  override func viewDidHide() {
    super.viewDidHide()
    hoverIntent.reset()
    longHoverIntent.reset()
    wasHovered = false
    fastClickSlot = nil
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    if shown.hovered { needsLayout = true }
  }

  // MARK: A swipe preview's draw-only row

  /// Its preview came on screen (a swipe began, or it stands in for the column after one) or left it. On screen it
  /// reads what it shows now, at once, and draws it as it is in the frame that shows it (`drawNextAsIs`: what changed
  /// while it was off screen takes its place without a motion, as if taken then), and observes its page and its favicon
  /// from the next update flush, as a list row does, its later changes moving as a list row's; off screen it stops
  /// observing and keeps what it drew. A list row: nothing.
  func setPreviewLive(_ live: Bool) {
    guard drawOnly, live != previewLive else { return }
    previewLive = live
    favicon.observes = live
    pairHalf?.setPreviewLive(live)
    if live {
      if window != nil { resumeObserving(asIs: true) }
    } else {
      observingPaused = true
      observeLater.cancel()
      observation?.cancel()
      observation = nil
      progressObservation?.cancel()
      progressObservation = nil
    }
  }

  /// It may carry tracking areas (a swipe preview strips them): a list or full preview row; a draw-only one only once a
  /// view that may own some was added to it (`didAddSubview`: Save, the rename field, or any view but its favicon, its
  /// labels, the grip's place and its draw-only buttons, the ← after the slot among them).
  var ownsTrackingAreas: Bool { !drawOnly || holdsAreaOwner }

  /// A view that may own tracking areas was added to this draw-only row: every path that adds one is caught here,
  /// not where each is made.
  private var holdsAreaOwner = false

  override func didAddSubview(_ subview: NSView) {
    super.didAddSubview(subview)
    if drawOnly, !Self.ownsNoAreas(subview) { holdsAreaOwner = true }
  }

  /// A view a draw-only row adds that never carries a tracking area: its favicon, a label, the grip's place, a draw-only
  /// button (no pointer, no hover area; `TabActionButton.drawOnly`).
  private static func ownsNoAreas(_ view: NSView) -> Bool {
    if let button = view as? TabActionButton { return button.drawOnly }
    if let half = view as? PairSideHalf { return half.drawOnly }
    return view is Favicon || view is Label || view is ClickThroughView
  }

  /// Tests: settled for a count, a list row or a full preview row observing with nothing waiting; a draw-only
  /// row off screen by design not observing, with nothing waiting either.
  var settledForTesting: Bool {
    if drawOnly, !previewLive { return observation == nil && progressObservation == nil && !updatePendingForTesting }
    return observesForTesting && !updatePendingForTesting
  }

  // MARK: Out of the window

  /// `DEW_ROWS_OBSERVE_OUT_OF_WINDOW=1`: a row out of its window keeps observing its page, as before.
  static let observesOutOfWindow = ProcessInfo.processInfo.environment["DEW_ROWS_OBSERVE_OUT_OF_WINDOW"] == "1"

  /// Its observations are off while it's out of a window (`pauseObserving`), until it's back.
  private var observingPaused = false

  /// Out of the window (a cell waiting in the table's reuse queue, a row taken out of a list): nothing it shows can be
  /// seen, so it stops observing its page and the window; each write that reached it read its ~30 inputs again for a row
  /// no one sees. Its observations are dropped, not only told to wait: a canceled one never runs again. Back in a window
  /// it reads what it shows once and observes again (`resumeObserving`).
  private func pauseObserving() {
    guard !Self.observesOutOfWindow, !observingPaused else { return }
    observingPaused = true
    hoverIntent.reset()
    longHoverIntent.reset()
    wasHovered = false
    fastClickSlot = nil
    observeLater.cancel()
    observation?.cancel()
    observation = nil
    progressObservation?.cancel()
    progressObservation = nil
    if ViewCounts.isOn { ViewCounts.fires["TabRow.paused", default: 0] += 1 }
  }

  /// Back in a window: what it shows read once now (as a page handed over is, so the row is drawn as it is in this
  /// pass, not a turn late), then observed again from the app's next update flush (`startSoon`; `startObserving`
  /// compares once more there). A row kept in the list across a switch that left the window and came back is the
  /// same row, its state as it was: a write between this reading and this turn's flush (its title, hover, selection,
  /// focus, the palette) is taken at that flush, before AppKit lays out and draws, as its old observation took it;
  /// waiting for the next turn would let the returning frame draw what it read here. The flush runs outside
  /// AppKit's layout tracking, so a row coming back inside the table's layout doesn't make the table observe it.
  ///
  /// `asIs` (a draw-only preview row coming on screen): what changed while it was off screen is drawn as it is
  /// now in that first frame (`drawNextAsIs`), not moved to from what it drew before (a load that finished there
  /// springing the fill from its old width, an icon that loaded fading in, the slot turning to its caret): each shows
  /// settled, as if taken when it happened.
  private func resumeObserving(asIs: Bool = false) {
    observingPaused = false
    if ViewCounts.isOn { ViewCounts.fires["TabRow.resumed", default: 0] += 1 }
    let now = Shown(self)
    let fill = loadFill
    let fillChanged = fill != LoadFill(progress: fillProgress, shows: fillShows)
    if asIs, now != shown || fillChanged { drawNextAsIs() }
    if now != shown {
      shown = now
      syncRename()
      needsLayout = true
    } else if shown.hovered {
      needsLayout = true
    }
    if fillChanged {
      takeLoadFill(fill)
      moveLoadFill()
    }
    observeLater.startSoon { [weak self] in self?.startObserving() }
  }

  /// The next layout draws what the row shows as it is: what it last drew is forgotten (as for another page in its
  /// cell, `forgetShownState`, but the press and the title's shimmer, which a preview's catching up leaves as they are),
  /// so no part moves from it, and once that layout and its controls' own are done, any motion still running on the row's
  /// layers ends where it was going (`finishMotions`). Its later changes move as before.
  private func drawNextAsIs() {
    stopSlides()
    laidOutDepth = nil
    laidOutShowsPin = nil
    dotsHide?.cancel()
    dotsHide = nil
    shownActions = [:]
    for work in actionHides.values { work.cancel() }
    actionHides = [:]
    lastProgress = nil
    lastFillShows = nil
    fillMovedSinceLayout = false
    caretOpen = nil
    titleBrightness = nil
    forgetTitleHighlight()
    backAfterShown = nil
    faviconActive = nil
    endLeaving()
    shownFace = nil
    drawsAsIs = true
    needsLayout = true
  }

  /// Whether the title was drawn as the page in front, and the pin's face, forgotten: the next layout draws the title
  /// and the pin as they are, with no crossfade from what the row showed before (another page's title, an unpinned
  /// page's outline). A fade still running from before ends now.
  private func forgetTitleHighlight() {
    titleHighlighted = nil
    title.layer?.removeAnimation(forKey: "dew.title.dim")
    count?.layer?.removeAnimation(forKey: "dew.title.dim")
    pinButton?.forgetShown()
  }

  /// The next layout is drawn as it is (`drawNextAsIs`).
  private var drawsAsIs = false

  /// The end of a layout drawn as it is: the row's controls (the pin's turn, a button's glyph, the favicon) laid out now,
  /// not after, so their own changes are made, then every motion on the row's layers (and their masks) removed: each
  /// layer's model value is already where it was going (`LayerMotion`), so that's what the frame shows.
  private func finishMotions() {
    for view in subviews { view.layoutSubtreeIfNeeded() }
    func finish(_ layer: CALayer) {
      layer.removeAllAnimations()
      if let mask = layer.mask { finish(mask) }
      for sublayer in layer.sublayers ?? [] { finish(sublayer) }
    }
    if let layer { finish(layer) }
  }

  /// Tests (`UIRowWakeTests.swift`): the row observes its page now (not paused, its observation made and not
  /// canceled: a page handed over cancels the old one until its own starts).
  var observesForTesting: Bool { observation?.liveForTesting == true && !observingPaused }
  /// The dragged row's slot outline is drawn (E2E: none while a row is held, `RowInputs.Drag.held`).
  var slotOutlineDrawnForTesting: Bool { shown.dragged && !dropOutline.isHidden }
  /// Tests: a change reached its observations and waits for the update flush.
  var updatePendingForTesting: Bool {
    observation?.pendingForTesting == true || progressObservation?.pendingForTesting == true
  }

  /// Tests: what the row draws as last laid out, and whether that's what it would read now (read outside a tracking).
  struct TestState {
    var activeInList: Bool
    var current: Bool
    var laidOut: Bool
    var title: String
    /// "double-click to rename" shows under the title; the title is struck through.
    var nudge: Bool
    var struck: Bool
  }
  var testState: TestState {
    TestState(activeInList: shown.activeInList, current: Shown(self) == shown, laidOut: !needsLayout, title: title.stringValue,
              nudge: nudgeShown, struck: titleStruck)
  }

  override func layout() {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("tabRow.layout", launchTally) }
    // Drawn as it is (`drawNextAsIs`): its motions end after everything below, its slides included.
    let asIs = drawsAsIs
    drawsAsIs = false
    defer { if asIs { finishMotions() } }
    layingOut = true
    defer { layingOut = false }
    super.layout()
    noteLaidOut()
    TabRowCounters.noteBackground(tab.id)
    TabRowCounters.noteFill(tab.id)
    let appearance = effectiveAppearance
    // A dragged row in a slot takes the slot's depth.
    let subTab = shownIsSubTab
    // `TabRowCell`'s `.animationWrapper(.easeInOut(duration: 0.1), value: isSub)`: a depth change in place (the drag slot
    // crossing between page and sub-page, Indent, Remove indent) slides the row's insides; another page or section in the
    // cell (`.transaction(value: rowID)`) takes its depth at once.
    let depth = DepthKey(tab: ObjectIdentifier(tab), section: section, subTab: subTab)
    // Laid out before for this page (a change since then can move; else it's drawn as it is).
    let laidOutBefore = laidOutDepth.map { $0.tab == depth.tab && $0.section == depth.section } == true
    let depthMotion = laidOutDepth.map { $0.tab == depth.tab && $0.section == depth.section && $0.subTab != depth.subTab } == true
      ? AnimationPolicy.app(.easeInOut(duration: 0.1)) : nil
    laidOutDepth = depth
    let beforeDepth = depthMotion == nil ? nil : partsSnapshot((layer?.sublayers ?? []).filter { $0 !== subTabDots && $0 !== dropOutline })
    defer { if let beforeDepth, let depthMotion { slideParts(from: beforeDepth, motion: depthMotion, key: "dew.depth.position") } }
    let leading: CGFloat = subTab ? RowSize.iconSlot + Metrics.tabPadding : 0
    // The pill: centered inside the row with `RowSize.pillInset` above and below.
    let pillRect = CGRect(x: leading, y: RowSize.pillInset, width: max(0, bounds.width - leading), height: RowSize.pill)
    // The fill grows with the shown page's loading ((x² + 0.3) / 1.3 of `displayedLoadProgress`), on an interactive
    // spring. (Its steps while the page loads move only the fill: `moveLoadFill`.)
    // Becoming or leaving the shown page: no spring of its own (the spring is keyed on the progress itself).
    let progress = fillProgress
    let fillRect = Self.loadFillRect(progress, in: pillRect)
    if lastProgress != nil, lastProgress != progress, lastPill == pillRect, lastFillShows == fillShows {
      LayerMotion.set(fill, frame: fillRect, animation: AnimationPolicy.app(.interactiveSpring()))
    } else if lastProgress == nil || (fillMovedSinceLayout && lastPill != pillRect) {
      // Another page in the cell, or a step taken this turn in the pill before a new size (the row resized in the same
      // pass), which springs to no width the row has: the fill takes its frame at once, as a layout with that step and
      // that size did.
      LayerMotion.stop(fill, "bounds.size")
      LayerMotion.stop(fill, "position")
      if fill.frame != fillRect { fill.frame = fillRect }
    } else if fill.frame != fillRect {
      // A new size: there at once; a step still springing goes on onto it, unless the row became or left the shown page
      // (then that spring stops, as above).
      if lastFillShows != fillShows {
        LayerMotion.stop(fill, "bounds.size")
        LayerMotion.stop(fill, "position")
      }
      fill.frame = fillRect
    }
    fillMovedSinceLayout = false
    lastProgress = progress
    lastFillShows = fillShows
    if lastPill != pillRect, window?.firstResponder === self { noteFocusRingMaskChanged() }  // the ring follows the pill
    lastPill = pillRect
    let shown = self.shown
    // A lit pair row's glass is neutral under its two tiles with `DEW_PAIR_ROW_LOOK=plain` (the half in front tinted).
    let neutralFill = pressed && shown.pill.fill == .none || (pairHalves && shown.pair?.litHalf != nil && !TabRow.pairRowTinted)
    let fillColor = (neutralFill ? shown.frameHighlight : shown.tabColor(opaque: false)).cgColor(in: appearance)
    if fill.backgroundColor != fillColor { fill.backgroundColor = fillColor }
    let embossed = shown.pill.isEmbossed && !pressed
    // One scale for both (the emboss's own falls back to the layer's without a window: a row drawn for a still).
    let edgeScale = window?.backingScaleFactor ?? layer?.contentsScale ?? 2
    keyEdge.update(rect: pillRect, cornerRadius: Metrics.tabRowCornerRadius, dark: ColorMath.isDark(appearance), isOn: embossed,
                   scale: edgeScale, darkFoot: true)
    emboss.update(rect: pillRect, cornerRadius: Metrics.tabRowCornerRadius, dark: ColorMath.isDark(appearance), isOn: embossed,
                  scale: edgeScale)
    // Dragged: never shown as a page in the list, its place a dashed outline (`PageDropOutline`), lit in its slot; none
    // while a row is held (its place kept, so nothing moves under the pointer).
    let dragged = shown.dragged
    let lit = shown.dragLit
    for view in [favicon, title] as [NSView] { view.isHidden = dragged }
    if fill.isHidden != dragged { fill.isHidden = dragged }
    dropOutline.isHidden = !dragged || shown.dragHeld
    if dragged {
      let color = section == .side ? shown.accentAlt : shown.accent
      dropOutline.frame = bounds
      dropOutline.path = Shapes.continuous(pillRect.insetBy(dx: 1, dy: 1), radius: Metrics.tabRowCornerRadius - 1)
      dropOutline.fillColor = color.opacity(lit ? 0.12 : 0).cgColor(in: appearance)
      dropOutline.strokeColor = color.opacity(lit ? 1 : 0.5).cgColor(in: appearance)
    }
    trackHover()
    layoutPair(pillRect: pillRect, subTab: subTab, appearance: appearance)
    layoutAttachOutline(pillRect: pillRect, appearance: appearance)
    // Icon slot: 25 pt after 5 pt of padding; the favicon centered in it.
    let slot = CGRect(x: pillRect.minX + Metrics.tabPadding, y: pillRect.minY, width: RowSize.iconSlot,
                      height: pillRect.height)
    lastIconSlot = dragged ? .zero : CGRect(x: slot.minX, y: slot.minY + Metrics.tabPadding, width: slot.width,
                                            height: slot.height - 2 * Metrics.tabPadding)
    lastBackAfterSlot = dragged ? .zero : CGRect(x: slot.maxX + Metrics.tabPadding, y: slot.minY + Metrics.tabPadding,
                                                 width: RowSize.iconSlot, height: slot.height - 2 * Metrics.tabPadding)
    // On whole pixels, a half going down (12.5 pt goes to 13; unrounded, Core Animation drew it a pixel higher).
    let faviconSide = RowSize.favicon
    if favicon.size != faviconSide { favicon.size = faviconSide }
    favicon.frame = Pixel.centered(CGSize(width: faviconSide, height: faviconSide), on: CGPoint(x: slot.midX, y: slot.midY),
                                  scale: window?.backingScaleFactor ?? 2)
    layoutFaviconLook()
    layoutRenameIcon(slot: slot, appearance: appearance)
    var face: SlotFace?
    if !dragged {
      face = layoutSlot(slot, appearance: appearance)
    } else {
      [caretButton, backButton, selectButton].forEach { $0?.isHidden = true }
      slotGlyph.isHidden = true
      folderFace?.isHidden = true
    }
    // The grip's place, made the first time the grip shows.
    let gripPlace = face == .grip ? makeGripProbe() : gripProbe
    gripPlace?.isHidden = face != .grip
    gripPlace?.frame = CGRect(x: slot.midX - 7.5, y: slot.minY, width: 15, height: slot.height)
    let handWas = openHandRect
    switch face {
    case .grip?: openHandRect = CGRect(x: slot.midX - 7.5, y: slot.minY + RowSize.pillPadding, width: 15, height: slot.height - 2 * RowSize.pillPadding)
    case .favicon?, .emoji?, .rename?:
      openHandRect = CGRect(x: slot.midX - faviconSide / 2, y: slot.midY - faviconSide / 2, width: faviconSide, height: faviconSide)
    default: openHandRect = nil
    }
    // The slot's face changed under a still pointer (a hover's grip, select mode, a rename): the cursor follows now, not
    // at the next move, once the rest of the row is laid out (its buttons keep their own). Hovered rows only.
    let refreshesHand = openHandRect != handWas && hovered
    defer { if refreshesHand { refreshPointer() } }
    flipSlot(to: face)
    // The caret holds the slot on a pinned page with sub-pages: the way back to its pinned page comes after it.
    let backWas = backAfterShown
    let afterWidth = layoutBackAfter(shows: !dragged && face == .caret && hoverSettled && shown.backToPinned, slot: slot, fresh: !laidOutBefore)
    // `.animationWrapper(.interactiveSpring(), value: showGoBackToLockedURL && …)` over the slot's HStack: as the ← comes
    // or goes, the title (and what follows it: the rename field, the nudge, "(N pages)", the strikethrough) moves aside on
    // the same spring.
    // (A ← made in this layout counts from hidden, unless the row is drawn as it is.)
    let backChanged = backAfterShown != nil && backWas != backAfterShown && (backWas != nil || laidOutBefore)
    // In the same layout as a depth slide, the depth slide moves the title already (not twice).
    let backMotion = backChanged && depthMotion == nil ? AnimationPolicy.app(.interactiveSpring()) : nil
    let beforeBack = backMotion == nil ? nil
      : partsSnapshot(([title.layer, count?.layer, nudge?.layer, renameField?.layer, strike.bar] as [CALayer?]).compactMap { $0 })
    defer { if let beforeBack, let backMotion { slideParts(from: beforeBack, motion: backMotion, key: "dew.back.position") } }
    layoutSubTabDots(appearance: appearance, motion: depthMotion)
    pin.isHidden = true  // the pin is the hover's button now (`PinToggle`)
    // A pair's main page's half ends 4 pt before the pill's middle (its tile 2 pt before it).
    let contentEnd = pairHalves ? pillRect.midX - PairTile.gap : pillRect.maxX - Metrics.tabPadding
    let pinWidth = dragged ? 0 : layoutActions(pillRect: pillRect, end: contentEnd,
                                               titleStart: slot.maxX + Metrics.tabPadding + afterWidth)
    for button in madeActions where dragged { button.isHidden = true }
    // The title: 13 pt, 5 pt after the slot; dimmed to 70 % once loaded unless it's the shown page; italic for a page
    // that closes by itself or a new page.
    let textTally = LaunchTally.begin()
    let loaded = shown.loaded
    // The title eases its dim over 0.1 s as the row becomes or stops being the shown page (while
    // `UnseenRowFade.plays`): on a page switch the two rows' titles fade. A crossfade of the
    // title's drawing over the same curve; with the same glyphs it is the opacity's ease.
    if let was = titleHighlighted, was != shown.highlighted, UnseenRowFade.plays,
       let fade = AnimationPolicy.app(.easeInOut(duration: 0.1)) {
      let transition = CATransition()
      transition.duration = fade.duration  // motion: `fade` is AnimationPolicy.app's (the app's length) above
      transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      title.wantsLayer = true
      title.layer?.add(transition, forKey: "dew.title.dim")
      countLabel(transition)
    }
    titleHighlighted = shown.highlighted
    setTitle(shown.title, italic: shown.italic, loaded: loaded)
    let dim: CGFloat = loaded && !shown.highlighted ? 0.7 : 1
    let textHeight = ceil(title.intrinsicContentSize.height)
    let textX = slot.maxX + Metrics.tabPadding + afterWidth
    // The label draws its text 2 pt in from its frame (`Label`): framed 2 pt early, its text starts at `textX` (pixel
    // sweep: the titles were 2 px right of where the layout puts them).
    title.frame = CGRect(x: textX - 2, y: pillRect.midY - textHeight / 2,
                         width: max(0, contentEnd - pinWidth - 7 - textX + 2), height: textHeight)
    // An archived thread's row quieter than a live one's: you can tell where it lives.
    let threadDim: CGFloat = shown.archivedThread ? 0.6 : 1
    if title.alphaValue != threadDim { title.alphaValue = threadDim }
    // A thread's chat in Agents: ✋ or its unread dot on the row's trailing edge, where the title's room
    // ends (the pill's 5 pt and the title's 7 pt). Made the first time a thread's row
    // shows.
    let showsMark = shown.isThread && !shown.renaming && !dragged
    if showsMark, threadMark == nil, let mark = AppExtras.sidebar?.threadMark(app: app) {
      addSubview(mark)
      threadMark = mark
    }
    threadMark?.isHidden = !showsMark
    if showsMark, let mark = threadMark {
      mark.show(tabID: tab.id, folderID: nil)
      // The name and "On <Mac>" share the title's room less the gap between them (another Mac's thread).
      mark.sharedRoom = max(0, title.frame.width - 2 - 8)
      let width = mark.markWidth
      mark.frame = CGRect(x: title.frame.maxX - width, y: pillRect.minY, width: width, height: pillRect.height)
      // The HStack's Spacer and its spacing before the mark.
      if width > 0 { title.frame.size.width = max(0, title.frame.width - width - 8) }
    }
    if favicon.lit != (shown.isThread && shown.highlighted) { favicon.lit = shown.isThread && shown.highlighted }
    LaunchTally.end("tabRow.text", textTally)
    // Renaming: Save / Cancel at the end (`SaveFromTextFieldButton`), the field up to it.
    var renameWidth = max(0, pillRect.maxX - Metrics.tabPadding - textX)
    let renaming = shown.renaming
    // Save / Cancel, made the first time a rename starts.
    if renaming { _ = makeSave() }
    save?.isHidden = !renaming
    if renaming, let save {
      let trimmed = renameText.trimmingCharacters(in: .whitespaces)
      save.show(cancel: (shown.overriddenTitle?.isEmpty != false && trimmed.isEmpty) || trimmed == shown.overriddenTitle,
                accent: shown.accent, appearance: appearance)
      let ss = save.fittingSize
      save.frame = CGRect(x: pillRect.maxX - Metrics.tabPadding - ss.width, y: pillRect.midY - ss.height / 2, width: ss.width, height: ss.height)
      renameWidth = max(0, save.frame.minX - 5 - textX)
    }
    let renameHeight = DewType.height(16)
    updateRename(frame: CGRect(x: textX, y: pillRect.midY - renameHeight / 2, width: renameWidth, height: renameHeight))
    layoutNudge(textX: textX, pillRect: pillRect, end: contentEnd, appearance: appearance)
    // A page whose sub-pages are hidden: "(N pages)" after its title (12 pt, gray, 3 pt closer), as dim as the title. A hub
    // chat folded: "· N pages", its open card's count (`FolderCountLabel`).
    let hubPages = shown.hubChat.flatMap { $0.folded && $0.pages > 0 ? $0.pages : nil }
    let children = hubPages ?? shown.visibleChildren
    // Made the first time it shows.
    var countShows = (shown.hubChat == nil ? shown.collapsed : hubPages != nil) && !renaming && !dragged
    // A hub chat's "· N pages" is a hint: it shortens to "· N", then goes, before the chat's name is cut
    // (design rule W10).
    var countWords = true
    if countShows, let pages = hubPages {
      // The label's width as `countWidth` takes it below (its text, the 8 pt gap less 3).
      func fits(_ words: Bool) -> Bool {
        let text = CountRoll().text(pages, words: words, size: 12, dark: ColorMath.isDark(appearance))
        return title.intrinsicContentSize.width + ceil(text.size().width) + 8 - 3 <= title.frame.width
      }
      if !fits(true) {
        countWords = false
        if !fits(false) { countShows = false }
      }
    }
    let countLabel = countShows ? makeCount() : count
    countLabel?.isHidden = !countShows
    var countWidth: CGFloat = 0
    if let count = countLabel, countShows {
      if hubPages != nil {
        // `FolderCountLabel`'s look: "· " lighter, the rest secondary (`CountRoll.text`, no roll).
        let words = CountRoll().text(children, words: countWords, size: 12, dark: ColorMath.isDark(appearance))
        if count.attributedStringValue != words { count.attributedStringValue = words }
      } else {
        let words = "(\(children) page\(children == 1 ? "" : "s"))"
        if count.stringValue != words { count.stringValue = words }
      }
      count.alphaValue = dim
      countWidth = count.intrinsicContentSize.width - 4 + 8 - 3
      title.frame.size.width = max(0, title.frame.width - countWidth)
    }
    // The title's frame is its own text's width (at most the room): the line runs across it.
    let fitTally = LaunchTally.begin()
    titleRoom = title.frame.width
    title.frame.size.width = min(title.frame.width, title.intrinsicContentSize.width)
    LaunchTally.end("tabRow.textFit", fitTally)
    // After the fit: the mask is the words' own width, and the band's slant follows it.
    layoutTitleShimmer(on: shown.dewAgentShimmer)
    if let count = countLabel, countShows {
      let cs = count.intrinsicContentSize
      count.frame = CGRect(x: title.frame.maxX - 2 + 8 - 3 - 2, y: pillRect.midY - cs.height / 2, width: cs.width, height: cs.height)
    }
    title.wantsLayer = true
    updateStrike(appearance: appearance)
    // `.brightness(!isHighlighted && hovered ? ±0.2 : 0)` on the title, easing 0.1 s: a hovered row's title lightens in
    // dark, darkens in light.
    // The filter is on the title only while it's off zero (hovered, or easing back): a filter at rest still sent every
    // commit with the row in it through Core Image (a panel opening hitched 7 times with it, once without).
    if Self.rowFilters, let titleLayer = title.layer {
      let bright: CGFloat = !shown.highlighted && hovered ? (ColorMath.isDark(appearance) ? 0.2 : -0.2) : 0
      if bright != 0 || titleLayer.filters != nil {
        titleFilterOff?.cancel()
        if titleLayer.filters == nil, let filter = CIFilter(name: "CIColorControls") {
          filter.name = "colors"
          filter.setValue(0, forKey: kCIInputBrightnessKey)
          title.layerUsesCoreImageFilters = true
          titleLayer.filters = [filter]
        }
        let motion = titleBrightness == nil ? nil : AnimationPolicy.app(.easeInOut(duration: 0.1))
        LayerMotion.replace(titleLayer, "filters.colors.inputBrightness", to: bright, animation: motion)
        if bright == 0 {
          let off = DispatchWorkItem { [weak self, weak titleLayer] in
            guard let self, let titleLayer, self.titleBrightness == 0 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            titleLayer.filters = nil
            CATransaction.commit()
          }
          titleFilterOff = off
          DispatchQueue.main.asyncAfter(deadline: .now() + (motion?.duration ?? 0) + 0.05, execute: off)
        }
      }
      titleBrightness = bright
    }
  }

  /// A pair's row (`TabRow.label` with `pairedSide`): the faint outer pill on a plain row (never on a lit, hovered or
  /// raised one: its glass and rims are the pill), the two tiles, and the side page's half from the pill's middle.
  private func layoutPair(pillRect: CGRect, subTab: Bool, appearance: NSAppearance) {
    let shown = self.shown
    guard pairHalves, let pair = shown.pair else {
      pairPill?.isHidden = true
      mainTile?.isHidden = true
      sideTile?.isHidden = true
      if let pairHalf {
        // A side page renamed in the half lets go of the keyboard before the half hides (its field would keep the keys).
        pairHalf.releaseRename()
        if !pairHalf.isHidden { pairHalf.isHidden = true }
      }
      return
    }
    if pairPill == nil {
      // Over the pill's fill and emboss, under the drag outline and the row's content: the outer pill, then the pair's
      // outline between the two, then the tiles over its fill.
      var below: CALayer = emboss.light
      for _ in 0..<3 {
        let made = StillLayer()
        made.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        made.cornerCurve = .continuous
        layer?.insertSublayer(made, above: below)
        below = made
        if pairPill == nil {
          pairPill = made
          if let attachOutline { below = attachOutline }
        } else if mainTile == nil { mainTile = made } else { sideTile = made }
      }
    }
    guard let outer = pairPill, let left = mainTile, let right = sideTile else { return }
    outer.isHidden = !(shown.pill.fill == .none && !shown.pill.isEmbossed)
    outer.frame = pillRect
    outer.cornerRadius = Metrics.tabRowCornerRadius
    outer.backgroundColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    // Each tile 3 pt in from the pill (the content's 5 pt less 2), a sub-page's half a point less tall.
    let vertical = PairTile.inset - (subTab ? 0.5 : 0)
    let y = pillRect.minY + vertical, height = pillRect.height - 2 * vertical
    let radius = Metrics.tabRowCornerRadius - PairTile.inset
    left.frame = CGRect(x: pillRect.minX + PairTile.inset, y: y,
                        width: max(0, pillRect.midX - PairTile.gap / 2 - pillRect.minX - PairTile.inset), height: height)
    right.frame = CGRect(x: pillRect.midX + PairTile.gap / 2, y: y,
                         width: max(0, pillRect.maxX - PairTile.inset - pillRect.midX - PairTile.gap / 2), height: height)
    for (tile, half) in [(left, PairShown.Half.main), (right, .side)] {
      tile.isHidden = false
      tile.cornerRadius = radius
      tile.backgroundColor = Self.pairTileColor(half, pair: pair, accent: shown.accent, accentAlt: shown.accentAlt,
                                                magic: shown.magicScheme, neutralPage: shown.neutralPage).cgColor(in: appearance)
    }
    // The side page's half: from the pill's middle to its content's end, the content's height.
    let side = pair.side.page
    let half: PairSideHalf
    if let pairHalf {
      half = pairHalf
      half.show(main: tab, side: side, shown: pair)
    } else {
      half = PairSideHalf(app: app, row: self, main: tab, side: side, shown: pair, drawOnly: drawOnly,
                              observes: !drawOnly || previewLive)
      addSubview(half)
      pairHalf = half
    }
    half.isHidden = false
    let inset = RowSize.pillPadding - (subTab ? 0.5 : 0)
    half.frame = CGRect(x: pillRect.midX, y: pillRect.minY + inset,
                        width: max(0, pillRect.maxX - Metrics.tabPadding - pillRect.midX), height: pillRect.height - 2 * inset)
    half.take(PairSideHalf.Look(accentAlt: shown.accentAlt, hovering: pair.hoveringSide,
                                hoverSettled: rowHoverSettled, longHovered: rowLongHovered))
  }

  /// A page held over this row's middle makes a folder of the two: the row turns
  /// into a folder's card, solid (never the dashed outline a slot or drop area has, which read as one more place in the
  /// list): the folder's accent at 16 % with a 1.5 pt line of it; its icon turns into a folder's (`SlotFace.folder`).
  private func layoutAttachOutline(pillRect: CGRect, appearance: NSAppearance) {
    let shows = shown.attachTarget
    guard shows || attachOutline != nil else { return }
    let outline = attachOutline ?? {
      let outline = StillShapeLayer()
      outline.lineWidth = 1.5
      outline.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "hidden": NSNull()]
      // Over the outer pill (or the emboss), under the tiles and the row's content: the tiles sit on its fill.
      if let pairPill { layer?.insertSublayer(outline, above: pairPill) } else { layer?.insertSublayer(outline, above: emboss.light) }
      attachOutline = outline
      return outline
    }()
    outline.isHidden = !shows
    let probe = attachProbe ?? {
      let probe = ClickThroughView()
      addSubview(probe)
      attachProbe = probe
      return probe
    }()
    probe.isHidden = !shows
    if shows {
      probe.frame = pillRect
      ViewAnchors.tag(probe, "tabRow.attachTarget.\(tab.id.uuidString)")
      outline.frame = bounds
      outline.path = Shapes.continuous(pillRect.insetBy(dx: 0.75, dy: 0.75), radius: Metrics.tabRowCornerRadius - 0.75)
      outline.fillColor = shown.accent.opacity(0.16).cgColor(in: appearance)
      outline.strokeColor = shown.accent.cgColor(in: appearance)
    } else {
      ViewAnchors.untag(probe)
    }
  }

  /// The title's room as last laid out (before it's fitted to its text), for `layoutTitleOnly`.
  private var titleRoom: CGFloat?

  /// A change of the title alone, after a full layout: the text set, the title fitted to it in the room it had, and what
  /// follows its width ("(N pages)", the strikethrough, the shimmer's mask) moved with it. False: lay the row out.
  private func layoutTitleOnly() -> Bool {
    guard let room = titleRoom, !shown.renaming, !shown.dragged else { return false }
    let shown = self.shown
    let height = title.frame.height
    setTitle(shown.title, italic: shown.italic, loaded: shown.loaded)
    guard ceil(title.intrinsicContentSize.height) == height else { return false }
    noteLaidOut()
    title.frame.size.width = min(room, title.intrinsicContentSize.width)
    if let count, !count.isHidden { count.frame.origin.x = title.frame.maxX - 2 + 8 - 3 - 2 }
    updateStrike(appearance: effectiveAppearance)
    titleShimmer?.frame = title.bounds
    return true
  }

  /// The row redrew (`TabRowCounters.rows`), and its cell counts as a row view laid out
  /// (`SidebarCellCounters.distinct`: the row lays itself out without its cell). Perf runs only: one nil check each.
  private func noteLaidOut() {
    TabRowCounters.noteRow(tab.id)
    SidebarRowRenderCounters.note(.row, tab.id)
    // A swipe preview's copy off screen keeps its last reading until its preview shows (`setPreviewLive`): no pill drawn.
    if !drawOnly || previewLive { TabRow.notePillStyle(shown.pillPressTracking) }
    guard SidebarCellCounters.distinct != nil else { return }
    var view: NSView = self
    while let up = view.superview, !(view is HostingCellView) { view = up }
    SidebarCellCounters.distinct?.insert(ObjectIdentifier(view))
  }

  /// The title strikes through: its ✓ hovered, its parent's ✓ hovered, or Clean up hovered.
  private var titleStruck: Bool { (hoveringDone && showsDone) || shown.parentDonePreview || shown.cleanUpStrikes }

  /// `animatedStrikethrough(previewsDone || parent's preview || Clean up hovered)` across the title's own text, as dim as
  /// the title (70 % once loaded unless it's the shown page).
  private func updateStrike(appearance: NSAppearance) {
    let dim: CGFloat = shown.loaded && !shown.highlighted ? 0.7 : 1
    let drawn = titleStruck && !shown.dragged && !shown.renaming
    SidebarCellCounters.noteTitle(tab.id, struck: drawn)
    strike.update(drawn, over: title, color: .secondaryLabelColor, baseOpacity: dim, appearance: appearance)
  }

  private var isRenaming: Bool { app.sidebar.renamingTabID == tab.id }

  static var rowFilters: Bool { LaunchMeasure.coreImage }

  /// `TabRowIcon.showActive`: the Advanced setting fades the icons of pages that aren't loaded (and new pages), unless
  /// the row is the shown page. Faded: 35 % and saturation 0.2, else 1.1; the change eases over 0.5 s, or comes at once
  /// while Dew is unseen and not in front (`UnseenRowFade`).
  private func layoutFaviconLook() {
    SidebarRowRenderCounters.note(.icon, tab.id)   // the icon's redraw
    let active = shown.faviconActive
    guard active != faviconActive, let layer = favicon.layer else { return }
    let first = faviconActive == nil
    faviconActive = active
    let unseen = faviconChangedUnseen
    faviconChangedUnseen = false
    // No fade while Dew is unseen and not in front (`UnseenRowFade`): the row takes its new look at once.
    let motion = first || unseen || !UnseenRowFade.plays ? nil : AnimationPolicy.app(.easeInOut(duration: 0.5))
    let recording = !first && UnseenRowFade.iconLooksForTesting != nil
    let keysBefore = recording ? Set(layer.animationKeys() ?? []) : []
    // Drawn into the icon's picture (`Favicon.setSaturation`), not a filter on the layer.
    favicon.setSaturation(active ? 1.1 : 0.2, animation: motion)
    LayerMotion.set(layer, "opacity", to: active ? 1 : 0.35, animation: motion)
    if recording {
      // Tests: the opacity motion this change added to the icon's layer, as Core Animation has it.
      let added = (layer.animationKeys() ?? []).filter { $0.hasPrefix("dew.opacity") && !keysBefore.contains($0) }
      let seconds = added.compactMap { layer.animation(forKey: $0) }.map { $0.duration / Double($0.speed == 0 ? 1 : $0.speed) }.max()
      UnseenRowFade.iconLooksForTesting?.append(.init(page: tab.id, gray: !active, fadeSeconds: seconds))
    }
  }

  /// The sub-page indicator: five rows of 2 pt dots 2 pt apart (18 pt square) centered in the 25 pt slot 5 pt in: one
  /// dot above the middle column, then the middle two of the row below and, while the row is the active one, a third;
  /// the accent (opaque) when active, else primary; 35 % unless active or hovered.
  ///
  /// It comes and goes with the depth's slide (a fade on the 0.1 s ease), and at once otherwise.
  private func layoutSubTabDots(appearance: NSAppearance, motion: Animation?) {
    guard drawsSubTabDots else {
      if let motion, !subTabDots.isHidden {
        // Fades where it was, then goes.
        LayerMotion.set(subTabDots, "opacity", to: 0, animation: motion)
        dotsHide?.cancel()
        let hide = DispatchWorkItem { [weak self] in
          guard let self, !self.drawsSubTabDots else { return }
          self.subTabDots.isHidden = true
          self.dotsHide = nil
        }
        dotsHide = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration, execute: hide)
      } else if dotsHide == nil {
        subTabDots.isHidden = true
      }
      return
    }
    dotsHide?.cancel()
    dotsHide = nil
    let appearing = subTabDots.isHidden || subTabDots.opacity == 0
    subTabDots.isHidden = false
    let active = shown.activeInList
    // The 18 pt grid centered in the icon slot, its origin on whole pixels (at 8.5 pt every dot was drawn over two
    // pixels).
    let scale = window?.backingScaleFactor ?? 2
    let origin = SubpageDots.origin(slotStart: Metrics.tabPadding, rowHeight: bounds.height, scale: scale)
    subTabDots.frame = bounds
    subTabDots.path = SubpageDots.path(at: origin, active: active)
    subTabDots.fillColor = SubpageDots.color(active: active, accent: shown.tabColor(opaque: true)).cgColor(in: appearance)
    let opacity = SubpageDots.opacity(active: active, hovered: hovered)
    if appearing, motion != nil {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      subTabDots.opacity = 0
      CATransaction.commit()
    }
    LayerMotion.set(subTabDots, "opacity", to: opacity, animation: appearing ? motion : nil)
  }

  /// A held row hides the slot (`dragHeld`), its depth's dots with it, so no subpage mark is left where the slot was;
  /// they come back with the slot.
  private var drawsSubTabDots: Bool { shownIsSubTab && !(shown.dragged && shown.dragHeld) }

  /// Hides the dots once their fade out has run (a depth change in place).
  private var dotsHide: DispatchWorkItem?

  /// The page, section and depth the row was last laid out at: the depth's slide runs when only the depth changed.
  private struct DepthKey {
    var tab: ObjectIdentifier
    var section: TabListSection
    var subTab: Bool
  }
  private var laidOutDepth: DepthKey?

  /// Where some of the row's parts were before a layout that moves them (a depth change, the ← coming): their frames,
  /// and the drag outline's path.
  private struct PartsSnapshot {
    var frames: [(layer: CALayer, frame: CGRect)]
    var outline: CGPath?
  }

  private func partsSnapshot(_ parts: [CALayer]) -> PartsSnapshot {
    PartsSnapshot(frames: parts.map { ($0, $0.frame) }, outline: dropOutline.path)
  }

  /// The slide, from where each part was to where the layout put it (the model is there already). The pill's own layers
  /// (the fill, the emboss) move and resize on the curve; a view's layer (the favicon, the title, the slot's buttons)
  /// and a picture of its own size slide by their leading edge and take their new size at once, so text is never
  /// stretched; the drag outline's path moves with the pill.
  private func slideParts(from before: PartsSnapshot, motion: Animation, key: String) {
    for (part, old) in before.frames where part.superlayer === layer && !part.isHidden {
      let new = part.frame
      guard new != old, old.width > 0 || old.height > 0 else { continue }
      if part.delegate is NSView || old.size == new.size {
        let delta = CGPoint(x: old.minX - new.minX, y: old.minY - new.minY)
        guard delta != .zero, let slide = motion.caAnimation(keyPath: "position", in: part) as? CABasicAnimation else { continue }
        slide.fromValue = NSValue(point: delta)
        slide.toValue = NSValue(point: .zero)
        slide.isAdditive = true
        LayerMotion.startsShown(slide)
        // A key of its own each time: a slide turned back before it settles adds to the one under way instead of
        // replacing it, so the part goes back from where it shows (as `LayerMotion`'s frames sum).
        slideSerial &+= 1
        part.add(slide, forKey: "\(key).\(slideSerial)")
        noteSlid(part)
      } else {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        part.frame = old
        CATransaction.commit()
        LayerMotion.set(part, frame: new, animation: motion)
        noteSlid(part)
      }
    }
    if let old = before.outline, let new = dropOutline.path, !dropOutline.isHidden, old != new {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      dropOutline.path = old
      CATransaction.commit()
      LayerMotion.set(dropOutline, path: new, animation: motion)
      noteSlid(dropOutline)
    }
  }
  private var slideSerial = 0
  /// The parts a depth or ← slide moved since the row last showed another page.
  private var slidLayers: [CALayer] = []
  private func noteSlid(_ part: CALayer) {
    // Parts gone from the row since (a rename field closed) leave the list.
    slidLayers.removeAll { $0.superlayer !== layer }
    if !slidLayers.contains(where: { $0 === part }) { slidLayers.append(part) }
  }

  /// Another page in the row: the last one's slides end where they were going, so the new page is drawn as it is.
  private func stopSlides() {
    for part in slidLayers {
      for key in part.animationKeys() ?? [] where key.hasPrefix("dew.depth.position.") || key.hasPrefix("dew.back.position.") {
        part.removeAnimation(forKey: key)
      }
      if part.delegate is NSView { continue }
      LayerMotion.stop(part, "bounds.size")
      LayerMotion.stop(part, "position")
      if part === dropOutline { part.removeAnimation(forKey: "dew.path") }
    }
    slidLayers = []
  }

  /// The ← after the slot (`BackToLockedURLButton` beside the caret), made the first time it shows.
  private var backAfter: TabActionButton?

  /// The row's own pointer as the pointer moves on it (`Pointer` sets the pointing hand as it comes in): the open hand
  /// over the slot's face (`openHandRect`), the pointing hand elsewhere on the pill. A button of the row's (the slot's
  /// ←, the actions, Save) or the rename field under the pointer keeps its own: the innermost pointer wins.
  fileprivate func movedPointer(at windowPoint: NSPoint, forceCursorSet: Bool = false) {
    let point = convert(windowPoint, from: nil)
    guard bounds.contains(point), let content = window?.contentView else { return }
    let root = content.superview ?? content
    guard let hit = root.hitTest(root.superview?.convert(windowPoint, from: nil) ?? windowPoint) else { return }
    var next: NSView? = hit
    while let candidate = next, candidate !== self {
      if candidate === moreButton || candidate === pinButton || candidate === doneButton || candidate === audioButton
        || candidate === miniButton || candidate === keepButton || candidate === caretButton || candidate === backButton
        || candidate === selectButton
        || candidate === backAfter || candidate === save || candidate === renameField
        || pairHalf?.ownsPointer(candidate) == true {
        return
      }
      next = candidate.superview
    }
    guard next === self else { return }
    let desired: NSCursor = openHandRect?.contains(point) == true ? .openHand : .pointingHand
    if forceCursorSet || NSCursor.current !== desired {
      desired.set()
    }
  }

  /// `movedPointer` where the pointer is now, without a move (the open hand's rect changed in layout under it). Nothing
  /// while the app isn't active (the slot's tracking area, `.activeInActiveApp`, wouldn't set it either) or another
  /// window is over the pointer.
  private func refreshPointer() {
    guard NSApp.isActive, let window, window.isVisible else { return }
    guard NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber else { return }
    movedPointer(at: window.mouseLocationOutsideOfEventStream, forceCursorSet: true)
  }
  private var backAfterTip: ToolTip?
  private var backAfterShown: Bool?

  /// Returns the room it takes after the slot (its 25 pt box and the row's 5 pt gap), sliding in 10 pt and fading on an
  /// interactive spring (`.transition(.offset(x: -10).combined(with: .opacity))`).
  private func layoutBackAfter(shows: Bool, slot: CGRect, fresh: Bool) -> CGFloat {
    guard shows || backAfter != nil else { return 0 }
    let button = backAfter ?? {
      // Made as it first shows in a row already laid out for this page: that's its insertion, which moves.
      if !fresh { backAfterShown = false }
      // A draw-only row's (a swipe preview's, which reads the list's hover of its page) is drawn only: no pointer, hover
      // area or tooltip.
      let button = TabActionButton(symbol: "arrow.left", drawOnly: drawOnly)
      button.action = { [weak self] in
        guard let self else { return }
        if let url = self.app.actions.resetToPinnedURL(self.tab) { self.app.runtime.navigate(self.tab, to: url) }
      }
      button.setAccessibilityLabel("Go back to pinned page")
      if !drawOnly { button.onHover = { [weak self] on in self?.pageButtonHovered(on) } }
      button.layer?.opacity = 0
      addSubview(button)
      if !drawOnly {
        let tip = ToolTip(on: button, app: app, side: .trailing) { [weak self] in
          guard let self else { return [] }
          return [DewToolTip("Go back to pinned page",
                             shortcut: self.tab.displayInSideView ? self.app.keycaps(.goBackToSidePinnedUrl) : self.app.keycaps(.goBackToMainPinnedUrl))]
        }
        tip.rowHovered = { [weak self] in self?.hovered }
        backAfterTip = tip
      }
      backAfter = button
      return button
    }()
    button.frame = CGRect(x: slot.maxX + Metrics.tabPadding, y: slot.minY + RowSize.pillPadding, width: RowSize.iconSlot,
                          height: slot.height - 2 * RowSize.pillPadding)
    button.isEnabled = shows
    if backAfterShown != shows {
      let animation = backAfterShown == nil ? nil : AnimationPolicy.app(.interactiveSpring())
      backAfterShown = shows
      LayerMotion.set(button.layer!, "opacity", to: shows ? 1 : 0, animation: animation)
      LayerMotion.replace(button.layer!, "transform.translation.x", to: shows ? 0 : -10, animation: animation)
    }
    return shows ? RowSize.iconSlot + Metrics.tabPadding : 0
  }

  /// The icon slot's face (`iconSlot`): the favicon gives way to select mode's box, the caret, the way back to the pinned
  /// page, the grip's dots or a report's emoji. The rename's icon (`layoutRenameIcon`) wins over all of them.
  private func layoutSlot(_ slot: CGRect, appearance: NSAppearance) -> SlotFace {
    let box = CGRect(x: slot.minX, y: slot.minY + RowSize.pillPadding, width: slot.width, height: slot.height - 2 * RowSize.pillPadding)
    let shown = self.shown
    let selectMode = shown.selectMode
    // A hub chat's caret is its thread's: shown while it has pages on its card.
    let visibleChildren = shown.hubChat.map { $0.pages > 0 } ?? (shown.visibleChildren > 0)
    let renaming = shown.renaming
    // Held on for a folder: the icon turns into a folder's, as the slot's other faces do; in select
    // mode too (several pages dragged), over the row's box.
    let folder = !renaming && shown.attachTarget
    // Only while hovered (or on a blank page, which has no favicon of its own): at rest the favicon shows, and hidden
    // sub-pages say how many after the title. A hub chat the same: its caret over the agent's icon while hovered.
    let showsCaret = !folder && (hoverSettled || shown.blankPage) && visibleChildren
    let showsBack = !renaming && !selectMode && !folder && !showsCaret && hoverSettled && shown.backToPinned
    let grip = !renaming && !selectMode && !folder && !showsCaret && !showsBack && gripSettled
    let emoji = !renaming && !selectMode && !folder && !showsCaret && !showsBack && !grip ? shown.emoji : nil
    if folder {
      let icon = folderFace ?? {
        let icon = FolderIcon()
        addSubview(icon)
        folderFace = icon
        return icon
      }()
      let side = RowSize.favicon + 2
      icon.frame = Pixel.centered(CGSize(width: side, height: side), on: CGPoint(x: slot.midX, y: slot.midY),
                                 scale: window?.backingScaleFactor ?? 2)
      // The new folder's glyph, folder and plus, in the accent.
      icon.show(icon: nil, fallback: "folder.fill.badge.plus", tint: shown.accent, open: false)
    }
    folderFace?.isHidden = !folder
    // Each made the first time it shows.
    let selectShows = selectMode && !renaming && !folder
    let caretShows = !selectMode && showsCaret && !renaming
    if selectShows { _ = makeSelect() }
    if caretShows { _ = makeCaret() }
    if showsBack { _ = makeBack() }
    selectButton?.isHidden = !selectShows
    caretButton?.isHidden = !caretShows
    backButton?.isHidden = !showsBack
    for button in [selectButton, caretButton, backButton].compactMap({ $0 }) where !button.isHidden { button.frame = box }
    if selectShows, let selectButton {
      selectButton.shownSymbol = shown.selected ? "xmark.square.fill" : "square"
      selectButton.alphaValue = shown.parentSelected ? 0.4 / 0.7 : 1
    }
    if caretShows, let caretButton {
      // `arrowtriangle.right.fill` at half its width, turned down while the sub-pages show (interactive spring).
      let open = shown.hubChat.map { !$0.folded } ?? !shown.collapsed
      let t = CATransform3DConcat(CATransform3DMakeScale(0.5, 1, 1), CATransform3DMakeRotation(open ? .pi / 2 : 0, 0, 0, 1))
      let animation = caretOpen != nil && caretOpen != open ? AnimationPolicy.app(.interactiveSpring()) : nil
      caretOpen = open
      LayerMotion.replace(caretButton.glyphLayer, "transform", to: NSValue(caTransform3D: t), animation: animation)
      if let row = shown.hubChat {
        caretButton.setAccessibilityLabel(open ? "Hide pages" : "Show pages")
        ViewAnchors.tag(caretButton, "tabRow.chatCaret.\(row.threadID.uuidString)")
      } else {
        caretButton.setAccessibilityLabel(open ? "Hide sub-pages" : "Show sub-pages")
        // A row shown for a hub chat before: its chat's tag goes (the caret has no other).
        ViewAnchors.untag(caretButton)
      }
    }
    // The grip's two ⋯ turned upright at 40 %, or the report's emoji (13 pt).
    let scale = window?.backingScaleFactor ?? 2
    var image: SymbolImages.Rendered?
    if grip {
      image = SymbolImages.image("ellipsis", pointSize: RowSize.symbol(13), color: NSColor.labelColor.opacity(0.4), appearance: appearance,
                                 scale: scale)
    }
    slotGlyph.isHidden = !(grip || emoji != nil)
    if grip, let image {
      // `VStack(spacing: 0) { ⋯; ⋯ }.rotationEffect(-90°)`: two rows of dots, one under the other, turned upright.
      let w = image.size.width, h = image.size.height
      let pair = NSImage(size: NSSize(width: w, height: h * 2), flipped: false) { _ in
        guard let context = NSGraphicsContext.current?.cgContext else { return false }
        context.draw(image.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        context.draw(image.image, in: CGRect(x: 0, y: h, width: w, height: h))
        return true
      }
      slotGlyph.contents = pair.layerContents(forContentsScale: scale)
      slotGlyph.contentsScale = scale
      slotGlyph.bounds = CGRect(x: 0, y: 0, width: w, height: h * 2)
      slotGlyph.position = CGPoint(x: slot.midX, y: slot.midY)
      slotGlyph.setAffineTransform(CGAffineTransform(rotationAngle: -.pi / 2))
    } else if let emoji, let drawn = IconGlyph.draw(.symbol(emoji), .init(color: nil, fontSize: DewType.icon(13), size: RowSize.favicon, height: RowSize.favicon),
                                                         cache: nil, offline: true,
                                                         appearance: appearance, scale: scale) {
      slotGlyph.setAffineTransform(.identity)
      drawn.apply(to: slotGlyph)
      slotGlyph.contentsScale = scale
      slotGlyph.frame = drawn.frame.offsetBy(dx: slot.midX - RowSize.favicon / 2, dy: slot.midY - RowSize.favicon / 2)
    }
    let faceShown = selectShows || caretShows || showsBack || grip || emoji != nil || folder
    if !renaming { favicon.isHidden = faceShown }
    if renaming { return .rename }
    if folder { return .folder }
    if selectMode { return .select }
    if showsCaret { return .caret }
    if showsBack { return .back }
    if grip { return .grip }
    return emoji != nil ? .emoji : .favicon
  }

  // MARK: The slot's flip (`simplePivotY`)

  /// What the icon slot shows (`iconSlot`, `TabRowIcon`).
  private enum SlotFace: Equatable { case select, caret, rename, back, grip, emoji, favicon, folder }

  private func faceLayer(_ face: SlotFace) -> CALayer? {
    switch face {
    case .select: return selectButton?.layer
    case .caret: return caretButton?.layer
    case .rename: return renameIcon
    case .back: return backButton?.layer
    case .grip, .emoji: return slotGlyph
    case .favicon: return favicon.layer
    case .folder: return folderFace?.layer
    }
  }

  /// The slot's new face: the one before turns away (0.1 s) while still shown, then this one turns in. TabRowIcon's
  /// faces turn the other way while renaming or on the grip (`reversed: isRenaming || hoveringLeftHalf`), select mode's box
  /// always. None on a row's first face, a page handed to the cell, or with animations off.
  private func flipSlot(to face: SlotFace?) {
    defer { showLeavingFace() }
    guard face != shownFace else { return }
    let old = shownFace
    shownFace = face
    endLeaving()
    guard let old, let face, AnimationPolicy.app.enabled else { return }
    let iconReversed = shown.renaming || shown.gripHovered
    func reversed(_ f: SlotFace) -> Bool { f == .select ? true : iconReversed }
    let sameLayer = [SlotFace.grip, .emoji].contains(old) && [SlotFace.grip, .emoji].contains(face)
    if !sameLayer, let layer = faceLayer(old) {
      leavingFace = old
      PivotY.goOut(layer, reversed: reversed(old))
      let work = DispatchWorkItem { [weak self] in
        self?.endLeaving()
        self?.needsLayout = true
      }
      leavingWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + Motion.duration(PivotY.time), execute: work)
    }
    if let layer = faceLayer(face) { PivotY.comeIn(layer, reversed: reversed(face)) }
  }

  /// The face turning away stays drawn until it's edge-on.
  private func showLeavingFace() {
    switch leavingFace {
    case .select?: selectButton?.isHidden = false
    case .back?: backButton?.isHidden = false
    case .rename?: renameIcon.isHidden = false
    case .grip?, .emoji?: slotGlyph.isHidden = false
    case .favicon?: favicon.isHidden = false
    case .folder?: folderFace?.isHidden = false
    case .caret?: caretButton?.isHidden = false
    case nil: break
    }
  }

  private func endLeaving() {
    leavingWork?.cancel()
    leavingWork = nil
    if let leavingFace, let layer = faceLayer(leavingFace) { PivotY.stop(layer) }
    leavingFace = nil
  }

  /// `showRenameNudge`: hovered past 0.3 s on the active row, unpinned, not renaming, a page without its own name, its
  /// title not struck through (its ✓ hovered: the title stays in the pill's middle, under the line). The title moves up
  /// for it (spring, 0.2 s); it fades in.
  private func layoutNudge(textX: CGFloat, pillRect: CGRect, end: CGFloat, appearance: NSAppearance) {
    let shown = self.shown
    // A pair's row: the pointer on the main page's half.
    // Hidden by the person (`ButtonLayout.Part.renameHint`): never.
    let shows = hovered && isLongHovered && shown.activeInList && !shown.pinned && !shown.renaming && !shown.pageRow.hidesRenameHint
      && shown.overriddenTitle == nil && !shown.dragged && !(shown.pair?.hoveringSide ?? false) && !titleStruck
    // Made the first time it shows. Never shown: the title sits in the pill's middle, as beside a hidden one.
    guard shows || self.nudge != nil else {
      title.frame.origin.y = pillRect.midY - title.frame.height / 2
      return
    }
    let nudge = self.nudge ?? makeNudge()
    if shows {
      // `.foregroundColor(.primary.opacity(0.8)).colorMultiply(accent)`: the accent in dark mode, black in light.
      let color = NSColor(cgColor: Self.nudgeColor(accent: shown.sideView ? shown.accentAlt : shown.accent).cgColor(in: appearance))
      if let color, nudge.textColor != color { nudge.textColor = color }
    }
    let ns = nudge.intrinsicContentSize
    let th = title.frame.height
    let block = th + ns.height
    let titleY = shows ? pillRect.midY - block / 2 : pillRect.midY - th / 2
    let motion = AnimationPolicy.app(.spring(response: 0.2, dampingFraction: 1))
    if shows != nudgeShown {
      // The layout has just put the title in the pill's middle: only the move up for the nudge springs. Going, the title
      // lands there at once (a spring up still running ends), as the line does.
      LayerMotion.set(title, frame: CGRect(x: title.frame.minX, y: titleY, width: title.frame.width, height: th), animation: motion)
      if !shows, let layer = title.layer { LayerMotion.stop(layer, "position") }
      // The strikethrough moves as the title does (its line, as `Strikethrough` places it): off ✓ back onto the row, it
      // shrinks away across the words as they move up, not above them; back on ✓, both are in the middle at once.
      LayerMotion.set(strike.bar, "position.y", to: titleY + th / 2 + 1, animation: shows ? motion : nil)
      if shows {
        nudge.isHidden = false
        nudge.layer?.opacity = 0
      }
      LayerMotion.set(nudge.layer!, "opacity", to: shows ? 1 : 0, animation: AnimationPolicy.app(.easeInOut(duration: 0.2)))
    } else {
      title.frame.origin.y = titleY
    }
    nudge.frame = CGRect(x: textX - 2, y: titleY + th, width: min(ns.width, max(0, end - textX + 4)), height: ns.height)
    if !shows, nudge.layer?.opacity == 0 { nudge.isHidden = true }
    nudgeShimmer.frame = nudge.bounds
    // After the frame: the band's slant follows the words' size (`ShimmerBand`).
    if shows, !nudgeShown { startShimmer() }
    nudgeShown = shows
  }

  /// The rename nudge's color: `.primary.opacity(0.8)` times the accent (SwiftUI's `colorMultiply`), so white × accent
  /// in dark mode and black in light mode, at 80 % of the label color's own alpha.
  static func nudgeColor(accent: NSColor) -> NSColor {
    NSColor.labelColor.opacity(0.8).multiplied(by: accent)
  }

  /// The title's shimmer after Dew Agent names the page, made the first time.
  private var titleShimmer: CAGradientLayer?
  private var titleShimmering = false

  /// `shimmering(active:, .easeInOut(duration: 1).delay(0.1).repeatCount(1, autoreverses: false))` on the title: while
  /// active its text is masked by a band at full strength over 30 %, which sweeps once from the top left to the bottom
  /// right and rests there (the mask goes with the mark, 1.5 s after the rename).
  private func layoutTitleShimmer(on: Bool) {
    guard on || titleShimmer != nil else { return }
    title.wantsLayer = true
    guard let titleLayer = title.layer else { return }
    let mask = titleShimmer ?? {
      let mask = CAGradientLayer()
      mask.actions = ["startPoint": NSNull(), "endPoint": NSNull(), "bounds": NSNull(), "position": NSNull(), "colors": NSNull()]
      mask.colors = ShimmerBand.colors
      titleShimmer = mask
      return mask
    }()
    mask.frame = title.bounds
    guard on != titleShimmering else { return }
    titleShimmering = on
    guard on else {
      mask.removeAllAnimations()
      if titleLayer.mask === mask { titleLayer.mask = nil }
      return
    }
    // Rests where the band ends once it has swept (`moved`).
    let sweeps = ShimmerBand.sweep(mask)
    titleLayer.mask = mask
    guard AnimationPolicy.app.enabled else { return }
    for sweep in sweeps {
      // A single sweep: at the app's length, its delay too; the nudge's repeating one below keeps its period
      // (`loop: true`).
      sweep.duration = Motion.duration(1)
      // On the title's clock (a mask has no superlayer of its own; Slow motion slows the window's, `DeveloperSpeed`).
      sweep.beginTime = titleLayer.convertTime(CACurrentMediaTime(), from: nil) + Motion.duration(0.1)
      sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      sweep.fillMode = .backwards
      mask.add(sweep, forKey: sweep.keyPath)
    }
  }

  /// A band at full strength over the words at 30 %, sweeping left to right (`ShimmerBand`) on a 1.25 s linear curve
  /// after 0.25 s, four times and autoreversing, then resting past the end.
  private func startShimmer() {
    nudgeShimmer.colors = ShimmerBand.colors
    nudgeShimmer.removeAllAnimations()
    let sweeps = ShimmerBand.sweep(nudgeShimmer)
    nudge?.layer?.mask = nudgeShimmer
    guard AnimationPolicy.app.enabled else { return }
    for sweep in sweeps {
      sweep.duration = 1.25  // motion: as designed — a repeating sweep (loop: true)
      // On the nudge's clock (its mask has no superlayer of its own).
      let now = nudge?.layer?.convertTime(CACurrentMediaTime(), from: nil) ?? CACurrentMediaTime()
      sweep.beginTime = now + 0.25  // motion: as designed — a repeating sweep
      sweep.repeatCount = 2
      sweep.autoreverses = true
      sweep.fillMode = .backwards
      nudgeShimmer.add(sweep, forKey: sweep.keyPath)
    }
  }

  private func commitRenameFromButton() {
    guard isRenaming else { return }
    app.actions.renameTab(tab, as: renameText.trimmingCharacters(in: .whitespaces))
    app.sidebar.renamingTabID = nil
  }

  private func layoutRenameIcon(slot: CGRect, appearance: NSAppearance) {
    let renaming = shown.renaming
    if renameIcon.superlayer == nil {
      renameIcon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
      layer?.addSublayer(renameIcon)
    }
    renameIcon.isHidden = !renaming
    favicon.isHidden = renaming || shown.dragged
    guard renaming else { return }
    let scale = window?.backingScaleFactor ?? 2
    let image: SymbolImages.Rendered? = renameWithDew
      ? SymbolImages.image(DewMark.symbol, pointSize: 13, color: shown.accent, appearance: appearance, scale: scale)
      : SymbolImages.image("highlighter", pointSize: 13, weight: .bold, color: NSColor.labelColor.opacity(0.7), appearance: appearance, scale: scale)
    guard let image else { return }
    renameIcon.contents = image.image
    renameIcon.contentsScale = image.scale
    renameIcon.frame = CGRect(x: slot.midX - image.size.width / 2, y: slot.midY - image.size.height / 2, width: image.size.width, height: image.size.height)
  }

  /// TabRow's rename: the field in the title's place (13 pt, the accent's caret), from the page's own custom title
  /// (empty: its title is the placeholder); Return or a click away renames, Esc cancels. Made or taken away when the
  /// row's observation sees the rename start or end (`syncRename`); layout only places it.
  private func updateRename(frame: CGRect) {
    title.isHidden = renameField != nil || shown.dragged
    // Placed by its alignment rect: otherwise its words sat 2 pt right.
    if let renameField { renameField.frame = renameField.frame(forAlignmentRect: frame) }
  }

  /// The rename started or ended (`shown.renaming`): the field comes, with what to start from, or goes.
  private func syncRename() {
    guard shown.renaming else {
      renameField?.removeFromSuperview()
      renameField = nil
      return
    }
    guard renameField == nil else { return }
    // The keys at once, not a turn later: a key typed in that turn ran a Dew shortcut (`RenameFocus.focusNow`).
    let focusesNow = RenameFocus.focusesNow(self)
    let field = SidebarNSTextField(fieldSize: 13, autoFocus: !focusesNow, accent: app.palette.accent)
    field.endsOnClickAway = true
    field.drawsBackground = false
    field.backgroundColor = .clear
    field.isBezeled = false
    field.isBordered = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.lineBreakMode = .byTruncatingTail
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    field.placeholderString = tab.renamePlaceholder
    renameText = tab.overriddenTitle ?? ""
    field.stringValue = renameText
    field.delegate = self
    addSubview(field)
    renameField = field
    RenameSession.opened &+= 1
    if focusesNow { RenameFocus.focusNow(field) }
    // A page without a custom title gets Dew Agent's suggestion in the field.
    renameWithDew = false
    if tab.overriddenTitle == nil {
      AppExtras.sidebar?.suggestTitle(for: tab, app: app) { [weak self, weak field] suggestion in
        guard let self, let field, self.isRenaming, self.renameField === field, self.renameText.isEmpty else { return }
        self.renameText = suggestion
        self.dewAgentSuggestion = suggestion
        self.renameWithDew = true
        field.stringValue = suggestion
        field.currentEditor()?.selectAll(nil)
        self.needsLayout = true
      }
    }
  }

  /// The title's words, face and color, set only when one of them changed (`setIfChanged`): setting a field's words,
  /// the same ones too, lays the window out again.
  /// Whether the title was last laid out as the shown page's (its dim's ease runs when that changes).
  private var titleHighlighted: Bool?

  /// The "(N pages)" after the title fades with it.
  private func countLabel(_ transition: CATransition) {
    guard let count, !count.isHidden else { return }
    count.wantsLayer = true
    count.layer?.add(transition, forKey: "dew.title.dim")
  }

  private func setTitle(_ text: String, italic: Bool, loaded: Bool) {
    // The title's look, worked out (`UISidebarRowUpdateTests`).
    SidebarRowRenderCounters.note(.title, tab.id)
    let now = TitleLook(text: text, italic: italic, loaded: loaded, isThread: shown.isThread, agentName: shown.threadAgentName)
    guard now != titleLook else { return }
    if now.italic != titleLook?.italic { DewType.track(title, 13, italic: italic) }
    let color: NSColor = loaded ? .labelColor : .secondaryLabelColor
    if now.isThread {
      // A thread's chat in Agents: its name alone, no "<Agent> · " (its icon
      // says which agent); the agent's name in its tooltip and VoiceOver label.
      let font = title.font ?? DewType.font(13)
      let words = now.agentName.map { AgentHub.rowTitle(text, agentName: $0) } ?? text
      title.attributedStringValue = NSAttributedString(string: words, attributes: [.font: font, .foregroundColor: color])
    } else {
      if now.text != titleLook?.text || titleLook?.isThread == true { title.stringValue = text }
      if now.loaded != titleLook?.loaded || titleLook?.isThread == true { title.textColor = color }
    }
    titleLook = now
  }

  private struct TitleLook: Equatable {
    var text: String
    var italic: Bool
    var loaded: Bool
    var isThread = false
    var agentName: String?
    /// The Text size it was set at: a thread's attributed name is made again at a new one.
    var scale = DewType.scale
  }

  private var titleLook: TitleLook?

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  // MARK: Accessibility

  /// To VoiceOver, a button (`tabRow.<id>`) named by its title (with "(N pages)" and the rename nudge while they show),
  /// whose press is the click. Its texts and favicon aren't elements of their own (they're the button's label); the
  /// drawn actions (✓, ⋯, the pin, the speaker, the slot's caret and way back) and the rename field are its children.
  /// Dragged (an outline in its place, the title hidden): no button.
  override func isAccessibilityElement() -> Bool { !title.isHidden }
  override func accessibilityRole() -> NSAccessibility.Role? { .button }
  override func accessibilityLabel() -> String? {
    // A hub chat named with its agent ("Claude Code, Fix login").
    let name = shown.hubChat.map { AgentHub.rowLabel(tab.drawnRowTitle, agentName: $0.agentName) } ?? title.stringValue
    return [name, count.map { $0.isHidden ? "" : $0.stringValue } ?? "", nudge.map { $0.isHidden ? "" : $0.stringValue } ?? "",
            shown.ownProfile.map { "in \($0.name)" } ?? ""]
      .filter { !$0.isEmpty }.joined(separator: ", ")
  }
  override func accessibilityChildren() -> [Any]? {
    let label: [NSView] = ([title, count, nudge, favicon] as [NSView?]).compactMap { $0 }
    return (super.accessibilityChildren() ?? []).filter { child in !label.contains { AccessibilityFixes.stands(child, for: $0) } }
  }
  override func accessibilityPerformPress() -> Bool {
    app.clickTabRow(tab, favoriteOpen: favoriteOpen)
    return true
  }
  /// A hub chat with pages: Show pages or Hide pages, as a VoiceOver action. A page with sub-pages: Show sub-pages or
  /// Hide sub-pages, its caret's press, which shows only while hovered.
  override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
    if shown.hubChat == nil, shown.visibleChildren > 0 {
      return [NSAccessibilityCustomAction(name: shown.collapsed ? "Show sub-pages" : "Hide sub-pages") { [weak self] in
        guard let self else { return false }
        self.app.actions.toggleCollapse(self.tab)
        return true
      }]
    }
    guard let row = shown.hubChat, row.pages > 0 else { return super.accessibilityCustomActions() }
    return [NSAccessibilityCustomAction(name: row.folded ? "Show pages" : "Hide pages") { [weak self] in
      guard let self, let thread = self.app.library.agentThread(row.threadID) else { return false }
      self.app.actions.toggleHubChatPages(thread)
      return true
    }]
  }

  // MARK: Keyboard (the pill with keyboard navigation on)

  /// A keyboard stop while keyboard navigation is on (`FullKeyboardAccess`): Tab reaches it, with a focus ring on the
  /// pill, and Space clicks it (`TabRow.pillButton`). Not while dragged, in a parked sidebar, or for a mouse down: a
  /// click goes to the row's own handling and leaves the keyboard focus where it was, as an AppKit button's click does.
  override var acceptsFirstResponder: Bool {
    guard FullKeyboardAccess.shared.isOn, !shown.dragged, !Sidebar.isParked(self) else { return false }
    switch NSApp.currentEvent?.type {
    case .leftMouseDown?, .rightMouseDown?, .otherMouseDown?: return false
    default: return true
    }
  }
  override var canBecomeKeyView: Bool { acceptsFirstResponder && AccessibilityFixes.isDrawn(self) }
  override var focusRingMaskBounds: NSRect { lastPill ?? bounds }
  override func drawFocusRingMask() {
    let pill = lastPill ?? bounds
    NSBezierPath(roundedRect: pill, xRadius: Metrics.tabRowCornerRadius, yRadius: Metrics.tabRowCornerRadius).fill()
  }
  override func keyDown(with event: NSEvent) {
    // Only while keyboard navigation is on and once per press, not per repeat.
    guard FullKeyboardAccess.shared.isOn, !event.isARepeat,
          event.modifierFlags.intersection([.command, .option, .control]).isEmpty, event.isSpaceKey,
          renameField == nil else { return super.keyDown(with: event) }
    app.clickTabRow(tab, favoriteOpen: favoriteOpen)
  }

  /// VoiceOver's "show menu": its context menu.
  override func accessibilityPerformShowMenu() -> Bool { AccessibilityFixes.showContextMenu(of: self) }
  /// Its frame to VoiceOver is the row from the pill's leading edge, as last laid out: the button starts at the row's
  /// indent (a sub-page's one indent in, axdump: [90,211 217x40] in a 247 pt row).
  override func accessibilityFrame() -> NSRect {
    guard let pill = lastPill, pill.minX > 0, let window else { return super.accessibilityFrame() }
    return window.convertToScreen(convert(CGRect(x: pill.minX, y: 0, width: bounds.width - pill.minX, height: bounds.height), to: nil))
  }

  // MARK: Click

  // Pointer action: page-drag, page-drag-pair, page-drag-to-workspace, page-drag-pin, page-drag-split, page-drag-favorites, page-drag-new-workspace, page-drag-out
  override func mouseDragged(with event: NSEvent) {
    // 10 pt from where it went down: the page is picked up (`tabDragSource`); the drag controller takes it from there.
    guard let start = mouseDownPoint, !app.sidebar.isDragging, renameField == nil else { return }
    let point = convert(event.locationInWindow, from: nil)
    if hypot(point.x - start.x, point.y - start.y) >= 10 {
      mouseDownPoint = nil
      press(false)
      Self.pairClickForgotten()
      app.dragController.beginTabDrag(tab)
    }
  }

  /// The click that makes the window key also presses the row, as a system button does since macOS 15
  /// (`allowsWindowActivationEvents`). That press drags too: the page row drags from it with another of Dew's windows
  /// key and with Dew behind another app (`ui-sidebar-activation`), as its folder row does (`FolderRows`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: page-drag, page-drag-pair, page-drag-to-workspace, page-drag-pin, page-drag-split, page-drag-favorites, page-drag-new-workspace, page-drag-out
  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if mainHovered, !hoverSettled, !shown.renaming, !shown.dragged, !shown.selectMode, !shown.attachTarget {
      let visibleChildren = shown.hubChat.map { $0.pages > 0 } ?? (shown.visibleChildren > 0)
      let target: FastClickSlot?
      if lastIconSlot.contains(point) {
        target = visibleChildren ? .caret : (shown.backToPinned ? .backInSlot : nil)
      } else if visibleChildren, shown.backToPinned, lastBackAfterSlot.contains(point) {
        target = .backAfter
      } else {
        target = nil
      }
      if let target {
        hoverIntent.activateNow()
        layoutSubtreeIfNeeded()
        fastClickSlot = target
        mouseDownPoint = nil
        return
      }
    }
    fastClickSlot = nil
    mouseDownPoint = point
    press(true)
  }

  /// The page's context menu (`TabRowMenuContent`).
  // Pointer action: page-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    // A pair's row: past the pill's middle it's the side page's, as a click there is (`mouseUp`).
    let point = convert(event.locationInWindow, from: nil)
    if pairHalves, lastPill.map({ point.x >= $0.midX }) == true, let side = pairHalf?.side {
      return Menus.menu(TabRowMenu.items(for: side, app: app, own: PageRowButtons.menuOwn(app: app)))
    }
    return Menus.menu(TabRowMenu.items(for: tab, app: app, own: menuOwn))
  }

  // Pointer action: page-double-click, page-command-click, page-shift-click
  override func mouseUp(with event: NSEvent) {
    if let target = fastClickSlot {
      fastClickSlot = nil
      let point = convert(event.locationInWindow, from: nil)
      switch target {
      case .caret:
        guard lastIconSlot.contains(point) else { return }
        if let row = shown.hubChat {
          if let thread = app.library.agentThread(row.threadID) { app.actions.toggleHubChatPages(thread) }
        } else {
          app.actions.toggleCollapse(tab)
        }
      case .backInSlot:
        guard lastIconSlot.contains(point) else { return }
        if let url = app.actions.resetToPinnedURL(tab) { app.runtime.navigate(tab, to: url) }
      case .backAfter:
        guard lastBackAfterSlot.contains(point) else { return }
        if let url = app.actions.resetToPinnedURL(tab) { app.runtime.navigate(tab, to: url) }
      }
      return
    }
    press(false)
    defer { mouseDownPoint = nil }
    let point = convert(event.locationInWindow, from: nil)
    guard mouseDownPoint != nil, bounds.contains(point) else { return }
    // A pair's row: the row's own click past the pill's middle (its edge beside the right half) is the right half's,
    // and never renames the main page.
    let half: PairShown.Half = pairHalves && lastPill.map({ point.x >= $0.midX }) == true ? .side : .main
    let bothHere = pairClickEnded(on: half, page: tab.id, clicks: event.clickCount) && half == .main
    // Every click of a double-click is a click, each on its release.
    app.clickTabRow(tab, favoriteOpen: favoriteOpen)
    // A double click renames, not in select mode, as its second click is let go, after that click's own click, not on
    // its second press: there the title hid and the field came in under the pointer before the release, and a second
    // press that moves 10 pt couldn't pick the page up. A third click lands on the field, or on a row already renaming.
    // Pointer action: page-double-click
    if event.clickCount >= 2, bothHere, tab.workspace?.isSelectMode != true { app.sidebar.renamingTabID = tab.id }
  }

}

extension TabRow: NSTextFieldDelegate {
  func controlTextDidBeginEditing(_ notification: Notification) {
    (notification.object as? SidebarNSTextField)?.configureEditor()
  }

  func controlTextDidChange(_ notification: Notification) {
    let new = (notification.object as? NSTextField)?.stringValue ?? renameText
    // Deleting from Dew Agent's suggestion makes it the person's text.
    if renameWithDew && new.count < renameText.count {
      renameWithDew = false
      needsLayout = true
    }
    renameText = new
    needsLayout = true  // Save or Cancel
  }

  /// A click away keeps what was typed, as Return does; Dew Agent's suggestion left untouched isn't saved (only Return takes
  /// it; typed onto, it's the person's). Nor is a name left as it was (`endRename`).
  func controlTextDidEndEditing(_ notification: Notification) {
    guard isRenaming else { return }
    if !renameWithDew || renameText != dewAgentSuggestion {
      app.actions.endRename(tab, typed: renameText.trimmingCharacters(in: .whitespaces))
    }
    app.sidebar.renamingTabID = nil
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
    switch commandSelector {
    case #selector(NSResponder.insertNewline(_:)):
      textView.selectedRange = NSRange(location: 0, length: (textView.string as NSString).length)
      app.actions.renameTab(tab, as: renameText.trimmingCharacters(in: .whitespaces))
      let app = self.app
      DispatchQueue.main.async { app.sidebar.renamingTabID = nil }
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      renameText = tab.overriddenTitle ?? ""
      app.sidebar.renamingTabID = nil
      return true
    default:
      return false
    }
  }
}

/// `TabRow`'s pointer as it moves on the row (its open hand over the icon slot).
/// Its `.mouseMoved` tracking area is attached only while the row is hovered so unhovered rows don't add 30-50
/// redundant `.mouseMoved` tracking areas to the window.
@MainActor
private final class SlotHand: NSResponder {
  private weak var row: TabRow?
  private var trackingArea: NSTrackingArea?

  init(on row: TabRow) {
    self.row = row
    super.init()
  }

  func setActive(_ active: Bool) {
    guard let row else { return }
    if active {
      guard trackingArea == nil else { return }
      // Pointer action: none — the pointer's look
      let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self)
      row.addTrackingArea(area)
      trackingArea = area
    } else if let area = trackingArea {
      row.removeTrackingArea(area)
      trackingArea = nil
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  // Pointer action: none — the pointer's look
  override func mouseMoved(with event: NSEvent) { row?.movedPointer(at: event.locationInWindow) }
}

/// Rename fields opened, app-wide: a deferred save of an edit that ended runs only if no field opened since
/// (`PairSideHalf.releaseRename`).
@MainActor
enum RenameSession {
  static var opened = 0
}
