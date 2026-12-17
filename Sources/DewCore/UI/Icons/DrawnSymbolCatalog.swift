import CoreGraphics
import Foundation

/// The drawn symbols this app can draw now (`DrawnSymbol`), by id: the library's, as it changes (`BrowserLibrary.
/// drawnSymbols`), and Dew Agent's drafts while a chat shows them (`addDraft`). Each symbol's outline is made once per weight,
/// off the main thread (stroking a drawing within every limit can still take a few tenths of a second, and a synced one
/// is anyone's), and kept until its source changes. Posts `didChange` after any change and when an outline is made, so
/// what draws a drawn icon draws it again (a command's icon can arrive before its symbol: the two are synced apart).
@MainActor
public enum DrawnSymbolCatalog {
  public static let didChange = Notification.Name("DrawnSymbolCatalog.didChange")

  /// What any thread may ask of a symbol by id (`CommandIcons` names and checks icons off the main actor): its name,
  /// whether it's a draft, and whether this Dew can draw it. Kept with every change, under `lock`.
  public struct Known: Equatable, Sendable {
    public var name: String
    public var isDraft: Bool
    public var isDrawable: Bool
  }

  private nonisolated static let lock = NSLock()
  nonisolated(unsafe) private static var known: [UUID: Known] = [:]

  /// A symbol by id, from any thread: the library's, else a draft; nil when neither has it.
  public nonisolated static func lookUp(_ id: UUID) -> Known? {
    lock.lock()
    defer { lock.unlock() }
    return known[id]
  }

  private static func changed() {
    var next: [UUID: Known] = [:]
    for (id, s) in drafts { next[id] = Known(name: s.name, isDraft: true, isDrawable: drawable(s)) }
    for (id, s) in saved { next[id] = Known(name: s.name, isDraft: false, isDrawable: drawable(s)) }
    lock.lock()
    known = next
    lock.unlock()
    postSoon()
  }

  /// Whether `symbol` passes the checks (`DrawnSymbol.isDrawable`, a whole parse), once per source: every change
  /// rebuilds `known`, and a sync can bring 200 symbols in.
  private static var checked: [UUID: (svg: String, format: Int, ok: Bool)] = [:]
  private static func drawable(_ symbol: DrawnSymbol) -> Bool {
    // Compared, not hashed: the same source is the same string, which compares at once.
    if let c = checked[symbol.id], c.svg == symbol.svg, c.format == symbol.format { return c.ok }
    checks += 1
    let ok = symbol.isDrawable
    checked[symbol.id] = (symbol.svg, symbol.format, ok)
    return ok
  }

  /// How many sources were checked (tests).
  static var checks = 0

