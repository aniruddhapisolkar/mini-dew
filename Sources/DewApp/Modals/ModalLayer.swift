import AppKit
import DewCore

/// The command system's backdrop showing now (`CommandSystem.modalBackdrop`): the modal layer, which draws its own
/// backdrop.
typealias ModalBackdropNSView = ModalLayer

/// The command system's modal layer, in AppKit: the backdrop, fading in on slowSmooth and out on fastSnap, then the
/// current modal centered at its width (`ModalLayout`), its top `topOffset` plus the top bar below the window's top,
/// with the floating glass panel's shadow around it. Clicks and hover pass through while no command modal shows. Built
/// afresh for each presentation (`modalID`), but the command bar: the main window's layer keeps its card between
/// openings, hidden while closed, opened again with each opening's new model.
///
/// Every command modal has its card, or a backend-stub card where this build lacks its system; the "not built" card
/// only for a case no route knows (logged). Our glass draws on every macOS, so macOS 15 has the same backdrop and
/// shadow.
@MainActor
final class ModalLayer: NSView {
  private let app: AppState
  private let system: CommandSystem
  private let backdrop = Backdrop()
  private let panelShadow = CardShadow(style: .glassPanel)
  /// The panel's shadow frame for E2E (`glassPanelShadow`'s `.e2eFrame("glassPanel.shadow")`): the glass it goes round.
  private let panelShadowFrame = ThemePickerPanel.Probe()
  private var content: NSView?
  /// The last command bar this layer showed (Lazy Search, ⌘K's command list, ⌘T's and Space's bars: all `.lazySearch`):
  /// its card stays in the layer, hidden (`LazySearch.close`), and the next opening shows it again with that opening's
  /// model (`reopen`). The main window's layer only: a mini-window's makes its bar afresh each time (a kept card there would
  /// stay in every mini-window). `DEW_COMMAND_CARD_FRESH=1` (`CommandModalLayer.rebuildsCommandBar`): made afresh.
  private var keptBar: LazySearch?
  /// The tour's first step, while it has Lazy Search open: its line over the bar, in the bar's own 💡 pill
  /// (CommandModalLayer's `ModalHintPill(title: hints.lazySearchLine)` overlay), and what it says.
  private var tourLine: ModalSearchList.HintPill?
  private var tourLineText: String?
  /// The line as its observation last read it (`layout()` reads this, not the hints).
  private var wantedTourLine: String?
  private var tourLineObservation: StateObservation?
  /// Lazy Search's answer over the bar (LazySearchView's `LazySearchAnswerAboveBar` overlay): for the bar shown now, its
  /// model and opening; not while the tour's line has that place.
  private var answerAboveBar: LazySearchAnswerAboveBar?
  /// The contextual tip beside a Lazy Search row, or over the bar (`LazySearchSideTips`, shared with a New Page's own
  /// search), and where the bar was last placed (nil: no bar shown).
  private lazy var sideTips = LazySearchSideTips(app: app, holder: self) { [weak self] in self?.placeSideTip() }
  private var sideTipBarFrame: CGRect?
  private var keepsCommandBar: Bool { miniWindowTabID == nil && !CommandModalLayer.rebuildsCommandBar }
  /// The content last placed (the import panel's stage changes ease; a new one is placed at once).
  private weak var placedContent: NSView?
  /// What the content was built for: the presentation, and for the account's modal whether it's signed in (it's the
  /// sign-in modal signed out, following the account while it shows).
  private var contentKey: ContentKey?
  private struct ContentKey: Equatable {
    var id: UUID
    var signedIn: Bool?
  }
  /// The modal shown, as `sync()` last read it (`layout()` reads this, not the modal center).
  private var shownModal: Modal?
  private var shown = false
  private var fade = 0
  /// E2E (`motion-length`): the backdrop's opacity on screen now (the render server's, mid-fade).
  var e2eBackdropOpacity: Float { backdrop.isHidden ? 0 : backdrop.layer.map { $0.presentation()?.opacity ?? $0.opacity } ?? 0 }
  /// `e2eBackdropOpacity` under the shared tests' name (`ModalBackdropNSView.e2eHostOpacity`,
  /// `CommandSystem.modalBackdrop`).
  var e2eHostOpacity: Float { e2eBackdropOpacity }
  /// The modal the backdrop is behind, and the one it went early for (`hideNow`), until a sync for another (or none).
  private var presentation: UUID?
  private var fadedPresentation: UUID?
  private(set) var topBarHeight: CGFloat = 0
  private var observation: StateObservation?
  /// Ctrl-Tab's recent pages (`RecentPagesSwitcherView`), in the main window's layer.
  private var recentPages: RecentPagesSwitcherView?
  /// A mini-window's own layer (`CommandModalLayer(miniWindowTabID:)`): the command modals presented while it was key
  /// (Save password?, credentials, …), over its page; nil, the main window's.
  private let miniWindowTabID: UUID?

  /// Opaque for max glass: in a window lying opaque over its desktop picture, the main window's layer reports itself
  /// opaque, so a close's redraw stops at it instead of reaching the window frame; `nomodalopaque`
  /// turns it off, the `modalopaque` measuring switch on everywhere. Asked of this layer's own window (`liesOpaque`),
  /// never of another window's. Its layer stays non-opaque, so nothing turns black. Never a mini-window's layer (its
  /// window is see-through).
  override var isOpaque: Bool {
    guard miniWindowTabID == nil else { return super.isOpaque }
    return MaxGlass.tests.contains("modalopaque")
      || (MaxGlassWallpaperView.liesOpaque(window) && !MaxGlass.tests.contains("nomodalopaque"))
      || super.isOpaque
  }

