import AppKit
import DewCore
import ImageIO
import WebKit

/// Catch the Raccoon outside its page, an experiment: the raccoons grab tabs from the sidebar and steal them, in colors
/// close to the sidebar's so they're harder to see, and the flashlight works on the sidebar too, to scare them off.
/// While the game is on screen with the sidebar's rows as its tabs (the window is in the Dark theme then,
/// `AppState.raccoonNight`):
/// - the rest of the window is a little darker still (a veil over everything but the game), with a round light where
///   the pointer is;
/// - the game's own pixel raccoons come to a page's row in the sidebar, from behind the game's page, from the window's
///   far edge or down the gutter by the game's page from the window's top, to be there just as the game has them take
///   the tab, lift it and go back the way they came with it: behind the game's page (and on its board again), off by
///   the far edge, or up the gutter and over the window's top. Their legs move only as far as they do, and they stand
///   at the row only for a moment's reach. A raccoon out here is never drawn in full: a faint shape and its glowing
///   eyes, the shape a little clearer in the light;
/// - the light held on a raccoon out there finds it, as the light on the board does (`__raccoonScare`);
/// - the game is told which rows are on screen (`__raccoonRows`), so a raccoon only goes for a tab that can be seen.
///
/// A layer-backed view beside the window's root hosting view, as the toast layer is (`ToastLayer.install`): it draws
/// over the sidebar, the pages and the game's web view and takes no clicks (`hitTest` is nil), so the sidebar still
/// works under it. It reads the rows' places from the sidebar's table (`UIAnchors`), so it is the same with Classic
/// sidebar on or off. The game owns what is stolen (`TabLiveState.takenByRaccoon`, the row's look); this only shows it,
/// and gives up rather than be wrong: with no sprites, a row that isn't on screen, Reduce Motion or animations off, no
/// raccoon runs (the rows still turn to trash).
@MainActor
final class RaccoonLayerView: NSView {
  /// Puts the layer right above `anchor` (or `content`, the window's root hosting view), on `content`'s frame.
  static func install(above content: NSView, relativeTo anchor: NSView? = nil, app: AppState) -> RaccoonLayerView? {
    guard let frameView = content.superview else { return nil }
    let view = RaccoonLayerView(frame: content.frame)
    view.app = app
    view.wantsLayer = true
    view.autoresizingMask = [.width, .height]
    frameView.addSubview(view, positioned: .above, relativeTo: anchor ?? content)
    app.raccoonLayer = view
    return view
  }

  /// A raccoon out for one page's row.
  @MainActor private final class Runner {
    enum Phase { case out, reach, back }
    /// Where it comes from and goes back to: behind the game's page, the window's far edge, or over the window's top
    /// (down the gutter by the game's page, and up it again).
    enum Door { case game, edge, top }
    var phase = Phase.out
    var began: CFTimeInterval
    /// When the game has it take the tab, as the game last said (it is asked again as the raccoon goes: the game's clock
    /// can run slow, or stop). It walks in to be at the row a reach before that; until the game has said, it waits at
    /// its door, out of sight.
    var grabAt: CFTimeInterval?
    var asked: CFTimeInterval
    /// How far along its way it is: 0 at its door, 1 at its place by the row.
    var along: CGFloat = 0
    /// Where it was on its way, and how far its reach had it off its place, when it turned back.
    var turnedAt: CGFloat = 1
    var sway: CGFloat = 0
    /// Where it last was and how far it has gone (points): its legs move by the distance, never on the spot.
    var last: CGPoint?
    var walked: CGFloat = 0
    /// It has the row's tab (it runs off with it over its head), and since when (the tab is lifted off the row).
    var carrying = false
    var lifted: CFTimeInterval?
    /// How long the light has been on it, and whether that found it (the game was told).
    var lit: CFTimeInterval = 0
    var found = false
    /// Where it is (this view's coordinates), for the light.
    var at = CGPoint.zero
    /// Which of the game's tabs the page is (its picture).
    let index: Int
    let door: Door
    /// Its shape, white and faint over the sidebar (`shade`, cut out by `cut`), and its eyes.
    let shade = CALayer()
    let cut = CALayer()
    let eyes = CALayer()
    let tab = CALayer()

