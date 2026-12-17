import CoreGraphics
import Foundation

/// The person taking a page back from an agent: which pages are
/// watched for the person's own use, which are paused, and when a pause ends. Pure, for the app's watch
/// (`AgentTakeoverWatch`) and `AgentPresence` to drive with what they see and the time.
///
/// - A page is watched from an agent's first input command on it (click, type, key, select, scroll) until `watchFor` after
///   its last one ends: an agent's steps come seconds apart, and the person using the page between two of them is what
///   this is for. Reading a page doesn't start a watch.
/// - On a watched page, the person's pointer moving over it, a click or scroll in it, or keys typed into it pause it. A
///   pointer that was resting there when the agent came doesn't: only movement counts.
/// - A paused page's next agent command waits until the page is the agent's again: the person hands it back (Resume
///   agent on its marker), or, for a pause only the pointer passing over made (no click, scroll or keys), the pointer has
///   been off the page for `pointerLeftFor`. A click, scroll or keys make the pause the person's until Resume agent.
///   Stopping the agent that was acting ends its pause, unless another agent waits on the page: then it's that one's.
///   A pause nobody waits on also ends `idleEndsAfter` after the person last used the page: the agent has moved on. The
///   page leaving the person's window doesn't end one: they may be fetching something to finish what they started.
/// - After Resume, moving the pointer doesn't pause the page again for `resumeGrace` (it's on its way off Resume agent,
///   often across the page); a click, scroll or keys pause at once.
public struct AgentTakeover<Key: Hashable & Sendable>: Sendable {
  public enum Input: String, Sendable, Equatable {
    case pointer, click, scroll, keys
  }

  /// Where a pointer position came from: the app's look at it (works whether or not Dew is in front), compared with its
  /// last look; or a mouse-moved event Dew got, which is movement by itself. Never one against the other.
  public enum PointerSource: Hashable, Sendable {
    case sampled, event
  }

  public struct Pause: Equatable, Sendable {
    /// The agent whose turn it is on the page.
    public var key: Key
    public var since: Date
    public var lastInput: Date
    /// What paused it.
    public var input: Input
    /// A click, scroll or keys came: only Resume agent hands it back. Else the pointer leaving does.
    public var held: Bool
    /// When the pointer was last over the page.
    public var pointerOver: Date
  }

  struct Watch: Equatable, Sendable {
    var key: Key
    var running: Int
    /// With none running: when the watch ends.
    var until: Date?
  }

  public static var watchFor: TimeInterval { 20 }
  public static var idleEndsAfter: TimeInterval { 120 }
  public static var resumeGrace: TimeInterval { 3 }
  public static var pointerLeftFor: TimeInterval { 3 }

  private(set) var watches: [UUID: Watch] = [:]
  public private(set) var pauses: [UUID: Pause] = [:]
  /// Commands waiting on each paused page, by agent.
  private(set) var waiting: [UUID: [Key: Int]] = [:]
  /// Pages handed back lately: the pointer moving doesn't pause them until then.
  private(set) var pointerQuietUntil: [UUID: Date] = [:]
  private var lastPointer: [PointerSource: CGPoint] = [:]

  public init() {}

  // MARK: The agent

  public mutating func agentBegan(on page: UUID, key: Key) {
    var watch = watches[page] ?? Watch(key: key, running: 0)
    watch.key = key
    watch.running += 1
    watch.until = nil
    watches[page] = watch
  }

  public mutating func agentEnded(on page: UUID, now: Date) {
    guard var watch = watches[page] else { return }
    watch.running = max(0, watch.running - 1)
    if watch.running == 0 { watch.until = now.addingTimeInterval(Self.watchFor) }
    watches[page] = watch
  }

  public func isWatching(_ page: UUID, now: Date) -> Bool {
    if pauses[page] != nil { return true }
    guard let watch = watches[page] else { return false }
    return watch.running > 0 || (watch.until.map { $0 > now } ?? false)
  }

  /// The pages to watch now (paused ones included: the person's use keeps a pause from ending).
  public func watched(now: Date) -> Set<UUID> {
    Set(watches.keys.filter { isWatching($0, now: now) }).union(pauses.keys)
  }

  /// Whose turn each paused page is.
  public var pausedBy: [UUID: Key] { pauses.mapValues(\.key) }