  init(app: AppState, system: CommandSystem, miniWindowTabID: UUID? = nil) {
    self.app = app
    self.system = system
    self.miniWindowTabID = miniWindowTabID
    super.init(frame: .zero)
    LayerTabLinks.install()
    wantsLayer = true
    isHidden = true
    backdrop.alphaValue = 0
    backdrop.isHidden = true
    backdrop.tap = { [weak system] in system?.env.modals.clickOut(keyboardShortcut: false) }
    backdrop.app = app
    addSubview(backdrop)
    panelShadow.isHidden = true
    panelShadowFrame.isHidden = true
    addSubview(panelShadow)
    addSubview(panelShadowFrame)
    ViewAnchors.tag(panelShadowFrame, "glassPanel.shadow")
    // Ctrl-Tab's recent pages, over the backdrop and under a modal (the main window's only).
    if miniWindowTabID == nil {
      let switcher = RecentPagesSwitcherView(app: app, env: system.env)
      // (Under the modal's shadow, which goes with the modal.)
      addSubview(switcher, positioned: .below, relativeTo: panelShadow)
      recentPages = switcher
    }
    if miniWindowTabID == nil {
      // Where a key that opens the bar lays the bar out at once (`CommandSystem.modalHostingView`): this window's
      // layer (`AppState.commandLayerView`), or with `DEW_COMMAND_LAYER_IN_ROOT=1` the root's
      // (`modalHostingViewInRoot`). Both are this view.
      app.commandLayerView = self
      system.modalHostingViewInRoot = self
      // DEW_COUNTS=1: each command modal and who presented it, into dew-input.log.
      InputLog.watchModals(system.env)
    }
    // Value-compared: `modal` changes only with a new `modalID` (`ModalCenter.present`).
    observation = StateObservation(value: { [weak self] () -> Reads in
      var r = Reads()
      guard let self else { return r }
      let modals = self.system.env.modals
      r.add(modals.modal != nil)
      r.add(modals.modalID)
      r.add(modals.showingInMiniWindowTabID)
      r.add(modals.blurBackground)
      r.add(self.system.env.settings.settings.allowBlurBehindModals)
      r.add(self.profileSignedIn(modals.modal))
      r.add(self.isActiveWindowsLayer)
      r.add(self.miniWindowTabID == nil && self.system.env.recentPages.isVisible)
      return r
    }, changed: { [weak self] _ in self?.sync() })
    wantedTourLine = app.hints?.lazySearchLine
    tourLineObservation = StateObservation(value: { [weak app] in app?.hints?.lazySearchLine }, changed: { [weak self] _ in
      guard let self else { return }
      self.wantedTourLine = self.app.hints?.lazySearchLine
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// A main window's layer shows the command modals only while its window is the active one. The root takes this layer
  /// out when its window stops being active, but on its own observation's turn: a bar presented in the same turn as
  /// another window became active (the window opened, the bar at once: ui/your buttons' second-window ⏎) was built here
  /// too, in the window left behind, and its field took the command bar's place (`CommandBarFieldRegistry.field`) from
  /// the active window's, which then never took the keyboard. A mini-window's layer is its own.
  private var isActiveWindowsLayer: Bool { miniWindowTabID != nil || app.isActiveWindow }

  /// Shows the modal already up as it goes into its window: this layer is made when its window becomes the active one,
  /// and a modal presented before that (in the same turn: the observation's first reading already had it) was never
  /// shown here, nor its bar's field given the keyboard.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { sync() }
  }

  /// `CommandModalHostingView.hitTest`: only while a command modal or the recent pages show.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let recent = miniWindowTabID == nil && system.env.recentPages.isVisible
    return recent || isActiveWindowsLayer && CommandModalLayer.showsContent(system.env.modals, miniWindowTabID: miniWindowTabID)
      ? super.hitTest(point) : nil
  }

  /// The key that opened the command bar lays it out at once (`KeyboardMonitor.layOutCommandBar`), so its field takes
  /// the keys typed while it opens: the presentation is read now, not when the turn's updates run. ⌘T's bar, shown in
  /// this (the main window's) layer (`opensNewPage`), brings the whole window up to date first
  /// (`RootView.catchUpForCommandBar`): its New Page, a new one or a kept one it reuses, the top bar and the sidebar's
  /// row go to the screen in one commit with the bar. Every other bar (⌘K, Space, ⌘L, a mini-window's) lays out only
  /// itself: a page switch still waiting (j's 100 ms debounce) shows when its refresh runs, under the bar.
  override func layoutSubtreeIfNeeded() {
    let modals = system.env.modals
    if miniWindowTabID == nil, modals.modalID != contentKey?.id, Self.opensNewPage(modals),
       let root = superview as? RootView, root.catchUpForCommandBar(), contentKey?.id == modals.modalID {
      // The catch-up's flush ran this layer's update (`sync`) and the root's pass laid it out: only what's left.
      super.layoutSubtreeIfNeeded()
      return
    }
    sync()
    super.layoutSubtreeIfNeeded()
  }

  /// The modal is ⌘T's bar, shown in the main window. It's known by the modal itself, not by state kept for it:
  /// `newPageCommand` (⌘T and "New page in side", which make or reuse the New Page first) and `openCommandBar(.newPage)`
  /// are the only ones that present Lazy Search with `createLastTab`, and its request has no `tabID`, so it never shows
  /// in a mini-window (`Modal.canShowInMiniWindow`); the check is that it isn't (`showingInMiniWindowTabID`). Read for
  /// one opening only (its `modalID`, before this layer has synced it): a later bar is another modal with its own
  /// request, so nothing carries over to it.
  static func opensNewPage(_ modals: ModalCenter) -> Bool {
    guard case .lazySearch(let request)? = modals.modal else { return false }
    return request.createLastTab && modals.showingInMiniWindowTabID == nil
  }

  /// For the command bar's commit lines and first-commit check (`CommandBarCommits`): the bar is this layer's
  /// content, in the window and shown, and laid out (this layer and the bar have no layout pending).
  var commandBarCommitState: (bar: Bool, barLaidOut: Bool) {
    guard let bar = content as? LazySearch, bar.window != nil, !bar.isHiddenOrHasHiddenAncestor else { return (false, false) }
    return (true, !needsLayout && !bar.needsLayout)
  }

  /// Where the layer is: the window's size, and the top bar's bottom (modals sit below it).
  func place(size: CGSize, topBarHeight: CGFloat) {
    self.topBarHeight = topBarHeight
    frame = CGRect(origin: .zero, size: size)
    needsLayout = true
  }

  /// The tour's line over Lazy Search's bar by its own height and a gap (40 pt, 6 pt: `ModalHintPill.lineHeight`), over
  /// the bar, not in its layout, taking no clicks; it comes up and fades in with the bar, over 0.2 s, as the bar's own
  /// pill, so the ask moving from the card to here reads as one move (it used to come 0.25 s after, over 0.3 s).
  private func placeTourLine(over bar: CGRect?) {
    let line = bar == nil ? nil : wantedTourLine
    if line != tourLineText {
      tourLine?.removeFromSuperview()
      tourLine = nil
      tourLineText = line
      if let line {
        let pill = ModalSearchList.HintPill(app: app, hint: .init(title: line, showAfter: 0, fadeInDuration: 0.2))
        pill.takesClicks = false
        ViewAnchors.tag(pill, "lazySearch.tourLine")
        addSubview(pill)
        tourLine = pill
      }
    }
    guard let bar, let tourLine else { return }
    tourLine.frame = CGRect(x: bar.minX, y: bar.minY - 40 - 6, width: bar.width, height: 40)
  }

  /// Lazy Search's answer over its bar, hung from the card's top edge: the bar's width, 8 pt over it, as tall as it is,
  /// its bottom fixed (its credit opens upward). Only for the bar shown now (`isShown`), while it has an answer, and
  /// not while the tour's line is over the bar (`lazySearchAboveBarTaken`). Made afresh for each opening; `top` is the
  /// room over the bar (`lazySearchRoomAboveBar`).
  private func placeAnswerAboveBar(over bar: CGRect?, top: CGFloat) {
    let search = content as? LazySearch
    guard let bar, let search, search.isShown, wantedTourLine == nil else {
      answerAboveBar?.stop()
      answerAboveBar?.removeFromSuperview()
      answerAboveBar = nil
      return
    }
    let view: LazySearchAnswerAboveBar
    if let shownView = answerAboveBar, shownView.model === search.model, shownView.sessionID == contentKey?.id {
      view = shownView
    } else {
      answerAboveBar?.stop()
      answerAboveBar?.removeFromSuperview()
      view = LazySearchAnswerAboveBar(app: app, system: system, model: search.model, sessionID: contentKey?.id)
      view.changed = { [weak self] in self?.needsLayout = true }
      addSubview(view, positioned: .above, relativeTo: search)
      answerAboveBar = view
    }
    view.roomAboveBar = top
    let height = view.prepare(width: bar.width)
    view.isHidden = height <= 0
    guard height > 0 else { return }
    view.frame = CGRect(x: bar.minX, y: bar.minY - 8 - height, width: bar.width, height: height)
    view.needsLayout = true
  }

  /// `y` on the window's pixel grid (a view's origin rounded to its display's pixels).
  private func pixelAligned(_ y: CGFloat) -> CGFloat {
    let scale = window?.backingScaleFactor ?? 2
    return (y * scale).rounded() / scale
  }

  /// The account's modal: whether it's signed in (nil for another modal).
  private func profileSignedIn(_ modal: Modal?) -> Bool? {
    guard case .profileView = modal else { return nil }
    guard let account = system.env.backend?.account else { return false }
    return account.isSignedIn && account.profile != nil
  }

  /// The backdrop gone now, with no fade, ahead of the sync that clears the modal
  /// (`CommandSystem.hideModalLayerUntilCommitted`): the layer is hidden with the Workspaces sheet, and a fade out
  /// still running when the layer shows again a frame or so later would bring the dim back for a moment, a flicker on
  /// close.
  func hideNow() {
    guard shown else { return }
    fadedPresentation = presentation
    shown = false
    fade += 1
    backdrop.layer?.removeAllAnimations()
    backdrop.layer?.opacity = 0
    backdrop.alphaValue = 0
    backdrop.isHidden = true
    updateLayerVisibility()
  }

  private func updateLayerVisibility() {
    let recentVisible = miniWindowTabID == nil && system.env.recentPages.isVisible
    isHidden = !(shown || !backdrop.isHidden || content != nil || recentVisible)
  }

  private func sync() {
    let modals = system.env.modals
    let shows = isActiveWindowsLayer && modals.modal != nil && CommandModalLayer.showsContent(modals, miniWindowTabID: miniWindowTabID)
    shownModal = shows ? modals.modal : nil
    // The main window's backdrop signs in with the command system while it shows: the one the Workspaces sheet's close
    // takes down at once (`hideNow`).
    if shows, miniWindowTabID == nil { system.modalBackdrop = self }
    // Gone ahead of its modal's clearing (`hideNow`): a sync before the clear still says shown for that modal, and must
    // not bring it back. Any other sync ends the hold: the clear's, or a modal presented since.
    var heldGone = false
    if let faded = fadedPresentation {
      if shows && modals.modalID == faded { heldGone = true } else { fadedPresentation = nil }
    }
    if shows, !heldGone { presentation = modals.modalID }
    // The backdrop, faded by the render server.
    if !heldGone, shows != shown {
      shown = shows
      fade += 1
      let generation = fade
      if shows {
        backdrop.restart(blur: system.env.settings.settings.allowBlurBehindModals && modals.blurBackground)
        backdrop.isHidden = false
      }
      // Not gated: it runs with Allow Animations off too. At the app's length (`Motion`): slowSmooth in, fastSnap out;
      // the hide below waits for its end.
      let animation: Animation? = shows ? Motion.slowSmooth : Motion.fastSnap
      LayerMotion.set(backdrop.layer!, "opacity", to: shows ? 1 : 0, animation: animation, gated: false)
      backdrop.alphaValue = shows ? 1 : 0
      DispatchQueue.main.asyncAfter(deadline: .now() + (animation?.duration ?? 0)) { [weak self] in
        guard let self, self.fade == generation, !self.shown else { return }
        self.backdrop.isHidden = true
        self.updateLayerVisibility()
      }
    }
    // The modal, made afresh for each presentation (the kept command bar opened again).
    let key = shows ? ContentKey(id: modals.modalID, signedIn: profileSignedIn(modals.modal)) : nil
    if key != contentKey {
      if let kept = keptBar, content === kept {
        // The kept command bar closes, or gives way to another modal: hidden, not taken out. Another command bar in its
        // place (⌘T, then ⌘K) is the same card opened again at once: its field keeps the keyboard meanwhile.
        var nextIsBar = false
        if shows, keepsCommandBar, let next = modals.modal, case .lazySearch = next { nextIsBar = true }
        if !nextIsBar {
          // Closing (or another modal): its field editor lets go of the keys, as a removed bar's does.
          Self.releaseKeyboard(leaving: content, in: window)
          kept.close()
        }
      } else {
        (content as? LazySearch)?.dismantle()
        Self.releaseKeyboard(leaving: content, in: window)
        content?.removeFromSuperview()
      }
      content = nil
      contentKey = key
      if shows, let modal = modals.modal {
        let view: NSView
        if case .lazySearch(let request) = modal {
          let model = system.lazySearchModel(modalID: modals.modalID, request: request)
          if keepsCommandBar, let kept = keptBar {
            kept.reopen(model: model, sessionID: modals.modalID)
            view = kept
          } else {
            let bar = LazySearch(system: system, app: app, model: model, sessionID: modals.modalID)
            if keepsCommandBar { keptBar = bar }
            view = bar
          }
        } else if let dialog = CommandDialogs.view(for: modal, env: system.env, app: app) {
          // `ModalDialogView`s: no `contentModal.title` frame.
          (dialog as? PromptCard)?.untagTitle()
          view = dialog
        } else if let list = ListModals.view(for: modal, env: system.env, app: app) {
          view = list
        } else if let picker = ShelfPicker.view(for: modal, env: system.env, app: app) {
          view = picker
        } else if let built = PasswordCommandModals.view(for: modal, system: system, app: app) {
          view = built
        } else if let built = WorkspaceAndReportModals.view(for: modal, env: system.env, app: app) {
          view = built
        } else if let shelves = ShelvesModals.view(for: modal, env: system.env, app: app) {
          view = shelves
        } else if case .syncBrowserView(let importTypes) = modal, let importer = system.importer {
          view = SyncBrowserModalView(app: app, importer: importer, flow: importer.flow(modalID: modals.modalID, importTypes: importTypes))
        } else if let stub = CommandDialogs.missingSystemStub(for: modal, env: system.env, app: app) {
          (stub as? PromptCard)?.untagTitle()
          view = stub
        } else if CommandDialogs.showsNothing(modal) {
          // An extension's prompt without the extension runtime, or its request already answered: nothing.
          view = EmptyModal()
        } else {
          // Only a case no route above knows: the stub that says it isn't built.
          view = ModalStub.card(app: app, title: modal.screenName) { [weak system] in system?.env.modals.dismiss() }
          Stub.notBuilt("command modal \(modal.screenName)")
        }
        if view.superview !== self { addSubview(view) }
        content = view
        // The main window's command bar opening: what its first commit holds (and, with DEW_COUNTS=1, each commit's).
        if miniWindowTabID == nil, view is LazySearch { CommandBarCommits.opened(session: modals.modalID, layer: self) }
      }
    }
    watchSideTip()
    updateLayerVisibility()
    needsLayout = true
  }

  // MARK: The side tip

  /// The bar shown now, beside whose rows the tip goes (`LazySearchSideTips.follow`).
  private func watchSideTip() { sideTips.follow(content as? LazySearch) }

  /// The tip beside its row or over the bar, in the window (`LazySearchSideTips.place`): only while the bar shows; over
  /// the bar it waits for the on-Mac answer to go (the answer's view lays this layer out again as it comes and goes).
  private func placeSideTip() {
    guard shown, let barFrame = sideTipBarFrame, let bar = content as? LazySearch else { return sideTips.place(nil) }
    let answerOver = answerAboveBar?.hasAnswer == true && answerAboveBar?.model === bar.model
    sideTips.place(.init(bar: barFrame, glassEdge: barFrame.maxX, room: bounds, over: .floating, overTaken: answerOver))
  }

  /// A modal leaving with the keyboard gives it up first, as its field goes. AppKit leaves a removed field's editor as
  /// the window's first responder: the next bar's field then never took the keys (they waited for it in
  /// `KeyboardMonitor`, ⌘⌫ reached nothing), and the page never got them back (`refocusDisplayedPage` skips while an
  /// NSTextView has them). An editor already left behind that way (its field out of the window) goes too.
  static func releaseKeyboard(leaving view: NSView?, in window: NSWindow?) {
    guard let window, let responder = window.firstResponder as? NSView else { return }
    let editor = responder as? NSTextView
    let holder = (editor?.isFieldEditor == true ? editor?.delegate as? NSView : nil) ?? responder
    let leaving = view.map { holder === $0 || holder.isDescendant(of: $0) } ?? false
    if leaving || holder.window !== window { window.makeFirstResponder(nil) }
  }

  override func layout() {
    let t0 = CACurrentMediaTime()
    defer {
      CommandModalHostingView.layouts += 1
      CommandModalHostingView.layoutMs += (CACurrentMediaTime() - t0) * 1000
    }
    super.layout()
    backdrop.frame = bounds
    recentPages?.frame = bounds
    guard let content, let modal = shownModal, !(content is EmptyModal) else {
      placeTourLine(over: nil)
      placeAnswerAboveBar(over: nil, top: 0)
      sideTipBarFrame = nil
      sideTips.place(nil)
      panelShadow.isHidden = true
      panelShadowFrame.isHidden = true
      return
    }
    let dimensions = ModalLayout.dimensions(for: modal)
    // The import sheet is offered what's left under its top: its height is the same on every step (568 pt), less in a
    // short window, 24 pt clear of its bottom.
    (content as? SyncBrowserModalView)?.offeredHeight = bounds.height - ModalLayout.topOffset(for: modal, windowHeight: bounds.height)
      - (ModalLayout.addsTopBarHeight(modal) ? topBarHeight : 0)
    // A dialog card is its own width (`ModalDialogView`'s frame), centered.
    // A wide dialog is 590 pt (`ModalDialogStyle.wide`), centered on its modal's box, which may be narrower.
    let wide = content is WideDialog || content is AutoSyncModal || content is MoveLinkRulesModal || content is any WideModal
    // A skinny card may widen to hold its buttons' row or its title (`ModalButtonRow`): the card's own width, no
    // wider than the layer less 20 pt each side (a mini-window's page: `ModalCardWidth.room`).
    PromptCard.fitAll(in: content, room: bounds.width - 40)
    let width = (content as? PromptCard)?.cardWidth ?? (wide ? WideDialog.width : content is FavoritePickerView ? FavoritePickerView.width
      // Settings (920 pt with its page list) never runs past a narrow window: 20 pt clear each side; its page side gives way.
      : content is PreferencesView ? min(content.fittingSize.width, max(0, bounds.width - 40))
      : content is SizedModal || content is SyncBrowserModalView ? content.fittingSize.width
      : dimensions.width.map { min($0, bounds.width) } ?? 480)
    var height: CGFloat
    if let search = content as? LazySearch {
      if search.frame.width != width { search.frame.size.width = width; search.layoutSubtreeIfNeeded() }
      height = dimensions.height ?? search.fittingHeight
    } else if content is PromptCard || wide {
      (content as? PromptCard)?.maxHeight = dimensions.height
      // A wide dialog is offered what's left under its top: its content gives way (Move links' list, at most 280 pt,
      // shrinks) so the card ends at the window's bottom with its buttons showing; uncapped, the card ran past it and
      // hid Move / Not now.
      let offered = dimensions.height ?? bounds.height - ModalLayout.topOffset(for: modal, windowHeight: bounds.height)
        - (ModalLayout.addsTopBarHeight(modal) ? topBarHeight : 0)
      (content as? WideDialog)?.maxHeight = offered
      (content as? MoveLinkRulesModal)?.maxHeight = offered
      (content as? any WideModal)?.maxHeight = offered
      height = content.fittingSize.height
    } else if content is ModalSearchList || content is RenameTabModal || content is FavoritePickerView || content is PreferencesView
                || content is SizedModal {
      // A list modal's rows stop short of the window's bottom: it's offered the window's height less its top.
      (content as? ModalSearchList)?.offeredHeight = bounds.height - ModalLayout.topOffset(for: modal, windowHeight: bounds.height)
        - (ModalLayout.addsTopBarHeight(modal) ? topBarHeight : 0)
      // The sign-in card gets the window's height less its top (the padding over it), and fits its texts to that.
      if let signIn = content as? SignInModal {
        signIn.maxHeight = bounds.height - ModalLayout.topOffset(for: modal, windowHeight: bounds.height)
          - (ModalLayout.addsTopBarHeight(modal) ? topBarHeight : 0) - signIn.extraTop(windowHeight: bounds.height)
      }
      height = content.fittingSize.height
    } else {
      height = dimensions.height ?? content.fittingSize.height
    }
    if content is Spinner {
      // The whole window, frosted; no answer left over the bar it took the place of.
      content.frame = bounds
      panelShadow.isHidden = true
      panelShadowFrame.isHidden = true
      placeAnswerAboveBar(over: nil, top: 0)
      return
    }
    var top = ModalLayout.topOffset(for: modal, windowHeight: bounds.height) + (ModalLayout.addsTopBarHeight(modal) ? topBarHeight : 0)
      + ((content as? SizedModal)?.extraTop(windowHeight: bounds.height) ?? 0)
    if content is PreferencesView {
      // Design exception S8: Settings is 620 pt tall and a short window can't hold it (measured: at 680 pt its bottom
      // 88 pt were past the window's, its last rows out of reach), so there it moves up, then gets shorter
      // (`SettingsModalRoom`) (2026-12-04).
      let room = SettingsModalRoom(windowHeight: bounds.height, topBar: ModalLayout.addsTopBarHeight(modal) ? topBarHeight : 0, height: height)
      top = room.top
      height = room.height
    }
    // In a box of a set height (auto-sync's 548; the screen share prompt's and ask-for-name's 350), a dialog card sits in
    // its middle (`.frame(width:height:)` centers it): the skinny card too, which sat ~30 pt high.
    let boxed = wide || content is PromptCard ? dimensions.height.map { (($0 - height) / 2).rounded() } ?? 0 : 0
    // The Workspaces sheet takes its size from the window (`WorkspaceOverviewLayout`).
    let frame = content is WorkspaceOverviewSheet
      ? WorkspaceOverviewSheet.frame(in: bounds, topBarHeight: topBarHeight, top: top)
      : WorkspaceAndReportModals.frame(for: content, in: bounds, topBarHeight: topBarHeight, top: top)
        // On the pixel grid: Lazy Search's top (26 % of the window) falls between pixels, and a card off the grid
        // leaves its clip views to align their content themselves, which AppKit skips now and then after the card's
        // height changes (⌘K's card after Space's): the list and the field half a point low.
        ?? CGRect(x: ((bounds.width - width) / 2).rounded(), y: pixelAligned(top + boxed), width: width, height: height)
    // Lazy Search's card follows History's edits on their motion (`LazySearch.heightMotion`), only in place.
    let searchMotion: Animation? = (content as? LazySearch).flatMap { search in
      placedContent === content && content.frame.width == frame.width && content.frame.minY == frame.minY ? search.heightMotion : nil
    }
    let placeMotion = searchMotion
    placedContent = content
    LayerMotion.set(content, frame: frame, animation: placeMotion)
    placeTourLine(over: content is LazySearch && shown ? frame : nil)
    placeAnswerAboveBar(over: content is LazySearch && shown ? frame : nil, top: top)
    // The side tip beside the bar's row, or over the bar (`.lazySearchSideTip(…)`, only while the bar shows).
    watchSideTip()
    sideTipBarFrame = content is LazySearch ? frame : nil
    placeSideTip()
    // Lazy Search's card draws its shadow round its own frame (`lazySearchDrawsOwnShadow`; not with
    // `DEW_LAZY_SEARCH_LAYOUT_EVERY_KEY=1`): placed here, on the card's motion, and none of the layer's.
    let search = content as? LazySearch
    search?.drawsOwnShadow = !LazySearchView.layoutEveryKey
    // The room Lazy Search's centered card leaves at the window's sides, where its shadow fades out instead of ending at the
    // window's edge (`CommandModalLayer.sideRoom`, `panelShadowRoom`): only Lazy Search fills its frame's width, and only
    // a set width counts. Nothing moves or resizes for it.
    let sideRoom: ShadowFade = modal.isLazySearch ? dimensions.width.map { barWidth in
      let gap = max(0, (bounds.width - min(barWidth, bounds.width)) / 2)
      return ShadowFade(leading: gap, trailing: gap)
    } ?? .none : .none
    if let search, search.drawsOwnShadow {
      panelShadow.isHidden = true
      panelShadowFrame.isHidden = true
      search.placeOwnShadow(animation: placeMotion, fade: sideRoom)
      return
    }
    // `glassPanelShadow`: around the panel's glass, 1 pt in (its rim inset), outside it only.
    if content.frame.width <= 0 || content.frame.height <= 0 || (content as? SizedModal)?.drawsOwnShadow == true {
      // Nothing drawn (an empty prompt): no shadow round nothing.
      panelShadow.isHidden = true
      panelShadowFrame.isHidden = true
    } else {
      panelShadow.isHidden = false
      panelShadow.frame = bounds
      // The import panel's corners are r18 (its glass's rim 1 pt in).
      let radius: CGFloat = content is SyncBrowserModalView ? SyncBrowserModalView.cornerRadius - 1
        : content is PreferencesListModal ? PreferencesListModal.cornerRadius - 1
        : content is WorkspaceOverviewSheet ? WorkspaceOverviewSheet.cornerRadius - 1
        // A prompt card is r18, its glass 1 pt in, bare or wrapped (`SizedModal.isR18Panel`: import passwords, save
        // card, save address, add card, sign-in).
        : content is PromptCard || (content as? SizedModal)?.isR18Panel == true || wide ? 17 : 13
      // A search list's hint pill isn't in it: the largest glass is (`glassPanelShadow`).
      let panel = (content as? ModalSearchList).map { $0.cardFrame.offsetBy(dx: content.frame.minX, dy: content.frame.minY) } ?? content.frame
      panelShadow.show([CardShadow.Card(rect: panel.insetBy(dx: 1, dy: 1), cornerRadius: radius, coverRadius: radius)], fade: sideRoom,
                       animation: placeMotion)
      panelShadowFrame.isHidden = false
      panelShadowFrame.frame = panel.insetBy(dx: 1, dy: 1)
    }
  }

  /// The backdrop (`ModalBackdrop`): the luminosity tone and the darker surface, drawn as the one plain veil they come to
  /// (`CommandSurfaces.backdropTone`); a click on it clicks out. `-BackdropBlend2 direct` (measuring only): the
  /// three blend layers straight on this view's own layer, as `ShellModals.Backdrop`'s tone, with group opacity off
  /// so the fade doesn't draw them as a group over clear either.
  final class Backdrop: NSView {
    /// The first click into a window that isn't key (or with Dew behind) clicks out.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var tap: (() -> Void)?
    weak var app: AppState?
    private let surface = SurfaceLayer()
    /// The blend layers of `-BackdropBlend2 direct` on this view's own layer (empty for the veil).
    private var directTone: [CALayer] = []
    /// The blur behind the modal: the frame's glass over the whole window, the theme's frame color at its glass fill, no
    /// rim (it was the tone instead: the rename modal's backdrop came out 182, not 189).
    private var frost: PanelGlass?

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      // `-BackdropCI YES` (a measuring switch with `-BackdropBlend2 direct`): the blend layers drawn through Core
      // Image.
      if UserDefaults.standard.bool(forKey: "BackdropCI") { layerUsesCoreImageFilters = true }
      layer?.addSublayer(surface)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func restart(blur: Bool) {
      pressedAt = nil  // a press cut off by the last modal closing never closes this one
      if blur, let app {
        let view = frost ?? {
          let view = PanelGlass(app: app)
          view.cornerRadius = 0
          view.showsRim = false
          addSubview(view, positioned: .below, relativeTo: nil)
          frost = view
          return view
        }()
        view.isHidden = false
        surface.isHidden = true
        removeDirectTone()
        needsLayout = true
        // Each showing starts afresh: the frost back, the peek allowed 0.1 s in (`.task`).
        blurred = true
        peekTimer?.cancel()
        peeking = false
        peekEnabled = false
        view.layer?.removeAllAnimations()
        view.layer?.opacity = 1
        let enable = DispatchWorkItem { [weak self] in self?.peekEnabled = true }
        enableTimer?.cancel()
        enableTimer = enable
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: enable)
        return
      }
      blurred = false
      frost?.isHidden = true
      showTone()
    }

    /// The tone for the current appearance: the veil in the holder, or (`direct`) the blend layers on this view's layer.
    private func showTone() {
      let blend = CommandSurfaces.backdropBlend
      let layers = CommandSurfaces.backdropTone(appearance: effectiveAppearance, blend: blend)
      removeDirectTone()
      guard blend != .veil, let layer else {
        surface.isHidden = false
        surface.show(layers)
        return
      }
      surface.isHidden = true
      surface.show([])
      // Each layer's opacity on its own during the fade: a group would be drawn over clear, where the blends see nothing.
      layer.allowsGroupOpacity = false
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      for tone in layers {
        tone.frame = bounds
        layer.addSublayer(tone)
      }
      CATransaction.commit()
      directTone = layers
    }

    private func removeDirectTone() {
      guard !directTone.isEmpty else { return }
      for tone in directTone { tone.removeFromSuperlayer() }
      directTone = []
      layer?.allowsGroupOpacity = true
    }

    /// A light/dark flip while the modal is up makes the tone again for the new appearance (the frost follows on its
    /// own). Not in `layout()`.
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      guard !blurred, !isHidden else { return }
      showTone()
    }

