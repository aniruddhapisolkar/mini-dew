import Foundation

/// A tweak: a small recipe built
/// only from Dew's own parts, which the person keeps. A recipe has no code: a name and an emoji, where it applies, and
/// steps from a fixed vocabulary that Dew turns into its own CSS, scripts and actions (page steps, commands and rules come
/// with their own pieces; this is the record they share). Kept per account and synced as a live-sync record (`tweak`),
/// readable on the server like link rules.
public struct Tweak: Identifiable, Hashable, Sendable {
  public var id: UUID
  public var recipe: TweakRecipe
  /// Its own switch. Whether it runs also depends on "Turn off all tweaks" and the ⌥ start (`BrowserLibrary.isTweakActive`).
  public var isOn: Bool
  /// The current version's number: 1 when kept, one more with each change.
  public var version: Int
  /// The earlier versions, newest first: at most `TweakVersion.kept - 1`, so with the current one a tweak keeps its last
  /// 10.
  public var versions: [TweakVersion]
  /// Who drafted it, and the page it was read from.
  public var source: TweakSource
  public var createdAt: Date
  /// When its recipe last changed (a switch doesn't count).
  public var updatedAt: Date
  /// Its place in Settings › Tweaks, set by the library.
  public var sortKey: Double

  public init(id: UUID = UUID(), recipe: TweakRecipe, isOn: Bool = true, version: Int = 1, versions: [TweakVersion] = [],
              source: TweakSource = TweakSource(), createdAt: Date = Date(), updatedAt: Date? = nil, sortKey: Double = 0) {
    self.id = id
    self.recipe = recipe
    self.isOn = isOn
    self.version = max(1, version)
    self.versions = versions
    self.source = source
    self.createdAt = Self.instant(createdAt)
    self.updatedAt = Self.instant(updatedAt ?? createdAt)
    self.sortKey = sortKey
  }

  /// A time as tweaks keep it: whole milliseconds, so it reads back the same from the database and from another Mac.
  public static func instant(_ date: Date) -> Date {
    Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
  }

  /// This tweak with `recipe` as its next version: the current one goes to the top of `versions`, the oldest past 10 go.
  public func changed(to recipe: TweakRecipe, by: String = "you", at date: Date = Date()) -> Tweak {
    var next = self
    next.versions = Array(([TweakVersion(version: version, recipe: self.recipe, savedAt: updatedAt, by: source.by)] + versions)
      .prefix(TweakVersion.kept - 1))
    next.version = version + 1
    next.recipe = recipe
    next.updatedAt = Self.instant(date)
    next.source.by = by
    return next
  }

  /// This tweak back at an earlier version, kept as a new one (going back is a change like any other, so it can be undone
  /// the same way). Nil when that version is no longer kept, or is the current one.
  public func restored(version wanted: Int, at date: Date = Date()) -> Tweak? {
    guard wanted != version, let old = versions.first(where: { $0.version == wanted }) else { return nil }
    return changed(to: old.recipe, at: date)
  }
}

/// What a tweak is and does: the part an agent drafts and the person keeps.
public struct TweakRecipe: Hashable, Sendable, Codable {
  public enum Kind: String, Hashable, Sendable, CaseIterable {
    /// How a site looks and a few things it does on load.
    case page
    /// A named list of Dew actions in the command bar, or a saved Dew Agent prompt.
    case command
    /// When something happens, Dew does something.
    case rule

    public var title: String {
      switch self {
      case .page: "Page"
      case .command: "Command"
      case .rule: "Rule"
      }
    }
  }

  public var name: String
  public var emoji: String
  /// `Kind`'s raw value. Kept as written: a kind a newer Dew added is kept whole here and never run
  /// (`knownKind` is nil).
  public var kind: String
  public var scope: TweakWhere
  /// Steps from the kind's vocabulary, each `{"verb": arguments}`. Kept as written, so a step a newer Dew added survives
  /// a round trip through this one.
  public var steps: [LiveValue]

  public init(name: String, emoji: String = TweakRecipe.defaultEmoji, kind: Kind, scope: TweakWhere = TweakWhere(), steps: [LiveValue]) {
    self.init(name: name, emoji: emoji, kind: kind.rawValue, scope: scope, steps: steps)
  }

  public init(name: String, emoji: String, kind: String, scope: TweakWhere, steps: [LiveValue]) {
    self.name = name
    self.emoji = emoji
    self.kind = kind
    self.scope = scope
    self.steps = steps
  }

