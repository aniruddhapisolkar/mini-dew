import AppKit
import DewCore

// The setup after sign-in in the card: the step's column on the left, the app on the right
// (the member card on the last step). The app stays put from step to step and changes with what each one sets; the
// column fades from one step to the next. `OnboardingSystem` (shared) holds where it is and drives what each page sets.

// MARK: - OnboardingSystem's views

extension OnboardingSystem {
  /// The setup in the card.
  func setupView(app: AppState, cornerRadius: CGFloat) -> SetupView {
    SetupView(app: app, system: self, cornerRadius: cornerRadius)
  }

  /// Magic's tint in the preview (`magicTint`): a violet (the new page's gradient leaves the brand accent as it is).
  var previewMagicTint: SetupPreviewColor { SetupPreviewColor(SetupLookThumbnail.defaultMagicTint) }

  /// The app on the right, as the page shows it (`previewSpec`): the example profile until an import landed or the user
  /// started fresh, then their own library; what the page sets marked on it.
  var appPreviewSpec: SetupPreviewSpec {
    let usesLibrary = startedFresh || importLanded || importSummary != nil
    let library = app.map { SetupPreviewSpec.library($0.library) } ?? .example
    var spec = usesLibrary ? library : .example
    switch model.page {
    case .importData:
      switch model.importStage {
      case .pick, .profiles:
        break
      case .what, .importing:
        let targets = Set(importRows.filter(isOn).compactMap(\.target))
        spec.highlights = spec.highlights(for: targets)
        spec.badges = true
      case .done:
        // The same rings and badges, turned green for rows that brought data.
        let landed = importRows.filter {
          BrowserImportSummary.rowResult(summary: importFlow?.summary, types: $0.types, count: $0.count,
                                         sourceName: selectedSourceName).outcome.isLit
        }
        spec.highlights = spec.highlights(for: Set(landed.compactMap(\.target)))
        spec.badges = !landed.isEmpty
        spec.checkBadges = true
      }
    case .apps:
      // The favorites there before setup, then the picks as they'll land.
      if let app { spec = SetupPreviewSpec.library(app.library, excludingFavorites: Set(addedFavorites.values)) }
      // A tile dragged over a place that takes it: the picks as they'd be after the drop, its place drawn faded.
      let shown = shownPicks
      let picks = shown.picks.compactMap { id in Self.appChoices.first { $0.id == id } }
      spec = spec.withFavorites(adding: picks.map { .asset($0.icon) })
      spec.dropSlot = shown.dropSlot
      spec.dashedEmpty = true
      // The page quieter, so the favorites read first.
      spec.pageVeil = 0.2
      // Zoomed in on the favorites, no ring round them: the frame stays, the sidebar's top fills it.
      spec.focus = SetupPreviewSpec.favoritesFocus
    case .browsing:
      // The made-up article with its spam ad, which the ad blocker pops.
      spec = spec.showingArticle(title: PreviewAdPage.pageTitle, icon: .asset("crumb"))
      spec.adBlocked = adBlockerOn
      spec.adBlockedAlready = adBlockerStartsOn
      // New Page's key in the shortcut mode picked.
      spec.newPageKeys = SetupShortcutExample.keys(settings.shortcutMappingMode)
    case .appIcon:
      // The Dock under the window, the icon picked in it.
      spec.overlay = .dock(icon: appIcon.rawValue)
    case .look, .basics, .ai, .plan, .passwords, .agents, .sync, .defaultBrowser, .joinSync, .welcome:
      break
    }
    if model.page != .importData, colorScheme == .magic { spec.frameTint = previewMagicTint.opacity(0.15) }
    if model.page != .importData, colorScheme == .custom {
      let theme = customTheme
      spec.customTheme = theme
      // The lit workspace in the theme's accent (none when its main color is near gray: the example's rose stays).
      if let light = theme.accent(dark: false), let dark = theme.accent(dark: true) {
        spec.accent = SetupPreviewColor(red: light.r, green: light.g, blue: light.b, opacity: light.a).opacity(0.45)
        spec.accentDark = SetupPreviewColor(red: dark.r, green: dark.g, blue: dark.b, opacity: dark.a).opacity(0.45)
      }
    }
    // macOS's prompt, until Dew is the default (then there's nothing to confirm). While the real one is up, not the
    // picture (two prompts at once, the picture's looking like the one to click): the preview waits for it instead.
    if model.page == .defaultBrowser, !dewIsDefault {
      spec.overlay = askingForDefault ? .macOSAsking : .defaultBrowserAlert(current: defaultBrowserName ?? "Safari")
    }
    // The sidebar as the app will show it: a new account's comes with the workspace row (Classic sidebar off; the
    // Pinned section follows the same switch), one already set the way it was keeps its column.
    spec.workspaceRow = app?.preferences.pinnedSectionEnabled ?? PinnedSection.isEnabled
    return spec
  }

  /// A search engine's icon (`icon(for:)`): bundled for the usual ones, else its site's.
  static func previewIcon(for engine: SearchEngine) -> SetupPreviewSpec.Icon {
    switch engine {
    case .google: return .asset("google")
    case .perplexity: return .asset("perplexity")
    case .chatGPT: return .asset("chatgpt")
    case .duckDuckGo: return .asset("duckduckgo")
    case .bing: return .asset("bing")
    default: return .site(page: URL(string: engine.searchURLTemplate), favicon: nil)
    }
  }
}

// MARK: - The setup view

/// The setup in the card (SetupPages.swift's `SetupView`, in AppKit): `SetupCard` with the step's column on the left
/// and, on the right, the app (`SetupAppPreview`, the spec `OnboardingSystem.appPreviewSpec` gives), on the Sync step
/// two Macs syncing (`SetupSyncPicture`), or, on the last step, the member card. A new column (the page, and on the import page its stage) comes in from 12 pt to the side it
/// goes (ease-out 0.25 s after 0.08 s) while the old one fades out (ease-in 0.12 s); the app changes with the step under
/// ease-in-out 0.3 s; the member card comes in from 96 % (ease-in-out 0.35 s) as the app fades. `pageDidAppear` runs on
/// every page, the first included.
@MainActor
final class SetupView: NSView {
  private let app: AppState
  let system: OnboardingSystem
  /// The window's corners (`WindowCorners`): the card is the window.
  var cornerRadius: CGFloat { didSet { card.cornerRadius = cornerRadius } }
  private let card: SetupCard
  private var column: NSView?
  private var columnKey = ""
  private var page: OnboardingPage
  private var showsWelcome = false
  /// What the right side shows: the app, two Macs syncing (the Sync step), the member card (the welcome), a page's own
  /// picture or the import going.
  private enum Right: Equatable { case app, sync, welcome, picture(SetupPicture), transfer(finished: Bool, issue: Bool) }
  private var transfer: TransferPicture?
  /// A page's own picture (`SetupAgentsStep.picture`).
  private var pagePicture: NSView?
  private var right = Right.app
  private var preview: SetupAppPreview?
  private var syncPicture: SetupSyncPicture?
  private var member: NSView?
  private var memberCard: MemberCardView?
  private var shownSpec: SetupPreviewSpec?
  private var pageTag: NSView?
  private var observation: StateObservation?

  private var model: OnboardingModel { system.model }