    override func layout() {
      super.layout()
      surface.frame = bounds
      frost?.frame = bounds
      for tone in directTone { tone.frame = bounds }
    }

    /// A click out is a press and a release both on the backdrop: a mouse-up whose mouse-down went elsewhere, or was
    /// dropped (a first click into an inactive window), closes nothing.
    /// A release over the modal (or anything else over the backdrop), or after a drag, closes nothing either.
    private var pressedAt: NSPoint?
    // Pointer action: backdrop-click
    override func mouseDown(with event: NSEvent) { pressedAt = event.locationInWindow }
    // Pointer action: backdrop-click
    override func mouseDragged(with event: NSEvent) {
      guard let start = pressedAt else { return }
      if hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 10 { pressedAt = nil }
    }
    // Pointer action: backdrop-click
    override func mouseUp(with event: NSEvent) {
      guard pressedAt != nil else { return }
      pressedAt = nil
      // The window's content view takes a point in its superview's (the window's) coordinates.
      guard let hit = window?.contentView?.hitTest(event.locationInWindow), hit === self || hit.isDescendant(of: self) else { return }
      tap?()
    }

    // MARK: The peek (`ModalBackdrop`'s hover): the frost clears 0.1 s after the pointer rests on the backdrop itself (not
    // on the modal over it), slowSmooth; it's back on fastSnap when the pointer leaves.