  public static let defaultEmoji = "✨"

  public var knownKind: Kind? { Kind(rawValue: kind) }

  // As the tweak format writes them: `where` is a Swift keyword, so the property is `scope`.
  private enum CodingKeys: String, CodingKey { case name, emoji, kind, scope = "where", steps }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    name = try c.decode(String.self, forKey: .name)
    emoji = try c.decodeIfPresent(String.self, forKey: .emoji) ?? Self.defaultEmoji
    kind = try c.decode(String.self, forKey: .kind)
    scope = try c.decodeIfPresent(TweakWhere.self, forKey: .scope) ?? TweakWhere()
    steps = try c.decodeIfPresent([LiveValue].self, forKey: .steps) ?? []
  }

  /// As live sync and the database keep it: `{name, emoji, kind, where: {site?, workspace?}, steps}`.
  public var value: LiveValue {
    var place: [String: LiveValue] = [:]
    if let site = scope.site { place["site"] = .string(site) }
    if let ws = scope.workspaceID { place["workspace"] = .string(ws.uuidString) }
    return .object(["name": .string(name), "emoji": .string(emoji), "kind": .string(kind), "where": .object(place), "steps": .array(steps)])
  }

  public init?(value: LiveValue) {
    guard let o = value.object, let name = o["name"]?.string, let kind = o["kind"]?.string else { return nil }
    let place = o["where"]?.object ?? [:]
    self.init(name: name, emoji: o["emoji"]?.string ?? Self.defaultEmoji, kind: kind,
              scope: TweakWhere(site: place["site"]?.string, workspaceID: place["workspace"]?.uuid), steps: o["steps"]?.array ?? [])
  }
}

/// Where a tweak applies: per account, with "only in <workspace>" as a where.
public struct TweakWhere: Hashable, Sendable, Codable {
  /// The site (registrable domain, as agent grants use: `SiteMatching.site`). Nil: not tied to a site (a command).
  public var site: String?
  /// Only in this workspace. Nil: every workspace.
  public var workspaceID: UUID?

  public init(site: String? = nil, workspaceID: UUID? = nil) {
    self.site = site
    self.workspaceID = workspaceID
  }

  private enum CodingKeys: String, CodingKey { case site, workspaceID = "workspace" }
}

/// One of a tweak's earlier versions (`Tweak.versions`).
public struct TweakVersion: Hashable, Sendable {
  /// How many versions a tweak keeps, the current one included (every tweak keeps its last 10).
  public static let kept = 10

  public var version: Int
  public var recipe: TweakRecipe
  public var savedAt: Date
  /// Who made that version ("you", "Dew Agent", an agent's name).
  public var by: String?

  public init(version: Int, recipe: TweakRecipe, savedAt: Date, by: String? = nil) {
    self.version = version
    self.recipe = recipe
    self.savedAt = Tweak.instant(savedAt)
    self.by = by
  }

  public var value: LiveValue {
    .object(["version": .number(Double(version)), "recipe": recipe.value, "savedAt": .number(savedAt.timeIntervalSince1970),
             "by": LiveValue(by)])
  }

  public init?(value: LiveValue) {
    guard let o = value.object, let n = o["version"]?.number, let recipe = o["recipe"].flatMap(TweakRecipe.init(value:)) else { return nil }
    self.init(version: Int(n), recipe: recipe, savedAt: o["savedAt"]?.date ?? Date(timeIntervalSince1970: 0), by: o["by"]?.string)
  }
}

/// Who drafted a tweak (the card says so), and the site it was read from: a proposal made while Dew Agent read a page is
/// marked "suggested while reading <site>", since a page can try to talk an agent into one.
public struct TweakSource: Hashable, Sendable {
  /// "you", "Dew Agent", or an outside agent's name (`AgentIdentity`).
  public var by: String
  public var whileReading: String?

  public init(by: String = "you", whileReading: String? = nil) {
    self.by = by
    self.whileReading = whileReading
  }

  public var value: LiveValue { .object(["by": .string(by), "whileReading": LiveValue(whileReading)]) }

  public init(value: LiveValue?) {
    let o = value?.object ?? [:]
    self.init(by: o["by"]?.string ?? "you", whileReading: o["whileReading"]?.string)
  }
}

/// What a recipe may be: checked before a tweak is kept, whoever drafted it. These are
/// the checks every kind shares; each kind's steps are checked by its own piece, against its vocabulary.
public enum TweakCheck {
  public static let maxName = 60
  public static let maxSteps = 40
  /// A recipe's size as JSON. With the current version and 9 earlier ones, a tweak's record stays under the server's
  /// 64 KB for tweaks.
  public static let maxRecipeBytes = 4 * 1024

