import AppKit
import DewCore
import ImageIO

/// A page's preview card beside the sidebar (`PageHoverCard` in DewCore has its rules and measurements): rest the
/// pointer on a page's row for half a second and its card comes out past the sidebar's edge, level with the row. With a
/// card up, resting on the next row moves it there. It's information, not a control: click-through, never the keyboard.
///
/// The sidebar list drives it from its hover samples (`TabListController.reconcileHover`), which already follow the real
/// pointer through scrolling, rows changing, the sidebar sliding and windows covering it. The pinned pages' tiles drive
/// one of their own (`Favorites`): a tile's card comes out level with the tile, as a row's does. An unloaded page's
/// card has its title and address and no picture (`cardPicture`). It goes when the pointer leaves the page rows or goes
/// onto a row's button (whose tooltip has that place), on a click, a key or a scroll (and that row gets no card again
/// until the pointer has left it), when a modal, a folder's peek or a drag comes, when Dew isn't the app in front, when
/// its window moves, and by itself after ten seconds.
@MainActor
final class PageHoverCardController {
  unowned let app: AppState
  /// The page row under the pointer that may have a card (nil: none, a row's button, or no card may show now).
  private weak var hoveredTab: BrowserTab?
  /// The hovered row's pill and the sidebar's column, in its window's coordinates.
  private var pill: CGRect = .zero
  /// The hovered row's pill while its card waits: the shown card stays by its own row until then.
  private var pendingPill: CGRect = .zero
  /// Its window is fading out (`close`): showing again fades it back in.
  private var fadingOut = false
  private var sidebar: CGRect = .zero
  private weak var parent: NSWindow?
  /// The page whose card shows.
  private(set) weak var shownTab: BrowserTab?
  /// The row whose card a click, a key, a scroll or its lifetime took away: it gets none until the pointer leaves it.
  private var suppressedID: UUID?
  private var showTask: Task<Void, Never>?
  private var closeTask: Task<Void, Never>?
  private var lifeTask: Task<Void, Never>?
  /// Whether the shown card's page (and a pair's side page) is loaded: its picture goes when it's unloaded.
  private var loadedObservation: StateObservation?
  private var window: PageHoverCardWindow?
  /// The card's view in its window (`makeCardContent`).
  private var content: NSView?
  let model = PageHoverCardModel()
  private let pictures = PageHoverPictureCache()
  /// The card's size, as last measured or laid out.
  private var size: CGSize?
  /// Where its window was last put (it may still be gliding there).
  private var placedFrame: CGRect?
  private var monitor: Any?
  /// The window whose moves take the card away, waiting or shown.
  private weak var watchedParent: NSWindow?
  private var parentObservers: [NSObjectProtocol] = []
  private var observers: [NSObjectProtocol] = []
  /// Its rows have buttons (the list's): a row's button hover (`SidebarState.pageButtonHoverID`) is this card's to keep
  /// and clear. The pinned pages' tiles have none, and leave the list's alone.
  private let rowButtons: Bool