    private var blurred = false
    private var peekEnabled = false
    private var peeking = false
    private var peekTimer: DispatchWorkItem?
    private var enableTimer: DispatchWorkItem?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: dialog-blur
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: dialog-blur
    override func mouseEntered(with event: NSEvent) { hover(event) }
    // Pointer action: dialog-blur
    override func mouseMoved(with event: NSEvent) { hover(event) }
    // Pointer action: dialog-blur
    override func mouseExited(with event: NSEvent) { setHovering(false) }

    /// On the backdrop only when it's what the pointer would click (the modal over it takes its own hover).
    private func hover(_ event: NSEvent) {
      guard let content = window?.contentView else { return }
      let hit = content.hitTest(content.convert(event.locationInWindow, from: nil))
      setHovering(hit.map { $0 === self || $0.isDescendant(of: self) } ?? false)
    }

    private var hovering = false

    private func setHovering(_ on: Bool) {
      guard on != hovering else { return }
      hovering = on
      peekTimer?.cancel()
      peekTimer = nil
      guard blurred, peekEnabled else { return }
      if on {
        let work = DispatchWorkItem { [weak self] in self?.setPeeking(true) }
        peekTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
      } else {
        setPeeking(false)
      }
    }

    private func setPeeking(_ on: Bool) {
      guard on != peeking, let layer = frost?.layer else { return }
      peeking = on
      LayerMotion.set(layer, "opacity", to: on ? 0 : 1, animation: AnimationPolicy.app(on ? .slowSmooth : .fastSnap))
    }
  }
}

