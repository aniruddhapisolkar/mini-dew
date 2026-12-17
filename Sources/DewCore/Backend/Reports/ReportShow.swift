import Foundation

// Show me: a Dew team reply can carry up to 3 buttons that show the person where something is in Dew. A button names
// one of Dew's own controls (an anchor, `UIAnchors`) or one of Help's bundled guides; the app owns what each does: it
// opens what holds the control and plays Help's guide box on it, or plays the guide. It only points and opens: nothing
// is changed for the person, and there's no command, address or script in it.

/// A button on a Dew team reply (`GET /v1/tickets/<code>` › `messages[].show`).
public struct DewReportShow: Codable, Equatable, Sendable {
  public enum Target: Equatable, Sendable {
    /// One of `ReportShow.targets`: `settings.preview-links`, `sidebar.tidy`, `tabRow.row.{front}`.
    case anchor(String)
    /// A bundled guide's id (`Resources/Help/guide-<id>.json`).
    case guide(String)
  }

  public var target: Target
  /// The button's words, when the team set them.
  public var label: String?
  /// What the guide card says, when the team wrote it.
  public var note: String?

  public init(_ target: Target, label: String? = nil, note: String? = nil) {
    self.target = target; self.label = label; self.note = note
  }

  private enum CodingKeys: String, CodingKey { case anchor, guide, label, note }

  /// One item; a kind this version doesn't know (neither `anchor` nor `guide`) fails, and `ReportShowList` drops it.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let anchor = try c.decodeIfPresent(String.self, forKey: .anchor) {
      target = .anchor(anchor)
    } else if let guide = try c.decodeIfPresent(String.self, forKey: .guide) {
      target = .guide(guide)
    } else {
      throw DecodingError.dataCorruptedError(forKey: .anchor, in: c, debugDescription: "neither anchor nor guide")
    }
    label = try c.decodeIfPresent(String.self, forKey: .label)
    note = try c.decodeIfPresent(String.self, forKey: .note)
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch target {
    case .anchor(let id): try c.encode(id, forKey: .anchor)
    case .guide(let id): try c.encode(id, forKey: .guide)
    }
    try c.encodeIfPresent(label, forKey: .label)
    try c.encodeIfPresent(note, forKey: .note)
  }
}

/// A message's buttons as decoded: items of a kind this version doesn't know are dropped, not the whole thread.
public struct ReportShowList: Codable, Equatable, Sendable {
  public var items: [DewReportShow]
  public init(_ items: [DewReportShow]) { self.items = items }

  private struct Lenient: Decodable {
    let item: DewReportShow?
    init(from decoder: any Decoder) throws { item = try? DewReportShow(from: decoder) }
  }

  public init(from decoder: any Decoder) throws {
    items = try decoder.singleValueContainer().decode([Lenient].self).compactMap(\.item)
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.singleValueContainer()
    try c.encode(items)
  }
}

public enum ReportShow {
  // A button's title fits it (design rule K3: a reply's buttons side by side at one width, never wrapped or cut). The
  // narrowest a button gets is a third of the thread (510 pt, `WideDialog`'s content, less two 8 pt gaps: 164 pt). A
  // button is its title's width and 52 pt (`PromptCard.ActionButton.idealWidth`: its label's 2 pt inset each side, less
  // the 4 it takes back, 15 pt padding each side, the scope symbol's 17 pt and 5 after it), so 112 pt is left for the
  // title; 111 here, as the label rounds its width up to a point. The server and the mock refuse a title wider than
  // that, measured by `advances`. It's measured at Default Text size: at Large and up the title grows and the row
  // doesn't, so a title near the limit on a row of three can be cut short.

