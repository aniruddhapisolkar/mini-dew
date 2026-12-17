import AppKit
import DewCore

/// The raccoon on the "No internet!" card, in the emoji's place (`ErrorPage`): the game's own pixel art
/// (`RaccoonCardArt`), `pixel` points a game pixel (3, or 2 on a compact card), drawn with no smoothing.
///
/// Each time the card shows (in a window, not hidden, its window on screen) it plays once, on the render server (design
/// rule M1): it scampers in from the card's left edge (the run's three frames), stops and looks, rummages three times a
/// few seconds apart, then sits still; about 9 s in all, and nothing runs after. Hidden, out of its window or its window
/// covered: the moves are taken off, not paused. With Reduce Motion on or "Allow Animations" off, or with `moves` off (a
/// card too small for the game's button), it only sits (design rule M7).
///
/// It's a button: the pointing hand, a tooltip and a VoiceOver name, "Catch the Raccoon!" (`RaccoonPlayButton.title`);
/// a click plays (`action`). VoiceOver skips it while the card's button of the same name is there (`speaks`). With the pointer on it, it stands up (the game's `rac_up0`), with no motion.
@MainActor
final class RaccoonCardView: NSView {
  /// What a click does: the game, as the card's button.
  var action: (() -> Void)?
  /// Points a game pixel.
  var pixel: CGFloat = 3 {
    didSet { if pixel != oldValue { invalidateIntrinsicContentSize(); needsLayout = true } }
  }
  /// Whether it plays its moves when the card shows. Turned off (the card shrank below the game's button), moves under
  /// way come off: it sits.
  var moves = true {
    didSet { if !moves, oldValue { stop() } }
  }
  /// VoiceOver reads it as a button only when it's the card's one way in (no "Catch the Raccoon!" button beside it), so
  /// the same name isn't read twice in a row.
  var speaks = true {
    didSet { if speaks != oldValue { setAccessibilityElement(speaks) } }
  }
  /// How far left of where it rests the run starts (points): the card's left edge.
  var runFrom: CGFloat = 0

  /// The id E2E finds it by (beside the card's button's, `RaccoonGame.playButtonID`).
  static let id = "content.errorPage.raccoonGame.raccoon"
  /// The box it rests in, in game pixels: the widest and the tallest of its frames at rest (the rummage's 27 × 14).
  static let box = (width: 27, height: 14)
  /// The tallest frame (up on its hind legs) rises above the box; the layer has room for it.
  private static let reach = 20

  private let sprite = CALayer()
  private var tip: ToolTip?
  private var tracking: NSTrackingArea?
  private var hovering = false
  /// It played (or began to) since the card last showed.
  private var played = false
  /// When its moves end (media time): Core Animation drops a finished animation only at its next commit, and a card
  /// that shows nothing new makes none.
  private var movesEnd: CFTimeInterval = 0
  private var occlusion: NSObjectProtocol?
  /// The animations' keys, so `stop` takes off only its own.
  private static let framesKey = "raccoonFrames", runKey = "raccoonRun"

  private static let images: [RaccoonCardArt.Frame: CGImage] = {
    var made: [RaccoonCardArt.Frame: CGImage] = [:]
    for frame in RaccoonCardArt.Frame.allCases { made[frame] = RaccoonCardArt.image(frame) }
    return made
  }()

  /// Whether the game's art is there (it always is; the card shows its emoji otherwise).
  static var available: Bool { images.count == RaccoonCardArt.Frame.allCases.count }

  init(app: AppState) {
    super.init(frame: .zero)
    wantsLayer = true
    sprite.anchorPoint = .zero
    sprite.contentsGravity = .bottomLeft
    sprite.magnificationFilter = .nearest
    sprite.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "contentsScale": NSNull()]
    sprite.contents = Self.images[.run0]
    layer?.addSublayer(sprite)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(RaccoonPlayButton.title)
    setAccessibilityIdentifier(Self.id)
    ViewAnchors.tag(self, Self.id)
    Pointer.button(self)
    // design rule I5: an icon-only control has a tooltip; its words are the button's.
    tip = ToolTip(on: self, app: app) { [DewToolTip(RaccoonPlayButton.title)] }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var intrinsicContentSize: NSSize {
    NSSize(width: CGFloat(Self.box.width) * pixel, height: CGFloat(Self.box.height) * pixel)
  }