/// What a command modal shows when it has nothing to show: no card, no shadow.
@MainActor
final class EmptyModal: NSView {
  override var fittingSize: NSSize { .zero }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A modal not built yet: the skinny dialog card with the hammer, its
/// name, "This screen isn't in this build." and a "Got it!" main button that closes it.
@MainActor
enum ModalStub {
  static func card(app: AppState, title: String, dismiss: @escaping () -> Void) -> NSView {
    let card = PromptCard(app: app, title: title, iconSpec: .symbol("hammer.fill"), text: "This screen isn't in this build.",
                              buttons: [PromptCard.Button(title: "Got it!", role: .mainAction, action: dismiss)], keyRowAlways: false, identifier: "modal.dialog")
    // A `ModalDialogView`: no content card title frame.
    card.untagTitle()
    return card
  }
}

/// The command modals that are `ModalDialogView`s (Modals/CommandModalLayer.swift's `CommandModalContent`): the skinny
/// dialog card (`PromptCard`) with the modal's copy and buttons.
@MainActor
enum CommandDialogs {
  /// `modals`: the window's (`ModalActionButtonView`'s `commandEnvironment`). A Cancel that closes the modal is a cancel as
  /// Esc is: back to the mini-window it was opened from (`ModalCenter.cancelling`).
  static func buttons(_ buttons: [ModalButton], modals: ModalCenter?) -> [PromptCard.Button] {
    buttons.map { button in
      let action: @MainActor () -> Void
      if button.style == .cancelAction, let modals {
        action = { @MainActor [weak modals] in
          guard let modals else { return button.action() }
          modals.cancelling { button.action() }
        }
      } else {
        action = button.action
      }
      return PromptCard.Button(title: button.title, role: button.style, keys: button.keyboardShortcuts, shortcutEnabled: button.shortcutEnabled, isEnabled: button.isEnabled,
                                   icon: button.icon, alsoTagged: "modal.button.\(button.title)", action: action)
    }
  }