  init(app: AppState, system: OnboardingSystem, cornerRadius: CGFloat) {
    self.app = app
    self.system = system
    self.cornerRadius = cornerRadius
    card = SetupCard(app: app, cornerRadius: cornerRadius)
    page = system.model.page
    super.init(frame: CGRect(origin: .zero, size: SetupMetrics.cardSize))
    wantsLayer = true
    addSubview(card)
    ViewAnchors.tag(self, "setup.card")
    // The card at the setup's size before the first column and the app go in its slots (they take the slots' bounds):
    // unlaid, the slots were 0 × 0 and the column laid itself out in no room, its parts shifted up by half the content
    // (Start fresh ~90 pt from the top). A setup opened again in the card window is placed at this same size, so
    // nothing laid it out again until some later pass: a click read from that frame went to the header's place (account/
    // setup "opened again mid-setup": Pick your apps never came; earlier "Start fresh again in sight — nil").
    card.frame = bounds
    card.needsLayout = true
    card.layoutSubtreeIfNeeded()
    needsLayout = true
    showColumn(key: currentColumnKey, animated: false)
    showRight(rightFor(page), animated: false)
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.currentColumnKey
      _ = self.rightFor(self.model.page)
      _ = self.model.isBack
      if self.model.page == .sync { _ = self.system.syncOn }
      if self.model.page == .welcome {
        _ = self.system.memberName
        _ = self.system.memberSince
        _ = self.system.memberLook
        _ = self.system.memberCardTiltForSnapshots
      } else {
        _ = self.system.appPreviewSpec
      }
    }, changed: { [weak self] motion in self?.update(motion) })
    // `.onChange(of: model.page, initial: true)`.
    system.pageDidAppear()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func removeFromSuperview() {
    observation?.cancel()
    finishPickDrag(landedIn: nil, animated: false)
    super.removeFromSuperview()
  }

  /// The column shown: the page, and on the import page its stage.
  private var currentColumnKey: String {
    if model.page == .importData {
      switch model.importStage {
      case .pick: return "import.pick"
      case .profiles: return "import.profiles"
      case .what: return "import.what"
      case .importing, .done: return "import.transfer"
      }
    }
    if model.page == .look, system.editingCustomTheme { return "look.custom" }
    if model.page == .defaultBrowser, system.showingUsageStats { return "defaultBrowser.usageStats" }
    return model.page.rawValue
  }

  private func update(_ motion: Animation?) {
    let key = currentColumnKey
    let keyChanged = key != columnKey
    let welcome = model.page == .welcome
    let wanted = rightFor(model.page)
    if keyChanged {
      // A drag going on ends with its column (Return mid-drag moved the step on): its copy goes, and no drop lands on
      // another page.
      finishPickDrag(landedIn: nil, animated: false)
      showColumn(key: key, animated: true)
    }
    if wanted != right {
      showRight(wanted, animated: true)
    } else if wanted == .sync {
      syncPicture?.setOn(picturedOn, animated: true)
    } else if welcome {
      memberCard?.update(.init(name: system.memberName, memberSince: system.memberSince, look: system.memberLook))
      if memberCard?.fixedTilt != system.memberCardTiltForSnapshots { memberCard?.fixedTilt = system.memberCardTiltForSnapshots }
    } else {
      let spec = system.appPreviewSpec
      if spec != shownSpec {
        shownSpec = spec
        // `.animationWrapper(.easeInOut(duration: 0.3), value: columnKey)`: the app changes with the step on its curve.
        AnimationTransaction.with(keyChanged ? AnimationPolicy.app(.easeInOut(duration: 0.3)) : motion) {
          if let preview = self.preview { preview.spec = spec }
        }
      }
    }
    if model.page != page {
      page = model.page
      system.pageDidAppear()
    }
  }

  // MARK: The column

  private func showColumn(key: String, animated: Bool) {
    let old = column
    let new = makeColumn()
    columnKey = key
    column = new
    card.columnSlot.addSubview(new)
    new.frame = card.columnSlot.bounds
    new.layoutSubtreeIfNeeded()
    if let old {
      if let leaving = old as? SetupLeavable { leaving.isLeaving = true }
      // The transition's own animations (`.easeIn(duration: 0.12)` out; in, a fade and a ±12 pt slide on
      // `.easeOut(duration: 0.25)` after 0.08 s), not the policy's, so the column fades with animations off too. All at
      // the app's length (`Motion.scaled`), the in's 0.08 s delay too.
      SetupTransition.remove(old, animation: animated ? Motion.scaled(Animation.easeIn(duration: 0.12)) : nil, gated: false)
    }
    if animated {
      SetupTransition.insert(new, animation: Motion.scaled(Animation.easeOut(duration: 0.25).delay(0.08)), dx: model.isBack ? -12 : 12, gated: false)
    }
    // A probe naming the column shown (`setup.page.<key>`), over the card, never hit.
    pageTag?.removeFromSuperview()
    let tag = SetupDecor()
    addSubview(tag)
    tag.frame = bounds
    ViewAnchors.tag(tag, "setup.page.\(key)")
    pageTag = tag
  }

  private func makeColumn() -> NSView {
    switch model.page {
    case .importData:
      switch model.importStage {
      case .pick: return ImportPickColumn(app: app, system: system)
      case .profiles: return ImportProfilesColumn(app: app, system: system)
      case .what, .importing, .done: return ImportWhatColumn(app: app, system: system)
      }
    case .apps: return PickAppsColumn(app: app, system: system)
    case .look:
      // Personal picked: the theme picker in the column (`PersonalLookColumn`).
      if system.editingCustomTheme { return PersonalLookColumn(app: app, system: system) }
      return LookColumn(app: app, system: system)
    case .appIcon: return AppIconColumn(app: app, system: system)
    case .basics: return SearchColumn(app: app, system: system)
    case .sync: return SyncColumn(app: app, system: system)
    case .passwords: return PasswordsColumn(app: app, system: system)
    // A build without Dew Agent has no such pages (`OnboardingModel.path`).
    case .ai, .plan, .agents: return system.agents?.column(app: app, system: system) ?? NSView()
    case .browsing: return BrowsingColumn(app: app, system: system)
    case .defaultBrowser:
      // See what’s shared: What Dew shares in the column (`UsageStatsColumn`).
      if system.showingUsageStats { return UsageStatsColumn(app: app, system: system) }
      return DefaultBrowserColumn(app: app, system: system)
    case .joinSync: return SyncJoinColumn(app: app, system: system)
    case .welcome: return WelcomeColumn(app: app, system: system)
    }
  }

  // MARK: The right side

  /// The two Macs' dots: Sync's switch, and on for the wait for the key (sync is on, this Mac is joining).
  private var picturedOn: Bool { model.page == .joinSync || system.syncOn }

  private func rightFor(_ page: OnboardingPage) -> Right {
    switch page {
    case .importData where model.importStage == .importing || model.importStage == .done:
      return .transfer(finished: model.importStage == .done, issue: model.importStage == .done && system.importHasIssue)
    case .welcome: return .welcome
    // The wait for the key: two Macs syncing, as Sync's step shows them on.
    case .sync, .joinSync: return .sync
    case .passwords, .ai, .plan, .agents:
      if let picture = system.agents?.picture(on: page) { return .picture(picture) }
      return .app
    default: return .app
    }
  }

  private func showRight(_ kind: Right, animated: Bool) {
    right = kind
    showsWelcome = kind == .welcome
    // `.animationWrapper(.easeInOut(duration: 0.35), value: model.page == .welcome)`.
    let animation = animated ? AnimationPolicy.app(.easeInOut(duration: 0.35)) : nil
    let slot = card.rightSlot
    // What leaves: the member card shrinks to 96 % as it fades, the others only fade.
    if kind != .welcome, let member { SetupTransition.remove(member, animation: animation, scale: 0.96) }
    if kind != .welcome { member = nil; memberCard = nil }
    if kind != .app, let preview { SetupTransition.remove(preview, animation: animation) }
    if kind != .app { preview = nil; shownSpec = nil }
    if kind != .sync, let syncPicture { SetupTransition.remove(syncPicture, animation: animation) }
    if kind != .sync { syncPicture = nil }
    if let pagePicture {
      SetupTransition.remove(pagePicture, animation: animation)
      self.pagePicture = nil
    }
    if let transfer {
      SetupTransition.remove(transfer, animation: animation)
      self.transfer = nil
    }
    switch kind {
    case .transfer(let finished, let issue):
      let picture = TransferPicture(app: app, system: system, finished: finished, issue: issue)
      slot.addSubview(picture)
      picture.frame = slot.bounds
      picture.autoresizingMask = [.width, .height]
      ViewAnchors.tag(picture, "setup.transfer")
      SetupTransition.insert(picture, animation: animation)
      transfer = picture
    case .picture(let made):
      let picture = made.make(app)
      slot.addSubview(picture)
      picture.frame = slot.bounds
      picture.autoresizingMask = [.width, .height]
      ViewAnchors.tag(picture, "setup.picture")
      SetupTransition.insert(picture, animation: animation)
      pagePicture = picture
    case .welcome:
      // `MemberCard`: it fills the right side and tilts toward the pointer anywhere over it.
      let cardView = MemberCardView(content: .init(name: system.memberName, memberSince: system.memberSince, look: system.memberLook),
                                        idPrefix: "setup")
      cardView.followsPointer = system.memberCardFollowsPointer
      cardView.fixedTilt = system.memberCardTiltForSnapshots
      slot.addSubview(cardView)
      cardView.frame = slot.bounds
      cardView.autoresizingMask = [.width, .height]
      cardView.layoutSubtreeIfNeeded()
      SetupTransition.insert(cardView, animation: animation, scale: 0.96)
      member = cardView
      memberCard = cardView
    case .sync:
      // Two Macs on the app's glass frame, dots going both ways between them while the switch is on.
      let picture = SetupSyncPicture(app: app, on: picturedOn)
      slot.addSubview(picture)
      picture.frame = slot.bounds
      picture.autoresizingMask = [.width, .height]
      ViewAnchors.tag(picture, "setup.syncPicture")
      SetupTransition.insert(picture, animation: animation)
      syncPicture = picture
    case .app:
      let spec = system.appPreviewSpec
      let picture = SetupAppPreview(app: app, spec: spec)
      shownSpec = spec
      slot.addSubview(picture)
      picture.frame = slot.bounds
      ViewAnchors.tag(picture, "setup.preview")
      SetupTransition.insert(picture, animation: animation)
      preview = picture
    }
  }

  override func layout() {
    super.layout()
    card.frame = bounds
    pageTag?.frame = bounds
  }

  // MARK: Dragging an app onto the favorites (Pick your apps)

  /// An app tile being dragged: a copy of it (`SetupPickCopy`), the tile itself faded to 35 % meanwhile, as a dragged
  /// favorite's place is (`Favorites`). Under the pointer the copy is the tile; over the place it would land in, it leaves the
  /// pointer and grows to fill that place as the preview's pinned page, going from place to place as the landing
  /// moves, and back under the pointer off
  /// the places.
  private struct PickDragging {
    let tile: SetupAppTile
    let copy: SetupPickCopy
    /// The pointer's place in the copy as the tile, and the tile's size.
    let grab: CGPoint
    let tileSize: CGSize
    /// The place the copy fills (nil: it's the tile, under the pointer).
    var filled: Int?
  }

  private var pickDragging: PickDragging?

  /// `tile` picked up with the pointer at `windowPoint`.
  fileprivate func beginPickDrag(_ tile: SetupAppTile, at windowPoint: NSPoint) {
    finishPickDrag(landedIn: nil, animated: false)
    let frame = convert(tile.bounds, from: tile)
    let copy = SetupPickCopy(choice: tile.choice)
    addSubview(copy)
    copy.showTile(frame: frame, animation: nil)
    ViewAnchors.tag(copy, "setup.appDrag")
    let start = convert(windowPoint, from: nil)
    pickDragging = PickDragging(tile: tile, copy: copy, grab: CGPoint(x: start.x - frame.minX, y: start.y - frame.minY), tileSize: frame.size)
    tile.alphaValue = 0.35
    system.dragPick(.init(id: tile.choice.id, slot: nil))
  }

  /// The pointer moved to `windowPoint`: the preview shows where it would land, and the copy fills that place, or
  /// follows the pointer as the tile when there's none.
  fileprivate func movePickDrag(to windowPoint: NSPoint, from tile: SetupAppTile) {
    guard var drag = pickDragging, drag.tile === tile else { return }
    let point = convert(windowPoint, from: nil)
    system.dragPick(.init(id: drag.tile.choice.id, slot: favoritePlace(at: point)))
    let landing = system.shownPicks.dropSlot
    let atPointer = CGRect(origin: CGPoint(x: point.x - drag.grab.x, y: point.y - drag.grab.y), size: drag.tileSize)
    let animation = AnimationPolicy.app(OnboardingSystem.pickMotion)
    if Motion.reduceMotion {
      // Reduce Motion (design rule M7): no growing or gliding. The copy stays the tile under the pointer and fades out
      // over a place that takes it, where the preview draws the pinned page instead.
      LayerMotion.set(drag.copy, frame: atPointer, animation: nil)
      drag.copy.fade(to: landing == nil ? 1 : 0, animation: animation)
    } else if landing != drag.filled {
      if let landing, let place = placeFrame(landing), let scale = preview?.favoriteScale {
        drag.copy.fill(frame: place, scale: scale, animation: animation)
      } else {
        drag.copy.showTile(frame: atPointer, animation: animation)
      }
    } else if landing == nil {
      // The tile under the pointer follows it at once; a move back from a place still under way settles round it.
      LayerMotion.leavesMotionsRunning = true
      LayerMotion.set(drag.copy, frame: atPointer, animation: nil)
      LayerMotion.leavesMotionsRunning = false
    }
    drag.filled = Motion.reduceMotion ? nil : landing
    pickDragging = drag
  }

  /// Let go at `windowPoint`: picked in the place under it if that takes it (the copy, already filling it, fades as the
  /// preview's pinned page comes in under it), else nothing changes and the copy goes back to its tile.
  fileprivate func endPickDrag(at windowPoint: NSPoint, from tile: SetupAppTile) {
    guard let drag = pickDragging, drag.tile === tile else { return }
    let landed = system.dropPick(drag.tile.choice.id, onSlot: favoritePlace(at: convert(windowPoint, from: nil)))
    finishPickDrag(landedIn: landed, animated: true)
  }

  /// The favorite place under `point` (this view's points): anywhere over the grid, 4 pt round it included, the nearest
  /// place, so a gap between two (8 pt at the window's size, wider as the preview zooms) never reads as none; nil: off
  /// the grid, or no preview.
  private func favoritePlace(at point: CGPoint) -> Int? {
    guard let preview, !showsWelcome else { return nil }
    let frames = preview.favoritePlaceFrames.map { convert($0, from: preview) }
    guard let grid = frames.dropFirst().reduce(frames.first, { $0?.union($1) }),
          grid.insetBy(dx: -4, dy: -4).contains(point) else { return nil }
    func distance(_ r: CGRect) -> CGFloat {
      hypot(max(r.minX - point.x, 0, point.x - r.maxX), max(r.minY - point.y, 0, point.y - r.maxY))
    }
    return frames.indices.min { distance(frames[$0]) < distance(frames[$1]) }
  }

  /// Favorite place `slot`'s frame in this view's points.
  private func placeFrame(_ slot: Int) -> CGRect? {
    guard let preview, !showsWelcome else { return nil }
    let frames = preview.favoritePlaceFrames
    return frames.indices.contains(slot) ? convert(frames[slot], from: preview) : nil
  }

  private func finishPickDrag(landedIn slot: Int?, animated: Bool) {
    guard let drag = pickDragging else { return }
    pickDragging = nil
    system.dragPick(nil)
    let animation = animated ? AnimationPolicy.app(OnboardingSystem.pickMotion) : nil
    let copy = drag.copy, tile = drag.tile
    guard let animation else {
      copy.removeFromSuperview()
      tile.alphaValue = 1
      return
    }
    if slot != nil || Motion.reduceMotion {
      // Picked: the copy fills its place (it already does, unless the drop came before the move to it) and fades as the
      // pinned page comes in under it. Under Reduce Motion it just fades where it is.
      tile.alphaValue = 1
      if !Motion.reduceMotion, let slot, let place = placeFrame(slot), let scale = preview?.favoriteScale {
        copy.fill(frame: place, scale: scale, animation: animation)
      }
      copy.fade(to: 0, animation: animation)
    } else {
      // Back to its tile.
      copy.showTile(frame: convert(tile.bounds, from: tile), animation: animation)
    }
    // motion: the copy goes once its move has run (the curve's own length)
    DispatchQueue.main.asyncAfter(deadline: .now() + animation.duration) { [weak self, weak copy, weak tile] in
      MainActor.assumeIsolated {
        copy?.removeFromSuperview()
        // Not a tile picked up again meanwhile: it stays faded while it's dragged.
        guard let tile, self?.pickDragging?.tile !== tile else { return }
        tile.alphaValue = 1
      }
    }
  }
}

// MARK: - A step's column

extension SetupSecondaryButton {
  static func later(_ system: OnboardingSystem) -> SetupSecondaryButton {
    SetupSecondaryButton(title: "Set up the rest later", id: "setup.later") { [weak system] in system?.setUpLater() }
  }
}

/// A step's column with its header, following the setup's state (the header's step, count and chevron, and what the
/// step's own column reads): `readState` reads it, `refresh` shows it (under the change's animation).
@MainActor
class SetupPageColumn: SetupColumn {
  let app: AppState
  let system: OnboardingSystem
  private var observation: StateObservation?

