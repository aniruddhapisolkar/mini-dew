import AppKit

/// Where Dew's own controls are on screen, by a stable id: what Help's guides point at and what E2E tests click with
/// real posted events.
///
/// The app's views tag themselves (`ViewAnchors.tag` / `anchor`): an id guides may point at (in the catalog) in
/// every build, any other for E2E tests only, under `--e2e`. Either installs a background `NSView` that takes no clicks
/// and doesn't affect layout; the view's window frame is read only when asked.
/// Several live views may carry one id (e.g. a row rendered twice during an animation): the one in the requested window,
/// on screen, wins. The ids guides may name, and what each is, are `UIAnchors.catalog`.
///
/// `uiAnchor`s are on in every build (this was `E2EViewFrames`, under `--e2e` only). `--ui-anchors=off` (or
/// the older `--e2e-frames=off`) leaves them out, for measuring their cost and for perf runs that compare against builds
/// from before.
@MainActor
public enum UIAnchors {
  /// `.uiAnchor`s are installed. `--ui-anchors=off` with `--e2e` turns only these off: `.e2eFrame`s stay, so an E2E test
  /// that finds a control by an anchor that's now a `.uiAnchor` fails there (perf runs pass `--e2e-frames=off`, which
  /// turns off both).
  public static let enabled = !(DevLaunch.anchorsOff || TestLaunch.framesOff)

  /// Launched by the E2E runner (`--e2e…`), and not a perf run (`--e2e-frames=off`): the test-only traces' switch,
  /// separate from the anchors'.
  public static let underE2E = TestLaunch.isE2E() && !TestLaunch.framesOff

  /// Anchors found by code instead of a probe view, by the fixed part of their id: given the rest and the window, the
  /// view that shows it and its rect in that view's coordinates. The same checks and clipping as a probe's apply. For
  /// what every row would otherwise carry a probe for: a probe on each page's row cost the sidebar's drag frames 0.7 ms
  /// (300 pages, Release, a test Mac), and a resolver costs nothing until something asks.
  public static var resolvers: [String: @MainActor (String, NSWindow) -> (view: NSView, rect: NSRect)?] = [:]
  /// The ids `resolvers` answer, for the catalog's check against the sources (the app registers them at launch). Kept
  /// by hand, and that test only finds the registration's text: a resolver that answers nothing passes it (the E2E,
  /// `ui/anchors`, asks it for a real row).
  public static let resolvedPrefixes: Set<String> = ["tabRow.row."]

  /// Every view that may show `id`, newest first, each with the rect within it: the tagged views (their bounds), then a
  /// resolver's answer.
  private static func targets(_ id: String, in window: NSWindow) -> [(view: NSView, rect: NSRect)] {
    var list: [(view: NSView, rect: NSRect)] = (views[id] ?? []).reversed().compactMap { entry in
      entry.view.map { ($0, $0.bounds) }
    }
    for (prefix, resolve) in resolvers where id.hasPrefix(prefix) && id.count > prefix.count {
      if let found = resolve(String(id.dropFirst(prefix.count)), window) { list.append(found) }
    }
    return list
  }

  private final class Weak { weak var view: NSView?; init(_ view: NSView) { self.view = view } }
  private static var views: [String: [Weak]] = [:]

  /// A read-only preview's container (the workspace swipe's neighbors): nothing tagged inside it is recorded, so a
  /// test always finds the real control.
  public static let previewIdentifier = "e2e.preview"

  /// Records `view` under `id` (a view of the app, docs/app-ui.md).
  public static func register(_ view: NSView, id: String) {
    var ancestor = view.superview
    while let a = ancestor {
      if a.identifier?.rawValue == previewIdentifier { return }
      ancestor = a.superview
    }
    var list = views[id, default: []].filter { $0.view != nil && $0.view !== view }
    list.append(Weak(view))
    views[id] = list
  }

  public static func unregister(_ view: NSView, id: String) {
    let left = views[id]?.filter { $0.view != nil && $0.view !== view } ?? []
    // Ids with a page's or row's id in them come and go all day: an id with no view left goes, so the table stays small.
    views[id] = left.isEmpty ? nil : left
  }