  /// `didChange` and `CommandIcons.changed` once on the main thread's next turn, however many changes and outlines came
  /// in this one (a library load starts one per symbol): each redraws every listener. A command's icon can name a symbol
  /// that arrives later (the two sync apart), so what draws command icons draws again.
  private static var postPending = false
  private static func postSoon() {
    guard !postPending else { return }
    postPending = true
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        postPending = false
        NotificationCenter.default.post(name: didChange, object: nil)
        NotificationCenter.default.post(name: CommandIcons.changed, object: nil)
      }
    }
  }

  private static var saved: [UUID: DrawnSymbol] = [:]
  private static var drafts: [UUID: DrawnSymbol] = [:]
  private struct Key: Hashable { var id: UUID; var svg: String; var weight: CGFloat }
  private static var outlines: [Key: CGPath?] = [:]
  private static var making: [Key: Task<Outline, Never>] = [:]

  /// A symbol by id: the library's, else a draft.
  public static func symbol(_ id: UUID) -> DrawnSymbol? { saved[id] ?? drafts[id] }

  /// Whether `id` is a draft, not kept in the library.
  public static func isDraft(_ id: UUID) -> Bool { saved[id] == nil && drafts[id] != nil }

  /// Where a symbol's outline at a weight is.
  public enum State {
    /// Made: draw it.
    case ready(CGPath)
    /// Being made off the main thread: hold its place (`didChange` follows), don't draw another icon in it.
    case pending
    /// Not here (not synced yet), in a newer format, or failing the checks: the caller draws its own icon.
    case missing
  }

  /// The outline of `id` at `weight` (`NSFont.Weight.rawValue`): y down, the 120-unit canvas. Starts making it when it
  /// isn't made yet.
  public static func state(_ id: UUID, weight: CGFloat) -> State {
    guard let key = key(id, weight: weight) else { return .missing }
    if let known = outlines[key] { return known.map(State.ready) ?? .missing }
    _ = start(key)
    return .pending
  }

  /// The outline, once it's made; nil while it's made and when it's missing (`state` tells them apart).
  public static func outline(_ id: UUID, weight: CGFloat) -> CGPath? {
    if case .ready(let path) = state(id, weight: weight) { return path }
    return nil
  }

  /// The outline, waiting for it to be made (the draw tool, tests).
  public static func outlineMade(_ id: UUID, weight: CGFloat) async -> CGPath? {
    guard let key = key(id, weight: weight) else { return nil }
    if let known = outlines[key] { return known }
    return await start(key).value.path
  }

  /// An outline made elsewhere from the same source (`BrowserLibrary.keepDrawnSymbol` has just checked it at regular).
  public static func seed(_ symbol: DrawnSymbol, weight: CGFloat, outline: CGPath) {
    outlines[Key(id: symbol.id, svg: symbol.svg, weight: weight)] = outline
  }

  private static func key(_ id: UUID, weight: CGFloat) -> Key? {
    guard let symbol = symbol(id), symbol.format == DrawnSymbol.currentFormat else { return nil }
    return Key(id: id, svg: symbol.svg, weight: weight)
  }

  private static func start(_ key: Key) -> Task<Outline, Never> {
    if let running = making[key] { return running }
    let svg = key.svg, weight = key.weight
    let task = Task<Outline, Never> {
      let made = await Task.detached(priority: .userInitiated) { () -> Outline in Outline(path: try? DrawnSymbolOutline.make(svg, weight: weight)) }.value
      making[key] = nil
      // Still its source: kept, and what draws it draws again.
      if symbol(key.id)?.svg == key.svg {
        outlines[key] = made.path
        postSoon()
      }
      return made
    }
    making[key] = task
    return task
  }

  /// Every outline being made, finished (tests).
  static func settle() async {
    while let task = making.values.first { _ = await task.value }
  }

  /// Whether an outline is kept for that exact source (tests).
  static func hasOutline(_ id: UUID, svg: String, weight: CGFloat) -> Bool { outlines[Key(id: id, svg: svg, weight: weight)] != nil }

  /// A path handed back from the background (CGPath is immutable once made, but not marked Sendable).
  struct Outline: @unchecked Sendable { var path: CGPath? }

  /// The library's symbols, as they are now (replacing the ones before).
  public static func take(_ symbols: [DrawnSymbol]) {
    let next = Dictionary(symbols.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    guard next != saved else { return }
    let before = saved
    saved = next
    forgetUnused()
    // The weights the app draws command icons at start now, as the library loads or syncs, so most are made before the
    // first frame draws them: regular (the top bar, rows, menus), medium (Lazy Search's header, the command bar's) and
    // semibold (the title pill). Only the new and changed sources: the rest started when they came.
    for (id, symbol) in next where before[id]?.svg != symbol.svg {
      for weight in Self.warmWeights { if let key = key(id, weight: weight), outlines[key] == nil { _ = start(key) } }
    }
    changed()
  }

  /// A draft Dew Agent (or `dew symbol draw`) drew, shown before the person keeps it (never synced or saved). Drafts nobody
  /// used for a day go, and past `maxDrafts` the oldest: never one a card is asking about (`hold`).
  public static func addDraft(_ symbol: DrawnSymbol, now: Date = Date()) {
    drafts = drafts.filter { held[$0.key] != nil || now.timeIntervalSince($0.value.createdAt) < Self.draftLife }
    drafts[symbol.id] = symbol
    let spare = drafts.values.filter { $0.id != symbol.id && held[$0.id] == nil }
      .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    for old in spare.prefix(max(0, drafts.count - Self.maxDrafts)) { drafts[old.id] = nil }
    forgetUnused()
    changed()
  }

  /// At most this many drafts (an outside agent drawing through `dew symbol draw` included).
  public static let maxDrafts = 20

  /// Drafts a card is asking about: kept past their day and the cap until the card is answered (`release`).
  private static var held: [UUID: Int] = [:]
  public static func hold(_ id: UUID) { held[id, default: 0] += 1 }
  public static func release(_ id: UUID) {
    guard let n = held[id] else { return }
    held[id] = n > 1 ? n - 1 : nil
  }

  /// The weights made ahead (`NSFont.Weight.rawValue`): regular, medium, semibold.
  static let warmWeights: [CGFloat] = [0, 0.23, 0.3]

  /// How long a draft nobody used is kept.
  public static let draftLife: TimeInterval = 24 * 3600

  public static func removeDrafts(_ ids: some Sequence<UUID>) {
    var changed = false
    for id in ids where drafts.removeValue(forKey: id) != nil { changed = true }
    guard changed else { return }
    forgetUnused()
    Self.changed()
  }

  /// Outlines of sources no symbol has any more.
  private static func forgetUnused() {
    outlines = outlines.filter { key, _ in symbol(key.id)?.svg == key.svg }
    checked = checked.filter { id, _ in symbol(id) != nil }
  }

  /// Back to empty (tests).
  public static func reset() {
    saved = [:]
    drafts = [:]
    outlines = [:]
    making = [:]
    checked = [:]
    checks = 0
    held = [:]
    lock.lock()
    known = [:]
    lock.unlock()
  }
}