  init(app: AppState, rowButtons: Bool = true) {
    self.app = app
    self.rowButtons = rowButtons
    // Dew went to the back, or the tooltips were all taken away (a modal, a folder's peek or a drag came, the sidebar
    // slid out from under the pointer).
    for (name, object) in [(NSApplication.didResignActiveNotification, nil as AnyObject?),
                           (DewToolTipCenter.didDismissAll, DewToolTipCenter.shared as AnyObject?)] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.dismiss(suppress: false) }
      })
    }
  }

  /// The list is going: the card with it, and what it watched.
  func tearDown() {
    close(animated: false)
    for observer in observers + parentObservers { NotificationCenter.default.removeObserver(observer) }
    observers = []
    parentObservers = []
    watchedParent = nil
  }

  // MARK: The list's hover

  /// The list sampled its hover: `target` is the page row under the pointer and its pill (window coordinates), if any.
  func hoverChanged(_ target: (tab: BrowserTab, pill: CGRect)?, in window: NSWindow?, sidebar: CGRect?) {
    // Fast path when no row is hovered and nothing is waiting/shown.
    if target == nil, hoveredTab == nil, shownTab == nil, suppressedID == nil, !rowButtons || app.sidebar.pageButtonHoverID == nil { return }
    // A row's button hover is its row's: its "exited" can be missed as the buttons go with the row's hover.
    if rowButtons, let id = app.sidebar.pageButtonHoverID, id != target?.tab.id { app.sidebar.pageButtonHoverID = nil }
    // Left the row whose card was taken away: the next visit has one again.
    if let suppressedID, target?.tab.id != suppressedID { self.suppressedID = nil }
    let eligible = target.flatMap { t -> BrowserTab? in
      guard let window, app.sidebar.pageButtonHoverID != t.tab.id, mayShow(t.tab, in: window) else { return nil }
      return t.tab
    }
    if let target, let window, let sidebar {
      pendingPill = target.pill
      self.sidebar = sidebar
      parent = window
    }
    guard eligible !== hoveredTab else {
      // The same row: its card follows it if the row moved under a still pointer.
      if let target, eligible != nil, shownTab === eligible, pill != target.pill {
        pill = target.pill
        place(glide: false)
      }
      return
    }
    hoveredTab = eligible
    showTask?.cancel()
    guard let tab = eligible, tab.id != suppressedID else {
      guard shownTab != nil else {
        stopMonitor()
        return
      }
      // Between two rows' pills (a few points), the card waits a moment for the next row; anything else takes it now.
      if target == nil, eligible == nil, suppressedID == nil { scheduleClose() } else { close(animated: true) }
      return
    }
    closeTask?.cancel()
    // A click, a key or a scroll while it waits takes it away too, and so does its window moving.
    startMonitor()
    if let parent { watch(parent) }
    let delay = shownTab != nil ? PageHoverCardTiming.switchDelay : PageHoverCardTiming.openDelay(reduceHints: app.preferences.reduceHints)
    showTask = Task { @MainActor [weak self, weak tab] in
      let lead = min(PageHoverCardTiming.pictureLead, delay)
      try? await Task.sleep(for: .seconds(delay - lead))
      guard !Task.isCancelled, let self, let tab else { return }
      self.prefetchPicture(of: tab)
      try? await Task.sleep(for: .seconds(lead))
      guard !Task.isCancelled, self.hoveredTab === tab, let parent = self.parent, self.mayShow(tab, in: parent) else { return }
      self.show(tab)
    }
  }

  /// Whether `tab`'s row may have a card now.
  private func mayShow(_ tab: BrowserTab, in window: NSWindow) -> Bool {
    let sidebar = app.sidebar
    guard app.preferences.pagePreviews, PanelKeyboard.appIsActive, !tab.isNewPage, !tab.liveState.pendingDeletion,
          sidebar.renamingTabID != tab.id, !sidebar.isDragging, sidebar.peekItemID == nil, app.layout.sidebarVisible else { return false }
    // A page on screen has none: it's right there.
    // That's also the row that says "double-click to rename" (never two hints at once).
    if app.runtime.visibleTabIDs.contains(tab.id) { return false }
    // Not under a modal, nor with ⌥⌘N's bar up (the tooltips' gate).
    return DewToolTipCenter.shared.gate(window, .base)
  }

  /// The sidebar's column in window coordinates, out to the sidebar's own edge, from the rows' (or tiles') part of it:
  /// where the page starts beside a docked sidebar, the panel's edge for a floating one (`ShellGeometry`).
  static func sidebarColumn(rows: CGRect, in window: NSWindow, app: AppState) -> CGRect {
    let layout = app.layout
    let width = app.sidebar.liveResizeWidth ?? layout.savedLeftPanelWidth
    let reach = layout.leftPanelFloatingEnabled ? ShellGeometry.floatingSidebarPanelMaxX(sidebarWidth: width) : width
    var column = rows
    if layout.sidebarOnRight, let windowWidth = window.contentView?.bounds.width {
      // Mirrored: out to the column's left edge, where the page ends beside it.
      let edge = windowWidth - reach
      column.size.width = max(rows.width, rows.maxX - edge)
      column.origin.x = min(rows.minX, edge)
    } else {
      column.size.width = max(rows.width, reach - rows.minX)
    }
    return column
  }

  // MARK: Showing

  // Pointer action: page-hover-card
  private func show(_ tab: BrowserTab) {
    guard let parent else { return }
    let moving = shownTab != nil && window?.parent === parent
    closeTask?.cancel()
    shownTab = tab
    pill = pendingPill
    let picture = Self.cardPicture(of: tab, app: app)
    // A pair's row: the two pages side by side, as they open.
    let side = Self.pairedSide(of: tab)
    let sidePicture = side.flatMap { Self.cardPicture(of: $0, app: app) }
    let cornerRadius = PageHoverCardMetrics.cornerRadius(windowCornerRadius: app.layout.windowCornerRadius)
    let info = PageHoverCardInfo(tab: tab, app: app, picture: picture, side: side, sidePicture: sidePicture)
    // Measured as it will be drawn, so it goes straight to its place (the view reports later changes, `resized`).
    size = measureCard(info, cornerRadius: cornerRadius)
    let image = picture.flatMap { pictures.cached($0, of: tab.id) }
    let sideImage = side.flatMap { side in sidePicture.flatMap { pictures.cached($0, of: side.id) } }
    if moving, app.preferences.enableAnimations {
      fadeCardContent { model.set(tab, image: image, side: side, sideImage: sideImage) }
    } else {
      model.set(tab, image: image, side: side, sideImage: sideImage)
    }
    if let picture, image == nil { loadPicture(picture, of: tab) }
    if let side, let sidePicture, sideImage == nil { loadPicture(sidePicture, of: side, pairedWith: tab) }
    let window = self.window ?? makeWindow()
    window.appearance = NSAppearance(named: app.palette.resolvedColorScheme == .dark ? .darkAqua : .aqua)
    window.tabID = tab.id
    window.showsPicture = picture != nil || sidePicture != nil
    window.sideTabID = side?.id
    if window.parent !== parent {
      window.parent?.removeChildWindow(window)
      window.level = parent.level
    }
    watch(parent)
    place(glide: moving)
    startMonitor()
    // Unloaded while it shows (by Dew, a command or the agent): its picture goes, the card stays (its view re-reads
    // `cardPicture` and lays out without it). Loaded while it shows (loaded ahead): its picture comes, decoded now, or
    // its slot would stay the page's background.
    loadedObservation?.cancel()
    loadedObservation = StateObservation(value: { [weak tab, weak side] in [tab?.isLoaded, side?.isLoaded] },
                                         changed: { [weak self, weak tab, weak side] _ in
      guard let self, let tab, self.shownTab === tab else { return }
      if !tab.isLoaded {
        self.model.image = nil
      } else if self.model.image == nil, let picture = Self.cardPicture(of: tab, app: self.app) {
        self.loadPicture(picture, of: tab)
      }
      if let side, self.model.side === side {
        if !side.isLoaded {
          self.model.sideImage = nil
        } else if self.model.sideImage == nil, let picture = Self.cardPicture(of: side, app: self.app) {
          self.loadPicture(picture, of: side, pairedWith: tab)
        }
      }
      self.window?.showsPicture = Self.cardPicture(of: tab, app: self.app) != nil
        || side.flatMap { Self.cardPicture(of: $0, app: self.app) } != nil
    })
    lifeTask?.cancel()
    lifeTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(PageHoverCardTiming.lifetime))
      guard !Task.isCancelled else { return }
      self?.dismiss(suppress: true)
    }
  }

  private func makeWindow() -> PageHoverCardWindow {
    let window = PageHoverCardWindow()
    window.model = model
    let content = makeCardContent { [weak self] size in self?.resized(size) }
    window.contentView = content
    self.window = window
    self.content = content
    return window
  }

  /// The card's content changed size while it shows (the page's title came in, its state changed).
  private func resized(_ size: CGSize) {
    // On whole points, as it was measured: a fraction alone is no change (it would cut a glide short).
    let size = CGSize(width: size.width, height: size.height.rounded(.up))
    guard shownTab != nil, size != self.size else { return }
    self.size = size
    place(glide: false)
  }

  /// Beside the sidebar, level with the hovered row (`PageHoverCardLayout`); `glide`: moving over from another row.
  private func place(glide: Bool) {
    guard let window, let parent, let size, shownTab != nil else { return }
    let screen = (parent.screen ?? NSScreen.main)?.visibleFrame ?? parent.frame
    guard let layout = PageHoverCardLayout.place(size: size, pill: parent.convertToScreen(pill), sidebar: parent.convertToScreen(sidebar),
                                                 window: parent.frame, screen: screen, mirrored: app.layout.sidebarOnRight) else {
      close(animated: false)
      return
    }
    window.layout = layout
    let showing = window.parent != nil && window.isVisible
    let animates = app.preferences.enableAnimations
    if !showing {
      placedFrame = layout.window
      window.setFrame(layout.window, display: false)
      window.alphaValue = animates ? 0 : 1
      parent.addChildPanel(window, ordered: .above)
      window.orderFront(nil)
      if animates {
        NSAnimationContext.runAnimationGroup { context in
          context.duration = PageHoverCardTiming.fadeIn  // motion: PageHoverCardTiming is scaled where it's defined
          window.animator().alphaValue = 1
        }
      }
    } else {
      // Still fading out from a moment ago: back in.
      if fadingOut {
        fadingOut = false
        NSAnimationContext.runAnimationGroup { context in
          context.duration = animates ? PageHoverCardTiming.fadeIn : 0  // motion: PageHoverCardTiming is scaled where it's defined
          window.animator().alphaValue = 1
        }
      }
      // Compared with where it was sent, not where it is: a pointer move mid-glide leaves the glide alone.
      guard layout.window != placedFrame else { return }
      placedFrame = layout.window
      if glide, animates {
        NSAnimationContext.runAnimationGroup { context in
          context.duration = PageHoverCardTiming.glide  // motion: PageHoverCardTiming is scaled where it's defined
          context.timingFunction = CAMediaTimingFunction(name: .easeOut)
          window.animator().setFrame(layout.window, display: true)
        }
      } else {
        window.setFrame(layout.window, display: true)
      }
    }
  }

  // MARK: Going away

  /// The pointer is off every page row: the card goes in a moment unless it reaches the next row first.
  private func scheduleClose() {
    closeTask?.cancel()
    closeTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(PageHoverCardTiming.closeDelay))
      guard !Task.isCancelled, let self, self.hoveredTab == nil else { return }
      self.close(animated: true)
    }
  }

  /// A click, a key, a scroll, its lifetime or Dew going to the back took it away. `suppress`: the row under the pointer
  /// gets no card until the pointer has left it.
  private func dismiss(suppress: Bool) {
    if suppress, let id = hoveredTab?.id ?? shownTab?.id { suppressedID = id }
    showTask?.cancel()
    hoveredTab = nil
    close(animated: true)
  }

  func close(animated: Bool) {
    showTask?.cancel()
    closeTask?.cancel()
    lifeTask?.cancel()
    loadedObservation?.cancel()
    loadedObservation = nil
    stopMonitor()
    guard shownTab != nil || window?.parent != nil else { return }
    shownTab = nil
    placedFrame = nil
    guard let window else { return }
    window.tabID = nil
    window.layout = nil
    let parent = window.parent
    let finish = { [weak self, weak window] in
      guard let window, self?.shownTab == nil else { return }
      self?.fadingOut = false
      parent?.removeChildWindow(window)
      window.orderOut(nil)
      self?.model.set(nil, image: nil)
    }
    guard animated, app.preferences.enableAnimations, window.isVisible else {
      finish()
      return
    }
    fadingOut = true
    NSAnimationContext.runAnimationGroup { context in
      context.duration = PageHoverCardTiming.fadeOut  // motion: PageHoverCardTiming is scaled where it's defined
      window.animator().alphaValue = 0
    }
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(PageHoverCardTiming.fadeOut + 0.02))
      finish()
    }
  }

  /// A click or a key (the person is acting, not asking), and a scroll (the rows move under the pointer) take the
  /// card away; watched only while a card waits or shows.
  private func startMonitor() {
    guard monitor == nil else { return }
    let events: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
    // Pointer action: page-hover-card
    monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
      MainActor.assumeIsolated { self?.dismiss(suppress: true) }
      return event
    }
  }

  private func stopMonitor() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
  }

  /// Its window moved, changed size or screen, or closed: the card goes (the row isn't where it was).
  private func watch(_ parent: NSWindow) {
    guard parent !== watchedParent else { return }
    watchedParent = parent
    for observer in parentObservers { NotificationCenter.default.removeObserver(observer) }
    parentObservers = []
    for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                 NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
      parentObservers.append(NotificationCenter.default.addObserver(forName: name, object: parent, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.dismiss(suppress: false) }
      })
    }
  }

  // MARK: The page's picture

  /// The picture a card shows for `tab`: the one Dew kept when the page was last shown (`PagePictures`), of the page
  /// at its address now, taken in its cookie jar now; none for a private page or one on screen now (the page is right
  /// there). A picture taken before the page changed still shows: it is the page as it was last seen.
  static func picture(of tab: BrowserTab, app: AppState) -> ComebackPicture? {
    let runtime = app.runtime
    guard !runtime.isPrivate(tab), !runtime.visibleTabIDs.contains(tab.id),
          let picture = runtime.comebacks.pictures.picture(for: tab.id), picture.isOf(tab.url),
          picture.profile?.isSameJar(as: runtime.expectedProfile(for: tab)) == true,
          PageHoverCardMetrics.pictureHeight(for: picture.pointSize) != nil else { return nil }
    return picture
  }

  /// The picture `tab`'s card shows (`picture(of:)`): none while it's unloaded (`BrowserTab.isLoaded`: not made yet,
  /// restored at launch and not shown since, freed by hand or by Dew), so its card is its title and address, and a
  /// pair's unloaded page shows its icon beside the other's picture. A page loading for the first time is loaded. The
  /// screen share picker still shows an unloaded page's kept picture.
  static func cardPicture(of tab: BrowserTab, app: AppState) -> ComebackPicture? {
    tab.isLoaded ? picture(of: tab, app: app) : nil
  }

  /// The side page a main page's row shows beside it (`Workspace.attachedSide`): its card shows both.
  static func pairedSide(of tab: BrowserTab) -> BrowserTab? {
    guard !tab.displayInSideView, let workspace = tab.workspace, !workspace.isAgents else { return nil }
    return workspace.attachedSide(of: tab)
  }

  /// Starts decoding the picture just before the card shows, so it's there with the card (a pair's two).
  private func prefetchPicture(of tab: BrowserTab) {
    if let picture = Self.cardPicture(of: tab, app: app), pictures.cached(picture, of: tab.id) == nil { loadPicture(picture, of: tab) }
    if let side = Self.pairedSide(of: tab), let picture = Self.cardPicture(of: side, app: app), pictures.cached(picture, of: side.id) == nil {
      loadPicture(picture, of: side, pairedWith: tab)
    }
  }

  /// Decodes `tab`'s picture for its card; `pairedWith`: the main page whose card shows `tab` beside it.
  private func loadPicture(_ picture: ComebackPicture, of tab: BrowserTab, pairedWith main: BrowserTab? = nil) {
    let scale = parent?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    let id = tab.id
    let cardID = main?.id ?? id
    Task { @MainActor [weak self, weak tab] in
      guard let self, let image = await self.pictures.load(picture, of: id, scale: scale) else { return }
      // Still this page's card (or its pair's), and still that picture.
      guard self.shownTab?.id == cardID, let tab, Self.cardPicture(of: tab, app: self.app)?.takenAt == picture.takenAt else { return }
      let isSide = main != nil
      guard isSide ? (self.model.side === tab && self.model.sideImage == nil) : self.model.image == nil else { return }
      let set = { if isSide { self.model.sideImage = image } else { self.model.image = image } }
      if self.app.preferences.enableAnimations {
        self.fadeCardContent { set() }
      } else {
        set()
      }
    }
  }
}