  /// The extension modals that draw nothing when the routes above gave nothing: no extension runtime, or a request
  /// prompt whose request is gone.
  static func showsNothing(_ modal: Modal) -> Bool {
    switch modal {
    case .extensionRequestPrompt, .extensionPermissionsPrompt, .extensionPopup: return true
    // Organize's sheet with its session already gone: nothing.
    case .organizeQuick: return true
    default: return false
    }
  }

  static func backendStub(title: String, icon: IconSpec, text: String, env: CommandEnvironment, app: AppState) -> NSView {
    PromptCard(app: app, title: title, iconSpec: icon, text: text,
                   buttons: buttons([ModalButton(title: "Got it!", style: .mainAction) { [env] in env.modals.dismiss() }], modals: env.modals), keyRowAlways: false, identifier: "modal.dialog")
  }

  static let backendReason = "This needs the Dew backend and isn't in this build."
  static let extensionRuntimeReason = "This needs the extension runtime and isn't in this build."

  /// The backend-stub cards for the modals whose system this build hasn't got: the routes above return nil for them.
  static func missingSystemStub(for modal: Modal, env: CommandEnvironment, app: AppState) -> NSView? {
    switch modal {
    case .syncBrowserView:
      return backendStub(title: "Migrate browser", icon: .symbol("arrow.triangle.2.circlepath.circle.fill"), text: backendReason, env: env, app: app)
    case .importView(.passwords):
      return backendStub(title: "Import your passwords into Dew!", icon: .symbol("key.fill"), text: backendReason, env: env, app: app)
    case .viewCredentials:
      return backendStub(title: "Search credentials", icon: .symbol("key.fill"), text: backendReason, env: env, app: app)
    case .viewCardCredentials:
      return backendStub(title: "View cards", icon: .symbol("creditcard.fill"), text: backendReason, env: env, app: app)
    case .chooseDefaultAdBlocker:
      return backendStub(title: "Choose an ad blocker", icon: .symbol("shield.checkerboard"), text: extensionRuntimeReason, env: env, app: app)
    case .chooseDefaultPasswordManager:
      return backendStub(title: "Choose a password manager", icon: .symbol("key.fill"), text: extensionRuntimeReason, env: env, app: app)
    case .installExtensionPrompt(let name, let icon, _):
      return backendStub(title: "Install \(name)", icon: icon, text: extensionRuntimeReason, env: env, app: app)
    default:
      return nil
    }
  }