  public enum Problem: Equatable, Sendable, CustomStringConvertible {
    case noName, nameTooLong, nameCharacters, emoji, unknownKind(String), noSteps, tooManySteps, badStep(Int), site(String), needsSite, tooLarge
    /// A step of a page tweak that isn't in its vocabulary (`PageTweakCheck`), and why.
    case pageStep(Int, String)
    /// A step of a command tweak that isn't in its vocabulary (`CommandTweakCheck`), and why.
    case commandStep(Int, String)

    public var description: String {
      switch self {
      case .noName: "A tweak needs a name."
      case .nameTooLong: "A tweak's name is at most \(maxName) characters."
      case .nameCharacters: "A tweak's name is one line of plain text."
      case .emoji: "A tweak's emoji is one emoji."
      case .unknownKind(let kind): "“\(kind)” isn't a kind of tweak this Dew knows."
      case .noSteps: "A tweak needs at least one step."
      case .tooManySteps: "A tweak has at most \(maxSteps) steps."
      case .badStep(let i): "Step \(i + 1) isn't one step: each is {\"step\": …}."
      case .site(let site): "“\(site)” isn't a website."
      case .needsSite: "A page tweak applies to one site."
      case .tooLarge: "A tweak is at most \(maxRecipeBytes / 1024) KB."
      case .pageStep(let i, let why): "Step \(i + 1) \(why)."
      case .commandStep(let i, let why): "Step \(i + 1) \(why)."
      }
    }
  }

  /// The recipe tidied for keeping: the name trimmed, the site as its registrable domain, a missing emoji the default.
  /// Problems, if any, in the order above; a recipe with none can be kept.
  public static func check(_ recipe: TweakRecipe) -> (recipe: TweakRecipe, problems: [Problem]) {
    var r = recipe
    var problems: [Problem] = []
    r.name = r.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if r.name.isEmpty { problems.append(.noName) }
    if r.name.count > maxName { problems.append(.nameTooLong) }
    if !isPlainName(r.name) { problems.append(.nameCharacters) }
    r.emoji = r.emoji.trimmingCharacters(in: .whitespacesAndNewlines)
    if r.emoji.isEmpty { r.emoji = TweakRecipe.defaultEmoji }
    if !isOneEmoji(r.emoji) { problems.append(.emoji) }
    if r.knownKind == nil { problems.append(.unknownKind(r.kind)) }
    if r.steps.isEmpty { problems.append(.noSteps) }
    if r.steps.count > maxSteps { problems.append(.tooManySteps) }
    for (i, step) in r.steps.enumerated() where !isStep(step) { problems.append(.badStep(i)); break }
    if let site = r.scope.site {
      if let tidy = self.site(site) { r.scope.site = tidy } else { problems.append(.site(site)) }
    } else if r.knownKind == .page {
      problems.append(.needsSite)
    }
    if r.knownKind == .page, !problems.contains(where: { if case .badStep = $0 { true } else { false } }) {
      problems += PageTweakCheck.problems(r.steps).map { .pageStep($0.index, $0.why) }
    }
    if r.knownKind == .command, !problems.contains(where: { if case .badStep = $0 { true } else { false } }) {
      problems += CommandTweakCheck.problems(r.steps).map { .commandStep($0.index, $0.why) }
    }
    if bytes(r) > maxRecipeBytes { problems.append(.tooLarge) }
    return (r, problems)
  }

  /// No characters that hide or reorder what a name says: control characters, line and paragraph separators, bidi
  /// controls (U+202A–U+202E, U+2066–U+2069), the zero-width space and the byte-order mark. Other format characters stay:
  /// the zero-width joiner and non-joiner (emoji sequences, Persian and Indic text), the variation selector, tag letters
  /// (flags), soft hyphens.
  static func isPlainName(_ name: String) -> Bool {
    !name.unicodeScalars.contains { scalar in
      switch scalar.value {
      case 0x202A...0x202E, 0x2066...0x2069, 0x200B, 0xFEFF: return true
      default: break
      }
      switch scalar.properties.generalCategory {
      case .control, .lineSeparator, .paragraphSeparator: return true
      default: return false
      }
    }
  }