  /// The widest a title may be, in points.
  public static let titleRoom: Double = 111
  /// What each character from space (32) to ~ (126) takes in the buttons' font (13 pt semibold, the system font),
  /// rounded up to a tenth; any other character takes `otherAdvance`, more than an emoji takes there (19). Summing
  /// them comes out at or over what the text takes (kerning only narrows it), so a title that fits by them fits on
  /// screen.
  public static let advances: [Double] = [
    3.4, 4.4, 6.9, 8.5, 8.5, 12.9, 9.5, 4.3, 5.3, 5.3, 6.2, 8.5, 4.3, 6.2, 4.3, 4.2,
    8.6, 6.4, 8.1, 8.5, 8.7, 8.4, 8.6, 7.7, 8.7, 8.6, 4.3, 4.3, 8.5, 8.5, 8.5, 7.0,
    12.0, 9.2, 8.8, 9.5, 9.6, 7.9, 7.6, 9.8, 10.0, 3.9, 7.5, 9.0, 7.6, 11.6, 9.8, 10.1,
    8.5, 10.1, 8.8, 8.6, 8.4, 9.7, 9.1, 12.9, 9.2, 8.9, 8.7, 5.3, 4.2, 5.3, 8.5, 7.9,
    6.5, 7.5, 8.3, 7.5, 8.3, 7.6, 5.1, 8.2, 8.0, 3.5, 3.5, 7.5, 3.6, 11.8, 7.9, 7.9,
    8.2, 8.2, 5.4, 7.1, 5.1, 7.9, 7.4, 10.6, 7.3, 7.5, 7.2, 5.3, 3.7, 5.3, 8.5
  ]
  public static let otherAdvance: Double = 20

  /// `title`'s width by `advances`.
  public static func titleWidth(_ title: String) -> Double {
    title.unicodeScalars.reduce(0) { sum, c in
      let i = Int(c.value) - 32
      return sum + (advances.indices.contains(i) ? advances[i] : otherAdvance)
    }
  }
  /// The card's name: the Dew team, as the thread names them.
  public static let byline = "Dew team"

  /// What holds a control: opened before it's pointed at.
  public enum Opener: Equatable, Sendable {
    /// On screen already, or in a hidden sidebar or top bar, which the guide box shows.
    case onScreen
    /// Settings, at this section (its row scrolled into sight).
    case settings(PreferencesCategory)
    /// A Dew command that only shows something: Lazy Search, a workspace's settings, All workspaces.
    case command(String)
  }

  /// A control the team may point at: its id, what it is, where it is, and what holds it.
  public struct Target: Equatable, Sendable {
    public let id: String
    /// What a button says for it when a message has several and the team gave no label (`buttonTitle`).
    public let name: String
    public let description: String
    public let place: String
    public let opener: Opener
  }

  /// Shell anchors left out: shown only mid-action (a drag, keys being recorded, Find), a page's row other than the
  /// one in front (patterns), or Settings' own (they come from `SettingsSearch`, with their section).
  static let leftOut: Set<String> = ["applets.add", "preferences.shortcuts.refused", "findBar"]

  /// Shell anchors that need something opened first.
  static func shellOpener(_ id: String) -> Opener? {
    if id.hasPrefix("commandBar.") { return .command("lazySearch") }
    if id.hasPrefix("workspaceSettings.") { return .command("editWorkspaceSettings") }
    if id == "workspaceOverview.search" { return .command("showAllWorkspaces") }
    if id == "preferences.waypoints" { return .settings(.pagesAndLinks) }
    if id == "preferences.shortcuts.search" { return .settings(.shortcuts) }
    if id == "preferences.search" || id == "preferences.close" { return .settings(.general) }
    return nil
  }

  /// Where a shell control is, for the dashboard's list.
  @MainActor
  static func shellPlace(_ id: String) -> String {
    if id.hasPrefix("topbar.") { return "in the top bar" }
    if id.hasPrefix("sidebar") || id.hasPrefix("applets") || id.hasPrefix("workspaceRow.") || id.hasPrefix("workspaceTitle.") { return "in the sidebar" }
    return UIAnchors.whereIs(id).place
  }

