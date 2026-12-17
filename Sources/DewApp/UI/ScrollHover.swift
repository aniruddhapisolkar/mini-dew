import AppKit

/// The row under the pointer in a list that scrolls, read again from where the pointer is.
///
/// AppKit gives a row that a scroll (wheel, trackpad, momentum) moves under or out from under a still pointer its enter
/// or exit late, out of order or not at all, so a hover kept by each row's own tracking area stayed on rows that slid
/// away and missed the one under the pointer. Here the list's clip view is watched: every bounds change (a scroll, the
/// list resized) asks again which row is under the pointer, and so do the row's own enter and exit, a move over the list
/// and rows made again (`sync`). It's the only writer of the list's hover: rows don't set their own.
///
/// The hover is kept as the row's key (its model's id, or its index), never its view, so a row made again or reused for
/// another item keeps or drops it rightly. `changed` hears only a real change, with the old and new keys: at most those
/// two rows are drawn again, and a scroll step that leaves the same row under the pointer writes nothing.
@MainActor
final class ScrollHover<Key: Hashable> {
  /// Where the pointer is taken from.
  enum Pointer {
    /// `mouseLocationOutsideOfEventStream`, with no window-server question: a list in a window that is in front where
    /// it shows (a popover, Settings, a sheet).
    case window
    /// Only while this window is the front one at the pointer (the window server's answer), and the view under it by a
    /// hit test: a list in the main window, which another window or a popover can cover.
    case frontmost
  }

  /// Where the pointer is, over the list's visible part.
  struct Sample {
    /// In the window's coordinates.
    let windowPoint: NSPoint
    /// The front-most view there (`.frontmost` only).
    let hit: NSView?
    /// The list's clip view.
    let clip: NSClipView

    /// The first of `rows` the pointer is over: the hit view or one of its ancestors (`.frontmost`), else the row whose
    /// frame holds the point. Rows out of the window, hidden or not laid out yet are passed over. The point is converted
    /// once per container, not once per row, so a list of hundreds of rows costs a frame test each.
    func row<R: NSView>(in rows: some Sequence<R>) -> R? {
      if let hit {
        if let row = rows.first(where: { hit === $0 || hit.isDescendant(of: $0) }) { return row }
        // Something in front of the list (a view over it in the window): no row. A view inside the list but in no row
        // (a gap, a fade laid over the rows): the row whose frame holds the point.
        guard hit === clip || hit.isDescendant(of: clip) else { return nil }
      }
      var container: NSView?
      var inContainer = NSPoint.zero
      for row in rows {
        guard let superview = row.superview, row.window != nil, !row.isHidden else { continue }
        if superview !== container {
          container = superview
          inContainer = superview.convert(windowPoint, from: nil)
        }
        if row.frame.contains(inContainer), !superview.isHiddenOrHasHiddenAncestor { return row }
      }
      return nil
    }
  }

  private(set) var current: Key?
  private weak var clip: NSClipView?
  private let pointer: Pointer
  private let row: (Sample) -> Key?
  private let changed: (_ old: Key?, _ new: Key?) -> Void
  private let scrolled: ((_ sync: () -> Void) -> Void)?
  private var syncScheduled = false
  nonisolated(unsafe) private var observer: NSObjectProtocol?