  /// `AskForNameModalView`: a new account's "How should we call you?" (Done, Later).
  static func askForName(env: CommandEnvironment, app: AppState) -> NSView {
    nameCard(app: app, name: "", text: "Your Dew account doesn’t have a name yet. It shows in Settings › Account.",
             save: "Done", cancel: "Later", modals: env.modals,
             update: { [weak env] name in
               guard let backend = env?.backend else { return }
               try await backend.account.updateName(name)
             },
             close: { [weak env] in env?.modals.dismiss() })
  }

  /// "How should we call you?" with the name's field (`name` in it, all selected) and, under it, why it couldn't be saved
  /// (callout, alert): a new account's (`askForName`) and Settings › Account's Change Name, over Settings. Return or
  /// `save` saves a name with words in it (`update`, `PATCH /v1/me {name}`), then closes; the same name closes without
  /// asking the server; an empty one does nothing. One save at a time, and `cancel` waits for it (a save that went out
  /// can't be called back): its buttons dim while it's on its way, and `saving` tells the card's host, so Esc and a click
  /// outside wait too.
  static func nameCard(app: AppState, name: String, text: String, save: String, cancel: String, modals: ModalCenter?,
                       update: @escaping @MainActor (String) async throws -> Void, close: @escaping @MainActor () -> Void,
                       saving onSaving: (@MainActor (Bool) -> Void)? = nil) -> NSView {
    let field = ModalField(app: app, placeholder: "Name")
    field.value = name
    ViewAnchors.tag(field, "account.nameField")
    let errorLabel = WrapLabel(wrappingLabelWithString: "")
    DewType.track(errorLabel, 12)
    errorLabel.textColor = .alert
    errorLabel.isHidden = true
    let stack = VerticalStack([field, errorLabel], spacing: 6)
    weak var card: NSView?
    var saving = false
    let setSaving = { (on: Bool) in
      saving = on
      (card as? PromptCard)?.setButtonsEnabled(!on)
      onSaving?(on)
    }
    let original = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let submit = {
      let typed = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !typed.isEmpty, !saving else { return }
      guard typed != original else { return close() }
      setSaving(true)
      Task { @MainActor in
        defer { setSaving(false) }
        do {
          try await update(typed)
          close()
        } catch {
          errorLabel.stringValue = DewAPIError.from(error).errorDescription ?? ""
          errorLabel.isHidden = false
          stack.needsLayout = true
          card?.needsLayout = true
          card?.superview?.needsLayout = true
        }
      }
    }
    field.onSubmit = submit
    let view = PromptCard(app: app, title: "How should we call you?", iconSpec: .symbol("hand.wave.fill"), text: text,
                          buttons: buttons([ModalButton(title: save, style: .mainAction) { submit() },
                                            ModalButton(title: cancel, style: .cancelAction) { if !saving { close() } }], modals: modals),
                          content: stack, keyRowAlways: false, identifier: "modal.dialog")
    card = view
    DispatchQueue.main.async { field.focus() }
    return view
  }