  /// How many probe views are registered (the cost measurement, `UIPerf`).
  public static var registeredCount: Int { views.values.reduce(0) { $0 + $1.filter { $0.view != nil }.count } }

  /// Frame of the tagged view in `window` coordinates; nil when it isn't in that window, hidden or zero-sized, or past
  /// either side edge of the window (a hidden sidebar stays mounted past its own) unless `pastLeftEdge`. Above or below the window
  /// counts: a control scrolled out of its list is scrolled back into sight from there.
  public static func frame(_ id: String, in window: NSWindow, pastLeftEdge: Bool = false) -> NSRect? {
    tagged(id, in: window, pastLeftEdge: pastLeftEdge)?.frame
  }

  /// `frame(_:in:pastLeftEdge:)` with the view it was read from (a test that reads where that view is shown now, its
  /// layers mid-animation).
  public static func tagged(_ id: String, in window: NSWindow, pastLeftEdge: Bool = false) -> (view: NSView, frame: NSRect)? {
    for (view, local) in targets(id, in: window) {
      guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
      let rect = view.convert(local, to: nil)
      // On screen: not past the window's left edge, nor its right one (a hidden sidebar on the right waits there).
      let inside = rect.maxX > 0 && rect.minX < (window.contentView?.bounds.width ?? .infinity)
      if rect.width > 0, rect.height > 0, pastLeftEdge || inside { return (view, rect) }
    }
    return nil
  }

  /// The part of the tagged view inside the visible part of its scroll view (and of the window), in `window`
  /// coordinates; nil when none of it is visible. Use it before clicking a control inside a scroll view. (Computed from
  /// the clip view: `visibleRect` of a view hosted in a scroll view reported the whole list.)
  public static func visibleFrame(_ id: String, in window: NSWindow) -> NSRect? {
    for (view, local) in targets(id, in: window) {
      guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
      var rect = view.convert(local, to: nil)
      var scroll = view.enclosingScrollView
      while let clip = scroll?.contentView {
        rect = rect.intersection(clip.convert(clip.bounds, to: nil))
        scroll = scroll?.enclosingScrollView
      }
      if let content = window.contentView { rect = rect.intersection(content.convert(content.bounds, to: nil)) }
      if !rect.isNull, rect.width > 0, rect.height > 0, rect.maxX > 0 { return rect }
    }
    return nil
  }

  /// Window frame of the visible part of the scroll view the tagged view is in (nil when it isn't in one): where a
  /// test turns the wheel to bring the view into sight.
  public static func scrollViewport(_ id: String, in window: NSWindow) -> NSRect? {
    for (view, _) in targets(id, in: window) {
      guard view.window === window, let clip = view.enclosingScrollView?.contentView else { continue }
      return clip.convert(clip.bounds, to: nil)
    }
    return nil
  }

  /// Every live view tagged `id` in `window`, on screen or not (a copy kept mounted off screen counts), in `window`
  /// coordinates: for a test that one control is drawn once.
  public static func frames(_ id: String, in window: NSWindow) -> [NSRect] {
    (views[id] ?? []).compactMap { entry in
      guard let view = entry.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return nil }
      let rect = view.convert(view.bounds, to: nil)
      return rect.width > 0 && rect.height > 0 ? rect : nil
    }
  }

  /// The live view tagged `id` in `window` (its tag's own view): the same object for as long as that view is kept, a
  /// new one when it's torn down and built again (a test that something isn't rebuilt).
  public static func taggedView(_ id: String, in window: NSWindow) -> NSView? {
    (views[id] ?? []).reversed().compactMap(\.view).first { $0.window === window }
  }

  /// Ids currently tagged in `window` with the given prefix (diagnostics).
  public static func ids(prefix: String, in window: NSWindow) -> [String] {
    views.keys.filter { $0.hasPrefix(prefix) && frame($0, in: window) != nil }.sorted()
  }
}

/// The older name, kept so tests and branches written against it build.
public typealias E2EViewFrames = UIAnchors