// MARK: - Window

/// The card's own window: borderless, see-through, never key, clicks go through to what's under it, no window shadow
/// (the card draws its emboss's), like the tooltips' (`ToolTipWindow`). Its own class: the tooltip tests look for
/// tooltips by theirs.
final class PageHoverCardWindow: NSPanel {
  /// The page whose card it shows, where it is and whether it has a picture (read by the E2E tests).
  var tabID: UUID?
  /// The side page it shows beside it, for a pair's row.
  var sideTabID: UUID?
  var layout: PageHoverCardLayout?
  var showsPicture = false
  /// What it shows, its decoded pictures included.
  weak var model: PageHoverCardModel?

  init() {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    ignoresMouseEvents = true
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    animationBehavior = .none
    collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .transient]
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

// MARK: - Content

/// What the card shows.
@MainActor
@Observable
final class PageHoverCardModel {
  private(set) var tab: BrowserTab?
  /// The page's picture, decoded (nil until it is, and without one).
  var image: CGImage?
  /// A pair's side page, shown beside it, and its picture.
  private(set) var side: BrowserTab?
  var sideImage: CGImage?

  func set(_ tab: BrowserTab?, image: CGImage?, side: BrowserTab? = nil, sideImage: CGImage? = nil) {
    self.tab = tab
    self.image = image
    self.side = side
    self.sideImage = sideImage
  }
}

/// The card's text and picture slot for a page.
struct PageHoverCardInfo {
  /// The page's own title (the row may show the name the person gave it), else its address.
  var title: String
  /// Its site, without "www.".
  var site: String?
  /// When it was last open; none for a page on screen.
  var when: String?
  var state: PageHoverCardState?
  /// "In Work": a page on its own profile, not its workspace's (Settings › Advanced › Experimental "Per-page profiles";
  /// the top bar's tag says so too while it shows).
  var profile: String?
  /// The picture's height; nil: no picture.
  var pictureHeight: CGFloat?
  /// Under the picture until it's decoded: the page's own background then.
  var pictureBackground: RGBA?
  /// A pair's side page, beside it (`PageHoverCardController.pairedSide`): the card shows the two side by side.
  var side: Side?
  struct Side {
    var title: String
    var site: String?
    var pictureBackground: RGBA?
  }
  /// A pair's pictures' height, side by side (`PageHoverCardMetrics.splitPictureHeight`), or its icons' tiles' with no
  /// picture at all.
  var splitPictureHeight: CGFloat?
  /// Which of a pair's two pages have a picture: one without (an extension's page: Dew keeps pictures of web pages
  /// only, `PageComebacks`) shows its icon in its tile.
  var mainHasPicture = false
  var sideHasPicture = false

