import Foundation
import DewCore

/// The user's sites for the picker, ranked once per history state (ranking scans every history item).
@MainActor
enum FavoritePickerSites {
  private static var cache: (key: Key, value: [FavoriteChoice])?
  /// Another account's data opens in this process: sites ranked from the last one's history go.
  static func forget() { cache = nil }
  private struct Key: Equatable {
    var count: Int
    var first: UUID?
    var last: UUID?
    var pinned: [URL]
  }

  static func ranked(history: [HistoryEntry], favoriteURLs: [URL]) -> [FavoriteChoice] {
    let key = Key(count: history.count, first: history.first?.id, last: history.last?.id, pinned: favoriteURLs)
    if let cache, cache.key == key { return cache.value }
    let value = FavoritePicker.mostVisited(history: history, favoriteURLs: favoriteURLs, limit: FavoritePicker.searchedSitesLimit)
    cache = (key, value)
    return value
  }
}
