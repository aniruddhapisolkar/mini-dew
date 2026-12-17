import CoreGraphics
import Foundation

/// Automatic Picture in Picture (Settings › Pages & Links › Pages), as plain values: when a video with sound plays on a
/// page the person leaves, its video floats; when they come back to the page, the window Dew opened closes and the video
/// plays on in the page.
///
/// A page goes out of sight in one of two ways (`Leave`):
/// - **In Dew** (`.page`): a window that showed it stops showing it while the window stays open: another page or
///   workspace in its pane, the window minimized (a mini-window too). It floats `delay` later.
/// - **Out of sight** (`.sight`): still shown, its window can't be seen any more (fully covered, on another desktop,
///   behind another app's full screen, Dew hidden), or, with another app in front, other apps' windows cover
///   `coveredShare` of the video. It floats `sightDelay` later, so ⌘-Tab away and straight back floats nothing.
/// Closing the page, its window or Dew, a mini-window ending, the account switching, and the page going into
/// a mini-window, Peek, a split pane or full screen (still shown) never count. The video floats if the page is still out
/// of sight when it's due and still `qualifies`, and only while no Picture in Picture is open anywhere: one already
/// floating, Dew's or the person's, stays.
/// Coming back closes only a window Dew opened (`opened`), never one the person opened: one opened in Dew when the page is
/// in sight again, one opened out of sight when the person is back with it (`back`: Dew in front, the page shown in a
/// window that can be seen), so another app's window moving off doesn't close it.
///
/// A float the person closes by its own minimize or close (`closedByPerson`, wherever they were) holds the page back: its
/// video doesn't float again on its own until the person comes back to the page (`back`, after they were away from it)
/// or the page goes to another address. After that, leaving it floats it again. Back to tab sets nothing.
public struct AutoPictureInPicture: Equatable, Sendable {
  /// What a page is doing when its float is due.
  public struct Page: Equatable, Sendable {
    public var id: UUID
    /// Its media session plays now (sound a person could hear: never a muted autoplay, never a sound under 5 s).
    public var isPlaying: Bool
    /// The page has a video: what plays is one that may float (`PageMediaSession.hasVideo`), or the page shows one
    /// (`TabLiveState.hasVideo`: a WebKit page's session doesn't offer a video marked `disablePictureInPicture`, which
    /// floats all the same). The page's script finds the one heard, or floats nothing.
    public var hasVideo: Bool
    /// Muted in Dew (the page row's speaker).
    public var isMuted: Bool
    /// A private page, or an agent's: never floats.
    public var isExcluded: Bool
    /// Uses the camera or microphone: a call, not a video.
    public var usesCameraOrMicrophone: Bool
    /// In its own full-screen window, or in Picture in Picture already.
    public var isFullscreen: Bool
    public var isInPictureInPicture: Bool
    /// When its media last started playing: of several due at once, the last started floats.
    public var startedAt: Date?
    /// Where the page is (`AutoPictureInPicture.address(of:)`): a page held back floats again once it's elsewhere.
    public var address: String?

    public init(id: UUID, isPlaying: Bool, hasVideo: Bool, isMuted: Bool = false, isExcluded: Bool = false,
                usesCameraOrMicrophone: Bool = false, isFullscreen: Bool = false, isInPictureInPicture: Bool = false,
                startedAt: Date? = nil, address: String? = nil) {
      self.id = id; self.isPlaying = isPlaying; self.hasVideo = hasVideo; self.isMuted = isMuted; self.isExcluded = isExcluded
      self.usesCameraOrMicrophone = usesCameraOrMicrophone; self.isFullscreen = isFullscreen
      self.isInPictureInPicture = isInPictureInPicture; self.startedAt = startedAt; self.address = address
    }

    /// May float. The page's script checks the rest: the video it takes is the one heard, playing, drawn at least
    /// 100 × 100.
    public var qualifies: Bool {
      isPlaying && hasVideo && !isMuted && !isExcluded && !usesCameraOrMicrophone && !isFullscreen && !isInPictureInPicture
    }
  }

  /// What the app does after a change.
  public enum Action: Equatable, Sendable {
    /// Ask the page to float its video (it answers with `answered`).
    case enter(UUID)
    /// Close the Picture in Picture Dew opened for the page: it's on screen again.
    case exit(UUID)
  }

  /// How a page went out of sight (see the type).
  public enum Leave: Equatable, Sendable {
    case page, sight
  }

  /// A page left in Dew: it floats this long after (a quick hop through pages floats nothing). The player card's own delay.
  public static let delay: TimeInterval = 0.4
  /// A page out of sight while still shown: it floats once it has been so this long (a glance away floats nothing).
  public static let sightDelay: TimeInterval = 1.0
  /// Covered this much by other apps' windows, the video counts as out of sight.
  public static let coveredShare = 0.8

  /// Left, and due to float then.
  private var due: [UUID: Date] = [:]
  /// How each page waiting (or asked) left.
  private var leaves: [UUID: Leave] = [:]
  /// Asked to float, no answer yet.
  private var asking: Set<UUID> = []
  /// Floating because Dew put them there, and how their page left.
  public private(set) var opened: [UUID: Leave] = [:]
  /// In sight at the last change.
  private var seen: Set<UUID> = []
  /// The person is with them (`back`) at the last change.
  private var with: Set<UUID> = []
  /// Pages held back by the person closing their float (see the type): the page's address then, and whether the person
  /// has been away from the page since (a close while with it holds the page until they leave and come back).
  private var heldBack: [UUID: Hold] = [:]
  private struct Hold: Equatable, Sendable {
    var address: String?
    var away: Bool
  }

  public init() {}