  @MainActor
  init(tab: BrowserTab, app: AppState, picture: ComebackPicture?, side: BrowserTab? = nil, sidePicture: ComebackPicture? = nil) {
    let live = tab.liveState
    let names = Self.names(of: tab)
    title = names.title
    site = names.site
    if let side {
      let (sideTitle, sideSite) = Self.names(of: side)
      self.side = Side(title: sideTitle, site: sideSite, pictureBackground: sidePicture?.background)
      splitPictureHeight = PageHoverCardMetrics.splitPictureHeight(for: [picture?.pointSize, sidePicture?.pointSize].compactMap { $0 })
        ?? PageHoverCardMetrics.splitIconTileHeight
      mainHasPicture = picture != nil
      sideHasPicture = sidePicture != nil
    }
    let onScreen = app.runtime.visibleTabIDs.contains(tab.id)
    when = onScreen ? nil : tab.lastAccessed.map { RelativeTime.full($0) }
    state = PageHoverCardState.of(troubled: live.isCrashed || live.trouble != nil, loadFailed: live.loadError != nil,
                                  audible: live.isAudible, muted: live.isMuted, inMiniWindow: live.miniWindowID != nil)
    profile = app.library.shownOwnProfile(of: tab).map { "In \($0.name)" }
    pictureHeight = picture.flatMap { PageHoverCardMetrics.pictureHeight(for: $0.pointSize) }
    pictureBackground = picture?.background
  }

