import AppKit

/// A command's icon the person chose (an SF Symbol, preferred, or an emoji; 2026-11-30): every button for the
/// command, in any place, its Lazy Search and
/// ⌘K rows, the Customize Buttons list and the New menu show it instead of Dew's. Kept per command in the layout
/// (`ButtonLayout.icons`), so it syncs with the buttons. Set through Dew Agent or `dew buttons icon`; no other UI.
public enum CommandIcon: Hashable, Sendable {
  /// An SF Symbol by its name ("lock.fill"): the first choice.
  case symbol(String)
  /// One emoji ("🚀", `TweakCheck.isOneEmoji`).
  case emoji(String)
  /// A symbol drawn for the person (`DrawnSymbol`), by its id (lowercase UUID text): drawn while this Mac has it
  /// (`DrawnSymbolCatalog`); until its record syncs in, the command shows Dew's icon and the choice is kept.
  case custom(String)
  /// A kind a newer build added, as its whole token: kept as it is, never drawn.
  case unknown(String)

  /// `<kind>:<value>`: `symbol:lock.fill`, `emoji:🚀`, `custom:<id>`; anything else is `unknown`, kept whole.
  public init(token: String) {
    guard let colon = token.firstIndex(of: ":") else { self = .unknown(token); return }
    let kind = token[..<colon], value = String(token[token.index(after: colon)...])
    guard !value.isEmpty else { self = .unknown(token); return }
    switch kind {
    case "symbol": self = .symbol(value)
    case "emoji": self = .emoji(value)
    case "custom": self = .custom(value)
    default: self = .unknown(token)
    }
  }

  public var token: String {
    switch self {
    case .symbol(let name): return "symbol:" + name
    case .emoji(let emoji): return "emoji:" + emoji
    case .custom(let id): return "custom:" + id
    case .unknown(let token): return token
    }
  }
}

/// Why an icon can't be used, in the words the reply gives ("There's no icon called star.filll on this Mac.").
public struct CommandIconProblem: Error, Equatable, Sendable, CustomStringConvertible {
  public var message: String
  public init(_ message: String) { self.message = message }
  public var description: String { message }
}

/// The person's icons, as every surface draws them (`icon(for:in:)`), names them (`describe`) and takes a new one
/// (`check`). A drawn symbol (`.custom`) is looked up in `DrawnSymbolCatalog`, from any thread.
public enum CommandIcons {
  /// Posted when what a command's icon draws may have changed: the layout's icons (`Preferences.buttonLayout`), and the
  /// drawn symbols (`DrawnSymbolCatalog`: one can sync after the icon that names it). Surfaces that draw a
  /// command's icon outside an observation of the layout redraw on it.
  public static let changed = Notification.Name("DewCommandIconsChanged")

  /// What `id`'s buttons and rows draw: the person's icon while this Mac can draw it; nil: Dew's own (none chosen, a
  /// symbol from a newer macOS, a drawn symbol, a newer build's kind).
  public static func icon(for id: CommandID, in layout: ButtonLayout) -> IconSpec? { layout.icons[id].flatMap(spec) }

  /// An icon as `IconSpec` draws it: a symbol this Mac has, an emoji (as workspace icons are drawn), a drawn symbol this
  /// Mac has and can draw; nil otherwise.
  public static func spec(_ icon: CommandIcon) -> IconSpec? {
    switch icon {
    case .symbol(let name): return symbolExists(name) ? .symbol(name) : nil
    case .emoji(let emoji): return TweakCheck.isOneEmoji(emoji) ? .symbol(emoji) : nil
    case .custom(let id):
      guard let uuid = DrawnSymbol.id(from: id), DrawnSymbolCatalog.lookUp(uuid)?.isDrawable == true else { return nil }
      return .drawn(id)
    case .unknown: return nil
    }
  }

  /// An icon in a sentence, a list and VoiceOver: a symbol's name, the emoji itself.
  public static func describe(_ icon: CommandIcon) -> String {
    switch icon {
    case .symbol(let name): return name
    case .emoji(let emoji): return emoji
    case .custom(let id):
      return DrawnSymbol.id(from: id).flatMap(DrawnSymbolCatalog.lookUp).map { "\($0.name) (drawn)" } ?? "a drawn symbol"
    case .unknown: return "an icon from a newer Dew"
    }
  }