  /// - Parameters:
  ///   - scroll: the list's scroll view (its clip view is watched; sideways or up and down alike).
  ///   - scrolled: on each bounds change, in place of a plain `sync`: the list's own work for a scroll (rows made in
  ///     sight, frames reported, a drag aimed again), calling `sync` when it wants the hover read (before or after its
  ///     work, or not at all while the keys hold the selection or the rows aren't laid out).
  ///   - row: the key of the row under the pointer (`Sample.row(in:)`), nil for none.
  ///   - changed: the hover moved from `old` to `new`: draw those rows.
  init(_ scroll: NSScrollView, pointer: Pointer = .window, scrolled: ((_ sync: () -> Void) -> Void)? = nil,
       row: @escaping (Sample) -> Key?, changed: @escaping (_ old: Key?, _ new: Key?) -> Void) {
    let clip = scroll.contentView
    self.clip = clip
    self.pointer = pointer
    self.row = row
    self.changed = changed
    self.scrolled = scrolled
    clip.postsBoundsChangedNotifications = true
    observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) {
      [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        if let scrolled = self.scrolled { scrolled { self.sync() } } else { self.sync() }
      }
    }
  }

  deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }

  /// The hover is the row under the pointer now: at `windowPoint` (a move's own location) or where the pointer is.
  func sync(at windowPoint: NSPoint? = nil) {
    set(sample(at: windowPoint).flatMap(row))
  }

  /// `sync` once the current run-loop turn is done, however many ask: from inside a layout pass, or while new rows have
  /// no size yet.
  func syncSoon() {
    guard !syncScheduled else { return }
    syncScheduled = true
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.syncScheduled = false
        self.sync()
      }
    }
  }

  /// The pointer left a row at `windowPoint`: the hover lets go unless that point is still on the hovered row, and no
  /// row lights here. An exit can land on a window over the list (which `.window` can't see), and can come before the
  /// next row's entry; entries, moves and scrolls light rows.
  func left(at windowPoint: NSPoint) {
    guard current != nil, sample(at: windowPoint).flatMap(row) != current else { return }
    set(nil)
  }

  /// No row hovered (the list hidden, out of its window, or made again empty).
  func clear() { set(nil) }

  /// No row hovered, without telling `changed`: the list already drew it so (the keys took the selection, or the row
  /// went). The pointer's next row is a change again.
  func forget() { current = nil }

  /// The hover is `key`: `changed` hears it if it's new.
  func set(_ key: Key?) {
    guard key != current else { return }
    let old = current
    current = key
    changed(old, key)
  }

  /// The pointer over the list's visible part, or nil: no window, a hidden list, the pointer off the clip view, or
  /// (`.frontmost`) another window in front there.
  private func sample(at windowPoint: NSPoint?) -> Sample? {
    guard let clip, let window = clip.window, window.isVisible, !clip.isHiddenOrHasHiddenAncestor else { return nil }
    let point: NSPoint
    var hit: NSView?
    switch pointer {
    case .window:
      point = windowPoint ?? window.mouseLocationOutsideOfEventStream
    case .frontmost:
      let screen = windowPoint.map { window.convertPoint(toScreen: $0) } ?? NSEvent.mouseLocation
      guard NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0) == window.windowNumber,
            let content = window.contentView else { return nil }
      point = window.convertPoint(fromScreen: screen)
      hit = content.hitTest(content.superview.map { $0.convert(point, from: nil) } ?? point)
      guard hit != nil else { return nil }
    }
    guard clip.bounds.contains(clip.convert(point, from: nil)) else { return nil }
    return Sample(windowPoint: point, hit: hit, clip: clip)
  }
}

/// `ScrollHover` for rows that no one list holds: rows spread through a page (Settings' link rows and choice tiles) or
/// a row inside a list with a hover of its own (the sidebar's New Page row). Each row signs up with the scroll view it's
/// in (`attach`, as it arrives in a window) and hands its entry and exit here (`pointerCrossed`); one `ScrollHover` per
/// clip view serves every row signed up there, so a scroll costs one sample whatever the number of rows.
@MainActor
enum ScrollHoverRows {
  private final class Entry {
    weak var row: NSView?
    let hover: (Bool) -> Void
    init(_ row: NSView, _ hover: @escaping (Bool) -> Void) { self.row = row; self.hover = hover }
  }

  private final class Clip {
    var entries: [Entry] = []
    var hover: ScrollHover<ObjectIdentifier>?
  }

  /// Per clip view, while it has rows signed up.
  private static var clips: [ObjectIdentifier: Clip] = [:]
  /// Each signed-up row's clip view.
  private static var clipOf: [ObjectIdentifier: ObjectIdentifier] = [:]

  /// `row` (in its window now, or out of it: then it signs off) takes its hover from here, set through `hover`, while it
  /// sits in a scroll view. Out of any scroll view it keeps its own (`pointerCrossed` sets it from the event).
  static func attach(_ row: NSView, hover: @escaping (Bool) -> Void) {
    detach(row)
    guard row.window != nil, let scroll = row.enclosingScrollView else { return }
    let key = ObjectIdentifier(scroll.contentView)
    let clip = clips[key] ?? {
      let made = Clip()
      made.hover = ScrollHover(scroll, row: { [weak made] sample in
        sample.row(in: made?.entries.compactMap(\.row) ?? []).map(ObjectIdentifier.init)
      }, changed: { [weak made] old, new in
        for entry in made?.entries ?? [] {
          guard let row = entry.row else { continue }
          let id = ObjectIdentifier(row)
          if id == old || id == new { entry.hover(id == new) }
        }
      })
      clips[key] = made
      return made
    }()
    clip.entries.append(Entry(row, hover))
    clipOf[ObjectIdentifier(row)] = key
  }

  /// `row` leaves: its hover goes with it (drawn off too, so it doesn't come back lit), and its clip view's watch when
  /// no row is left there.
  static func detach(_ row: NSView) {
    guard let key = clipOf.removeValue(forKey: ObjectIdentifier(row)), let clip = clips[key] else { return }
    if clip.hover?.current == ObjectIdentifier(row) {
      clip.hover?.forget()
      clip.entries.first { $0.row === row }?.hover(false)
    }
    clip.entries.removeAll { $0.row == nil || $0.row === row }
    if clip.entries.isEmpty { clips[key] = nil }
  }

  /// The pointer came onto (`entered`) or left `row`: read from the pointer in its scroll view, else the row's own.
  static func pointerCrossed(_ row: NSView, entered: Bool, hover: (Bool) -> Void) {
    guard let key = clipOf[ObjectIdentifier(row)], let clip = clips[key]?.hover else { return hover(entered) }
    clip.sync()
  }
}
