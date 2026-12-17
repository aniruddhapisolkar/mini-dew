import CoreGraphics
import Foundation

/// Drawn symbols in the library (`DrawnSymbol`). Every change goes through these,
/// so each is logged (`ModelChangeLog.touchDrawnSymbol`): written with the next flush and synced as a `symbol` record.
extension BrowserLibrary {
  /// At most this many are kept: past it, the oldest ones nothing uses go (`drawnSymbolInUse`).
  public static let maxDrawnSymbols = 200

  public func drawnSymbol(withID id: UUID) -> DrawnSymbol? { drawnSymbols.first { $0.id == id } }

  /// Keeps a symbol (a draft the person chose, or one drawn again under the same id). Its source is checked first
  /// (`DrawnSymbolSVG`): one that doesn't pass isn't kept, and the problem comes back.
  @discardableResult
  public func keepDrawnSymbol(_ symbol: DrawnSymbol) -> Result<DrawnSymbol, DrawnSymbolProblem> {
    guard symbol.format == DrawnSymbol.currentFormat else { return .failure(DrawnSymbolProblem("is in a format this Dew doesn't know")) }
    let regular: CGPath
    do {
      regular = try DrawnSymbolOutline.make(symbol.svg)
    } catch {
      return .failure(error)
    }
    var kept = symbol
    kept.name = DrawnSymbol.cleanName(symbol.name)
    if let i = drawnSymbols.firstIndex(where: { $0.id == kept.id }) {
      guard drawnSymbols[i] != kept else { return .success(kept) }
      drawnSymbols[i] = kept
    } else {
      drawnSymbols.append(kept)
      trimDrawnSymbols(keeping: kept.id)
    }
    changeLog.touchDrawnSymbol(kept.id)
    DrawnSymbolCatalog.seed(kept, weight: 0, outline: regular)
    return .success(kept)
  }

  public func removeDrawnSymbol(id: UUID) {
    guard let i = drawnSymbols.firstIndex(where: { $0.id == id }) else { return }
    drawnSymbols.remove(at: i)
    changeLog.touchDrawnSymbol(id)
  }

  /// Past `maxDrawnSymbols`, the oldest ones nothing uses go (never `keeping`).
  func trimDrawnSymbols(keeping: UUID) {
    var over = drawnSymbols.count - Self.maxDrawnSymbols
    guard over > 0 else { return }
    let oldestFirst = drawnSymbols.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    for symbol in oldestFirst where over > 0 && symbol.id != keeping && !(drawnSymbolInUse?(symbol.id) ?? false) {
      removeDrawnSymbol(id: symbol.id)
      over -= 1
    }
  }

  // MARK: Restore and sync

  /// The symbols as saved, without recording changes (session restore). Repeated ids keep the first.
  public func restoreDrawnSymbols(_ restored: [DrawnSymbol]) {
    var seen = Set<UUID>()
    changeLog.withoutRecording {
      drawnSymbols = restored.filter { seen.insert($0.id).inserted }.sorted(by: Self.drawnOrder)
    }
  }

  /// A symbol as another Mac has it (live sync): made, or replaced whole. Kept even when this Dew can't draw it (a newer
  /// format): it goes back unchanged.
  func takeSyncedDrawnSymbol(_ symbol: DrawnSymbol) { takeSyncedDrawnSymbols([symbol], deleting: []) }

  /// A sync's symbols taken in at once (`LiveSyncApplier`): those deleted on another Mac removed, then each one made or
  /// replaced whole, as `takeSyncedDrawnSymbol` does. One change to `drawnSymbols`, so the catalog takes them in once
  /// (`DrawnSymbolCatalog.take`) however many came.
  func takeSyncedDrawnSymbols(_ incoming: [DrawnSymbol], deleting: Set<UUID>) {
    var byID = Dictionary(drawnSymbols.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var touched: [UUID] = []
    for id in deleting where byID.removeValue(forKey: id) != nil { touched.append(id) }
    for symbol in incoming where byID[symbol.id] != symbol {
      byID[symbol.id] = symbol
      touched.append(symbol.id)
    }
    guard !touched.isEmpty else { return }
    drawnSymbols = byID.values.sorted(by: Self.drawnOrder)
    touched.forEach(changeLog.touchDrawnSymbol)
  }

  static func drawnOrder(_ a: DrawnSymbol, _ b: DrawnSymbol) -> Bool { (a.createdAt, a.id.uuidString) < (b.createdAt, b.id.uuidString) }
}
