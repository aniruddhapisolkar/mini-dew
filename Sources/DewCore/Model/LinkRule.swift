import Foundation

/// An "always open in" rule (Air Traffic): a link from another app that matches opens in the rule's workspace. Rules
/// are one list (Settings › Pages & Links › Waypoints), for workspaces only: the workspace's profile comes along with it.
///
/// A rule matches when the link **contains** its text ("github.com" also catches gist.github.com and a
/// search for "github.com"), or **is exactly** it, which ignores the scheme, a leading "www.", a trailing "/" and the
/// "#…" part (the "?…" part still has to match). When several match, "is exactly" wins, then the longest text, then the
/// first in the list (`LinkRule.best`). A rule whose workspace is archived is paused: it acts as if it weren't there
/// until the workspace comes back (`BrowserLibrary.linkRule(for:)`).
public struct LinkRule: Identifiable, Hashable, Sendable, Codable {
  public enum Match: String, Hashable, Sendable, Codable, CaseIterable {
    case contains, exactly

    public var title: String {
      switch self {
      case .contains: "contains"
      case .exactly: "is exactly"
      }
    }
  }

  public var id: UUID
  public var match: Match
  /// As typed (the list shows it so); compared trimmed and lowercased (`key`).
  public var text: String
  /// External links' id (an earlier build's rule, saved here or sent by an older Mac) reads as Junk drawer's, where
  /// External links went: the rule opens there, its menu shows Junk drawer, and a save or sync writes
  /// Junk drawer's id, which older builds know too.
  public var workspaceID: UUID { didSet { if workspaceID == Workspace.externalLinksID { workspaceID = Self.target(workspaceID) } } }
  /// Its place in the list (`BrowserLibrary.linkRules`), set by the library.
  public var sortKey: Double = 0

  public init(id: UUID = UUID(), match: Match = .contains, text: String, workspaceID: UUID, sortKey: Double = 0) {
    self.id = id
    self.match = match
    self.text = text
    self.workspaceID = Self.target(workspaceID)
    self.sortKey = sortKey
  }

  /// Where a rule naming `id` opens: Junk drawer for External links' old id, else `id`.
  public nonisolated static func target(_ id: UUID) -> UUID {
    id == Workspace.externalLinksID ? Workspace.quickWorkspaceId : id
  }

  private enum CodingKeys: String, CodingKey { case id, match, text, workspaceID, sortKey }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    match = (try? c.decodeIfPresent(Match.self, forKey: .match)) ?? .contains
    text = try c.decode(String.self, forKey: .text)
    workspaceID = Self.target(try c.decode(UUID.self, forKey: .workspaceID))
    sortKey = try c.decodeIfPresent(Double.self, forKey: .sortKey) ?? 0
  }

  /// The text as compared: trimmed, lowercased; for "is exactly" also tidied like the link (`tidy`).
  public var comparedText: String {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return match == .exactly ? Self.tidy(t) : t
  }

  /// One rule per match and text: saving a rule with the same key replaces the old one.
  public var key: String { "\(match.rawValue)|\(comparedText)" }

  public var isEmpty: Bool { comparedText.isEmpty }

  /// Whether `url` is a link this rule sends to its workspace (web links only).
  public func matches(_ url: URL) -> Bool {
    guard Self.isWebLink(url) else { return false }
    let t = comparedText
    guard !t.isEmpty else { return false }
    switch match {
    case .contains: return url.absoluteString.lowercased().contains(t)
    case .exactly: return Self.tidy(url.absoluteString) == t
    }
  }

  /// "is exactly"'s comparison form: lowercased, without the scheme, a leading "www.", the "#…" part and a trailing "/".
  public static func tidy(_ s: String) -> String {
    var t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let r = t.range(of: "^[a-z][a-z0-9+.-]*://", options: .regularExpression) { t.removeSubrange(r) }
    if t.hasPrefix("www.") { t.removeFirst(4) }
    if let hash = t.firstIndex(of: "#") { t = String(t[..<hash]) }
    while t.hasSuffix("/") { t.removeLast() }
    return t
  }

  public static func isWebLink(_ url: URL) -> Bool {
    let scheme = url.scheme?.lowercased()
    return scheme == "http" || scheme == "https"
  }

  /// The rule a link follows among `rules` (those `isActive` lets count): "is exactly" first, then the longest text, then
  /// the first in the list. Nil when none matches.
  public static func best(for url: URL, in rules: [LinkRule], isActive: (LinkRule) -> Bool = { _ in true }) -> LinkRule? {
    rules.enumerated()
      .filter { isActive($0.element) && $0.element.matches(url) }
      .min { a, b in
        let (ra, rb) = (a.element, b.element)
        if ra.match != rb.match { return ra.match == .exactly }
        if ra.comparedText.count != rb.comparedText.count { return ra.comparedText.count > rb.comparedText.count }
        return a.offset < b.offset
      }?.element
  }

  /// The text "Remember" saves from the mini-window: the site the page is on, without "www.".
  public static func siteText(for url: URL?) -> String? {
    guard let url, isWebLink(url), var host = url.host()?.lowercased(), !host.isEmpty else { return nil }
    if host.hasPrefix("www.") { host.removeFirst(4) }
    return host
  }
}

/// How links from other apps preview in the mini-window first (Settings › Pages & Links).
public enum LinkPreviewMode: String, Hashable, Sendable, Codable, CaseIterable {
  /// Every link previews (the switch on, the default).
  case always
  /// Only links without a rule; a link with one goes straight to its workspace, with a toast to change it.
  case withoutRule
  /// No link previews (the switch off).
  case never

  /// Its row, on Settings › Pages & Links and in Waypoints' footer, where people look for it beside the waypoints.
  public static let settingTitle = "Preview in the mini-window first"
  public static let settingSubtitle = "A link that skips it opens in its workspace, with a toast to move it."

  public var title: String {
    switch self {
    case .always: "Always"
    case .withoutRule: "Links without a rule"
    case .never: "Never"
    }
  }

  /// Whether a link previews, given whether it follows a rule.
  public func previews(hasRule: Bool) -> Bool {
    switch self {
    case .always: true
    case .withoutRule: !hasRule
    case .never: false
    }
  }
}

extension Workspace {
  /// The page of this workspace at `url`'s address, compared like an "is exactly" rule (the scheme, "www.", a trailing
  /// "/" and the "#…" part aside; the "?…" part counts): a link from another app shows it instead of a copy.
  /// Pages being closed don't count.
  public func openPage(at url: URL) -> BrowserTab? {
    guard LinkRule.isWebLink(url) else { return nil }
    let address = LinkRule.tidy(url.absoluteString)
    return tabs.first { tab in
      guard !tab.liveState.pendingDeletion, let page = tab.url else { return false }
      return LinkRule.tidy(page.absoluteString) == address
    }
  }
}