  init(app: AppState, system: OnboardingSystem, title: String, subtitle: String, primary: SetupPrimaryButton,
       secondary: SetupSecondaryButton? = nil) {
    self.app = app
    self.system = system
    let model = system.model
    // Not while macOS asks about the default browser: its prompt would stay up over the pages after.
    let header = SetupStepHeader(step: model.step, count: model.stepCount, canGoBack: model.canGoBack && !system.askingForDefault,
                                     showsBack: model.showsBack) {
      [weak system] in system?.goBack()
    }
    super.init(header: header, title: title, subtitle: subtitle, primary: primary, secondary: secondary, content: NSView())
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Shows the state and starts following it (the last thing a column's init does).
  func start() {
    refresh(animation: nil)
    observation = StateObservation(read: { [weak self] in self?.readState() }, changed: { [weak self] motion in self?.refresh(animation: motion) })
  }

  func readState() {
    let model = system.model
    _ = model.step
    _ = model.stepCount
    _ = model.canGoBack
    _ = model.showsBack
    _ = system.askingForDefault
  }

  func refresh(animation: Animation?) {
    let model = system.model
    header.update(step: model.step, count: model.stepCount, canGoBack: model.canGoBack && !system.askingForDefault, showsBack: model.showsBack,
                  animation: animation)
  }

  override func removeFromSuperview() {
    observation?.cancel()
    super.removeFromSuperview()
  }
}

// MARK: - Import: pick a browser

/// Bring it all over (SetupPages.swift's `ImportPickColumn`): the browsers on this Mac as rows to pick (their icon at
/// 32 pt, what each has, a radio; dimmed to 60 % with nothing to bring); with more than four, three and a "More browsers"
/// row (the next three icons fanned, their names) that opens them all in a scrolling list (four rows high) on ease-in-out
/// 0.25 s. Continue with the one picked, or Start fresh.
@MainActor
private final class ImportPickColumn: SetupPageColumn {
  /// Rows shown before "More browsers".
  private static let shownBeforeMore = 3
  private var contentKey: String?

  init(app: AppState, system: OnboardingSystem) {
    let primary = SetupPrimaryButton(title: "Continue") { [weak system] in
      guard let system else { return }
      if system.selectedBrowser == nil { system.startFresh() } else { Task { await system.showWhatComesOver() } }
    }
    let secondary = SetupSecondaryButton(title: "Start fresh", id: "setup.startFresh") { [weak system] in system?.startFresh() }
    super.init(app: app, system: system, title: "Bring it all over", subtitle: "",
               primary: primary, secondary: secondary)
    start()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func readState() {
    super.readState()
    _ = system.selectedBrowser
    _ = key()
  }

  override func refresh(animation: Animation?) {
    super.refresh(animation: animation)
    let picked = system.selectedBrowser
    primary.update(title: picked.map { "Continue with \($0.displayName)" } ?? "Continue", progress: nil, animation: animation)
    let key = key()
    guard key != contentKey else {
      // Only the pick changed: the list keeps its rows (and its scroll offset), only the radios and rings change.
      updateSelection()
      return
    }
    let first = contentKey == nil
    contentKey = key
    rows = [:]
    setContent(makeContent(), animation: first ? nil : animation)
  }

  /// Each browser's row, to change its pick in place.
  private var rows: [ImportBrowser: (button: SetupHostButton, row: SetupChoiceRow, radio: SetupRadio)] = [:]

  private func updateSelection() {
    let picked = system.selectedBrowser
    for (browser, parts) in rows {
      let selected = browser == picked
      parts.row.selected = selected
      parts.radio.on = selected
      parts.button.setAccessibilitySelected(selected)
    }
  }

  private func icon(_ browser: ImportBrowser) -> NSImage? {
    system.importer?.iconImage(for: browser)
  }

  /// What the list shows: the browsers, whether all show, and the icons loaded.
  private func key() -> String {
    // Not the pick: that changes the rows in place (`updateSelection`).
    var parts = ["\(system.showsAllSources)"]
    for source in system.sources {
      let image = icon(source.browser).map { "\(ObjectIdentifier($0).hashValue)" } ?? "-"
      parts.append("\(source.browser.rawValue)|\(source.hasData)|\(SetupImport.detail(source))|\(image)")
    }
    return parts.joined(separator: ";")
  }

  private func makeContent() -> NSView {
    let sources = system.sources
    if sources.isEmpty {
      return TextRow("Nothing to bring from other browsers.",
                         font: DewType.font(12.5), color: .secondaryLabelColor)
    }
    if system.showsAllSources || sources.count <= Self.shownBeforeMore + 1 {
      return SetupSourceList(rows: sources.map { row($0) as ListRow })
    }
    let stack = VStack()
    for (k, source) in sources.prefix(Self.shownBeforeMore).enumerated() { stack.add(row(source), spacing: k == 0 ? 0 : 10) }
    stack.add(moreRow(Array(sources.dropFirst(Self.shownBeforeMore))), spacing: 10)
    return stack
  }

  private func row(_ source: ImportBrowserOption) -> SetupHostButton {
    let selected = system.selectedBrowser == source.browser
    let detail = SetupImport.detail(source)
    let radio = SetupRadio(on: selected)
    let content = SetupChoiceRow(selected: selected, title: source.browser.displayName, detail: detail,
                                     leading: SetupAppIcon(image: icon(source.browser), size: 32, fallback: source.browser.iconFallback),
                                     trailing: radio)
    content.alphaValue = source.hasData ? 1 : 0.6
    let browser = source.browser
    let button = SetupHostButton(press: .signIn, child: content) { [weak system] in system?.chooseSource(browser) }
    button.setAccessibilityLabel("\(source.browser.displayName), \(detail)")
    // VoiceOver says which browser is picked (the radio only shows it).
    button.setAccessibilitySelected(selected)
    ViewAnchors.tag(button, "setup.source.\(source.browser.rawValue)")
    rows[browser] = (button, content, radio)
    return button
  }

  /// "Zen, Brave, Firefox, Dia and 4 more": as many names as fit the row's line.
  static func moreCaption(_ names: [String]) -> String {
    for shown in stride(from: min(4, names.count), through: 1, by: -1) {
      let rest = names.count - shown
      let caption = names.prefix(shown).joined(separator: ", ") + (rest > 0 ? " and \(rest) more" : "")
      if caption.count <= 34 { return caption }
    }
    return "\(names.count) more"
  }

  private func moreRow(_ rest: [ImportBrowserOption]) -> SetupHostButton {
    let names = Self.moreCaption(rest.map(\.browser.displayName))
    // The first three, in the caption's order.
    let content = SetupChoiceRow(title: "More browsers", detail: names,
                                     leading: SetupIconCluster(images: rest.prefix(3).map { icon($0.browser) }),
                                     trailing: SetupSymbol("chevron.right", pointSize: 11, weight: .semibold, color: .secondaryLabelColor,
                                                               frameWidth: 18))
    let button = SetupHostButton(press: .signIn, child: content) { [weak system] in
      guard let system else { return }
      withAppAnimation(.easeInOut(duration: 0.25)) { system.showsAllSources = true }
    }
    button.setAccessibilityLabel("More browsers, \(names)")
    ViewAnchors.tag(button, "setup.moreSources")
    return button
  }
}

/// Every browser in a scrolling list, at most four rows high (`ScrollView` with `.frame(maxHeight: 4 × 56 + 3 × 10 + 2)`),
/// the rows 10 apart and 1 pt in, the scroller as the system shows it.
@MainActor
private final class SetupSourceList: NSScrollView, SetupFlexible {
  private let stack = VStack()

  init(rows: [ListRow]) {
    super.init(frame: .zero)
    drawsBackground = false
    hasVerticalScroller = true
    hasHorizontalScroller = false
    autohidesScrollers = true
    borderType = .noBorder
    stack.inset = NSEdgeInsets(top: 1, left: 1, bottom: 1, right: 1)
    for (k, row) in rows.enumerated() { stack.add(row, spacing: k == 0 ? 0 : 10) }
    documentView = stack
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func heightRange(width: CGFloat) -> ClosedRange<CGFloat> { 0...(4 * 56 + 3 * 10 + 2) }

  override func layout() {
    super.layout()
    let w = contentSize.width
    stack.frame = CGRect(x: 0, y: 0, width: w, height: stack.height(width: w))
  }
}

/// App icons by URL, read once (SetupPages.swift's `SetupIconCache`; Launch Services is slow enough to feel in a list).
@MainActor
enum SetupIconCache {
  private static var images: [URL: NSImage] = [:]

  static func image(at url: URL?) -> NSImage? {
    guard let url else { return nil }
    if let image = images[url] { return image }
    let image = NSWorkspace.shared.icon(forFile: url.path)
    images[url] = image
    return image
  }
}

// MARK: - Import: pick profiles

/// Pick your profiles: a browser with two or more profiles gets its own stage between picking the browser and What
/// comes over, in the same column (the main action where every step has it). Each profile a 44 pt row in the list's
/// well, ticked unless left out; up to five show, more scroll (row-snapped, with a thin bar always shown). Continue
/// moves on to what comes over; with every profile unticked, Continue without it. With keyboard navigation on, Tab
/// moves through Back, the rows and Continue (a keyboard scope).
@MainActor
private final class ImportProfilesColumn: SetupPageColumn, SetupKeyboardScope {
  fileprivate struct Row: Equatable {
    var id: String
    var name: String
  }

  private var shownRows: [Row]?
  private weak var list: SetupImportProfiles?
  /// Tab's order: the header's Back, the rows in their order, then Continue.
  private lazy var keyboard = SetupKeyboardLoop(self) { [weak self] in
    guard let self else { return [] }
    return [self.header, self.content, self.primary, self.secondary]
  }

  init(app: AppState, system: OnboardingSystem) {
    super.init(app: app, system: system, title: "Pick your profiles", subtitle: "", primary: SetupPrimaryButton(title: "Continue") {})
    start()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { keyboard.start() } else { keyboard.stop() }
  }

  override func readState() {
    super.readState()
    for profile in system.importProfiles { _ = system.isProfileOn(profile) }
    _ = system.importFlow?.includedProfiles.isEmpty
  }

  override func refresh(animation: Animation?) {
    super.refresh(animation: animation)
    if system.importFlow?.includedProfiles.isEmpty ?? true {
      primary.update(title: "Continue without it", progress: nil, action: { [weak system = self.system] in system?.startFresh() }, animation: animation)
    } else {
      primary.update(title: "Continue", progress: nil, action: { [weak system = self.system] in system?.continueFromProfiles() }, animation: animation)
    }
    let profiles = system.importProfiles
    let rows = profiles.map { Row(id: $0.id, name: $0.name) }
    let on = profiles.map { system.isProfileOn($0) }
    // Only the ticks changed: the rows stay (and the list's scroll); new profiles make a new list, scrolled to the top.
    if rows == shownRows, let list {
      list.update(on: on)
      return
    }
    let first = shownRows == nil
    shownRows = rows
    let items = zip(rows, on).enumerated().map { index, pair -> SetupImportProfileItem in
      let (row, on) = pair
      let item = SetupImportProfileItem(name: row.name, on: on, last: index == rows.count - 1) { [weak system = self.system] in
        guard let system, let profile = system.importProfiles.first(where: { $0.id == row.id }) else { return }
        system.toggleProfile(profile)
      }
      ViewAnchors.tag(item, "setup.importProfile.\(row.name)")
      item.focusKey = "setup.importProfile#\(row.id)"  // by id: two profiles can share a name
      return item
    }
    let view = SetupImportProfiles(items: items)
    ViewAnchors.tag(view, "setup.importProfiles")
    list = view
    setContent(view, animation: first ? nil : animation)
  }
}

/// Pick your profiles' list in its well (r12, clipped), 3 pt in above and below: the 44 pt rows; more than five scroll in a
/// five-row window (no system scroller, a bounce only past the ends), settling on a row's top once a scroll ends
/// (`.scrollTargetBehavior(.viewAligned)`), with a 3 pt capsule (primary at 22 %) 4 pt in from the right and the track's
/// ends, as long as the share shown and as far down as the list is scrolled.
@MainActor
private final class SetupImportProfiles: SetupBox {
  static var rowHeight: CGFloat { DewType.height(44) }
  static let maxUnscrolledRows = 5
  static var scrollHeight: CGFloat { rowHeight * CGFloat(maxUnscrolledRows) }

  private let well = SetupListWell()
  /// The clip (`.clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))`).
  private let clip = SetupBox()
  private let items: [SetupImportProfileItem]
  private let scroll: SetupSnappingScrollView?
  private let document = VStack()
  private let thumb: SetupDecor?
  private let thumbShape = SetupLayers.quiet(StillLayer())

  init(items: [SetupImportProfileItem]) {
    self.items = items
    if items.count > Self.maxUnscrolledRows {
      scroll = SetupSnappingScrollView(rowHeight: Self.rowHeight)
      thumb = SetupDecor()
    } else {
      scroll = nil
      thumb = nil
    }
    super.init(frame: .zero)
    addSubview(well)
    addSubview(clip)
    clip.layer?.masksToBounds = true
    clip.layer?.cornerRadius = 12
    clip.layer?.cornerCurve = .continuous
    if let scroll, let thumb {
      for item in items { document.add(item, spacing: 0) }
      scroll.documentView = document
      clip.addSubview(scroll)
      thumb.layer?.addSublayer(thumbShape)
      clip.addSubview(thumb)
      ViewAnchors.tag(thumb, "setup.importProfiles.scrollbar")
      scroll.onScroll = { [weak self] in self?.placeThumb() }
    } else {
      for item in items { clip.addSubview(item) }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The ticks, in the rows' order.
  func update(on: [Bool]) {
    for (item, on) in zip(items, on) { item.on = on }
  }

  override func height(width: CGFloat) -> CGFloat {
    (scroll != nil ? Self.scrollHeight : CGFloat(items.count) * Self.rowHeight) + 6
  }

  override func layout() {
    super.layout()
    well.frame = bounds
    clip.frame = bounds
    if let scroll {
      scroll.frame = CGRect(x: 0, y: 3, width: bounds.width, height: Self.scrollHeight)
      document.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: CGFloat(items.count) * Self.rowHeight)
      placeThumb()
    } else {
      for (k, item) in items.enumerated() {
        item.frame = CGRect(x: 0, y: 3 + CGFloat(k) * Self.rowHeight, width: bounds.width, height: Self.rowHeight)
      }
    }
  }

  /// The bar where the scroll is: its track the window less 4 pt at each end, its length the share shown.
  private func placeThumb() {
    guard let scroll, let thumb else { return }
    let track = Self.scrollHeight - 8
    let content = Self.rowHeight * CGFloat(items.count)
    let length = track * (Self.scrollHeight / max(Self.scrollHeight, content))
    let maxOffset = max(0, content - Self.scrollHeight)
    let progress = maxOffset > 0 ? min(1, max(0, scroll.contentView.bounds.minY / maxOffset)) : 0
    thumb.frame = CGRect(x: bounds.width - 4 - 3, y: 3 + 4 + (track - length) * progress, width: 3, height: length)
    thumbShape.frame = thumb.bounds
    thumbShape.cornerRadius = 1.5
    thumbShape.backgroundColor = NSColor.labelColor.opacity(0.22).cgColor(in: effectiveAppearance)
  }
}

/// One profile (`ImportProfilesColumn.profileRow`): its person symbol (16 pt medium gray, 18 wide), 9 pt, its name (13 pt
/// semibold, one line, cut in the middle), then the tick in a 14 pt box 2 pt in; 10 pt in either side, 44 pt high, a
/// hairline under it (primary at 6 %, 37 pt in) unless it's the last. Dimmed to 55 % while it's off. A `.dewPlain` button.
@MainActor
fileprivate final class SetupImportProfileItem: SetupButton {
  private let line = SetupBox()
  private let symbol = SetupSymbol("person.crop.circle", pointSize: 16, weight: .medium, color: .secondaryLabelColor, frameWidth: 18)
  private let nameLabel: NSTextField
  private let checkbox: SetupCheckbox
  private let divider = SetupLayers.quiet(StillLayer())
  private let last: Bool

  var on: Bool {
    didSet {
      guard on != oldValue else { return }
      checkbox.on = on
      line.alphaValue = on ? 1 : 0.55
      setAccessibilityValue(on ? "On" : "Off")
    }
  }

  fileprivate init(name: String, on: Bool, last: Bool, action: @escaping () -> Void) {
    self.last = last
    self.on = on
    nameLabel = SetupText.line(name, size: 13, weight: .semibold)
    nameLabel.lineBreakMode = .byTruncatingMiddle
    checkbox = SetupCheckbox(on: on)
    super.init(press: .plain, action: action)
    line.alphaValue = on ? 1 : 0.55
    addSubview(line)
    for view in [symbol, nameLabel, checkbox] as [NSView] { line.addSubview(view) }
    layer?.addSublayer(divider)
    setAccessibilityLabel(name)
    setAccessibilityValue(on ? "On" : "Off")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func height(width: CGFloat) -> CGFloat { SetupImportProfiles.rowHeight }

  override func layout() {
    super.layout()
    line.frame = bounds
    let h = bounds.height
    let ss = symbol.intrinsicContentSize
    symbol.frame = CGRect(x: 10, y: (h - ss.height) / 2, width: 18, height: ss.height)
    checkbox.frame = CGRect(x: bounds.width - 10 - 14, y: (h - 14) / 2, width: 14, height: 14)
    // From the right: the 14 pt box 10 in, 2 pt before it, then the stack's 9, the spacer's 4 and 9 again.
    let x: CGFloat = 10 + 18 + 9
    let room = max(0, bounds.width - 10 - 16 - 9 - 4 - 9 - x)
    let ns = SetupText.size(nameLabel)
    SetupText.place(nameLabel, x: x, y: (h - ns.height) / 2, width: min(ns.width, room))
    divider.isHidden = last
    divider.frame = CGRect(x: 37, y: h - 0.5, width: max(0, bounds.width - 37), height: 0.5)
    divider.backgroundColor = NSColor.labelColor.opacity(0.06).cgColor(in: effectiveAppearance)
  }
}

// MARK: - Import: what comes over, bringing it over, all moved in

/// What comes over, then All moved in (SetupPages.swift's `ImportWhatColumn`): the browser's kinds as ticked rows (25 pt,
/// 10 pt in, a hairline between them 37 pt in) in a well, each with its badge (where it lands in the picture) or a plain
/// symbol, its name (and Dew's word for it), its count and a tick; while the import runs, a spinner on the kind being read
/// and a green check on the ones read, the main action filling with the progress; done, what landed lit and green, the
/// rest dimmed. Under the list, one callout: the heads-up for the first prompt, the wait for a switch in System Settings,
/// what went wrong and what to do (never silent), or that the browser kept everything. A browser's profiles have their
/// own stage before it (`ImportProfilesColumn`).
@MainActor
private final class ImportWhatColumn: SetupPageColumn {
  fileprivate struct RowState: Equatable {
    var id: String
    var symbol: String
    var badge: Bool
    var done: Bool
    var title: String
    var landsAs: String?
    var trailingText: String?
    var trailingMono: Bool
    var control: SetupImportItem.Control?
    var lit: Bool
    var on: Bool
  }

  private struct ActionSpec: Equatable {
    var title: String
    var id: String
    var permission: ImportPermission?
    var kind = SetupCalloutAction.Kind.link
  }

  private struct Callout: Equatable {
    var icon: String
    var title: String
    var detail: String?
    var done = false
    var actions: [ActionSpec] = []
    var e2e: String?
  }

  private struct ContentState: Equatable {
    var scanning: Bool
    var rows: [RowState]
    var callout: Callout?
    var hits: Bool
  }

  private var shown: ContentState?

  init(app: AppState, system: OnboardingSystem) {
    super.init(app: app, system: system, title: "What comes over", subtitle: "", primary: SetupPrimaryButton(title: "Bring it over") {})
    start()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private var flow: ImportFlow? { system.importFlow }
  private var stage: OnboardingImportStage { system.model.importStage }
  private var done: Bool { stage == .done }
  private var sourceName: String { system.selectedSourceName }

  override func readState() {
    super.readState()
    _ = contentState()
    _ = primaryState()
    _ = transferDetail
    _ = system.importHasIssue
    _ = sourceName
  }

  override func refresh(animation: Animation?) {
    super.refresh(animation: animation)
    let transferring = stage == .importing
    let issue = done && system.importHasIssue
    let title = done ? BrowserImportSummary.doneHeading(summary: flow?.summary, hasProblem: issue)
      : transferring ? "Moving to Dew" : "What comes over"
    titleView.update(title: title, subtitle: transferring || done ? transferDetail : "")
    needsLayout = true
    let p = primaryState()
    primary.update(title: p.title, progress: p.progress, action: p.action, animation: animation)
    primary.isHidden = issue && flow?.problem != nil
    primary.disabled = primary.isHidden
    if done && !issue {
      if shown != nil {
        shown = nil
        setContent(NSView(), animation: animation)
      }
      return
    }
    let state = contentState()
    guard state != shown else { return }
    let first = shown == nil
    shown = state
    setContent(makeContent(state), animation: first ? nil : animation)
  }

  private var transferDetail: String {
    if done, let summary = flow?.summary {
      let totals = [(summary.tabs, "page"), (summary.favorites, "favorite"), (summary.bookmarks, "bookmark"),
                    (summary.workspaces, "workspace"), (summary.historyItems, "history item"), (summary.passwords, "password")]
      let brought = totals.filter { $0.0 > 0 }.prefix(3).map { count, name in
        "\(count) \(name)\(count == 1 ? "" : "s")"
      }
      if !brought.isEmpty { return brought.joined(separator: " · ") }
      return summary.hasAppliedData ? "Imported from \(sourceName)" : ""
    }
    guard stage == .importing else { return "" }
    if let progress = flow?.progress, let kind = progress.current, progress.phase == .reading {
      let matches = system.importRows.filter { $0.types.contains(kind) && system.isOn($0) }
      if let first = matches.first {
        let item = matches.count > 1 ? "Sidebar" : first.title
        return "\(item) from \(sourceName)"
      }
    }
    return "From \(sourceName)"
  }

  private func primaryState() -> (title: String, progress: Double?, action: () -> Void) {
    switch stage {
    case .done:
      return ("Continue", nil, { [weak system = self.system] in system?.leaveImport() })
    case .importing:
      let progress = flow?.progress
      let title = progress?.phase == .saving ? "Putting it in place" : progress?.phase == .waitingForKeychain ? "Waiting for your password"
        : progress?.phase == .waitingForTouchID ? ImportSystem.touchIDWaitTitle()
        : progress == nil ? "Checking with your Mac" : "Bringing it over"
      return (title, progress?.fraction ?? 0, {})
    case .pick, .profiles, .what:
      if flow?.nothingSelected ?? true {
        return ("Continue without it", nil, { [weak system = self.system] in system?.startFresh() })
      }
      return ("Bring it over", nil, { [weak system = self.system] in system?.bringItOver() })
    }
  }

  private func contentState() -> ContentState {
    let moving = stage == .importing
    let rows = system.importRows.filter { !moving || system.isOn($0) }
    let progress = flow?.progress
    let read = Set(progress?.done ?? [])
    let active = progress?.current.flatMap { kind in rows.first { $0.types.contains(kind) }?.id }
    let summary = flow?.summary
    let states = rows.map { row -> RowState in
      let on = system.isOn(row)
      let result = done ? BrowserImportSummary.rowResult(summary: summary, types: row.types, count: row.count, sourceName: sourceName) : nil
      var text: String?
      var mono = false
      var control: SetupImportItem.Control?
      if let result {
        text = result.trailingText
        mono = result.trailingMono
      } else {
        if let count = row.count {
          text = count
          mono = true
        }
        if !moving {
          control = .box(on)
        } else if row.types.isSubset(of: read) {
          control = .check
        } else if row.id == active {
          // Several rows can belong to the same sidebar read. Only the first needs a spinner.
          control = .spinner
        }
      }
      let lit = moving ? control != nil : (result?.outcome.isLit ?? on)
      // Done: what landed (whole or partial) is lit, the rest (failed, left out) dimmed; green badge only when whole.
      return RowState(id: row.id, symbol: row.symbol, badge: result?.outcome.showsDoneBadge ?? (!moving && row.target != nil),
                      done: done, title: moving ? (row.landsAs ?? row.title) : row.title,
                      landsAs: moving ? nil : row.landsAs, trailingText: text, trailingMono: mono, control: control, lit: lit, on: on)
    }
    return ContentState(scanning: flow?.scanning == true && rows.allSatisfy { $0.count == nil }, rows: states,
                        callout: callout(), hits: stage == .what)
  }

  /// One slot under the list (`callout`).
  private func callout() -> Callout? {
    guard let flow, let browser = flow.browser else { return nil }
    if let problem = flow.problem, flow.access != .waitingForBrowserData, flow.access != .waitingForFullDiskAccess {
      return Callout(icon: "exclamationmark",
                     title: problem.calloutTitle(hasAppliedData: flow.summary?.hasAppliedData ?? false, showsOutcome: done, browser: browser),
                     detail: problem.message, actions: problemActions(problem, flow: flow), e2e: "setup.importProblem")
    } else if flow.access == .waitingForBrowserData {
      return Callout(icon: "lock.fill", title: "Dew needs access to \(browser.displayName)’s data", detail: nil,
                     actions: waitActions(flow, settings: .browserData), e2e: "setup.importWaiting")
    } else if flow.access == .waitingForFullDiskAccess {
      return Callout(icon: "lock.shield.fill", title: "Waiting for Full Disk Access", detail: "Drag Dew into the list that opened, then turn it on.",
                     actions: waitActions(flow, settings: .fullDiskAccess), e2e: "setup.importWaiting")
    } else if done, browser == .sigmaOSAccount {
      return Callout(icon: "checkmark", title: "Brought from your SigmaOS account", detail: nil, done: true)
    } else if done {
      return Callout(icon: "checkmark", title: "\(browser.displayName) stays as it was", detail: nil, done: true)
    } else if browser == .sigmaOSAccount, flow.activePrompt == nil {
      // Nothing on this Mac is read: the box says where it comes from instead of a macOS prompt.
      let callout = SetupImport.sigmaOSAccountCallout(system.importer?.sigmaOSAccount?.listing)
      return Callout(icon: "icloud.fill", title: callout.title, detail: callout.detail, e2e: "setup.importHeadsUp")
    } else if let prompt = flow.activePrompt ?? flow.upcomingPrompts.first {
      switch prompt {
      case .keychain:
        return nil
      case .touchID:
        guard ImportSystem.canUseTouchID() else { return nil }
        let headsUp = ImportSystem.touchIDHeadsUp()
        return Callout(icon: headsUp.icon, title: headsUp.title, detail: headsUp.detail,
                       e2e: "setup.importHeadsUp")
      case .browserData:
        // The folder's open panel (Authorize); SigmaOS before macOS 27 gets macOS's own ask first. Files & Folders only
        // after a closed panel.
        return Callout(icon: "lock.fill", title: "Let Dew read \(browser.displayName)’s data",
                       detail: ImportSystem.browserDataHeadsUp(browser), e2e: "setup.importHeadsUp")
      case .fullDiskAccess:
        return Callout(icon: "lock.shield.fill", title: "Let Dew read \(browser.displayName)", detail: "Click **Authorize** in the window that opens.",
                       e2e: "setup.importHeadsUp")
      }
    }
    return nil
  }

  private func problemActions(_ problem: ImportProblem, flow: ImportFlow) -> [ActionSpec] {
    var actions: [ActionSpec] = []
    if problem.canRetry { actions.append(ActionSpec(title: "Try again", id: "retry")) }
    if let permission = problem.settingsPermission { actions.append(ActionSpec(title: "Open Settings", id: "settings", permission: permission)) }
    if flow.mayNeedRelaunch { actions.append(ActionSpec(title: "Quit & Reopen", id: "relaunch")) }
    actions.append(ActionSpec(title: problem.canContinueWithout ? "Continue without" : "Skip", id: "continue"))
    return actions
  }

  /// One row that never wraps: the step to take, the one beside it, and the way out. Once a retry still found it off
  /// (macOS may only tell a reopened Dew), Quit & Reopen takes Try again's place.
  private func waitActions(_ flow: ImportFlow, settings: ImportPermission) -> [ActionSpec] {
    [ActionSpec(title: "Open Settings", id: "settings", permission: settings, kind: .filled),
     flow.mayNeedRelaunch ? ActionSpec(title: "Quit & Reopen", id: "relaunch", kind: .tinted) : ActionSpec(title: "Try again", id: "retry", kind: .tinted),
     ActionSpec(title: "Skip", id: "continue", kind: .quiet)]
  }

  private func run(_ spec: ActionSpec) -> () -> Void {
    switch spec.id {
    case "retry": return { [weak system = self.system] in system?.retryImport() }
    case "settings":
      let permission = spec.permission
      return { [weak system = self.system] in if let permission { system?.openSettings(for: permission) } }
    case "relaunch": return { [weak system = self.system] in system?.relaunchToContinue() }
    default: return { [weak system = self.system] in system?.continueWithoutRest() }
    }
  }

  private func makeContent(_ state: ContentState) -> NSView {
    let stack = VStack()
    let items = state.rows.enumerated().map { index, row -> SetupImportItem in
      let rowModel = system.importRows.first { $0.id == row.id }
      let item = SetupImportItem(state: row, last: index == state.rows.count - 1) { [weak system = self.system] in
        if let system, let rowModel { system.toggle(rowModel) }
      }
      item.allowsHits = state.hits
      if !state.hits {
        item.setAccessibilityRole(.staticText)
        item.setAccessibilityValue(row.done ? "" : row.control == .check ? "Read" : row.control == .spinner ? "Reading" : "Waiting")
      }
      ViewAnchors.tag(item, "setup.importItem.\(row.id)")
      return item
    }
    let list = SetupImportList(scanning: state.scanning, items: items)
    ViewAnchors.tag(list, "setup.importItems")
    stack.add(list, spacing: 0)
    if let c = state.callout {
      let view = SetupPromptCallout(icon: c.icon, title: c.title, detail: c.detail, done: c.done,
                                        actions: c.actions.map { SetupCalloutAction(title: $0.title, id: $0.id, kind: $0.kind, run: run($0)) })
      if let id = c.e2e { ViewAnchors.tag(view, id) }
      stack.add(view, spacing: 14)
    }
    return stack
  }
}

/// What comes over's list in its well, 2 pt in above and below: the rows, or a small spinner (100 pt high) while the
/// browser is still being counted.
@MainActor
private final class SetupImportList: SetupBox {
  private let well = SetupListWell()
  private let items: [SetupImportItem]
  private let spinner: NSProgressIndicator?

  init(scanning: Bool, items: [SetupImportItem]) {
    self.items = scanning ? [] : items
    if scanning {
      let indicator = NSProgressIndicator()
      indicator.style = .spinning
      indicator.controlSize = .small
      indicator.isIndeterminate = true
      indicator.sizeToFit()
      indicator.startAnimation(nil)
      spinner = indicator
    } else {
      spinner = nil
    }
    super.init(frame: .zero)
    addSubview(well)
    if let spinner { addSubview(spinner) }
    for item in self.items { addSubview(item) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func height(width: CGFloat) -> CGFloat {
    (spinner != nil ? 100 : CGFloat(items.count) * SetupMetrics.listRowHeight) + 4
  }

  override func layout() {
    super.layout()
    well.frame = bounds
    if let spinner {
      let s = spinner.frame.size
      spinner.frame = CGRect(x: (bounds.width - s.width) / 2, y: 2 + (100 - s.height) / 2, width: s.width, height: s.height)
    }
    for (k, item) in items.enumerated() { item.frame = CGRect(x: 0, y: 2 + CGFloat(k) * SetupMetrics.listRowHeight, width: bounds.width, height: SetupMetrics.listRowHeight) }
  }
}

/// One kind in What comes over (`ImportWhatColumn.row`): a disc where the row has its badge in the picture (green once it
/// landed), a plain outline symbol otherwise (14 pt medium gray, 18 wide); 9 pt; its name (12.5 pt semibold) with Dew's
/// word after an arrow (9 pt bold, tertiary), or, done, Dew's word alone; then its count (11.5 pt, even digits, gray) and
/// the tick (or the spinner, or a green check) in a 14 pt box; done, what happened instead. Dimmed to 55 % unless it's on
/// (done: unless it landed). A plain button: it takes clicks only while the kinds can be picked.
@MainActor
fileprivate final class SetupImportItem: SetupButton {
  enum Control: Equatable { case check, spinner, box(Bool) }

  private let line = SetupBox()
  private let leading: NSView
  private let titleLabel: NSTextField
  private let arrow: SetupSymbol?
  private let landsLabel: NSTextField?
  private let trailingLabel: NSTextField?
  private let control: NSView?
  private let divider = SetupLayers.quiet(StillLayer())
  private let last: Bool

  fileprivate init(state: ImportWhatColumn.RowState, last: Bool, action: @escaping () -> Void) {
    self.last = last
    if state.badge {
      leading = SetupRowBadge(symbol: state.symbol, done: state.done)
    } else {
      leading = SetupSymbol(SetupImportItem.outline(state.symbol), pointSize: 14, weight: .medium, color: .secondaryLabelColor, frameWidth: 18)
    }
    if state.done {
      titleLabel = SetupText.line(state.landsAs ?? state.title, size: 12.5, weight: .semibold)
      arrow = nil
      landsLabel = nil
    } else {
      titleLabel = SetupText.line(state.title, size: 12.5, weight: .semibold)
      arrow = state.landsAs.map { _ in SetupSymbol("arrow.right", pointSize: 9, weight: .bold, color: .tertiaryLabelColor) }
      landsLabel = state.landsAs.map { SetupText.line($0, size: 12.5, color: .secondaryLabelColor) }
    }
    trailingLabel = state.trailingText.map {
      SetupText.line($0, size: 11.5, design: state.trailingMono ? .monospacedDigit : .default, color: .secondaryLabelColor)
    }
    switch state.control {
    case .check?: control = SetupSymbol("checkmark.circle.fill", pointSize: 15, color: .systemGreen)
    case .spinner?:
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .mini
      spinner.isIndeterminate = true
      spinner.sizeToFit()
      spinner.startAnimation(nil)
      control = spinner
    case .box(let on)?: control = SetupCheckbox(on: on)
    case nil: control = nil
    }
    super.init(press: .plain, action: action)
    line.alphaValue = state.lit ? 1 : 0.55
    addSubview(line)
    for view in [leading, titleLabel, arrow, landsLabel, trailingLabel, control].compactMap({ $0 }) { line.addSubview(view) }
    layer?.addSublayer(divider)
    setAccessibilityLabel([state.done ? state.landsAs ?? state.title : state.title, state.done ? nil : state.landsAs, state.trailingText]
      .compactMap { $0 }.joined(separator: ", "))
    // VoiceOver says whether it comes over (the tick only shows it); done, the row's own words say what landed.
    setAccessibilityValue(state.done ? "" : state.on ? "On" : "Off")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// A plain row's symbol, in outline (the discs keep the filled ones).
  static func outline(_ symbol: String) -> String {
    symbol == "key.fill" ? "key.horizontal" : symbol.replacingOccurrences(of: ".fill", with: "")
  }

  override func height(width: CGFloat) -> CGFloat { SetupMetrics.listRowHeight }

  override func layout() {
    super.layout()
    line.frame = bounds
    let h = bounds.height
    let ls = leading.intrinsicContentSize
    leading.frame = CGRect(x: 10, y: (h - ls.height) / 2, width: 18, height: ls.height)
    // From the right: the control's 14 pt box (2 pt before it), then the trailing text 9 pt before that; the spacer keeps
    // 4 pt, with the stack's 9 either side of it.
    var right = bounds.width - 10
    var trailingLeft: CGFloat?
    if let control {
      let box = CGRect(x: right - 14, y: (h - 14) / 2, width: 14, height: 14)
      let s = control is NSProgressIndicator ? control.frame.size : control.intrinsicContentSize
      control.frame = CGRect(x: box.midX - s.width / 2, y: box.midY - s.height / 2, width: s.width, height: s.height)
      right -= 16
      trailingLeft = right
      right -= 9
    }
    if let trailingLabel {
      let s = SetupText.size(trailingLabel)
      SetupText.place(trailingLabel, x: right - s.width, y: (h - s.height) / 2, width: s.width)
      trailingLeft = right - s.width
    }
    let titleRight = (trailingLeft.map { $0 - 9 } ?? bounds.width - 10) - 4 - 9
    var x: CGFloat = 10 + 18 + 9
    let ts = SetupText.size(titleLabel)
    let ty = (h - ts.height) / 2
    SetupText.place(titleLabel, x: x, y: ty, width: max(0, min(ts.width, titleRight - x)))
    x += min(ts.width, max(0, titleRight - x))
    if let arrow, let landsLabel {
      let a = arrow.intrinsicContentSize
      arrow.frame = CGRect(x: x + 5, y: (h - a.height) / 2, width: a.width, height: a.height)
      x = arrow.frame.maxX + 5
      let s = SetupText.size(landsLabel)
      SetupText.place(landsLabel, x: x, y: (h - s.height) / 2, width: max(0, min(s.width, titleRight - x)))
    }
    divider.isHidden = last
    divider.frame = CGRect(x: 37, y: h - 0.5, width: max(0, bounds.width - 37), height: 0.5)
    divider.backgroundColor = NSColor.labelColor.opacity(0.06).cgColor(in: effectiveAppearance)
  }
}

// MARK: - Pick your apps

/// Pick your apps (SetupPages.swift's `PickAppsColumn`): popular apps of the favorite catalog as 70 × 66 tiles, four to a
/// row 10 apart, each its logo on a white 28 pt tile and its name; picked, raised with the ring and a tick; under them
/// how many are picked and how many places are left. Add them, or Not now.
@MainActor
private final class PickAppsColumn: SetupPageColumn {
  private let grid: SetupAppsGrid

  init(app: AppState, system: OnboardingSystem) {
    grid = SetupAppsGrid(system: system)
    let primary = SetupPrimaryButton(title: system.favoritesAction) { [weak system] in
      guard let system else { return }
      Task { await system.model.next() }
    }
    super.init(app: app, system: system, title: "Pick your favorites", subtitle: "", primary: primary)
    setContent(grid, animation: nil)
    start()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func readState() {
    super.readState()
    _ = system.pickedApps
    _ = system.favoritePlaces
  }

  override func refresh(animation: Animation?) {
    super.refresh(animation: animation)
    primary.update(title: system.favoritesAction, progress: nil, animation: animation)
    grid.update(picked: system.pickedApps, count: countText)
  }

  private var countText: String {
    let picked = system.pickedApps.count
    let places = system.favoritePlaces
    if picked == 0 { return places == 0 ? "No room for more favorites" : "Pick up to \(places)" }
    return "\(picked) of \(places) picked"
  }
}

/// The apps' tiles (a 4 × 70 pt grid, 10 apart), then 16 pt down how many are picked (12 pt gray, full width).
@MainActor
private final class SetupAppsGrid: SetupBox {
  private var tiles: [SetupAppTile] = []
  private let countBox = SetupDecor()
  private let countLabel = SetupText.line("", size: 12, color: .secondaryLabelColor)

  init(system: OnboardingSystem) {
    super.init(frame: .zero)
    for choice in OnboardingSystem.appChoices {
      let id = choice.id
      let tile = SetupAppTile(choice: choice) { [weak system] in system?.togglePick(id) }
      ViewAnchors.tag(tile, "setup.app.\(choice.icon)")
      addSubview(tile)
      tiles.append(tile)
    }
    countBox.addSubview(countLabel)
    addSubview(countBox)
    ViewAnchors.tag(countBox, "setup.appsCount")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private var rows: Int { (tiles.count + 3) / 4 }
  private var gridHeight: CGFloat { CGFloat(rows) * 66 + CGFloat(max(0, rows - 1)) * 10 }

  func update(picked: [String], count: String) {
    for tile in tiles { tile.on = picked.contains(tile.choice.id) }
    if countLabel.stringValue != count {
      countLabel.stringValue = count
      needsLayout = true
    }
  }

  override func height(width: CGFloat) -> CGFloat { gridHeight + 16 + SetupText.size(countLabel).height }

  override func layout() {
    super.layout()
    // The grid's four fixed columns, centered.
    let gridWidth: CGFloat = 4 * 70 + 3 * 10
    let x0 = (bounds.width - gridWidth) / 2
    for (k, tile) in tiles.enumerated() {
      tile.frame = CGRect(x: x0 + CGFloat(k % 4) * 80, y: CGFloat(k / 4) * 76, width: 70, height: 66)
    }
    let ch = SetupText.size(countLabel).height
    countBox.frame = CGRect(x: 0, y: gridHeight + 16, width: bounds.width, height: ch)
    countLabel.textColor = .secondaryLabelColor
    SetupText.place(countLabel, x: 0, y: 0, width: min(bounds.width, SetupText.size(countLabel).width))
  }
}

/// An app tile being dragged (`SetupView`'s `PickDragging`): as the tile, its card (white 55 % light, 8 % dark, a hairline,
/// r12) with the logo on its white 28 pt plate and its name, and the sidebar drag card's soft shadow (`DragPreview`); filling
/// a pinned page place, the preview's pinned page there at the preview's scale: the light chip (white 42 % light, 6 % dark)
/// in the favorites' emboss, the logo 18 pt in window points, on a small white plate in dark when it's a dark mark
/// (`PreviewWindow.favorites`, `PreviewFavicon`). Its frame and every part move together on the change's curve
/// (design rule M6), the tile's parts fading out as the pinned page's fade in. Never hit, not for VoiceOver.
@MainActor
private final class SetupPickCopy: NSView {
  let choice: OnboardingSystem.AppChoice
  /// Filling a place: the preview's scale (window points to these); nil: the tile.
  private var placeScale: CGFloat?
  private let card = StillLayer()
  private let chip = StillLayer()
  private let chipShadow = StillLayer()
  private let chipFill = StillLayer()
  private let chipLight = StillLayer()
  private let plate = StillLayer()
  private let iconBox = StillLayer()
  private let iconPicture = StillLayer()
  private let nameLabel: NSTextField
  /// The emboss pictures' size, dark and scale as last drawn.
  private var embossDrawn: (size: CGSize, dark: Bool, ink: CGFloat)?

  init(choice: OnboardingSystem.AppChoice) {
    self.choice = choice
    nameLabel = SetupText.line(choice.name, size: 12, weight: .medium)
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityElement(false)
    guard let layer else { return }
    layer.masksToBounds = false
    layer.shadowRadius = 3
    layer.shadowOffset = .zero
    card.cornerCurve = .continuous
    card.borderWidth = 0.5
    chipFill.cornerCurve = .continuous
    for picture in [chipShadow, chipLight] { picture.contentsGravity = .resize }
    for part in [chipShadow, chipFill, chipLight] { chip.addSublayer(part) }
    iconBox.masksToBounds = true
    iconBox.cornerCurve = .continuous
    iconPicture.contentsGravity = .resize
    iconPicture.minificationFilter = .trilinear
    iconBox.addSublayer(iconPicture)
    layer.addSublayer(card)
    layer.addSublayer(chip)
    // The tile's white plate and its shadow, as `SetupAppTile` has them.
    SetupAppTile.addPlate(plate, to: layer)
    layer.addSublayer(iconBox)
    addSubview(nameLabel)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func accessibilityChildren() -> [Any]? { [] }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    apply(nil)
  }

  /// The tile at `frame`.
  func showTile(frame: CGRect, animation: Animation?) {
    placeScale = nil
    LayerMotion.set(self, frame: frame, animation: animation)
    apply(animation)
  }

  /// Filling the place at `frame`, the preview drawn at `scale`.
  func fill(frame: CGRect, scale: CGFloat, animation: Animation?) {
    placeScale = scale
    LayerMotion.set(self, frame: frame, animation: animation)
    apply(animation)
  }

  func fade(to opacity: CGFloat, animation: Animation?) {
    guard let layer, CGFloat(layer.opacity) != opacity else { return }
    LayerMotion.set(layer, "opacity", to: opacity, animation: animation)
  }

  /// Every part where the state puts it, on `animation`.
  private func apply(_ animation: Animation?) {
    guard let layer else { return }
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let size = bounds.size
    let local = CGRect(origin: .zero, size: size)
    let filled = placeScale != nil
    let s = placeScale ?? 1
    func move(_ part: CALayer, _ frame: CGRect) { LayerMotion.set(part, frame: frame, animation: animation) }
    func show(_ part: CALayer, _ shown: Bool) {
      let to: CGFloat = shown ? 1 : 0
      if CGFloat(part.opacity) != to { LayerMotion.set(part, "opacity", to: to, animation: animation) }
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.shadowColor = NSColor.labelColor.cgColor(in: appearance)
    card.backgroundColor = SetupSelectableCard.plainFill(dark: dark).cgColor
    card.borderColor = SetupSelectableCard.hairline(dark: dark).cgColor
    chipFill.backgroundColor = PreviewFavoriteEmboss.fill(dark: dark).cgColor
    iconPicture.contents = NSImage(named: "signin-fav-\(choice.icon)")?
      .layerContents(forContentsScale: (window?.backingScaleFactor ?? 2) * max(1, s) * 1.5)
    CATransaction.commit()
    // The tile's soft shadow, or the pinned page's own emboss.
    let shadow: CGFloat = filled ? 0 : 0.2
    if CGFloat(layer.shadowOpacity) != shadow { LayerMotion.set(layer, "shadowOpacity", to: shadow, animation: animation) }
    // The card and the chip, both the copy's whole frame, one fading into the other.
    let radius = filled ? Metrics.tabRowCornerRadius * s : 12
    move(card, local)
    LayerMotion.set(card, "cornerRadius", to: radius, animation: animation)
    show(card, !filled)
    move(chip, local)
    move(chipFill, local)
    LayerMotion.set(chipFill, "cornerRadius", to: radius, animation: animation)
    drawEmboss(size: size, scale: s, dark: dark)
    let reach = Emboss.reach * s
    move(chipShadow, CGRect(x: -reach, y: -reach, width: size.width + 2 * reach, height: size.height + 2 * reach))
    move(chipLight, local)
    show(chip, filled)
    // The logo: on the tile's plate above the name, or centered in the place at the preview's size.
    let ns = SetupText.size(nameLabel)
    let icon: CGFloat = filled ? 18 * s : 18
    let center: CGPoint
    if filled {
      center = CGPoint(x: size.width / 2, y: size.height / 2)
    } else {
      let top = (size.height - (28 + 5 + ns.height)) / 2
      center = CGPoint(x: size.width / 2, y: top + 14)
    }
    let plateSide = filled ? icon : 28
    move(plate, CGRect(x: center.x - plateSide / 2, y: center.y - plateSide / 2, width: plateSide, height: plateSide))
    // text-size: a favicon's corner as a share of its side (a ratio, not a size).
    LayerMotion.set(plate, "cornerRadius", to: filled ? Metrics.faviconCornerRadius * icon / Metrics.faviconSize : 7.5, animation: animation)
    show(plate, !filled)
    let plated = filled && dark && PreviewFavicon.needsPlate(.asset(choice.icon))
    move(iconBox, CGRect(x: center.x - icon / 2, y: center.y - icon / 2, width: icon, height: icon))
    // text-size: a favicon's corner as a share of its side (a ratio, not a size).
    LayerMotion.set(iconBox, "cornerRadius", to: Metrics.faviconCornerRadius * icon / Metrics.faviconSize, animation: animation)
    LayerMotion.replace(iconBox, "backgroundColor", to: (plated ? NSColor.white : NSColor.clear).cgColor, animation: animation)
    let inner = plated ? icon * PreviewFavicon.plateInset : icon
    move(iconPicture, CGRect(x: (icon - inner) / 2, y: (icon - inner) / 2, width: inner, height: inner))
    // The name under the plate, gone in the place.
    nameLabel.textColor = .labelColor
    // The text's box 2 pt wider each side than its words, as `SetupText.place` puts it (no room: cut short).
    let nameFrame = CGRect(x: (size.width - ns.width) / 2 - 2, y: center.y + (filled ? icon / 2 : 14) + 5, width: ns.width + 4, height: ns.height)
    LayerMotion.set(nameLabel, frame: nameFrame, animation: animation)
    if let label = nameLabel.layer { show(label, !filled) }
  }

  /// The favorites' emboss pictures (`Emboss`, as `PreviewFavoriteEmboss` draws them) for a place of `size` at `scale`.
  private func drawEmboss(size: CGSize, scale: CGFloat, dark: Bool) {
    let ink = (window?.backingScaleFactor ?? 2) * scale
    let points = CGSize(width: size.width / scale, height: size.height / scale)
    guard placeScale != nil, embossDrawn.map({ $0.size != points || $0.dark != dark || $0.ink != ink }) ?? true else { return }
    embossDrawn = (points, dark, ink)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    chipShadow.contents = Emboss.shadowImage(size: points, cornerRadius: Metrics.tabRowCornerRadius, dark: dark, scale: ink)
    chipLight.contents = Emboss.lightImage(size: points, cornerRadius: Metrics.tabRowCornerRadius, dark: dark, scale: ink)
    CATransaction.commit()
  }
}

/// An app's tile: every logo on the same white tile (28 pt, r7.5, black 12 % shadow r1.5 1 down), like an app icon, so
/// they read as one set; its name 5 pt under it (12 pt medium, 85 % until picked); on a choice's card, the tick (14 pt)
/// 5 pt in at the top right when picked.
@MainActor
private final class SetupAppTile: SetupButton {
  let choice: OnboardingSystem.AppChoice
  var on = false { didSet { if on != oldValue { apply() } } }
  /// Where the button went down (window points), and whether the press has become a drag: moved 10 pt, as a pinned
  /// page is picked up in the sidebar (`Favorites`), it's dragged onto the preview's favorite places (`SetupView`) and
  /// isn't a click. The setup it was picked up in, kept: a step moved on mid-drag takes the tile out of it.
  private var pressPoint: NSPoint?
  private var dragging = false
  private weak var dragHost: SetupView?
  private let card = SetupSelectableCard(selected: false, cornerRadius: 12)
  private let plate = SetupLayers.quiet(StillLayer())
  private let favicon: SetupFaviconView
  private let nameLabel: NSTextField
  private let radio = SetupRadio(on: true, size: 14)

  init(choice: OnboardingSystem.AppChoice, action: @escaping () -> Void) {
    self.choice = choice
    favicon = SetupFaviconView(.asset(choice.icon), size: 18, forcesLight: true)
    nameLabel = SetupText.line(choice.name, size: 12, weight: .medium)
    super.init(press: .signIn, action: action)
    addSubview(card)
    if let layer { Self.addPlate(plate, to: layer) }
    favicon.appearance = NSAppearance(named: .aqua)
    addSubview(favicon)
    addSubview(nameLabel)
    addSubview(radio)
    setAccessibilityLabel(choice.name)
    apply()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The logo's white 28 pt plate (r7.5), black 12 % shadow r1.5 1 down, added to `parent` (its shadow's offset set once
  /// it's in the view tree, `Shadow`).
  static func addPlate(_ plate: CALayer, to parent: CALayer) {
    plate.backgroundColor = NSColor.white.cgColor
    plate.cornerRadius = 7.5
    plate.cornerCurve = .continuous
    plate.shadowColor = NSColor.black.cgColor
    plate.shadowOpacity = 0.12
    plate.shadowRadius = 1.5
    parent.addSublayer(plate)
    plate.shadowOffset = Shadow.offset(down: 1, for: plate)
  }

  private func apply() {
    card.selected = on
    radio.isHidden = !on
    setAccessibilitySelected(on)
    needsLayout = true
  }

  private var setupView: SetupView? {
    var view = superview
    while let next = view {
      if let setup = next as? SetupView { return setup }
      view = next.superview
    }
    return nil
  }

  // Pointer action: setup-app-drag
  override func mouseDown(with event: NSEvent) {
    pressPoint = event.locationInWindow
    dragging = false
    super.mouseDown(with: event)
  }

  // Pointer action: setup-app-drag
  override func mouseDragged(with event: NSEvent) {
    if !dragging, isEnabledButton, let start = pressPoint,
       hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 10, let setup = setupView {
      dragging = true
      dragHost = setup
      cancelPress()
      setup.beginPickDrag(self, at: start)
    }
    guard dragging else { return super.mouseDragged(with: event) }
    dragHost?.movePickDrag(to: event.locationInWindow, from: self)
  }

  // Pointer action: setup-app-drag
  override func mouseUp(with event: NSEvent) {
    pressPoint = nil
    guard dragging else { return super.mouseUp(with: event) }
    dragging = false
    dragHost?.endPickDrag(at: event.locationInWindow, from: self)
    dragHost = nil
  }

  override func layout() {
    super.layout()
    card.frame = bounds
    let ns = SetupText.size(nameLabel)
    let total = 28 + 5 + ns.height
    let top = (bounds.height - total) / 2
    let square = CGRect(x: (bounds.width - 28) / 2, y: top, width: 28, height: 28)
    plate.frame = square
    plate.shadowPath = Shapes.continuous(CGRect(origin: .zero, size: square.size), radius: 7.5)
    favicon.frame = square
    nameLabel.textColor = NSColor.labelColor.opacity(on ? 1 : 0.85)
    let w = min(ns.width, bounds.width)
    SetupText.place(nameLabel, x: (bounds.width - w) / 2, y: square.maxY + 5, width: w)
    // Clear of the icon: 14 pt, 5 pt in.
    radio.frame = CGRect(x: bounds.width - 5 - 14, y: 5, width: 14, height: 14)
  }
}

// MARK: - Look

/// Pick your look (SetupPages.swift's `LookColumn`): Magic, Light, Dark and System as 150 × 125 tiles, two by two 10 apart,
/// each the app small in that look (`SetupLookThumbnail`, without the page's tint), its name (13.5 pt semibold), the
/// tick (16 pt) when it's the one, and what it means (11 pt gray). Picking one sets the color scheme at once.
@MainActor
private final class LookColumn: SetupPageColumn {
  private var tiles: [SetupLookTile] = []

  init(app: AppState, system: OnboardingSystem) {
    let primary = SetupPrimaryButton(title: "Continue") { [weak system] in
      guard let system else { return }
      Task { await system.model.next() }
    }
    super.init(app: app, system: system, title: "Pick your look", subtitle: "", primary: primary, secondary: .later(system))
    // Magic and System side by side, Personal under them (Light and Dark are the picker's sun and moon).
    let looks: [(ColorSchemeSetting, String)] = [(.magic, "Tinted by each site"), (.system, "Follows your Mac")]
    tiles = looks.map { look, detail in
      SetupLookTile(app: app, look: look, detail: detail, spec: tileSpec, magicTint: SetupLookThumbnail.defaultMagicTint) { [weak system] in
        system?.colorScheme = look
      }
    }
    personal = SetupPersonalTile(app: app, spec: tileSpec, magicTint: SetupLookThumbnail.defaultMagicTint) { [weak system] in
      system?.editCustomTheme()
    }
    setContent(SetupLookGrid(tiles: tiles, personal: personal), animation: nil)
    start()
  }

  private var personal: SetupPersonalTile?

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The little app in a look: the preview's, without what the page marks on it.
  private var tileSpec: SetupPreviewSpec {
    var spec = system.appPreviewSpec
    spec.frameTint = nil
    spec.customTheme = nil
    spec.accent = nil
    spec.accentDark = nil
    return spec
  }

  override func readState() {
    super.readState()
    _ = system.colorScheme
    _ = tileSpec
    _ = system.editingCustomTheme
  }

  override func refresh(animation: Animation?) {
    super.refresh(animation: animation)
    let spec = tileSpec
    let scheme = system.colorScheme
    for tile in tiles { tile.update(on: scheme == tile.look, spec: spec, magicTint: system.previewMagicTint.nsColor) }
    personal?.update(on: scheme == .custom, spec: spec, magicTint: system.previewMagicTint.nsColor)
  }
}

/// Magic and System side by side, 10 apart, and Personal across under them.
@MainActor
private final class SetupLookGrid: SetupBox {
  private let tiles: [SetupLookTile]
  private let personal: SetupPersonalTile?

  init(tiles: [SetupLookTile], personal: SetupPersonalTile?) {
    self.tiles = tiles
    self.personal = personal
    super.init(frame: .zero)
    for tile in tiles { addSubview(tile) }
    if let personal { addSubview(personal) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func height(width: CGFloat) -> CGFloat { 125 + (personal == nil ? 0 : 10 + 89) }

  override func layout() {
    super.layout()
    for (k, tile) in tiles.enumerated() {
      tile.frame = CGRect(x: CGFloat(k % 2) * 160, y: CGFloat(k / 2) * 135, width: 150, height: 125)
    }
    personal?.frame = CGRect(x: 0, y: 135, width: 310, height: 89)
  }
}

/// One look's tile, 10 pt in: the thumbnail (130 × 69) at the top; at the bottom its name with the tick on the right, and
/// 2 pt under it what it means.
@MainActor
private final class SetupLookTile: SetupButton {
  let look: ColorSchemeSetting
  private var on = false
  private let card = SetupSelectableCard(selected: false, cornerRadius: 12)
  private let thumbnail: SetupLookThumbnail
  private let titleLabel: NSTextField
  private let detailLabel: NSTextField
  private let radio = SetupRadio(on: true, size: 16)

  init(app: AppState, look: ColorSchemeSetting, detail: String, spec: SetupPreviewSpec, magicTint: NSColor, action: @escaping () -> Void) {
    self.look = look
    thumbnail = SetupLookThumbnail(app: app, look: look, spec: spec, magicTint: magicTint)
    titleLabel = SetupText.line(look.title, size: 13.5, weight: .semibold)
    detailLabel = SetupText.line(detail, size: 11, color: .secondaryLabelColor)
    super.init(press: .signIn, action: action)
    addSubview(card)
    addSubview(thumbnail)
    addSubview(titleLabel)
    addSubview(detailLabel)
    addSubview(radio)
    radio.isHidden = true
    setAccessibilityLabel("\(look.title), \(detail)")
    ViewAnchors.tag(self, "setup.look.\(look.rawValue)")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(on: Bool, spec: SetupPreviewSpec, magicTint: NSColor) {
    if on != self.on {
      self.on = on
      card.selected = on
      radio.isHidden = !on
      setAccessibilitySelected(on)
      needsLayout = true
    }
    if thumbnail.spec != spec { thumbnail.spec = spec }
    if thumbnail.magicTint != magicTint { thumbnail.magicTint = magicTint }
  }

  override func layout() {
    super.layout()
    card.frame = bounds
    let inner = bounds.insetBy(dx: 10, dy: 10)
    let ts = thumbnail.intrinsicContentSize
    thumbnail.frame = CGRect(x: inner.minX, y: inner.minY, width: ts.width, height: ts.height)
    titleLabel.textColor = .labelColor
    detailLabel.textColor = .secondaryLabelColor
    let ds = SetupText.size(detailLabel)
    SetupText.place(detailLabel, x: inner.minX, y: inner.maxY - ds.height, width: min(ds.width, inner.width))
    let tsz = SetupText.size(titleLabel)
    let rowH = max(tsz.height, on ? 16 : 0)
    let rowY = inner.maxY - ds.height - 2 - rowH
    SetupText.place(titleLabel, x: inner.minX, y: rowY + (rowH - tsz.height) / 2, width: min(tsz.width, inner.width - (on ? 16 : 0)))
    radio.frame = CGRect(x: inner.maxX - 16, y: rowY + (rowH - 16) / 2, width: 16, height: 16)
  }
}

// MARK: - Default browser

/// Make it the default: the current default browser (its icon at 80 pt, its name) → Dew, on the same neutral glass as
/// the other steps' lists, stretching down to the callout (macOS will ask you to confirm; or, declined, where to pick
/// it later). Already the default: Dew alone with a green check, and Continue.
@MainActor
private final class DefaultBrowserColumn: SetupPageColumn {
  private var contentKey: String?
  /// Not now goes on even while macOS asks: someone who never answers isn't held on the page. macOS's prompt stays (Dew
  /// can't take it away), and its answer still counts when it comes.
  private lazy var notNow = SetupSecondaryButton(title: "Not now", id: "setup.notNow") { [weak system = self.system] in
    guard let system else { return }
    if system.askingForDefault { system.notNowWhileAsking() } else { system.model.advance() }
  }

  init(app: AppState, system: OnboardingSystem) {
    let primary = SetupPrimaryButton(title: "Make Dew my default") { [weak system] in
      guard let system else { return }
      Task { await system.model.next() }
    }
    super.init(app: app, system: system, title: "Make it the default", subtitle: "", primary: primary)
    start()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func readState() {
    super.readState()
    _ = system.dewIsDefault
    _ = system.askingForDefault
    _ = system.defaultBrowserName
    _ = system.defaultBrowserURL
    _ = system.defaultDeclined
    _ = system.shareUsageStats
  }

  private func refreshColumn(animation: Animation?) {
    super.refresh(animation: animation)
    let already = system.dewIsDefault
    titleView.update(title: already ? "Dew is your default" : "Make it the default", subtitle: "")
    primary.update(title: already ? "Continue" : system.askingForDefault ? "Waiting for your Mac" : "Make Dew my default", progress: nil,
                   animation: animation)
    setSecondary(already ? nil : notNow)
    let key = "\(already)|\(system.defaultBrowserName ?? "-")|\(system.defaultBrowserURL?.path ?? "-")|\(system.defaultDeclined)"
    guard key != contentKey else { return }
    let first = contentKey == nil
    contentKey = key
    let content = SetupDefaultBrowserContent(already: already, name: system.defaultBrowserName, url: system.defaultBrowserURL,
                                                 declined: system.defaultDeclined, tick: SetupUsageStatsTick(system: system))
    browserContent = content
    setContent(content, animation: first ? nil : animation)
  }

  private weak var browserContent: SetupDefaultBrowserContent?

  override func refresh(animation: Animation?) {
    refreshColumn(animation: animation)
    browserContent?.tick.update(on: system.shareUsageStats)
  }
}

/// The switch on its glass (stretching), 14 pt, then the callout and 5 pt under it (15 pt above the button, as on the
/// import's step).
@MainActor
private final class SetupDefaultBrowserContent: SetupBox, SetupFlexible {
  private let box = SetupSelectableCard(selected: false, cornerRadius: 12)
  private let current: (icon: SetupAppIcon, name: NSTextField, tag: SetupDecor)?
  private let arrow: SetupSymbol?
  private let dew = SetupAppIcon(image: SetupAppIcon.dew, size: 80)
  private let dewName = SetupText.line("Dew", size: 13.5, weight: .semibold)
  private let check: CALayer?
  private let callout: SetupPromptCallout?
  /// "Share usage stats" and See what’s shared, 14 pt under the switch's glass.
  let tick: SetupUsageStatsTick

  init(already: Bool, name: String?, url: URL?, declined: Bool, tick: SetupUsageStatsTick) {
    self.tick = tick
    if !already, let name {
      current = (SetupAppIcon(image: SetupIconCache.image(at: url), size: 80),
                 SetupText.line(name, size: 13.5, color: .secondaryLabelColor), SetupDecor())
      arrow = SetupSymbol("arrow.right", pointSize: 19, weight: .semibold, color: .secondaryLabelColor)
    } else {
      current = nil
      arrow = nil
    }
    check = already ? SetupLayers.quiet(StillLayer()) : nil
    if declined && !already {
      callout = SetupPromptCallout(icon: "exclamationmark", title: "Dew isn’t your default yet",
                                       detail: "Try again, or pick it later in System Settings › Desktop & Dock.")
    } else if !already {
      callout = SetupPromptCallout(icon: "cursorarrow", title: "Your Mac will ask you to confirm", detail: "Then click **Use “Dew”**.")
    } else {
      callout = nil
    }
    super.init(frame: .zero)
    addSubview(box)
    if let current {
      current.tag.addSubview(current.icon)
      current.tag.addSubview(current.name)
      addSubview(current.tag)
      ViewAnchors.tag(current.tag, "setup.currentDefault")
    }
    if let arrow { addSubview(arrow) }
    addSubview(dew)
    addSubview(dewName)
    if let check { layer?.addSublayer(check) }
    addSubview(tick)
    if let callout { addSubview(callout) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private var columnHeight: CGFloat { 80 + 8 + SetupText.size(dewName).height }

  func heightRange(width: CGFloat) -> ClosedRange<CGFloat> {
    let calloutPart = callout.map { $0.height(width: width) + 5 } ?? 0
    return (columnHeight + 14 + SetupUsageStatsTick.height + 14 + calloutPart)...CGFloat.greatestFiniteMagnitude
  }

  override func height(width: CGFloat) -> CGFloat { heightRange(width: width).lowerBound }

  override func layout() {
    super.layout()
    let calloutH = callout.map { $0.height(width: bounds.width) } ?? 0
    let tickH = SetupUsageStatsTick.height
    let boxH = max(0, bounds.height - 14 - tickH - 14 - (callout == nil ? 0 : calloutH + 5))
    box.frame = CGRect(x: 0, y: 0, width: bounds.width, height: boxH)
    tick.frame = CGRect(x: 0, y: boxH + 14, width: bounds.width, height: tickH)
    if let callout { callout.frame = CGRect(x: 0, y: boxH + 14 + tickH + 14, width: bounds.width, height: calloutH) }
    // The row (22 apart), centered in the box: [the current browser] → [Dew].
    let nameH = SetupText.size(dewName).height
    let colH = 80 + 8 + nameH
    let currentW = current.map { max(80, SetupText.size($0.name).width) } ?? 0
    let arrowS = arrow?.intrinsicContentSize ?? .zero
    let arrowBlock = CGSize(width: arrowS.width, height: arrowS.height + 25)
    let dewW = max(80, SetupText.size(dewName).width)
    let total = (current != nil ? currentW + 22 + arrowBlock.width + 22 : 0) + dewW
    var x = (bounds.width - total) / 2
    let midY = boxH / 2
    if let current {
      current.tag.frame = CGRect(x: x, y: midY - colH / 2, width: currentW, height: colH)
      current.icon.frame = CGRect(x: (currentW - 80) / 2, y: 0, width: 80, height: 80)
      current.name.textColor = .secondaryLabelColor
      let ns = SetupText.size(current.name)
      SetupText.place(current.name, x: (currentW - min(ns.width, currentW)) / 2, y: 88, width: min(ns.width, currentW))
      x += currentW + 22
      if let arrow {
        // The arrow sits 25 pt above the middle (its bottom padding), level with the icons.
        arrow.frame = CGRect(x: x, y: midY - arrowBlock.height / 2, width: arrowS.width, height: arrowS.height)
        x += arrowS.width + 22
      }
    }
    dew.frame = CGRect(x: x + (dewW - 80) / 2, y: midY - colH / 2, width: 80, height: 80)
    dewName.textColor = .labelColor
    let ds = SetupText.size(dewName)
    SetupText.place(dewName, x: x + (dewW - ds.width) / 2, y: dew.frame.maxY + 8, width: ds.width)
    if let check {
      // The green check at the icon's bottom right, 4 pt out.
      let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .regular).applying(NSImage.SymbolConfiguration(paletteColors: [.white, .systemGreen]))
      if let symbol = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
        // Two colors (a palette), so drawn here at its own size; shown 1:1 on whole pixels (`Raster.size`, `Pixel.origin`).
        check.contents = Raster.draw(size: symbol.size, scale: scale, appearance: effectiveAppearance) {
          symbol.draw(in: CGRect(origin: .zero, size: symbol.size))
        }
        check.contentsScale = scale
        let size = Raster.size(symbol.size, scale: scale)
        check.frame = Pixel.origin(CGRect(x: dew.frame.maxX - size.width + 4, y: dew.frame.maxY - size.height + 4, width: size.width, height: size.height),
                                   scale: scale)
      }
    }
  }
}

// MARK: - Welcome

/// The finale (SetupPages.swift's `WelcomeColumn`), bookending the sign-in: its logo where the steps were (37 pt down),
/// then between two equal spaces "you’re in, <first name>" (display 50 bold at its own line height, down to 60 %,
/// the sign-in's three strokes after it) 40 pt down and "Welcome home." 14 pt under it; then, unless Dew is in the Dock
/// already, "Keep Dew in the Dock" (an 18 pt tick, 13 pt) 20 pt above what follows; then, when an import brought pages
/// (any) or bookmarks a setup reads (`offersSetup`, AI on or off), "Set Up with Dew" (the tick, on at
/// first) 20 pt above Let's go.
@MainActor
private final class WelcomeColumn: SetupBox, SetupLeavable {
  private let system: OnboardingSystem
  private let logo = SignInLogo()
  private let titleView: SetupWelcomeTitle
  private let subtitle = SetupText.wrapping("Welcome home.", size: 13.5, color: .secondaryLabelColor)
  private let keepInDock: SetupKeepInDock
  private let setUpWithDew: SetupDewAgentTick
  private let primary: SetupPrimaryButton
  private var observation: StateObservation?
  var isLeaving = false

  init(app: AppState, system: OnboardingSystem) {
    self.system = system
    titleView = SetupWelcomeTitle(firstName: system.firstName)
    keepInDock = SetupKeepInDock(on: system.keepInDock) { [weak system] in system?.keepInDock.toggle() }
    setUpWithDew = SetupDewAgentTick(on: system.setUpWithDew) { [weak system] in system?.setUpWithDew.toggle() }
    primary = SetupPrimaryButton(title: "Let’s go", icon: "arrow.right") { [weak system] in
      guard let system else { return }
      Task { await system.model.next() }
    }
    super.init(frame: .zero)
    addSubview(logo)
    addSubview(titleView)
    addSubview(subtitle)
    addSubview(keepInDock)
    addSubview(setUpWithDew)
    addSubview(primary)
    ViewAnchors.tag(titleView, "setup.welcomeTitle")
    ViewAnchors.tag(keepInDock, "setup.keepInDock")
    ViewAnchors.tag(setUpWithDew, "setup.setUpWithDew")
    refresh()
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.system.firstName
      _ = self.system.offersKeepInDock
      _ = self.system.keepInDock
      _ = self.system.offersSetup
      _ = self.system.setUpWithDew
      SetupLogo.observe()
    }, changed: { [weak self] _ in self?.refresh() })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { isLeaving ? nil : super.hitTest(point) }

  override func removeFromSuperview() {
    observation?.cancel()
    super.removeFromSuperview()
  }

  private func refresh() {
    titleView.update(firstName: system.firstName)
    keepInDock.isHidden = !system.offersKeepInDock
    keepInDock.on = system.keepInDock
    setUpWithDew.isHidden = !system.offersSetup
    setUpWithDew.update(on: system.setUpWithDew)
    logo.needsLayout = true
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let x: CGFloat = 34
    let w = SetupMetrics.columnWidth
    let top: CGFloat = 30
    let bottom = bounds.height - 24
    let ls = logo.fittingSize
    logo.frame = CGRect(x: x, y: top + 37, width: ls.width, height: ls.height)
    let titleH = titleView.height(width: w)
    subtitle.textColor = .secondaryLabelColor
    let subH = SetupText.height(subtitle, width: w)
    let dockH: CGFloat = keepInDock.isHidden ? 0 : keepInDock.intrinsicContentSize.height + 20
    let dewAgentH: CGFloat = setUpWithDew.isHidden ? 0 : setUpWithDew.height(width: w) + 20
    // From the bottom: the quiet action's room, Let's go, Set Up with Dew, the Dock's tick.
    let primaryY = bottom - SetupMetrics.secondaryRoom - SetupMetrics.primaryHeight
    primary.frame = CGRect(x: x, y: primaryY, width: w, height: SetupMetrics.primaryHeight)
    let dewAgentY = primaryY - dewAgentH
    if !setUpWithDew.isHidden {
      setUpWithDew.frame = CGRect(x: x, y: dewAgentY, width: setUpWithDew.width(in: w), height: dewAgentH - 20)
    }
    let dockY = dewAgentY - dockH
    if !keepInDock.isHidden {
      let ks = keepInDock.intrinsicContentSize
      keepInDock.frame = CGRect(x: x, y: dockY, width: ks.width, height: ks.height)
    }
    // The two spacers share what's left.
    let free = max(0, dockY - logo.frame.maxY - titleH - 14 - subH)
    let titleY = logo.frame.maxY + free / 2
    titleView.frame = CGRect(x: x, y: titleY, width: w, height: titleH)
    SetupText.place(subtitle, x: x, y: titleView.frame.maxY + 14, width: w, height: subH)
  }
}

/// "you’re in, <name>" on two lines, 40 pt under what's above it (its frame keeps the 40 pt, as the padded view's), with
/// the sign-in's three strokes (`SignInSpark` at 50: fig, raspberry and mandarin capsules) at its top right.
@MainActor
private final class SetupWelcomeTitle: SetupDecor {
  private let label = Label(labelWithString: "")
  private var strokes: [CAShapeLayer] = []
  private let size: CGFloat = 50
  private(set) var firstName: String
  private var fittedWidth: CGFloat = -1

  init(firstName: String) {
    self.firstName = firstName
    super.init(frame: .zero)
    label.maximumNumberOfLines = 2
    label.lineBreakMode = .byTruncatingTail
    label.cell?.truncatesLastVisibleLine = true
    addSubview(label)
    for color in [SetupColors.fig, BrandColor.raspberry.nsColor(dark: false), BrandColor.mandarin.nsColor(dark: false)] {
      let stroke = SetupLayers.quiet(StillShapeLayer())
      // Display P3: blended unclamped (`NSColor.composable`).
      stroke.fillColor = NSColor.composable(color.cgColor)
      layer?.addSublayer(stroke)
      strokes.append(stroke)
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    apply(width: SetupMetrics.columnWidth)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(firstName: String) {
    guard firstName != self.firstName else { return }
    self.firstName = firstName
    fittedWidth = -1
    needsLayout = true
    superview?.needsLayout = true
  }

  private var lines: [String] { ["you’re in,", firstName] }

  /// The text set at the size that fits `width` (`minimumScaleFactor(0.6)`), at the font's own line height. The
  /// design's `.lineSpacing(-50 × 0.18)` isn't applied: its lines sit 57 pt apart (measured on macOS 27), display 50's
  /// natural 56.65, so the two lines aren't drawn closer here either.
  private func apply(width: CGFloat) {
    guard width != fittedWidth else { return }
    fittedWidth = width
    // text-size: welcome's hero (display 50, fitted to the column), fixed at every size.
    let font = SetupText.fitting(lines, font: DewFont.display(size, weight: .bold), width: width, minimumScale: 0.6)
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = .byTruncatingTail
    label.attributedStringValue = NSAttributedString(string: lines.joined(separator: "\n"),
                                                     attributes: [.font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor.labelColor])
    setAccessibilityLabel(lines.joined(separator: " "))
  }

  override func height(width: CGFloat) -> CGFloat {
    apply(width: width)
    return 40 + label.intrinsicContentSize.height
  }

  override func layout() {
    super.layout()
    apply(width: bounds.width)
    label.textColor = .labelColor
    let s = label.intrinsicContentSize
    let textW = min(bounds.width, max(0, s.width - 4))
    label.frame = CGRect(x: -2, y: 40, width: textW + 4, height: s.height)
    // The spark (`SignInSpark`): its 0.06 × 0.22 box at the text's top right, moved (0.22, −0.08) × size; each capsule
    // 0.06 × size wide, turned about its middle.
    let box = CGPoint(x: textW - size * 0.03 + size * 0.22, y: 40 + size * 0.11 - size * 0.08)
    let specs: [(h: CGFloat, angle: CGFloat, dx: CGFloat, dy: CGFloat)] = [(0.22, 10, -0.06, -0.04), (0.2, 55, 0.06, 0.04), (0.16, 95, 0.1, 0.2)]
    for (k, spec) in specs.enumerated() {
      let w = size * 0.06, h = size * spec.h
      let path = CGMutablePath()
      path.addRoundedRect(in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h), cornerWidth: w / 2, cornerHeight: w / 2)
      strokes[k].path = path
      strokes[k].position = CGPoint(x: box.x + size * spec.dx, y: box.y + size * spec.dy)
      strokes[k].setAffineTransform(CGAffineTransform(rotationAngle: spec.angle * .pi / 180))
    }
  }
}

/// "Set Up with Dew" (`WelcomeColumn`, `offersSetup`): the 18 pt tick at the top, 9 pt, then the command's name
/// (13 pt) and 2 pt under it "Sets up Dew from your import" (12 pt gray, wrapping: Dew Agent starts on its own on landing
/// after an import). It shows the pointing hand; VoiceOver hears On or Off.
@MainActor
private final class SetupDewAgentTick: SetupButton {
  private let checkbox: SetupCheckbox
  private let title = SetupText.line("Set Up with Dew", size: 13)
  private let detail = SetupText.wrapping("Sets up Dew from your import", size: 12, color: .secondaryLabelColor)

  init(on: Bool, action: @escaping () -> Void) {
    checkbox = SetupCheckbox(on: on, size: 18)
    super.init(press: .plain, action: action)
    addSubview(checkbox)
    addSubview(title)
    addSubview(detail)
    // VoiceOver hears the name, then the line under it.
    setAccessibilityLabel("Set Up with Dew, " + detail.stringValue)
    setAccessibilityValue(on ? "On" : "Off")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(on: Bool) {
    checkbox.on = on
    setAccessibilityValue(on ? "On" : "Off")
  }

  /// The text column's width in a column `width` wide: what's left after the tick and 9 pt.
  private func textWidth(_ width: CGFloat) -> CGFloat { max(0, width - 18 - 9) }

  /// Its own width (a button hugs its label): the tick, 9 pt, the wider of the two lines, as wrapped in `width`.
  func width(in width: CGFloat) -> CGFloat {
    let room = textWidth(width)
    let detailW = min(room, ceil(detail.sizeThatFits(NSSize(width: room + 4, height: .greatestFiniteMagnitude)).width) - 4)
    return 18 + 9 + max(min(room, SetupText.size(title).width), detailW)
  }

  override func height(width: CGFloat) -> CGFloat {
    let room = textWidth(width)
    return max(18, SetupText.size(title).height + 2 + SetupText.height(detail, width: room))
  }

  override func layout() {
    super.layout()
    checkbox.frame = CGRect(x: 0, y: 0, width: 18, height: 18)
    title.textColor = .labelColor
    detail.textColor = .secondaryLabelColor
    let room = max(0, bounds.width - 27)
    let ts = SetupText.size(title)
    SetupText.place(title, x: 27, y: 0, width: min(room, ts.width))
    SetupText.place(detail, x: 27, y: ts.height + 2, width: room, height: SetupText.height(detail, width: room))
  }
}

/// "Keep Dew in the Dock": the 18 pt tick, 9 pt, 13 pt text; a plain button; VoiceOver hears On or Off.
@MainActor
private final class SetupKeepInDock: SetupButton {
  var on: Bool { didSet { checkbox.on = on; setAccessibilityValue(on ? "On" : "Off") } }
  private let checkbox: SetupCheckbox
  private let label = SetupText.line("Keep Dew in the Dock", size: 13)

  init(on: Bool, action: @escaping () -> Void) {
    self.on = on
    checkbox = SetupCheckbox(on: on, size: 18)
    super.init(press: .plain, action: action)
    addSubview(checkbox)
    addSubview(label)
    setAccessibilityLabel("Keep Dew in the Dock")
    setAccessibilityValue(on ? "On" : "Off")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var intrinsicContentSize: NSSize { NSSize(width: 18 + 9 + SetupText.size(label).width, height: max(18, SetupText.size(label).height)) }

  override func layout() {
    super.layout()
    checkbox.frame = CGRect(x: 0, y: (bounds.height - 18) / 2, width: 18, height: 18)
    label.textColor = .labelColor
    let s = SetupText.size(label)
    SetupText.place(label, x: 27, y: (bounds.height - s.height) / 2, width: s.width)
  }
}

/// A pulse travels from the selected browser to Dew.
@MainActor
private final class TransferPicture: SetupSkyPicture {
  private let source = NSImageView()
  private let destination = SetupFaviconView(.dew, size: 84)
  private let sender: NSTextField
  private let receiver = SetupText.line("Dew", size: 12.5, weight: .medium, color: .labelColor)
  private let trail = SetupDecor()
  private let dots = (0..<SetupSyncPicture.dotsPerLane).map { _ in SetupLayers.quiet(CALayer()) }
  private let outcome: SetupSymbol
  private let finished: Bool
  private var span: CGFloat = 0

  init(app: AppState, system: OnboardingSystem, finished: Bool, issue: Bool) {
    self.finished = finished
    sender = SetupText.line(system.selectedSourceName, size: 12.5, weight: .medium, color: .labelColor)
    outcome = SetupSymbol(issue ? "exclamationmark.circle.fill" : "checkmark.circle.fill",
                          pointSize: 30, weight: .medium, color: issue ? .accentMain : .systemGreen)
    super.init(app: app)
    holder.addSubview(trail)
    for dot in dots {
      dot.backgroundColor = SetupColors.accent.cgColor
      dot.cornerRadius = 4
      trail.layer?.addSublayer(dot)
    }
    if let browser = system.selectedBrowser { source.image = system.importer?.iconImage(for: browser) }
    if source.image == nil { source.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil) }
    source.imageScaling = .scaleProportionallyUpOrDown
    for view in [source, destination, sender, receiver, outcome] as [NSView] { holder.addSubview(view) }
    outcome.isHidden = !finished
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(optionsChanged),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  @objc private func optionsChanged() {
    DispatchQueue.main.async { [weak self] in self?.animate() }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    animate()
  }

  override func layout() {
    super.layout()
    let box = holder.bounds, y = box.height * 0.46
    let left = box.width * 0.23, right = box.width - left
    source.frame = CGRect(x: left - 42, y: y - 42, width: 84, height: 84)
    destination.frame = CGRect(x: right - 42, y: y - 42, width: 84, height: 84)
    for (label, x) in [(sender, left), (receiver, right)] {
      let width = min(2 * left, SetupText.size(label).width)
      SetupText.place(label, x: x - width / 2, y: y + 52, width: width)
    }
    trail.frame = box
    let extent = max(0, right - left - 116)
    for (index, dot) in dots.enumerated() {
      let x = box.midX + extent * (CGFloat(index) / CGFloat(dots.count - 1) - 0.5)
      dot.frame = CGRect(x: x - 4, y: y - 4, width: 8, height: 8)
    }
    let size = outcome.intrinsicContentSize
    outcome.frame = CGRect(x: right + 29 - size.width / 2, y: y + 29 - size.height / 2, width: size.width, height: size.height)
    if span != extent {
      span = extent
      animate()
      if finished, !Motion.reduceMotion { SetupTransition.insert(outcome, animation: AnimationPolicy.app(.slowSmooth), scale: 0.6) }
    }
  }

  private func animate() {
    let moving = !finished && span > 0 && window != nil && !Motion.reduceMotion && Motion.animationsAllowed && AnimationPolicy.app.enabled
    let now = CACurrentMediaTime(), period = SetupSyncPicture.period
    for (index, dot) in dots.enumerated() {
      dot.removeAnimation(forKey: "transfer")
      dot.opacity = moving ? 0.22 : 0.8
      guard moving else { continue }
      let pulse = CAKeyframeAnimation(keyPath: "opacity")
      pulse.values = [0.22, 1, 0.22, 0.22]
      pulse.keyTimes = [0, 0.15, 0.3, 1]
      // motion: match Sync's deliberate loop period (design rule M1).
      pulse.duration = period
      pulse.repeatCount = .infinity
      // motion: stagger the dots from left to right.
      pulse.beginTime = dot.convertTime(now, from: nil) - period + period * 0.1 * Double(index)
      dot.add(pulse, forKey: "transfer")
    }
  }
}