  static func view(for modal: Modal, env: CommandEnvironment, app: AppState) -> NSView? {
    switch modal {
    case .sensitiveOperation(let operation):
      if operation.large {
        // `style: .wide`.
        return WideDialog(app: app, title: operation.presentedTitle, iconSpec: operation.presentedIcon, text: operation.message,
                              buttons: buttons(operation.presentedButtons { [env] in env.modals.dismiss() }, modals: env.modals), identifier: "modal.dialog")
      }
      return PromptCard(app: app, title: operation.presentedTitle, iconSpec: operation.presentedIcon, text: operation.message,
                            buttons: buttons(operation.presentedButtons { [env] in env.modals.dismiss() }, modals: env.modals),
                            content: operation.option.map { SensitiveOptionView(app: app, option: $0) }, keyRowAlways: false,
                            identifier: "modal.dialog")
    case .modalAlert(let content, let large):
      let iconColor: NSColor? = content.destructive ? .mildDanger : nil
      if large {
        return WideDialog(app: app, title: content.title, iconSpec: content.icon, iconColor: iconColor, iconFlipped: content.horizontalFlipIcon,
                              text: content.text, buttons: buttons(content.buttons, modals: env.modals), identifier: "modal.dialog")
      }
      return PromptCard(app: app, title: content.title, iconSpec: content.icon, iconColor: iconColor, iconFlipped: content.horizontalFlipIcon,
                            text: content.text, buttons: buttons(content.buttons, modals: env.modals), keyRowAlways: false, identifier: "modal.dialog")
    // Backend stubs: the screen's title and icon, why it isn't here, Got it!.
    case .moveLinkRules(let workspaceID):
      return MoveLinkRulesModal(app: app, env: env, workspaceID: workspaceID)
    case .organizeQuick:
      // Organize's sheet: the private side's (`ModalsExtras.organizeQuick`).
      return AppExtras.modals?.organizeQuick(app: app, env: env)
    case .askForName:
      return askForName(env: env, app: app)
    case .workspaceOverview:
      return WorkspaceOverviewSheet(app: app, env: env)
    case .signIn:
      return SignInModal(app: app, env: env)
    case .profileView:
      return ProfileModal.view(env: env, app: app)
    case .autoSyncPreferences:
      return AutoSyncModal(app: app, env: env)
    case .preferencesList(let host):
      // `SitePreferencesModalView` ("Website settings"); without site settings, the stub.
      guard let sites = app.commandSystem?.sitePreferences else { return nil }
      return PreferencesListModal(sites: sites, env: env, app: app, host: host)
    case .quitting:
      // The glass keys with what to do beside them, then only what quitting stops; no empty button row.
      return PromptCard(app: app, title: "Quitting Dew?", iconSpec: .symbol("👋"), titleKeys: ["command", "Q"],
                            titleKeysLabel: AlertCatalog.quittingKeysLabel,
                            text: AlertCatalog.quittingStops(activeDownloads: env.context.activeDownloadCount,
                                                               dewAgentChats: env.context.dewAgentRunningChatCount,
                                                               agents: env.context.agentsAtRestart), buttons: [],
                            keyRowAlways: false, identifier: "modal.dialog")
    case .setSearchEngine(let engine):
      return PromptCard(app: app, title: "Change default search engine", iconSpec: engine.logoIcon,
                            text: "Set **\(engine.name)** as your default search engine?", buttons: buttons([
                              // The title already says default, so the button says only "Use <engine>".
                              ModalButton(title: "Use \(engine.name)", style: .mainAction) { [env] in
                                env.settings.settings.preferredSearchEngine = engine
                                env.modals.dismiss()
                              },
                              ModalButton(title: "Cancel", style: .cancelAction) { [env] in env.modals.dismiss() },
                            ], modals: env.modals), keyRowAlways: false, identifier: "modal.dialog")
    case .displayCapturePermissionPrompt(let host, let share, let deny):
      return PromptCard(app: app, title: "Share your screen?", iconSpec: .symbol("rectangle.inset.filled.on.rectangle"),
                            text: "\(host) is requesting to share your screen", buttons: buttons([
                              ModalButton(title: share.title, style: .mainAction, action: share.injecting { [env] in env.modals.dismiss() }.action),
                              ModalButton(title: deny.title, style: .cancelAction, action: deny.injecting { [env] in env.modals.dismiss() }.action),
                            ], modals: env.modals), keyRowAlways: false, identifier: "modal.dialog")
    case .deleteWorkspace(let selection):
      let copy = AlertCatalog.deleteWorkspace(selection, context: env.context)
      return PromptCard(app: app, title: "Are you sure?", iconSpec: .symbol("trash.fill"), iconColor: .mildDanger, text: copy.text,
                            buttons: buttons([
                              ModalButton(title: copy.mainTitle, style: .mildDanger) { [env] in deleteWorkspaces(selection, env: env) },
                              ModalButton(title: "Cancel", style: .cancelAction) { [env] in env.modals.present(.archivedWorkspaces) },
                            ], modals: env.modals), keyRowAlways: false, identifier: "modal.dialog")
    default:
      return nil
    }
  }

  /// `CommandModalContent.deleteWorkspaces`.
  static func deleteWorkspaces(_ selection: DeleteWorkspaceSelection, env: CommandEnvironment) {
    let ctx = env.context
    switch selection {
    case .single(let id):
      ctx.deleteWorkspace(id, undoable: false)
      if ctx.archivedWorkspaces.isEmpty { env.modals.dismiss() } else { env.modals.present(.archivedWorkspaces) }
    case .multiple:
      for workspace in ctx.archivedWorkspaces { ctx.deleteWorkspace(workspace.id, undoable: false) }
      env.modals.dismiss()
    }
  }
}

/// `CommandModalHostingView`'s layout counters (Modals/CommandModalLayer.swift; CommandTrackSuites'
/// `lazySearchLayoutTests`): the app's modal layer (`ModalLayer`) is the window's modal host, and counts its layout
/// passes and their main-thread time here.
@MainActor enum CommandModalHostingView {
  static var layouts = 0
  static var layoutMs = 0.0
}