  /// The pages in sight now, and those the person is with (`back`: Dew in front, the page shown in a window that can be
  /// seen). `left`: those that went out of sight in a way that counts, and how (see the type); any other page that went
  /// out of sight is forgotten. A page in sight again stops waiting, and closes what Dew opened for it in Dew; what Dew
  /// opened for it out of sight closes once the person is back with it.
  public mutating func update(seen now: Set<UUID>, back: Set<UUID>, left: [UUID: Leave], at date: Date) -> [Action] {
    var actions: [Action] = []
    for id in now.subtracting(seen) {
      due[id] = nil
      if asking.contains(id) == false { leaves[id] = nil }
    }
    for (id, hold) in heldBack {
      if !back.contains(id) {
        heldBack[id]?.away = true
      } else if hold.away {
        heldBack[id] = nil
      }
    }
    for (id, leave) in opened where leave == .page ? now.contains(id) : back.contains(id) {
      opened[id] = nil
      actions.append(.exit(id))
    }
    for id in seen.subtracting(now) {
      guard let leave = left[id] else { continue }
      due[id] = date.addingTimeInterval(leave == .page ? Self.delay : Self.sightDelay)
      leaves[id] = leave
    }
    seen = now
    with = back
    return actions
  }

  /// When the next float falls due, if one waits.
  public var nextDue: Date? { due.values.min() }

  /// The pages whose float is on its way: asked and not answered yet, or waiting to fall due and able to float then (out
  /// of sight, `qualifies`, nothing floating anywhere). The player card comes with these.
  public func floatsComing(anyPictureInPicture: Bool, page: (UUID) -> Page?) -> Set<UUID> {
    guard !anyPictureInPicture else { return asking }
    return asking.union(due.keys.filter { id in
      guard !seen.contains(id), let page = page(id), page.qualifies else { return false }
      return !isHeldBack(page)
    })
  }

  /// The person closed the page's float by its own minimize or close: it holds the page back (see the type) while the
  /// page stays at `address`.
  public mutating func closedByPerson(_ id: UUID, address: String?) {
    heldBack[id] = Hold(address: address, away: !with.contains(id))
  }

  /// The page is held back now: closed by the person, still at the address it had then.
  public func isHeldBack(_ page: Page) -> Bool {
    guard let hold = heldBack[page.id] else { return false }
    return hold.address == page.address
  }

  /// Where a page is, for the hold: its URL without the fragment (a jump within the page isn't another address).
  public static func address(of url: URL?) -> String? {
    guard let url else { return nil }
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
    parts.fragment = nil
    return parts.string ?? url.absoluteString
  }

  /// The floats due by `date`, given what each page does now (nil: the page is gone). At most one: only while nothing
  /// floats (`anyPictureInPicture`), and not when the setting is off (`enabled`; those due are dropped).
  public mutating func takeDue(at date: Date, enabled: Bool, anyPictureInPicture: Bool, page: (UUID) -> Page?) -> [Action] {
    let ready = due.filter { $0.value <= date }.map(\.key)
    guard !ready.isEmpty else { return [] }
    for id in ready { due[id] = nil }
    let pages = ready.compactMap(page)
    // A page held back that's gone, or at another address now: its hold ends.
    for id in ready where heldBack[id] != nil {
      if let page = pages.first(where: { $0.id == id }), isHeldBack(page) { continue }
      heldBack[id] = nil
    }
    guard enabled, !anyPictureInPicture, asking.isEmpty else { return [] }
    let pick = pages.filter { $0.qualifies && !seen.contains($0.id) && !isHeldBack($0) }
      .max { ($0.startedAt ?? .distantPast, $0.id.uuidString) < ($1.startedAt ?? .distantPast, $1.id.uuidString) }
    guard let pick else { return [] }
    asking.insert(pick.id)
    return [.enter(pick.id)]
  }

  /// The page's answer to `.enter`: its video floats, or nothing could. Back on screen meanwhile: it closes at once.
  public mutating func answered(_ id: UUID, entered: Bool) -> [Action] {
    guard asking.remove(id) != nil else { return [] }
    let leave = leaves.removeValue(forKey: id) ?? .page
    guard entered else { return [] }
    if leave == .page ? seen.contains(id) : with.contains(id) { return [.exit(id)] }
    opened[id] = leave
    return []
  }

  /// The page's Picture in Picture closed by other means (its window's ✕, the player card, the page itself), or the
  /// page went away: what opens next for it is no longer Dew's.
  public mutating func ended(_ id: UUID) {
    opened[id] = nil
    asking.remove(id)
    leaves[id] = nil
  }

  /// The share of `rect` that `covers` (other apps' windows in front) cover together, 0 to 1. Overlaps between them
  /// count once.
  public static func coveredFraction(of rect: CGRect, by covers: [CGRect]) -> Double {
    guard rect.width > 0, rect.height > 0 else { return 0 }
    let parts = covers.map { $0.intersection(rect) }.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
    guard !parts.isEmpty else { return 0 }
    // Sweep the strips between every edge: each strip's covered height, added up.
    let xs = Array(Set(parts.flatMap { [$0.minX, $0.maxX] })).sorted()
    var area = 0.0
    for (x0, x1) in zip(xs, xs.dropFirst()) where x1 > x0 {
      let spans = parts.filter { $0.minX <= x0 && $0.maxX >= x1 }.map { ($0.minY, $0.maxY) }.sorted { $0.0 < $1.0 }
      var covered = 0.0, end = -Double.infinity
      for (y0, y1) in spans {
        if y0 > end { covered += y1 - y0; end = y1 } else if y1 > end { covered += y1 - end; end = y1 }
      }
      area += covered * (x1 - x0)
    }
    return min(1, area / (rect.width * rect.height))
  }

  /// Quitting, switching accounts: nothing more floats.
  public mutating func reset() { self = AutoPictureInPicture() }
}
