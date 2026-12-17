import Darwin
import Foundation

/// A process and the ones it started, as `proc_listpids` and `proc_pidinfo` see them.
public enum ProcessTree {
  /// Adds the processes under `root`, and under any seen before (one whose parent ended is under launchd now), to `seen`.
  public static func track(_ root: pid_t, into seen: inout [pid_t: UInt64]) {
    var queue = [root] + Array(seen.keys)
    var visited: Set<pid_t> = []
    while let parent = queue.popLast() {
      guard visited.insert(parent).inserted else { continue }
      for child in children(of: parent) where seen[child] == nil {
        if let started = startTime(child) { seen[child] = started }
        queue.append(child)
      }
    }
  }

  public static func children(of parent: pid_t) -> [pid_t] {
    var buffer = [pid_t](repeating: 0, count: 256)
    let bytes = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(parent), &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
    guard bytes > 0 else { return [] }
    return buffer.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
  }

  /// When `pid` started (microseconds), nil when it's gone.
  public static func startTime(_ pid: pid_t) -> UInt64? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec)
  }
}