  /// The first click into a window that isn't key plays too, as the card's button does.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    // A game pixel is `pixel` points: the image drawn at 1 / pixel of a point a pixel, scaled up with no smoothing.
    sprite.contentsScale = 1 / pixel
    sprite.bounds = CGRect(x: 0, y: 0, width: CGFloat(Self.box.width) * pixel, height: CGFloat(Self.reach) * pixel)
    sprite.position = .zero  // its feet on the box's bottom (the view isn't flipped), its tail at the box's left
    CATransaction.commit()
  }

  // MARK: Showing

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
    occlusion = nil
    guard let window else {
      stop()
      played = false
      return
    }
    occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window,
                                                       queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.shownChanged() }
    }
    // After the card's layout (where it rests, and how far it runs in from).
    DispatchQueue.main.async { [weak self] in self?.shownChanged() }
  }

  override func viewDidHide() {
    super.viewDidHide()
    stop()
    played = false
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    shownChanged()
  }

  /// On screen: it plays, once a showing. Not: its moves come off.
  private func shownChanged() {
    guard let window, window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor else {
      stop()
      return
    }
    guard !played, moves, !hovering else { return }
    played = true
    play()
  }

  /// Whether it may move: "Allow Animations" on and Reduce Motion off (design rule M7).
  static var movesAllowed: Bool { AnimationPolicy.app.enabled && !Motion.reduceMotion }

  /// The moves, once: in, a look, three rummages, at rest.
  private func play() {
    guard Self.movesAllowed, let run0 = Self.images[.run0], let run1 = Self.images[.run1], let run2 = Self.images[.run2],
          let dig0 = Self.images[.dig0], let dig1 = Self.images[.dig1] else { return }
    // Its run is the game's (`RUN`: 0, 1, 2, 1), a frame each 0.08 s; it runs at about 400 pt a second, 0.5 to 1.2 s.
    let runTime = Motion.duration(min(1.2, max(0.5, runFrom / 400)))
    var times: [Double] = []
    var values: [CGImage] = []
    func at(_ time: Double, _ image: CGImage) { times.append(time); values.append(image) }
    let cycle = [run0, run1, run2, run1]
    var t = 0.0, i = 0
    while t < runTime { at(t, cycle[i % cycle.count]); t += 0.08; i += 1 }
    at(runTime, run0)
    // The rummage is the game's (`rac_dig0` / `rac_dig1` six times a second), a second at a time, 2.8 s apart.
    let rummages = [runTime + 1.6, runTime + 4.4, runTime + 7.2]
    for start in rummages {
      for step in 0..<6 { at(start + Double(step) / 6, step % 2 == 0 ? dig0 : dig1) }
      at(start + 1, run0)
    }
    let total = (times.last ?? 0) + 0.01
    let begin = CACurrentMediaTime() + 0.25  // after the card's spring in
    let frames = CAKeyframeAnimation(keyPath: "contents")
    frames.values = values
    frames.keyTimes = times.map { NSNumber(value: $0 / total) }
    frames.calculationMode = .discrete
    // motion: the frames keep the game's own pace (its 0.08 s run and 6 a second rummage), as a loop keeps its period
    frames.duration = total
    // motion: a wait before the moves (the card's spring in), not a move's length
    frames.beginTime = begin
    frames.fillMode = .backwards
    let runIn = CABasicAnimation(keyPath: "position.x")
    runIn.fromValue = -runFrom
    runIn.toValue = 0
    // motion: `runTime` is already at the app's length (`Motion.duration`, above)
    runIn.duration = runTime
    runIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
    // motion: the same wait as the frames'
    runIn.beginTime = begin
    runIn.fillMode = .backwards
    movesEnd = begin + total
    sprite.add(frames, forKey: Self.framesKey)
    sprite.add(runIn, forKey: Self.runKey)
  }

  /// Its moves taken off: it sits where it rests.
  private func stop() {
    sprite.removeAnimation(forKey: Self.framesKey)
    sprite.removeAnimation(forKey: Self.runKey)
    movesEnd = 0
  }

  /// Whether it's moving now (E2E: its moves end, and never start under Reduce Motion).
  var isMoving: Bool {
    CACurrentMediaTime() < movesEnd
      && (sprite.animation(forKey: Self.framesKey) != nil || sprite.animation(forKey: Self.runKey) != nil)
  }

  // MARK: Pointer

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — it stands up while the pointer is on it
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — it stands up while the pointer is on it
  override func mouseEntered(with event: NSEvent) {
    hovering = true
    stop()
    played = true
    setPose(.up0)
  }

  // Pointer action: none — back to rest
  override func mouseExited(with event: NSEvent) {
    hovering = false
    setPose(.run0)
  }

  private func setPose(_ frame: RaccoonCardArt.Frame) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    sprite.contents = Self.images[frame]
    CATransaction.commit()
  }

  // Pointer action: none — a button: a let-go on it plays
  override func mouseUp(with event: NSEvent) {
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    action?()
  }

  // Pointer action: none — a button: its click is the let-go
  override func mouseDown(with event: NSEvent) {}

  override func accessibilityPerformPress() -> Bool { action?(); return true }
}