  // MARK: The person

  /// The person's click, scroll or keys on `page` (nil: not on a watched page). Returns the page when this paused it.
  @discardableResult
  public mutating func person(_ input: Input, on page: UUID?, now: Date) -> UUID? {
    guard let page else { return nil }
    if var pause = pauses[page] {
      pause.lastInput = now
      if input != .pointer { pause.held = true }
      if input == .pointer { pause.pointerOver = now }
      pauses[page] = pause
      return nil
    }
    guard isWatching(page, now: now), let watch = watches[page] else { return nil }
    pauses[page] = Pause(key: watch.key, since: now, lastInput: now, input: input, held: input != .pointer, pointerOver: now)
    return page
  }

  /// Where the pointer is (screen points) and the page under it, if any. Returns the page when its moving there paused it.
  @discardableResult
  public mutating func pointer(at location: CGPoint, over page: UUID?, now: Date, from source: PointerSource = .sampled) -> UUID? {
    let moved = source == .event || lastPointer[source].map { $0 != location } ?? false
    lastPointer[source] = location
    guard let page else { return nil }
    // Resting over a paused page keeps it the person's.
    pauses[page]?.pointerOver = now
    guard moved, (pointerQuietUntil[page].map { now >= $0 } ?? true) else { return nil }
    return person(.pointer, on: page, now: now)
  }

  /// Forgets where the pointer was: when nothing is watched, so the first look after a watch starts doesn't count as a move.
  public mutating func pointerUnknown() {
    lastPointer = [:]
  }

  // MARK: Handing back

  /// The person hands the page back (Resume agent).
  public mutating func resume(_ page: UUID, now: Date) {
    pauses[page] = nil
    pointerQuietUntil[page] = now.addingTimeInterval(Self.resumeGrace)
    // The agent's turn again: watched afresh from here, as if it had just acted.
    if var watch = watches[page], watch.running == 0 {
      watch.until = now.addingTimeInterval(Self.watchFor)
      watches[page] = watch
    }
  }

  /// The agents with `keys` were stopped (or their session ended). Their pauses end, except on a page another agent
  /// waits on, which stays paused as that one's. Returns the pages whose pause ended.
  @discardableResult
  public mutating func stopped(_ keys: Set<Key>) -> [UUID] {
    var ended: [UUID] = []
    for (page, pause) in pauses where keys.contains(pause.key) {
      if let other = (waiting[page] ?? [:]).keys.first(where: { !keys.contains($0) }) {
        pauses[page]?.key = other
      } else {
        pauses[page] = nil
        ended.append(page)
      }
    }
    return ended
  }

  /// The page closed or went out of the person's reach: whatever was on it goes.
  public mutating func forget(_ page: UUID) {
    watches[page] = nil
    pauses[page] = nil
    pointerQuietUntil[page] = nil
  }

  public mutating func beginWaiting(on page: UUID, key: Key) { waiting[page, default: [:]][key, default: 0] += 1 }

  public mutating func endWaiting(on page: UUID, key: Key) {
    let left = (waiting[page]?[key] ?? 1) - 1
    waiting[page]?[key] = left > 0 ? left : nil
    if waiting[page]?.isEmpty == true { waiting[page] = nil }
  }

  public func isWaited(on page: UUID) -> Bool { !(waiting[page] ?? [:]).isEmpty }

  /// Ends what's run out: watches past their time; pauses the pointer alone made, once it has been off the page for
  /// `pointerLeftFor`; and pauses nobody waits on that the person hasn't used for `idleEndsAfter`. Returns the pauses
  /// that ended (the page is the agent's again).
  @discardableResult
  public mutating func expire(now: Date) -> [UUID] {
    var ended: [UUID] = []
    for (page, pause) in pauses {
      let pointerLeft = !pause.held && now.timeIntervalSince(pause.pointerOver) >= Self.pointerLeftFor
      let idle = !isWaited(on: page) && (watches[page]?.running ?? 0) == 0 && now.timeIntervalSince(pause.lastInput) >= Self.idleEndsAfter
      guard pointerLeft || idle else { continue }
      pauses[page] = nil
      ended.append(page)
    }
    for (page, watch) in watches where watch.running == 0 && pauses[page] == nil && (watch.until.map { $0 <= now } ?? true) {
      watches[page] = nil
    }
    pointerQuietUntil = pointerQuietUntil.filter { $0.value > now }
    return ended
  }
}