    var layers: [CALayer] { [shade, eyes, tab] }

    init(index: Int, door: Door, began: CFTimeInterval) {
      self.index = index
      self.door = door
      self.began = began
      asked = began
      for layer in [shade, cut, eyes, tab] {
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .nearest
        layer.anchorPoint = CGPoint(x: 0.5, y: 0)
      }
      cut.anchorPoint = .zero
      shade.mask = cut
      tab.isHidden = true
    }

    /// Back to its door from where it is now (no jump from a reach, or from a way it had not finished).
    func turnBack(_ now: CFTimeInterval) {
      guard phase != .back else { return }
      turnedAt = phase == .reach ? 1 : along
      phase = .back
      began = now
    }

    func carry(_ on: Bool, _ now: CFTimeInterval) {
      if on, !carrying { lifted = now }
      carrying = on
    }
  }

  private weak var app: AppState?
  private weak var game: WKWebView?
  /// The pages the game's tabs are named after, in the game's order.
  private var pages: [UUID] = []
  private var sprites: RaccoonSprites?
  private var runners: [UUID: Runner] = [:]
  private var taken: Set<UUID> = []
  /// What the game last said of its raids (`update`), and those whose raccoon went because its row was out of sight
  /// for a moment: it is sent out again if the row is back while the game still has it out (`tellRows`).
  private var raid: Set<UUID> = [], fromEdge: Set<UUID> = [], fromTop: Set<UUID> = []
  private var indexes: [UUID: Int] = [:]
  private var rowLost: Set<UUID> = []
  private var link: CADisplayLink?
  private var lastTick: CFTimeInterval = 0
  /// The dark over everything but the game and the light.
  private let veil = CAShapeLayer()
  /// Where the raccoons are drawn: the window up to the game's page, so its edge hides one that goes behind it.
  private let den = CALayer()
  /// The pointer, in this view; nil outside the window.
  private var pointer: CGPoint?
  private var watch: Timer?
  private var watchTicks = 0
  /// The rows-on-screen mask the game was last told; -1 before the first.
  private var rowsTold = -1

  /// Points per sprite pixel at a row (the sidebar's rows are about two sprites high).
  private static let scale: CGFloat = 2
  /// The light outside the game: its radius, and how long it must stay on a raccoon to find it (the game's hold).
  private static let lightRadius: CGFloat = 64
  private static let hold: CFTimeInterval = 0.45
  /// A raccoon's walk in: it sets out `walkIn` before it must be at the row (it waits at its door till then), goes no
  /// quicker than the whole way in `walkInLeast` and no slower than in `walkInMost`, and stands at the row for `reach`
  /// before it has the tab. The game's fastest raid has the tab 0.9 s after it set out, its slowest 1.7 s. One that comes
  /// down the gutter has further to go, so it sets out `climbIn` before.
  private static let walkIn: CFTimeInterval = 1.0
  private static let climbIn: CFTimeInterval = 1.4
  private static let walkInLeast: CFTimeInterval = 0.45
  private static let walkInMost: CFTimeInterval = 1.6
  private static let reach: CFTimeInterval = 0.3
  /// How long a raccoon waits at its door for the game to say when it has the tab, before it goes by the fastest raid;
  /// and how often the game is asked again while it is on its way.
  private static let planWait: CFTimeInterval = 0.2
  private static let askEvery: CFTimeInterval = 0.25
  /// How it looks out here, never in full: its shape (white, this strong, over whatever the sidebar is; in the light
  /// a little stronger, and the veil is off it there) with its eyes, and the tab it carries.
  private static let shapeStrength: (dark: CGFloat, lit: CGFloat) = (0.07, 0.12)
  private static let tabStrength: (dark: Float, lit: Float) = (0.2, 0.5)
  /// Points a raccoon goes per frame of its walk and of its carry (the game's own strides, at `scale`).
  private static let stride: (run: CGFloat, carry: CGFloat) = (5 * scale, 6 * scale)
  /// On the gutter: a frame of its climb every `climbStride` points, and no more than `climbFrames` on the whole way (a
  /// low row is a long way in the same time: it slides, its paws do not blur).
  private static let climbStride: CGFloat = 6 * scale
  private static let climbFrames: CGFloat = 8

