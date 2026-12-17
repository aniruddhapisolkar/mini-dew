import Foundation

/// `--settled`: when a page has gone quiet after something was done to it. Chromium has no such
/// signal, so this decides from what can be watched: the page loading, its network requests (DevTools `Network` events),
/// DOM changes and layout shifts (observers in the page), and a frame drawn after all that. Times are seconds since the
/// wait began. Whatever watches the page (`DewCommands.PageSettling`) feeds `Sample`s in; an engine signal (Chrome's
/// `PageStabilityMonitor`) could take its place without changing this or the commands.
public enum DewSettle {
  public struct Rules: Equatable, Sendable {
    /// No request may start or end for this long.
    public var networkQuiet: TimeInterval = 0.5
    /// DOM changes are counted over this window…
    public var domWindow: TimeInterval = 0.5
    /// …and this many are still quiet (a clock ticking, a cursor blinking in a field).
    public var domAllowance = 2
    /// No layout shift for this long.
    public var shiftQuiet: TimeInterval = 0.3
    /// A request running this long is a stream or a long poll: reported, not waited for.
    public var longRequest: TimeInterval = 5
    public init() {}
  }

  public struct Sample: Equatable, Sendable {
    public var at: TimeInterval
    public var loading = false
    /// When each request still running began.
    public var requests: [TimeInterval] = []
    /// The last time a request began or ended (the wait's start counts as one).
    public var lastNetwork: TimeInterval = 0
    public var recentMutations = 0
    public var lastMutation: TimeInterval?
    public var lastShift: TimeInterval?
    public var lastFrame: TimeInterval?
    /// A hidden page draws no frames, so none is waited for.
    public var hidden = false
    /// The page didn't answer in time (its main thread busy): not settled.
    public var unresponsive = false

    public init(at: TimeInterval, loading: Bool = false, requests: [TimeInterval] = [], lastNetwork: TimeInterval = 0,
                recentMutations: Int = 0, lastMutation: TimeInterval? = nil, lastShift: TimeInterval? = nil,
                lastFrame: TimeInterval? = nil, hidden: Bool = false, unresponsive: Bool = false) {
      self.at = at; self.loading = loading; self.requests = requests; self.lastNetwork = lastNetwork
      self.recentMutations = recentMutations; self.lastMutation = lastMutation; self.lastShift = lastShift
      self.lastFrame = lastFrame; self.hidden = hidden; self.unresponsive = unresponsive
    }
  }

  public enum Pending: Equatable, Sendable {
    case loading
    case requests(Int)
    case network
    case dom(Int)
    case layout
    case frame
    case unresponsive

    public func description(_ rules: Rules) -> String {
      switch self {
      case .loading: "the page still loading"
      case .requests(let n): "\(n) request\(n == 1 ? "" : "s") still running"
      case .network: "requests ended under \(Int(rules.networkQuiet * 1000)) ms ago"
      case .dom(let n): "the page still changing (\(n) DOM changes in the last \(Int(rules.domWindow * 1000)) ms)"
      case .layout: "the layout still shifting"
      case .frame: "no frame drawn since"
      case .unresponsive: "the page not answering (its main thread busy)"
      }
    }
  }

  /// When a wait gives up: a `--timeout` covers the whole command, so it ends `timeout` after the command began, whatever
  /// the command's load, input or `--wait` took; without one, `limit` after the watch began.
  public static func deadline(timeout: TimeInterval?, commandBegan: Date, watchBegan: Date, limit: TimeInterval) -> Date {
    timeout.map { commandBegan.addingTimeInterval($0) } ?? watchBegan.addingTimeInterval(limit)
  }

  /// What's still keeping the page from being settled; nothing when it is.
  public static func pending(_ s: Sample, rules: Rules = Rules()) -> [Pending] {
    var pending: [Pending] = []
    if s.unresponsive { pending.append(.unresponsive) }
    if s.loading { pending.append(.loading) }
    let running = s.requests.filter { s.at - $0 < rules.longRequest }.count
    if running > 0 {
      pending.append(.requests(running))
    } else if s.at - s.lastNetwork < rules.networkQuiet {
      pending.append(.network)
    }
    if s.recentMutations > rules.domAllowance { pending.append(.dom(s.recentMutations)) }
    if let shift = s.lastShift, s.at - shift < rules.shiftQuiet { pending.append(.layout) }
    if !s.hidden {
      let quietSince = max(s.lastNetwork, s.lastMutation ?? 0, s.lastShift ?? 0)
      if (s.lastFrame ?? -1) <= quietSince { pending.append(.frame) }
    }
    return pending
  }

  /// The page's requests from DevTools `Network` events: what's running, and when anything last began or ended.
  /// Streams the page keeps open (EventSource) aren't counted, nor addresses that never reach the network.
  public struct Requests: Equatable, Sendable {
    public private(set) var running: [String: TimeInterval] = [:]
    public private(set) var lastActivity: TimeInterval = 0
    public private(set) var seen = 0