  /// Every control the team may point at: each row and section of Settings (`SettingsSearch.entries`), Dew's other fixed
  /// controls, and the row of the page in front. The person's own settings included: a point only
  /// shows where, and what only the person answers is never an anchor. `server/convex/lib/showTargets.json` is written
  /// from this (`ReportShowTests`).
  @MainActor
  public static var targets: [Target] {
    var out: [Target] = []
    var seen: Set<String> = []
    func add(_ target: Target) { if seen.insert(target.id).inserted { out.append(target) } }
    // Not Plan & usage while billing is off for everyone: Settings opens General in its place, so the card would find
    // nothing. Its rows come back here when billing ships.
    for entry in SettingsSearch.entries() where entry.tab != .planAndUsage {
      guard let description = UIAnchors.describe(entry.anchor) ?? (entry.anchor.hasPrefix("preferences.") ? "\(entry.label)." : nil) else { continue }
      let where_ = entry.anchor.hasPrefix("preferences.category.")
        ? "Settings' list of sections"
        : "Settings › \(entry.tab.name)\(entry.group.map { " › \($0)" } ?? "")"
      // Its own label (a section's name, a row's title): the catalog names a section or a row with no switch of its
      // own only by what kind it is.
      add(Target(id: entry.anchor, name: entry.label, description: description, place: where_,
                 opener: .settings(entry.tab)))
    }
    for entry in UIAnchors.shellAnchors where !entry.isPattern && !leftOut.contains(entry.id) {
      let opener = shellOpener(entry.id)
      if entry.id.hasPrefix("preferences."), opener == nil { continue }
      add(Target(id: entry.id, name: UIAnchors.name(entry.id) ?? entry.id, description: entry.description, place: shellPlace(entry.id),
                 opener: opener ?? .onScreen))
    }
    add(Target(id: "tabRow.row.{front}", name: "The page's row", description: "The row of the page in front, in the sidebar.",
               place: "in the sidebar", opener: .onScreen))
    return out
  }

  /// `id`'s target, if the team may point at it in this version.
  @MainActor
  public static func target(_ id: String) -> Target? { targets.first { $0.id == id } }

  /// The words on a button: the team's label, else "Show me" when it's the message's only one, or the control's (or
  /// guide's) name when it has several. The server takes only those that fit (`titleRoom`).
  // Design exception W5: among several buttons each says what it shows (a control's name or the team's label), not a
  // verb: "Show me" on each would not tell them apart.
  @MainActor
  public static func buttonTitle(_ show: DewReportShow, among count: Int, guideTitle: (String) -> String? = { _ in nil }) -> String {
    if let label = show.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty { return label }
    guard count > 1 else { return "Show me" }
    switch show.target {
    case .anchor(let id): return target(id)?.name ?? "Show me"
    case .guide(let id): return guideTitle(id) ?? "Show me"
    }
  }

  /// What the card says without a note from the team: a Settings row is where it's changed; another control, its line in
  /// the catalog.
  @MainActor
  public static func defaultNote(_ id: String) -> String {
    if id.hasPrefix("settings.") || id.hasPrefix("preferences.find.") { return "Here's where you change it." }
    if id.hasPrefix("tabRow.row.") { return "This is the page's row." }
    return UIAnchors.describe(id.replacingOccurrences(of: "{front}", with: "x")) ?? "Here it is."
  }

  /// What the card says when the control isn't on screen: when a Settings row shows ("Keep pinned pages on top shows
  /// with Classic sidebar on."), else that it isn't in this window.
  @MainActor
  public static func missingNote(_ id: String) -> String {
    let name = UIAnchors.name(id.replacingOccurrences(of: "{front}", with: "x")) ?? "It"
    if id.hasPrefix("settings."), let setting = DewSettings.setting(String(id.dropFirst("settings.".count))),
       let place = UIAnchors.place(for: setting), let when = place.shownWhen {
      return "\(place.label) shows \(when)."
    }
    let entries = SettingsSearch.entries()
    if let entry = entries.first(where: { $0.anchor == id }), let by = entry.revealedBy, let revealer = entries.first(where: { $0.anchor == by }) {
      return "\(entry.label) shows with \(revealer.label) on."
    }
    return "\(name) isn't in this window now."
  }
}

extension DewReportMessage {
  /// Its buttons (a Dew team reply's), those this version knows how to show.
  @MainActor
  public var knownShow: [DewReportShow] { show.filter { $0.isKnown } }
}

extension DewReportShow {
  /// This version can do it: an anchor in `ReportShow.targets`, or a guide bundled with it.
  @MainActor
  public var isKnown: Bool {
    switch target {
    case .anchor(let id): return ReportShow.target(id) != nil
    case .guide(let id): return Guide.bundled().contains { $0.id == id }
    }
  }
}
