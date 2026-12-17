import Foundation

/// Fractional ordering keys: inserting between two neighbors takes the midpoint, so a move rewrites only
/// the moved row(s). When the gap is exhausted (after ~50 bisections at the same spot) the caller
/// renumbers the whole list (`spaced`), which is rare and O(n).
public enum SortKey {
  public static let step: Double = 1024

  /// A key strictly between `lower` and `upper` (either may be nil = open end), or nil when there is no
  /// representable room left.
  public static func between(_ lower: Double?, _ upper: Double?) -> Double? {
    switch (lower, upper) {
    case (nil, nil): return 0
    case (let l?, nil): return l + step
    case (nil, let u?): return u - step
    case (let l?, let u?):
      guard u > l else { return nil }
      let mid = l + (u - l) / 2
      guard mid > l, mid < u, (u - l) > max(abs(l), abs(u), 1) * 1e-12 else { return nil }
      return mid
    }
  }

  /// New keys for the items outside the longest run already in order (strictly increasing), by index, so `keys` read in
  /// their order with the fewest changes; nil when there's no room between two kept keys (space them all then).
  public static func rekeyed(_ keys: [Double]) -> [Int: Double]? {
    var length = [Int](repeating: 1, count: keys.count), previous = [Int](repeating: -1, count: keys.count)
    for i in keys.indices {
      for j in 0..<i where keys[j] < keys[i] && length[j] + 1 > length[i] {
        length[i] = length[j] + 1
        previous[i] = j
      }
    }
    guard var k = length.indices.max(by: { length[$0] < length[$1] }) else { return [:] }
    var kept = Set<Int>()
    while k >= 0 { kept.insert(k); k = previous[k] }
    var out: [Int: Double] = [:]
    var lower: Double?
    for i in keys.indices {
      if kept.contains(i) { lower = keys[i]; continue }
      let upper = keys.indices[(i + 1)...].first(where: kept.contains).map { keys[$0] }
      guard let key = between(lower, upper) else { return nil }
      out[i] = key
      lower = key
    }
    return out
  }

  /// Evenly spaced keys for `count` items.
  public static func spaced(count: Int) -> [Double] {
    (0..<count).map { Double($0) * step }
  }
}