  /// The one check `dew buttons icon` and Dew Agent's `buttons` tool run on an icon as typed: an SF Symbol this Mac has
  /// (`symbol:` optional), one emoji (`emoji:` optional), or a drawn symbol this Mac has, a draft included
  /// (`custom:<id>`); nil for `default`, which puts back Dew's. A symbol it doesn't have names close ones that it does,
  /// for one retry.
  public static func check(_ text: String) throws -> CommandIcon? {
    var typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !typed.isEmpty else { throw CommandIconProblem("Name an icon: an SF Symbol's name, or one emoji.") }
    if ["default", "dew", "dew's", "reset", "none"].contains(typed.lowercased()) { return nil }
    if typed.lowercased().hasPrefix("custom:") {
      let id = String(typed.dropFirst("custom:".count)).lowercased()
      guard let uuid = DrawnSymbol.id(from: id), let known = DrawnSymbolCatalog.lookUp(uuid) else {
        throw CommandIconProblem("There's no drawn icon \(typed) on this Mac.")
      }
      guard known.isDrawable else { throw CommandIconProblem("\(known.name) can't be drawn by this Dew.") }
      return .custom(id)
    }
    if typed.hasPrefix("emoji:") { typed = String(typed.dropFirst("emoji:".count)) }
    if TweakCheck.isOneEmoji(typed) { return .emoji(typed) }
    if typed.hasPrefix("symbol:") { typed = String(typed.dropFirst("symbol:".count)) }
    let name = typed.lowercased()
    guard name.count <= 80, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") }), name.first?.isLetter == true else {
      throw CommandIconProblem("An icon is an SF Symbol's name, like lock.fill, or one emoji.")
    }
    guard symbolExists(name) else {
      let close = closeSymbols(to: name)
      throw CommandIconProblem("There's no icon called \(name) on this Mac." + (close.isEmpty ? "" : " Close ones: \(close.joined(separator: ", "))."))
    }
    return .symbol(name)
  }

  /// Whether this Mac has the SF Symbol (a newer macOS's, synced in, may be missing here).
  public static func symbolExists(_ name: String) -> Bool {
    !name.isEmpty && NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
  }

  /// Up to four symbols this Mac has that `name` may have meant: its own parts (`star.filll` → `star`), with or without
  /// `.fill` or `.circle`, and the common names (`SymbolNames.common`) one or two letters off it or sharing a word.
  public static func closeSymbols(to name: String, limit: Int = 4) -> [String] {
    let words = name.split(separator: ".").map(String.init)
    var picks: [String] = []
    func take(_ candidate: String) {
      guard picks.count < limit, candidate != name, !picks.contains(candidate), symbolExists(candidate) else { return }
      picks.append(candidate)
    }
    // A letter or two off a common name first: a typo.
    let near = SymbolNames.common.map { ($0, editDistance($0, name, cap: 3)) }.filter { $0.1 <= 2 }.sorted { $0.1 < $1.1 }
    for (candidate, _) in near { take(candidate) }
    // Its own start, and that with .fill or .circle.
    for n in stride(from: words.count, through: 1, by: -1) {
      let stem = words.prefix(n).joined(separator: ".")
      take(stem)
      take(stem + ".fill")
    }
    // Common names with one of its words, the most shared first.
    let wordSet = Set(words.filter { !["fill", "circle", "square", "badge", "and"].contains($0) })
    let sharing = SymbolNames.common.map { candidate in (candidate, Set(candidate.split(separator: ".").map(String.init)).intersection(wordSet).count) }
      .filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
    for (candidate, _) in sharing { take(candidate) }
    return picks
  }

  /// Levenshtein distance, stopping once it passes `cap`.
  static func editDistance(_ a: String, _ b: String, cap: Int) -> Int {
    let a = Array(a), b = Array(b)
    if abs(a.count - b.count) > cap { return cap + 1 }
    if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
    var row = Array(0...b.count)
    for i in 1...a.count {
      var previous = row[0]
      row[0] = i
      var best = row[0]
      for j in 1...b.count {
        let current = row[j]
        row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (a[i - 1] == b[j - 1] ? 0 : 1))
        previous = current
        best = min(best, row[j])
      }
      if best > cap { return cap + 1 }
    }
    return row[b.count]
  }
}