  /// E2E: raccoons out now; the window is veiled; the mask the game was told; the light held on a page's raccoon.
  var runnerCount: Int { runners.count }
  var isDark: Bool { game != nil && !veil.isHidden }
  var rowsOnScreen: Int { rowsTold }
  var e2eLightOn: UUID?

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    if game != nil { drawVeil() }
  }

  /// The game is on screen with the sidebar's rows as its tabs: the window gets darker around it, and its raccoons may
  /// come out. `sprites` nil: none to be had, so none runs.
  func begin(game: WKWebView, pages: [UUID], sprites: RaccoonSprites?) {
    end()
    self.game = game
    self.pages = pages
    self.sprites = sprites
    if veil.superlayer == nil {
      // On top of the Dark theme: enough that the light shows, and a raccoon in the sidebar's color is easy to miss.
      veil.fillColor = NSColor.black.withAlphaComponent(0.4).cgColor
      veil.zPosition = 10   // over the raccoons: they are seen well only in the light
      layer?.addSublayer(veil)
    }
    veil.isHidden = false
    drawVeil()
    tellRows()
    // The pointer and the rows are looked at 30 and 6 times a second while the game is on screen (this view takes no
    // mouse events of its own, and a row can scroll away at any time).
    let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.look() }
    }
    RunLoop.main.add(timer, forMode: .common)
    watch = timer
  }

  /// The game is gone (its page closed, left, or it failed): the window is itself again and no raccoon is out.
  func end() {
    watch?.invalidate()
    watch = nil
    clearRunners()
    veil.isHidden = true
    game = nil
    pages = []
    sprites = nil
    taken = []
    raid = []
    fromEdge = []
    fromTop = []
    indexes = [:]
    rowLost = []
    pointer = nil
    rowsTold = -1
    e2eLightOn = nil
  }

  /// What the game says now: the pages a raccoon is out at the sidebar for (`raid`; `fromEdge`, `fromTop`: those whose
  /// raccoon came from the window's far edge, or down from its top), the pages whose tab a raccoon has (`taken`), and
  /// which of the game's tabs each page is.
  func update(raid: Set<UUID>, fromEdge: Set<UUID>, fromTop: Set<UUID>, taken: Set<UUID>, indexes: [UUID: Int]) {
    let newlyTaken = taken.subtracting(self.taken)
    self.taken = taken
    self.raid = raid
    self.fromEdge = fromEdge
    self.fromTop = fromTop
    self.indexes = indexes
    rowLost.formIntersection(raid)
    // Nothing is taken from a row that is not in sight. The game only sends a raccoon for a row it was told is on
    // screen, and one gives up when its row goes; a row that went in the instant before the grab is caught here: the
    // game puts the tab back (`__raccoonDrop`).
    if let game, let window {
      for page in newlyTaken {
        guard let index = indexes[page], RaccoonRows.onScreen(page, in: window) == nil else { continue }
        game.evaluateJavaScript("typeof window.__raccoonDrop === 'function' && window.__raccoonDrop(\(index)); 0", completionHandler: nil)
      }
    }
    guard game != nil, sprites != nil, !Motion.reduceMotion, Motion.animationsAllowed, app?.showsWelcomeCard != true else {
      clearRunners()
      return
    }
    let now = CACurrentMediaTime()
    for page in raid where runners[page] == nil { sendRunner(to: page, now) }
    for (page, runner) in runners {
      if taken.contains(page) {
        // It has the tab: off with it (also when its raid was told over a moment before).
        runner.carry(true, now)
        runner.turnBack(now)
      } else {
        // The tab is not (or no longer) its: it was found with it, or the raid is off. Off empty-handed.
        runner.carry(false, now)
        if !raid.contains(page) { runner.turnBack(now) }
      }
    }
    // A tab taken with no raccoon seen at its row (the row came on screen late): one runs to the game from the row with it.
    for page in newlyTaken where runners[page] == nil {
      guard let index = indexes[page] else { continue }
      let runner = Runner(index: index, door: .game, began: now)
      runner.along = 1
      runner.carry(true, now)
      runner.turnBack(now)
      add(runner, for: page)
    }
    if !runners.isEmpty { start() }
  }

  /// A raccoon sets out for a page's row, by the door the game said.
  private func sendRunner(to page: UUID, _ now: CFTimeInterval) {
    guard let index = indexes[page] else { return }
    let runner = Runner(index: index, door: fromTop.contains(page) ? .top : fromEdge.contains(page) ? .edge : .game, began: now)
    add(runner, for: page)
    askGrab(runner, now)
  }

  /// Asks the game when the raccoon it has out for this runner's tab takes it (`__raccoonGrabIn`: seconds from now; under
  /// 0 when it has it already or is not out): the runner walks in to be at the row just then.
  private func askGrab(_ runner: Runner, _ now: CFTimeInterval) {
    runner.asked = now
    game?.evaluateJavaScript("typeof window.__raccoonGrabIn === 'function' ? window.__raccoonGrabIn(\(runner.index)) : -1") { [weak runner] value, _ in
      MainActor.assumeIsolated {
        guard let runner, let seconds = (value as? NSNumber)?.doubleValue, seconds.isFinite, seconds >= 0 else { return }
        runner.grabAt = CACurrentMediaTime() + min(4, seconds)
      }
    }
  }

  private func clearRunners() {
    for runner in runners.values { runner.layers.forEach { $0.removeFromSuperlayer() } }
    runners.removeAll()
    link?.invalidate()
    link = nil
  }

  private func add(_ runner: Runner, for page: UUID) {
    if den.superlayer == nil {
      den.masksToBounds = true
      layer?.addSublayer(den)
    }
    runner.layers.forEach { den.addSublayer($0) }
    runners[page] = runner
  }

  private func remove(_ page: UUID) {
    guard let runner = runners.removeValue(forKey: page) else { return }
    runner.layers.forEach { $0.removeFromSuperlayer() }
  }

  private func start() {
    guard link == nil else { return }
    lastTick = CACurrentMediaTime()
    let link = displayLink(target: self, selector: #selector(tick(_:)))
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  // MARK: The dark, the light and the rows

  /// The game's page area in this view (its web view), nil when it isn't in this window.
  private func gameRect() -> CGRect? {
    guard let game, game.window === window, window != nil else { return nil }
    let rect = convert(game.bounds, from: game)
    return rect.width > 0 && rect.height > 0 ? rect : nil
  }

  /// The pointer's place, the rows on screen: looked at while the game is on screen.
  private func look() {
    guard game != nil, let window, e2eLightOn == nil else { return }
    let inWindow = window.mouseLocationOutsideOfEventStream
    let point = window.isKeyWindow && window.contentView?.frame.contains(inWindow) == true ? convert(inWindow, from: nil) : nil
    if point != pointer {
      pointer = point
      drawVeil()
    }
    watchTicks += 1
    if watchTicks % 5 == 0 { tellRows() }
  }

  /// Darker over the whole window but the game's page and a round light at the pointer (none over the game: it has its own).
  private func drawVeil() {
    guard let hole = gameRect() else { veil.path = CGPath(rect: bounds, transform: nil); return }
    var lit = CGPath(roundedRect: hole, cornerWidth: 10, cornerHeight: 10, transform: nil)
    if let pointer, !hole.contains(pointer) {
      let r = Self.lightRadius
      lit = lit.union(CGPath(ellipseIn: CGRect(x: pointer.x - r, y: pointer.y - r, width: 2 * r, height: 2 * r), transform: nil))
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    veil.frame = bounds
    veil.path = CGPath(rect: bounds, transform: nil).subtracting(lit)
    CATransaction.commit()
  }

  /// Whether most of a page's row is on screen in the sidebar (`RaccoonRows.onScreen`).
  private func rowOnScreen(_ page: UUID) -> Bool {
    window.map { RaccoonRows.onScreen(page, in: $0) != nil } ?? false
  }

  /// Which of the game's tabs' rows are on screen now, a bit a tab (also E2E).
  func rowsOnScreenNow() -> Int {
    var mask = 0
    for (index, page) in pages.enumerated() where index < RaccoonGame.tabCount && rowOnScreen(page) { mask |= 1 << index }
    return mask
  }

  /// Tells the game which of its tabs' rows are on screen, when that changed.
  private func tellRows() {
    guard let game else { return }
    let mask = rowsOnScreenNow()
    // A raccoon that went because its row was out of sight for a moment: out again, the row back in sight and the game
    // still having it out (it gives up there itself once it hears the row is gone).
    if sprites != nil, !Motion.reduceMotion, Motion.animationsAllowed, app?.showsWelcomeCard != true {
      for page in rowLost where runners[page] == nil && raid.contains(page) && !taken.contains(page) && rowOnScreen(page) {
        rowLost.remove(page)
        sendRunner(to: page, CACurrentMediaTime())
        start()
      }
    }
    guard mask != rowsTold else { return }
    rowsTold = mask
    game.evaluateJavaScript("typeof window.__raccoonRows === 'function' && window.__raccoonRows(\(mask)); 0", completionHandler: nil)
  }

  // MARK: The raccoons

  /// A page's row in this view: its left and right ends and where a raccoon's feet stand on it; nil when it isn't on screen.
  private func rowSpan(_ page: UUID) -> (minX: CGFloat, maxX: CGFloat, y: CGFloat)? {
    guard let window, let row = RaccoonRows.onScreen(page, in: window) else { return nil }
    let low = convert(CGPoint(x: row.minX, y: row.minY + 3), from: nil), high = convert(CGPoint(x: row.maxX, y: row.minY + 3), from: nil)
    return (min(low.x, high.x), max(low.x, high.x), low.y)
  }

  @objc private func tick(_ link: CADisplayLink) {
    guard let sprites, let gamePage = gameRect() else { clearRunners(); return }
    let now = CACurrentMediaTime()
    let passed = min(0.1, max(0, now - lastTick))
    lastTick = now
    // The way to the row is timed by the game (`askGrab`): at the row a reach before the game has it take the tab. The
    // way back is the game's own time too (`sprites.back`, `edgeBack`): its raccoon is on the board again, or the tab is
    // gone, the moment this one is at its door.
    let lift = Motion.duration(0.16)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    // The raccoons are seen up to the game's page: one comes out from behind its edge and goes back behind it.
    den.frame = CGRect(x: 0, y: 0, width: gamePage.minX, height: bounds.height)
    for (page, runner) in runners {
      guard let row = rowSpan(page) else {
        remove(page)
        if raid.contains(page) { rowLost.insert(page) }
        continue
      }
      // Its door and its place by the row. From the game or the far edge the door is at the row's own height (behind the
      // game's page, or past the window's edge) and its place the near part of the row: it walks in level along the row,
      // and out the same way. From the top its door is over the window's top and its place the row's height, both on
      // the gutter, by the game's page: it comes straight down, reaches over to the row, and goes straight up again.
      let climbs = runner.door == .top
      let door: CGPoint, stand: CGPoint
      switch runner.door {
      case .game:
        door = CGPoint(x: den.frame.maxX + 20, y: row.y)
        stand = CGPoint(x: row.minX + (row.maxX - row.minX) * 0.64, y: row.y)
      case .edge:
        door = CGPoint(x: -24, y: row.y)
        stand = CGPoint(x: row.minX + (row.maxX - row.minX) * 0.36, y: row.y)
      case .top:
        let x = den.frame.maxX - CGFloat(sprites.shape.climb[0].width) * Self.scale / 2 - 1
        door = CGPoint(x: x, y: bounds.maxY + 4)
        stand = CGPoint(x: x, y: row.y)
      }
      let age = now - runner.began
      var sway: CGFloat = 0
      var toDoor = false
      switch runner.phase {
      case .out:
        if now - runner.asked >= Self.askEvery { askGrab(runner, now) }
        // The game has not said when it takes the tab (an older page, or it is slow to answer): as on its fastest raid.
        if runner.grabAt == nil, age >= Self.planWait { runner.grabAt = runner.began + Self.walkInLeast + Self.reach }
        guard let grabAt = runner.grabAt else { break }
        // It waits at its door, then goes the way that is left in the time that is left, at a walk's pace (no dash, no
        // crawl), a little slower over its last steps.
        let left = grabAt - Self.reach - now, way = 1 - Double(runner.along)
        if runner.along == 0, left > Motion.duration(climbs ? Self.climbIn : Self.walkIn) { break }
        let pace = min(1 / Motion.duration(Self.walkInLeast), max(1 / Self.walkInMost, way / max(left, 0.001)))
        runner.along = min(1, runner.along + CGFloat(pace * min(1, 0.4 + 0.6 * way / 0.25) * passed))
        if runner.along >= 1 { runner.phase = .reach; runner.began = now }
      case .reach:
        // motion: its reach for the tab, standing: one slow pull at the row and back, again while it must wait
        runner.along = 1
        sway = CGFloat(1 - cos(age * 2 * .pi / 0.4)) * 0.75 * (door.x > stand.x ? 1 : -1)
        runner.sway = sway
      case .back:
        let t = min(1, age / (climbs ? sprites.topBack : runner.door == .edge ? sprites.edgeBack : sprites.back))
        runner.along = runner.turnedAt * CGFloat(Self.steady(1 - t, slowing: 0.25))   // quickly up to its running pace
        sway = runner.sway * CGFloat(max(0, 1 - t * 8))
        toDoor = true
        if t >= 1 { remove(page); continue }
      }
      let spot = CGPoint(x: door.x + (stand.x - door.x) * runner.along, y: door.y + (stand.y - door.y) * runner.along)
      let point = CGPoint(x: spot.x + sway, y: spot.y)
      let size = Self.scale
      let facesLeft = !climbs && (door.x > stand.x) != toDoor
      // Its legs go by how far it went: a frame a stride, and none while it stands.
      runner.walked += runner.last.map { hypot(spot.x - $0.x, spot.y - $0.y) } ?? 0
      runner.last = spot
      let carrying = runner.carrying
      let standing = runner.phase == .reach
      let stride = climbs ? max(Self.climbStride, abs(door.y - stand.y) / Self.climbFrames) : carrying ? Self.stride.carry : Self.stride.run
      let step = Int(runner.walked / stride)
      let frame: (RaccoonSprites.Frames) -> CGImage = { set in
        // On the gutter it holds on as on the game's pipes, with the tab too (over its head, as on the pipe).
        if climbs { return set.climb[standing ? 0 : step % set.climb.count] }
        return carrying ? set.carry[step % set.carry.count] : set.run[standing ? 1 : [0, 1, 2, 1][step % 4]]
      }
      let image = frame(sprites.shape)
      let height = CGFloat(image.height) * size
      runner.at = CGPoint(x: point.x, y: point.y + height / 2)
      shine(on: runner, page: page, for: passed)
      // Never in full out here: its faint shape and its eyes, the shape a little clearer in the light.
      let inLight = pointer.map { hypot($0.x - runner.at.x, $0.y - runner.at.y) <= Self.lightRadius } == true
      self.place(runner.eyes, frame(sprites.eyes), at: point, scale: size, flipped: facesLeft)
      self.place(runner.shade, nil, size: image, at: point, scale: size, flipped: facesLeft)
      runner.cut.contents = image
      runner.cut.frame = runner.shade.bounds
      runner.shade.backgroundColor = NSColor.white.withAlphaComponent(inLight ? Self.shapeStrength.lit : Self.shapeStrength.dark).cgColor
      if carrying, runner.index < sprites.tabs.count, let tab = sprites.tabs[runner.index] {
        // The tab comes up off the row to over its head as it is picked up.
        let up = runner.lifted.map { CGFloat(min(1, (now - $0) / lift)) } ?? 1, raised = 1 - (1 - up) * (1 - up)
        self.place(runner.tab, tab, at: CGPoint(x: point.x, y: point.y + 6 + (height - 5) * raised), scale: size, flipped: false)
        runner.tab.isHidden = false
        runner.tab.opacity = (inLight ? Self.tabStrength.lit : Self.tabStrength.dark) * Float(up)
      } else {
        runner.tab.isHidden = true
      }
    }
    CATransaction.commit()
    if runners.isEmpty {
      self.link?.invalidate()
      self.link = nil
    }
  }

  /// A way gone at one pace that slows to a stop over its last `slowing` part: how far along (0 to 1) at time `t` (0 to
  /// 1). Read backwards (`1 - steady(1 - t)`, which is what a way back from 1 to 0 does) it starts from a standstill.
  private static func steady(_ t: Double, slowing: Double) -> Double {
    let pace = 1 / (1 - slowing / 2)
    return t <= 1 - slowing ? t * pace : 1 - pace * (1 - t) * (1 - t) / (2 * slowing)
  }

  /// The light on a raccoon out at a row: held on it for the game's hold, it is found. The game is told
  /// (`__raccoonScare`) and takes it from there: the raid is off, and a tab it already had comes back.
  private func shine(on runner: Runner, page: UUID, for passed: CFTimeInterval) {
    if e2eLightOn == page, pointer != runner.at {
      pointer = runner.at
      drawVeil()
    }
    guard !runner.found else { return }
    let lit = pointer.map { hypot($0.x - runner.at.x, $0.y - runner.at.y) <= Self.lightRadius } == true
    runner.lit = lit ? runner.lit + passed : max(0, runner.lit - 2 * passed)
    guard runner.lit >= Self.hold else { return }
    // Found only if the game says so (it finds none while it is paused): else the light has to be held on it again.
    runner.lit = 0
    game?.evaluateJavaScript("typeof window.__raccoonScare === 'function' && window.__raccoonScare(\(runner.index)) === true") { [weak runner] value, _ in
      MainActor.assumeIsolated { if (value as? Bool) == true { runner?.found = true } }
    }
  }

  /// A sprite layer standing on `point` (its bottom middle); `image` nil: only its size, taken from `size`.
  private func place(_ layer: CALayer, _ image: CGImage?, size: CGImage? = nil, at point: CGPoint, scale: CGFloat, flipped: Bool) {
    guard let shape = image ?? size else { return }
    if let image { layer.contents = image }
    layer.bounds = CGRect(x: 0, y: 0, width: CGFloat(shape.width) * scale, height: CGFloat(shape.height) * scale)
    layer.position = CGPoint(x: point.x.rounded(), y: point.y.rounded())
    layer.setAffineTransform(flipped ? CGAffineTransform(scaleX: -1, y: 1) : .identity)
  }
}

/// Which rows of the sidebar a game may play for: the one test of "on screen", for the game's tabs when they are dealt
/// (`RaccoonTabs`) and for what the game is told while it runs (`RaccoonLayerView.tellRows`), so a raccoon only grabs
/// from the visible part of the sidebar.
@MainActor
enum RaccoonRows {
  /// Where a page's row is in `window` when most of it (three fifths of its height) is in sight in the sidebar's list:
  /// not with a hidden sidebar, a row scrolled away or one in a closed folder (`UIAnchors.visibleFrame`), nor one gone
  /// under a section's label stuck on the list's top edge, where the list hides its pages
  /// (`TabListContainerView.pagesArea`).
  static func onScreen(_ page: UUID, in window: NSWindow) -> NSRect? {
    let id = "tabRow.row.\(page.uuidString)"
    guard var seen = UIAnchors.visibleFrame(id, in: window), let whole = UIAnchors.frame(id, in: window) else { return nil }
    if let scroll = UIAnchors.tagged(id, in: window)?.view.enclosingScrollView,
       let area = (scroll.superview as? TabListContainerView)?.pagesArea(of: scroll) {
      seen = seen.intersection(area)
    }
    guard !seen.isNull, seen.height >= whole.height * 0.6 else { return nil }
    return seen
  }
}

/// The game's own sprites as images, read once from its page (`window.__raccoonSprites()`, JSON text). The run (three),
/// carry (two) and climb (two) frames two ways: as one flat shape (`shape`) and as only what glows (`eyes`); and `tabs`, one picture per tab, "" for a tab that isn't one of Dew's pages. Dew's own bundled
/// page drew them, but they come from a web process, so each is checked on arrival: a PNG data URL of a bounded length
/// that decodes to a small image. Anything else and there are no sprites (no raccoon runs; the rows still turn to trash).
struct RaccoonSprites {
  struct Frames {
    let run: [CGImage]
    let carry: [CGImage]
    let climb: [CGImage]

    init?(_ object: [String: Any]) {
      guard let run = object["run"] as? [String], let carry = object["carry"] as? [String], let climb = object["climb"] as? [String],
            run.count == 3, carry.count == 2, climb.count == 2 else { return nil }
      let runImages = run.compactMap(RaccoonSprites.image), carryImages = carry.compactMap(RaccoonSprites.image)
      let climbImages = climb.compactMap(RaccoonSprites.image)
      guard runImages.count == 3, carryImages.count == 2, climbImages.count == 2 else { return nil }
      self.run = runImages
      self.carry = carryImages
      self.climb = climbImages
    }
  }

  let shape: Frames
  let eyes: Frames
  let tabs: [CGImage?]
  /// The seconds between a raccoon having a tab and its being back on the board (`back`), gone by the window's far
  /// edge (`edgeBack`) or gone over its top (`topBack`): how long Dew's raccoon takes from the row to its door. The
  /// page's own, kept within 0.2 to 2 s.
  let back: Double
  let edgeBack: Double
  let topBack: Double

  /// What Dew asks the page (always a string).
  static let script = "typeof window.__raccoonSprites === 'function' ? window.__raccoonSprites() : ''"

  init?(json: Any?) {
    guard let text = json as? String, text.utf8.count <= 64_000,
          let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
          let shapeObject = object["shape"] as? [String: Any], let shape = Frames(shapeObject),
          let eyesObject = object["eyes"] as? [String: Any], let eyes = Frames(eyesObject) else { return nil }
    self.shape = shape
    self.eyes = eyes
    let tabURLs = (object["tabs"] as? [String]) ?? []
    tabs = tabURLs[..<min(tabURLs.count, RaccoonGame.tabCount)].map(RaccoonSprites.image)
    let seconds: (String, Double) -> Double = { key, fallback in
      guard let value = object[key] as? Double, value.isFinite else { return fallback }
      return min(2, max(0.2, value))
    }
    back = seconds("back", 0.45)
    edgeBack = seconds("edgeBack", 0.6)
    topBack = seconds("topBack", 1)
  }

  /// A PNG data URL of at most 12,000 characters that decodes to an image of at most 128x64 px, else nil.
  static func image(_ url: String) -> CGImage? {
    let prefix = "data:image/png;base64,"
    guard url.hasPrefix(prefix), url.utf8.count <= 12_000, let data = Data(base64Encoded: String(url.dropFirst(prefix.count))),
          data.starts(with: [0x89, 0x50, 0x4E, 0x47]),
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width > 0, image.width <= 128,
          image.height > 0, image.height <= 64 else { return nil }
    return image
  }
}