/// Where the agent's pointer and the element it acts on go over a page (`AgentCursorOverlay`), from what the page says
/// in CSS pixels: page zoom and pinch zoom taken out, so the drawing lands on the element whatever the zoom.
public enum AgentCursorGeometry {
  /// What the page said about the element (`DewCommands.cursorTargetScript`).
  public struct PageFacts: Equatable, Sendable {
    /// The element's box in the top document's layout viewport (CSS pixels, frame offsets added); nil: no box to show
    /// (inside a frame Dew can't see into, or the element is most of the page).
    public var rect: CGRect?
    /// The click's point, same space.
    public var point: CGPoint?
    /// `innerWidth`: the layout viewport's width in CSS pixels.
    public var innerWidth: Double
    /// `visualViewport`: pinch zoom's scale and where the visible part starts.
    public var visualScale: Double
    public var visualOffset: CGPoint
    /// Where the page itself is in its view (points, top left origin) when it doesn't fill it: DevTools docked beside it.
    /// Nil: the page is the whole view.
    public var pageFrame: CGRect?

    public init(rect: CGRect?, point: CGPoint?, innerWidth: Double, visualScale: Double = 1, visualOffset: CGPoint = .zero,
                pageFrame: CGRect? = nil) {
      self.rect = rect; self.point = point; self.innerWidth = innerWidth; self.visualScale = visualScale; self.visualOffset = visualOffset
      self.pageFrame = pageFrame
    }

    public init?(json: [String: Any]) {
      func number(_ key: String) -> Double? { (json[key] as? NSNumber)?.doubleValue }
      guard let width = number("iw"), width > 0 else { return nil }
      var rect: CGRect?
      if let r = json["rect"] as? [NSNumber], r.count == 4 {
        rect = CGRect(x: r[0].doubleValue, y: r[1].doubleValue, width: r[2].doubleValue, height: r[3].doubleValue)
      }
      var point: CGPoint?
      if let p = json["point"] as? [NSNumber], p.count == 2 { point = CGPoint(x: p[0].doubleValue, y: p[1].doubleValue) }
      self.init(rect: rect, point: point, innerWidth: width, visualScale: number("vs") ?? 1,
                visualOffset: CGPoint(x: number("vx") ?? 0, y: number("vy") ?? 0))
    }
  }

  /// How much of the visible page a box may cover and still be shown: a box round most of the page says nothing.
  public static let largestShare = 0.6

  /// CSS pixels → points of the page's view (`viewWidth` wide, top left origin): the page fills it, or is at its
  /// `pageFrame` in it.
  public static func viewPoint(_ p: CGPoint, facts: PageFacts, viewWidth: Double) -> CGPoint {
    let page = facts.pageFrame ?? CGRect(x: 0, y: 0, width: viewWidth, height: 0)
    let zoom = page.width / facts.innerWidth * facts.visualScale
    return CGPoint(x: page.minX + (p.x - facts.visualOffset.x) * zoom, y: page.minY + (p.y - facts.visualOffset.y) * zoom)
  }

  public static func viewRect(_ r: CGRect, facts: PageFacts, viewWidth: Double) -> CGRect {
    let origin = viewPoint(r.origin, facts: facts, viewWidth: viewWidth)
    let zoom = Double(facts.pageFrame?.width ?? CGFloat(viewWidth)) / facts.innerWidth * facts.visualScale
    return CGRect(x: origin.x, y: origin.y, width: r.width * zoom, height: r.height * zoom)
  }

  /// The highlight's box in the view, or nil: none, empty, out of view, or most of the view.
  public static func highlight(_ facts: PageFacts, viewSize: CGSize) -> CGRect? {
    guard let rect = facts.rect, rect.width >= 1, rect.height >= 1, viewSize.width > 0, viewSize.height > 0 else { return nil }
    let box = viewRect(rect, facts: facts, viewWidth: viewSize.width)
    let seen = box.intersection(CGRect(origin: .zero, size: viewSize))
    guard !seen.isNull, seen.width >= 1, seen.height >= 1 else { return nil }
    guard seen.width * seen.height <= largestShare * viewSize.width * viewSize.height else { return nil }
    return box
  }
}
