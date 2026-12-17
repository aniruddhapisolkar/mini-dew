import Foundation

/// What suggestions offer: one of Dew's settings, an "always open in" link rule, and (held last
/// in case it's dropped) a site's zoom for the person's other Macs. Each reads `SuggestionLog`; the app records
/// the signals (never from incognito or for an agent) and makes the change when one is taken.
public extension SuggestionSignal {
  /// The page's address looked at: Copy link, or the title clicked to see or edit it.
  static let addressChecked = SuggestionSignal("address-checked")

  /// A link from another app to `host` (its exact host, `PagePreference.normalizedHost`: docs.google.com isn't
  /// mail.google.com), moved by the person from where it opened to `workspace`.
  static func linkMoved(host: String, to workspace: UUID) -> SuggestionSignal {
    SuggestionSignal("link-moved", "\(host)>\(workspace.uuidString)")
  }

  /// A page at `host` zoomed with ⌘+ / ⌘− on this Mac. By exact host, as site settings match (`pagePreference(for:)`):
  /// zooming docs.google.com is about docs.google.com, never google.com.
  static func zoomed(host: String) -> SuggestionSignal { SuggestionSignal("zoomed", host) }

  // A page's address becomes the host its signals are about through `host(of:)` (Suggestions.swift), as forgetting a site
  // whose pages left history does.

  /// A page at `url` zoomed with ⌘+ / ⌘−; nil for a page with no host.
  static func zoomed(url: URL?) -> SuggestionSignal? { host(of: url).map { zoomed(host: $0) } }

  /// A link from another app at `url`, moved by the person to `workspace`; nil for a page with no host.
  static func linkMoved(url: URL?, to workspace: UUID) -> SuggestionSignal? { host(of: url).map { linkMoved(host: $0, to: workspace) } }
}

/// "Show the website name in the top bar?" (Settings › General › Website name in the top bar): the address checked on 3 different days in a week while the title bar shows
/// the page's title.
@MainActor
public final class AddressSuggestions: SuggestionMaker {
  public static let kind = "address-in-title-bar"
  public let kinds = [kind]
  /// Whether the title bar shows the address already.
  let showsAddress: () -> Bool
  let perform: @MainActor @Sendable () -> Void

  public init(showsAddress: @escaping () -> Bool, perform: @escaping @MainActor @Sendable () -> Void) {
    self.showsAddress = showsAddress
    self.perform = perform
  }

  public func suggestions(from log: SuggestionLog, at date: Date) -> [Suggestion] {
    let days = log.days(.addressChecked, within: 7, at: date)
    guard !showsAddress(), days >= 3 else { return [] }
    return [Suggestion(id: Self.kind, kind: Self.kind, title: "Show the website name in the top bar?",
                       detail: "Checked an address on \(days) days this week", actionTitle: "Show website name", icon: "link",
                       perform: perform)]
  }
}

/// "Open linear.app links in Work?": links from other apps to one host, moved by the person to the same workspace 3 times
/// in a month, with no "always open in" rule for it. Shown while a page of that host's site is in front.
@MainActor
public final class LinkRuleSuggestions: SuggestionMaker {
  public static let kind = "link-rule"
  public let kinds = [kind]
  private weak var library: BrowserLibrary?
  let perform: @MainActor @Sendable (_ site: String, _ workspace: UUID) -> Void

  public init(library: BrowserLibrary, perform: @escaping @MainActor @Sendable (_ site: String, _ workspace: UUID) -> Void) {
    self.library = library
    self.perform = perform
  }