  /// One emoji: one character made only of emoji (with the variation selector, joiners, keycaps and tag letters that
  /// build them), shown as an emoji: "🩳", "☀️", "1️⃣", "👩‍💻", a flag. Not "1", "©" alone, "é", "中", or an invisible
  /// character.
  static func isOneEmoji(_ s: String) -> Bool {
    guard s.count == 1 else { return false }
    let builders: Set<UInt32> = [0xFE0F, 0x200D, 0x20E3]
    let scalars = s.unicodeScalars
    guard scalars.allSatisfy({ $0.properties.isEmoji || builders.contains($0.value) || (0xE0020...0xE007F).contains($0.value) }) else {
      return false
    }
    // At least one emoji itself: a selector or joiner alone shows nothing.
    let isBuilder = { (scalar: Unicode.Scalar) in builders.contains(scalar.value) || (0xE0020...0xE007F).contains(scalar.value) }
    guard scalars.contains(where: { $0.properties.isEmoji && !isBuilder($0) }) else { return false }
    return scalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F || $0.value == 0x20E3 }
  }

  /// One step: an object with one key, a lowercase verb (`hide`, `open`, `move-to-folder`).
  static func isStep(_ step: LiveValue) -> Bool {
    guard let o = step.object, o.count == 1, let verb = o.keys.first else { return false }
    return verb.range(of: "^[a-z][a-z0-9-]{0,31}$", options: .regularExpression) != nil
  }

  /// A site as tweaks keep it: a web host (typed or as a link; a Unicode name as its punycode) cut to its registrable
  /// domain (`SiteMatching.site`). Nil for anything else: Dew's own pages, files, other schemes, single labels, IP
  /// addresses, malformed labels (`a..com`, `-x-.com`), and a public suffix by itself (`co.uk`, `github.io`).
  ///
  /// A host under a platform where each person's site is a subdomain keeps its label (`personalSiteSuffixes`:
  /// `alice.substack.com`, `x.myshopify.com`), beyond the hosting platforms `SiteMatching` lists.
  public static func site(_ text: String) -> String? {
    var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.contains("://") {
      guard let url = URL(string: t), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = url.host(percentEncoded: false) else { return nil }
      t = host
    }
    if let slash = t.firstIndex(of: "/") { t = String(t[..<slash]) }
    if let colon = t.lastIndex(of: ":"), t[t.index(after: colon)...].allSatisfy(\.isNumber) { t = String(t[..<colon]) }
    t = t.lowercased()
    if !t.allSatisfy(\.isASCII) {
      var c = URLComponents()
      c.host = t
      guard let encoded = c.encodedHost?.lowercased(), encoded.allSatisfy(\.isASCII) else { return nil }
      t = encoded
    }
    if t.hasPrefix("www.") { t.removeFirst(4) }
    let labels = t.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.count >= 2, t.count <= 253, labels.allSatisfy(isLabel),
          !(labels.last ?? "").allSatisfy(\.isNumber),
          !SiteMatching.multiLabelSuffixes.contains(t) else { return nil }
    // A person's own site on a platform: its label too, so a tweak for one blog isn't for all of them.
    if let suffix = personalSiteSuffixes.first(where: { t.hasSuffix("." + $0) }),
       let label = t.dropLast(suffix.count + 1).split(separator: ".").last {
      return "\(label).\(suffix)"
    }
    return SiteMatching.site(of: t)
  }

  /// Platforms where each person's site is a subdomain, beyond `SiteMatching`'s list (which passwords and agent grants
  /// share): a tweak's site keeps the label under them (`alice.substack.com`, not `substack.com`). The platform's own site
  /// (`substack.com`) is a site as it is.
  static let personalSiteSuffixes: [String] = [
    "substack.com", "myshopify.com", "wordpress.com", "tumblr.com", "notion.site", "webflow.io", "wixsite.com",
    "squarespace.com", "itch.io", "neocities.org", "carrd.co", "bandcamp.com", "medium.com", "ghost.io", "framer.website",
  ]

  /// A host's label: 1–63 letters, digits and hyphens, not starting or ending with a hyphen.
  static func isLabel(_ label: Substring) -> Bool {
    guard (1...63).contains(label.count), label.first != "-", label.last != "-" else { return false }
    return label.allSatisfy { ($0.isASCII && $0.isLetter) || ($0.isASCII && $0.isNumber) || $0 == "-" }
  }

  static func bytes(_ recipe: TweakRecipe) -> Int {
    (try? JSONEncoder().encode(recipe.value).count) ?? .max
  }
}