  /// A page's own title (the row may show the name the person gave it), else its address; and its site.
  @MainActor
  static func names(of tab: BrowserTab) -> (title: String, site: String?) {
    let title: String
    if let own = tab.title.map(BrowserTab.oneLine)?.trimmingCharacters(in: .whitespaces), !own.isEmpty {
      title = own
    } else {
      title = tab.urlString.isEmpty ? tab.titleForTabRow : tab.urlString
    }
    var site: String?
    if BrowserTab.isInternal(tab.url) {
      site = "Dew"
    } else if let host = tab.url?.host(), !host.isEmpty {
      site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    } else if tab.url?.isFileURL == true {
      site = "File on this Mac"
    }
    return (title, site)
  }
}

// MARK: - Pictures

/// The last few pictures decoded for cards, at the card's size (a page's kept picture is a JPEG at the screen's pixels),
/// decoded off the main thread.
@MainActor
final class PageHoverPictureCache {
  private struct Key: Hashable {
    var id: UUID
    var takenAt: Date
  }

  private static let capacity = 4
  /// Most recently used last.
  private var images: [(key: Key, image: CGImage)] = []
  private var loading: [Key: Task<PageHoverPictureDecoder.Decoded, Never>] = [:]

  func cached(_ picture: ComebackPicture, of id: UUID) -> CGImage? {
    let key = Key(id: id, takenAt: picture.takenAt)
    guard let index = images.firstIndex(where: { $0.key == key }) else { return nil }
    let entry = images.remove(at: index)
    images.append(entry)
    return entry.image
  }

