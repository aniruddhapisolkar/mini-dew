import Foundation

/// The launch marks' switch and their stderr lines (the app's `LaunchMarks`, the engine's `dew::LaunchMark` writes the same
/// `dew launch:` line). Off unless `DEW_LAUNCH_MARKS=1` is in the environment; launch timing runs read
/// the lines.
public enum LaunchMarkLines {
  /// The environment variable that turns the marks on.
  public static let variable = "DEW_LAUNCH_MARKS"

  /// On only for exactly `1`: unset, empty, `0` or anything else is off.
  public static func isOn(environment: [String: String]) -> Bool {
    environment[variable] == "1"
  }

  /// `dew launch: <name> <ms since process start> ms`, one decimal.
  public static func mark(_ name: String, ms: Double) -> String {
    "dew launch: \(name) \(String(format: "%.1f", ms)) ms\n"
  }

  /// Whether the requested marks each occur once, in the expected order, among the other launch and engine logs.
  public static func containsInOrder(_ expected: [String], in log: String) -> Bool {
    let names = Set(expected)
    let observed = log.split(separator: "\n").compactMap { line -> String? in
      let prefix = "dew launch: "
      guard line.hasPrefix(prefix), let end = line.dropFirst(prefix.count).firstIndex(of: " ") else { return nil }
      let name = String(line[line.index(line.startIndex, offsetBy: prefix.count)..<end])
      return names.contains(name) ? name : nil
    }
    return observed == expected
  }

  /// `dew launch step: totals.<label> at <ms> ms: …`, the totals so far: the root view's layout passes, the engine's
  /// main-thread pump turns and the request contexts made (counts and ms; -1 where the engine gave none).
  public static func totals(_ label: String, atMs: Double, rootLayouts: Int, rootLayoutMs: Double, pumpTurns: Double,
                            pumpMs: Double, pumpMaxMs: Double, contexts: Double, contextsMs: Double) -> String {
    String(format: "dew launch step: totals.%@ at %.1f ms: rootLayouts %ld took %.1f ms; pumpTurns %.0f took %.1f ms (longest %.1f); contexts %.0f took %.1f ms\n",
           label, atMs, rootLayouts, rootLayoutMs, pumpTurns, pumpMs, pumpMaxMs, contexts, contextsMs)
  }
}