    public init() {}

    public mutating func event(_ method: String, _ params: [String: Any], at time: TimeInterval) {
      guard let id = params["requestId"] as? String else { return }
      switch method {
      case "Network.requestWillBeSent":
        let url = (params["request"] as? [String: Any])?["url"] as? String ?? ""
        if url.hasPrefix("data:") || url.hasPrefix("blob:") || params["type"] as? String == "EventSource" { return }
        // A redirect is the same request going on.
        if running[id] == nil { seen += 1 }
        running[id] = running[id] ?? time
        lastActivity = time
      case "Network.loadingFinished", "Network.loadingFailed":
        guard running.removeValue(forKey: id) != nil else { return }
        lastActivity = time
      default:
        return
      }
    }

    /// Something finished that began before the events were watched (a page's resource timing says so).
    public mutating func activity(at time: TimeInterval) { lastActivity = max(lastActivity, time) }

    public func longRunning(at time: TimeInterval, rules: Rules = Rules()) -> Int {
      running.values.filter { time - $0 >= rules.longRequest }.count
    }
  }

  /// The page's DOM changes during a wait, from the page's running total. Counted from the total when the watch began,
  /// before the command's input: a click's handler changes the page as the click lands, before the wait's first look, and
  /// those changes are the click's doing (a cart badge going to 1). Without a total from the start, from the first look.
  /// A new document starts its total again.
  public struct MutationCount: Equatable, Sendable {
    var start: Int?

    public init(atBegin: Int?) { start = atBegin }

    /// The changes so far, given the page's total now.
    public mutating func count(total: Int) -> Int {
      if start == nil { start = total }
      if total < (start ?? 0) { start = 0 }
      return total - (start ?? 0)
    }
  }

  /// How a wait ended.
  public struct Report: Equatable, Sendable {
    public var settled: Bool
    public var waited: TimeInterval
    public var requests: Int
    public var mutations: Int
    public var pending: [Pending]
    public var longRequests: Int
    public var hidden: Bool
    /// The page's engine. A WebKit page has no DevTools `Network` events and no layout-shift entries: its requests are
    /// seen only as they finish (resource timing), and its layout shifts not at all (`unseen`).
    public var engine: PageEngine
    public var rules: Rules

    public init(settled: Bool, waited: TimeInterval, requests: Int = 0, mutations: Int = 0, pending: [Pending] = [],
                longRequests: Int = 0, hidden: Bool = false, engine: PageEngine = .chromium, rules: Rules = Rules()) {
      self.settled = settled; self.waited = waited; self.requests = requests; self.mutations = mutations
      self.pending = pending; self.longRequests = longRequests; self.hidden = hidden; self.engine = engine; self.rules = rules
    }

    /// What the wait couldn't watch on this page.
    public var unseen: [String] { engine == .webkit ? ["requests still running", "layout shifts"] : [] }

    static func seconds(_ time: TimeInterval) -> String { String(format: "%.1f s", time) }

    /// "settled after 1.4 s: 2 requests, 14 DOM changes, then quiet, and a frame drawn".
    public var text: String {
      if settled {
        var saw: [String] = []
        if requests > 0 { saw.append("\(requests) request\(requests == 1 ? "" : "s")") }
        if mutations > 0 { saw.append("\(mutations) DOM change\(mutations == 1 ? "" : "s")") }
        // Without the requests, "nothing happened" would claim more than was seen.
        let none = unseen.isEmpty ? "nothing happened" : "no DOM changes"
        var text = "settled after \(Self.seconds(waited)): " + (saw.isEmpty ? none : saw.joined(separator: ", ") + ", then quiet")
        text += hidden ? " (the page is hidden: no frame to wait for, and its timers are slowed, so this may be early)" : ", and a frame drawn"
        if longRequests > 0 { text += "; \(longRequests) long request\(longRequests == 1 ? "" : "s") (a stream or long poll) not waited for" }
        return text + unseenNote
      }
      return "the page hadn't settled after \(Self.seconds(waited)): " + pending.map { $0.description(rules) }.joined(separator: ", ") + unseenNote
    }

    private var unseenNote: String {
      unseen.isEmpty ? "" : "; on a \(engine.title) page, " + unseen.joined(separator: " and ") + " aren't seen"
    }

    public var data: [String: Any] {
      var data: [String: Any] = ["settled": settled, "ms": Int((waited * 1000).rounded()), "requests": requests, "mutations": mutations,
                                 "hidden": hidden, "longRequests": longRequests]
      if !pending.isEmpty { data["pending"] = pending.map { $0.description(rules) } }
      if !unseen.isEmpty { data["unseen"] = unseen }
      return data
    }
  }
}