  func load(_ picture: ComebackPicture, of id: UUID, scale: CGFloat) async -> CGImage? {
    if let image = cached(picture, of: id) { return image }
    let key = Key(id: id, takenAt: picture.takenAt)
    if let task = loading[key] { return await task.value.image }
    // The longer side's pixels for the picture's width on this screen (a tall page's, past the slot's height).
    let aspect = picture.pixelSize.width > 0 ? max(1, picture.pixelSize.height / picture.pixelSize.width) : 1
    let maxPixels = Int((PageHoverCardMetrics.pictureWidth * scale * aspect).rounded(.up))
    let jpeg = picture.jpeg
    let task = Task.detached(priority: .userInitiated) { PageHoverPictureDecoder.decode(jpeg, maxPixels: maxPixels) }
    loading[key] = task
    let image = await task.value.image
    loading[key] = nil
    if let image {
      images.removeAll { $0.key.id == id }
      images.append((key, image))
      if images.count > Self.capacity { images.removeFirst(images.count - Self.capacity) }
    }
    return image
  }
}

/// Decodes a kept picture at a card's size, off the main thread.
enum PageHoverPictureDecoder {
  /// A decoded picture handed back from the decoding thread (a `CGImage` is immutable).
  struct Decoded: @unchecked Sendable { var image: CGImage? }

  nonisolated static func decode(_ jpeg: Data, maxPixels: Int) -> Decoded {
    Decoded(image: thumbnail(jpeg, maxPixels: maxPixels))
  }

  private nonisolated static func thumbnail(_ jpeg: Data, maxPixels: Int) -> CGImage? {
    guard maxPixels > 0, let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixels,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }
}