  public func suggestions(from log: SuggestionLog, at date: Date) -> [Suggestion] {
    guard let library else { return [] }
    var out: [(times: Int, s: Suggestion)] = []
    for signal in log.signals(of: "link-moved") {
      let parts = signal.subject.split(separator: ">", maxSplits: 1).map(String.init)
      guard parts.count == 2, let id = UUID(uuidString: parts[1]) else { continue }
      let host = parts[0]
      let times = log.times(signal, at: date)
      // A rule that already sends this host's links somewhere: the host is in its text, or its text in the host
      // ("google.com" covers docs.google.com).
      guard times >= 3, let ws = library.workspaces.first(where: { $0.id == id }), !ws.isPrivate, !ws.isBuiltIn,
            !library.linkRules.contains(where: { $0.comparedText.contains(host) || host.contains($0.comparedText) }) else { continue }
      let title = ws.displayTitle
      out.append((times, Suggestion(id: "\(Self.kind)|\(host)|\(id.uuidString)", kind: Self.kind, title: "Open \(host) links in \(title)?",
                                    detail: "Moved there \(times) times", actionTitle: "Always open in \(title)",
                                    icon: "arrow.triangle.branch", place: .site(SiteMatching.site(of: host))) { [perform] in perform(host, id) }))
    }
    return out.sorted { $0.times > $1.times }.map(\.s)
  }
}

/// "Keep 125% for docs.example.com on other Macs?": a host zoomed with ⌘+ / ⌘− on this Mac on 2 different days, its page
/// there now at another zoom than the default, while its synced zoom (by exact host, as site settings match) is the default, on an account that has another Mac
/// (Chromium remembers ⌘+ / ⌘− per site on one Mac only; the site menu's zoom is the synced setting). Worded plainly
/// about other Macs, and last in c2's order.
@MainActor
public final class ZoomSuggestions: SuggestionMaker {
  public static let kind = "site-zoom"
  public let kinds = [kind]
  /// The zoom of `host`'s page in front now, percent; nil when none is.
  let pageZoom: (String) -> Int?
  /// `host`'s synced zoom (its site settings' zoom, or the default's when it has none of its own), percent.
  let siteZoom: (String) -> Int
  /// The default zoom (Settings' default row), percent: a host at it has nothing of its own to keep.
  let defaultZoom: () -> Int
  let hasAnotherMac: () -> Bool
  /// A command's keys as hints show them (`ShortcutStore.glyphs(for:)`), nil when it has none: the line names Zoom in's
  /// and Zoom out's keys only when they have some.
  let keys: (CommandID) -> String?
  let perform: @MainActor @Sendable (_ site: String, _ percent: Int) -> Void

  public init(pageZoom: @escaping (String) -> Int?, siteZoom: @escaping (String) -> Int, defaultZoom: @escaping () -> Int = { 100 },
              hasAnotherMac: @escaping () -> Bool, keys: @escaping (CommandID) -> String? = { _ in nil },
              perform: @escaping @MainActor @Sendable (_ site: String, _ percent: Int) -> Void) {
    self.pageZoom = pageZoom
    self.siteZoom = siteZoom
    self.defaultZoom = defaultZoom
    self.hasAnotherMac = hasAnotherMac
    self.keys = keys
    self.perform = perform
  }

  public func suggestions(from log: SuggestionLog, at date: Date) -> [Suggestion] {
    guard hasAnotherMac() else { return [] }
    return log.signals(of: "zoomed").compactMap { signal in
      let host = signal.subject
      // Against the default zoom, not 100%: with a 110% default, a host without its own zoom reads 110.
      let base = defaultZoom()
      guard log.days(signal, at: date) >= 2, let percent = pageZoom(host), percent != base, siteZoom(host) == base else { return nil }
      return Suggestion(id: "\(Self.kind)|\(host)|\(percent)", kind: Self.kind, title: "Keep \(percent)% for \(host) on other Macs?",
                        detail: ShortcutSentences.zoomStaysHere(zoomIn: keys(.zoomIn), zoomOut: keys(.zoomOut)), actionTitle: "Keep \(percent)% everywhere", icon: "plus.magnifyingglass",
                        place: .site(SiteMatching.site(of: host))) { [perform] in perform(host, percent) }
    }
  }
}
