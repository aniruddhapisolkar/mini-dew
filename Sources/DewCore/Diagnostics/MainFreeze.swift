import Foundation

/// One main-thread freeze as the engine's recorder wrote it (`DewMainFreeze.h`): when, how long, and the record's lines
/// (what the main thread was running, what input waited, the Mac's state). Stacks, timings and system state only: never
/// a key, a page's address or title, or page content. Kept by the flight recorder for 24 hours.
public struct MainFreeze: Codable, Sendable, Equatable {
  public var time: Date
  public var ms: Double
  public var lines: [String]

  public init(time: Date, ms: Double, lines: [String]) {
    self.time = time; self.ms = ms; self.lines = lines
  }

  /// From the engine's handler (`DewEngineBootstrap.onMainFreeze`); nil for anything else.
  public init?(engineRecord record: [String: Any]) {
    guard let time = record["at"] as? Date, let ms = (record["ms"] as? NSNumber)?.doubleValue,
          let lines = record["lines"] as? [String] else { return nil }
    self.init(time: time, ms: ms, lines: lines)
  }

  enum CodingKeys: String, CodingKey { case time = "t", ms, lines = "l" }

  /// The journal's note: "0.41 s".
  public var lengthNote: String { String(format: "%.2f s", ms / 1000) }
}

/// The engine recorder's counts since it was installed (`DewEngineBootstrap.mainFreezes`): every freeze by length,
/// recorded or not, and how late each kind of input reached the main thread. Counts and times only. They tell "the main
/// thread held the keys" (late keys with freezes) from "keys came late with no freeze".
public struct MainFreezeTotals: Sendable, Equatable {
  public struct Bucket: Sendable, Equatable {
    public var name: String
    public var count: Int
    public init(_ name: String, _ count: Int) { self.name = name; self.count = count }
  }
  public struct Input: Sendable, Equatable {
    public var kind: String
    public var count: Int
    public var delays: [Bucket]
    public var maxMs: Double
  }

  public var since: Date
  public var freezes: Int
  public var lengths: [Bucket]
  public var longestMs: Double
  public var recorded: Int
  public var notRecorded: Int
  public var nestedWaits: Int
  public var input: [Input]

  static let inputKinds = ["key", "click", "scroll", "gesture"]

  /// From the engine's stats; nil when the recorder isn't installed.
  public init?(engineStats s: [String: Any]) {
    guard s["installed"] as? Bool == true, let since = s["since"] as? Date else { return nil }
    func int(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }
    func double(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
    func buckets(_ v: Any?, order: Any?) -> [Bucket] {
      let counts = v as? [String: Any] ?? [:]
      let names = (order as? [String]) ?? counts.keys.sorted()
      return names.map { Bucket($0, int(counts[$0])) }
    }
    self.since = since
    freezes = int(s["freezes"])
    lengths = buckets(s["freezeLengths"], order: s["freezeLengthNames"])
    longestMs = double(s["longestMs"])
    recorded = int(s["recorded"])
    notRecorded = int(s["notRecorded"])
    nestedWaits = int(s["nestedWaits"])
    let kinds = s["input"] as? [String: Any] ?? [:]
    input = (Self.inputKinds + kinds.keys.filter { !Self.inputKinds.contains($0) }.sorted()).compactMap { kind in
      guard let k = kinds[kind] as? [String: Any] else { return nil }
      return Input(kind: kind, count: int(k["count"]), delays: buckets(k["delays"], order: s["delayNames"]), maxMs: double(k["maxMs"]))
    }
  }

}
