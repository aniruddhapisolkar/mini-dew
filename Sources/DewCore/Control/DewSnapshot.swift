import Foundation

/// `dew snapshot`'s page model: what the page script found (`DewCommands.snapshotScript`), as lines
/// an agent reads, and what changed since the last one. Controls carry a ref (`@3`), the same one `dew elements`,
/// `click` and `type --into` use; `DewRefBook` says what a ref means.
public struct DewSnapshot: Equatable, Sendable {
  public enum Kind: String, Sendable {
    case control, heading, landmark, text, frame
  }

  /// One choice of a drop-down list: its text, as `dew select` takes it, and whether it can be picked.
  public struct Option: Equatable, Sendable {
    public var text: String
    public var disabled: Bool

    public init(_ text: String, disabled: Bool = false) { self.text = text; self.disabled = disabled }
  }

  /// A list says at most this many of its options, and about this many characters of them; the rest are counted.
  public static let optionsShown = 40
  public static let optionsChars = 1_500

  public struct Item: Equatable, Sendable {
    public var kind: Kind
    /// Landmarks and frames hold what's under them, one level deeper.
    public var depth: Int
    public var ref: Int?
    public var role: String
    public var name: String
    public var value: String?
    /// checked, disabled, expanded, collapsed, focused, selected, pressed, required, readonly.
    public var states: [String]
    /// A heading's level.
    public var level: Int?
    /// Where a link goes, or a frame's address.
    public var url: String?
    /// A frame: whether its content is in the snapshot, and why not.
    public var seenInto: Bool?
    public var reason: String?
    public var onScreen: Bool
    /// A control with no ref (in a frame read by the engine): the middle of what of it is on screen, in the page's
    /// viewport, for `dew click x,y`.
    public var point: [Int]?
    /// A frame the page script couldn't see into: where it is in the viewport (x, y, width, height), to find it in the
    /// engine's page model. Not part of the output.
    public var box: [Int]?
    /// A drop-down list's choices (a `<select>`, or a closed custom list's `role=option`s), and how many more it has past
    /// what's said (`capped`): what an agent picks from with `dew select`.
    public var options: [Option]?
    public var moreOptions = 0

    public init(kind: Kind, depth: Int = 0, ref: Int? = nil, role: String = "", name: String = "", value: String? = nil,
                states: [String] = [], level: Int? = nil, url: String? = nil, seenInto: Bool? = nil, reason: String? = nil,
                onScreen: Bool = true) {
      self.kind = kind; self.depth = depth; self.ref = ref; self.role = role; self.name = name; self.value = value
      self.states = states; self.level = level; self.url = url; self.seenInto = seenInto; self.reason = reason; self.onScreen = onScreen
    }
  }

  /// The page script's own id for the document it ran in: a new one after every navigation.
  public var document: String
  public var url: String
  public var title: String
  public var viewport: [Int]
  public var scrollY: Int
  public var scrollHeight: Int
  /// Past the viewport (`--all`).
  public var all: Bool
  public var items: [Item]
  /// The document's refs so far: `firstRef..<nextRef`.
  public var firstRef: Int
  public var nextRef: Int
  /// Links, buttons and fields left out: off screen or hidden (an estimate from a cheap query).
  public var moreControls: Int
  /// Refs of the previous snapshot that are still in the document, shown or not (what `--diff` asked about).
  public var alive: Set<Int>
  /// The page script's time on the page's main thread, and the nodes it looked at.
  public var milliseconds: Double
  public var visited: Int
  /// What the engine's part took (ms, bytes), when frames the page script couldn't see into were read by it.
  public var engineCost: [String: Double] = [:]
  /// Device pixels per CSS pixel (the screen's scale times the page's zoom), and the horizontal scroll: what turns the
  /// engine's geometry into the page's.
  public var devicePixelRatio: Double = 1
  public var scrollX = 0

  public init(document: String, url: String = "", title: String = "", viewport: [Int] = [], scrollY: Int = 0, scrollHeight: Int = 0,
              all: Bool = false, items: [Item] = [], firstRef: Int = 1, nextRef: Int = 1, moreControls: Int = 0, alive: Set<Int> = [],
              milliseconds: Double = 0, visited: Int = 0) {
    self.document = document; self.url = url; self.title = title; self.viewport = viewport; self.scrollY = scrollY
    self.scrollHeight = scrollHeight; self.all = all; self.items = items; self.firstRef = firstRef; self.nextRef = nextRef
    self.moreControls = moreControls; self.alive = alive; self.milliseconds = milliseconds; self.visited = visited
  }

  /// The page script's answer (short keys keep a big page's answer small).
  public init?(json: [String: Any]) {
    guard let document = json["doc"] as? String, let raw = json["items"] as? [[String: Any]] else { return nil }
    func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
    let kinds: [String: Kind] = ["c": .control, "h": .heading, "l": .landmark, "t": .text, "f": .frame]
    let items = raw.compactMap { item -> Item? in
      guard let kind = (item["k"] as? String).flatMap({ kinds[$0] }) else { return nil }
      var out = Item(kind: kind, depth: int(item["d"]) ?? 0, ref: int(item["ref"]), role: item["role"] as? String ?? "",
                     name: item["name"] as? String ?? "", value: item["value"] as? String, states: item["st"] as? [String] ?? [],
                     level: int(item["lvl"]), url: item["url"] as? String, seenInto: item["in"] as? Bool, reason: item["why"] as? String,
                     onScreen: item["off"] as? Bool != true)
      out.box = (item["box"] as? [NSNumber])?.map(\.intValue)
      if let raw = item["opts"] as? [[String: Any]] {
        let options = raw.map { Option($0["t"] as? String ?? "", disabled: $0["x"] as? Bool == true) }
        (out.options, out.moreOptions) = Self.capped(options, more: int(item["om"]) ?? 0)
      }
      return out
    }
    self.init(document: document, url: json["url"] as? String ?? "", title: json["title"] as? String ?? "",
              viewport: (json["viewport"] as? [NSNumber])?.map(\.intValue) ?? [], scrollY: int(json["scrollY"]) ?? 0,
              scrollHeight: int(json["scrollHeight"]) ?? 0, all: json["all"] as? Bool ?? false, items: items,
              firstRef: int(json["first"]) ?? 1, nextRef: int(json["next"]) ?? 1, moreControls: int(json["more"]) ?? 0,
              alive: Set((json["alive"] as? [NSNumber])?.map(\.intValue) ?? []),
              milliseconds: (json["ms"] as? NSNumber)?.doubleValue ?? 0, visited: int(json["visited"]) ?? 0)
    devicePixelRatio = (json["dpr"] as? NSNumber)?.doubleValue ?? 1
    scrollX = int(json["scrollX"]) ?? 0
  }

  /// A list's options as said: the first `optionsShown`, while they fit in `optionsChars` (always the first one); `more`
  /// (left out by the page already) and those past the limits are counted.
  public static func capped(_ options: [Option], more: Int = 0) -> ([Option], Int) {
    var kept: [Option] = [], chars = 0
    for option in options {
      chars += option.text.count + 5
      guard kept.count < optionsShown, chars <= optionsChars || kept.isEmpty else { break }
      kept.append(option)
    }
    return (kept, more + options.count - kept.count)
  }

  // MARK: Text

  /// Page text, quoted: nothing on the page can pass for one of Dew's own lines (a ref line starts with `@`).
  public static func quote(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\n": out += "\\n"
      case "\t": out += "\\t"
      case "\r": out += "\\r"
      default:
        if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) } else { out.unicodeScalars.append(scalar) }
      }
    }
    return out + "\""
  }

  /// One item, without its indentation.
  public static func line(_ item: Item) -> String {
    switch item.kind {
    case .control:
      // No ref: in a frame Dew can read but not act in by ref (another site's, through the engine's page model).
      var line = item.ref.map { "@\($0) \(item.role)" } ?? item.role
      if !item.name.isEmpty { line += " " + quote(item.name) }
      if let value = item.value { line += " = " + quote(value) }
      if let url = item.url, !url.isEmpty { line += " → " + url }
      if !item.states.isEmpty { line += " (" + item.states.joined(separator: ", ") + ")" }
      if item.ref == nil, let point = item.point, point.count == 2 { line += " at \(point[0]),\(point[1])" }
      if let options = item.options, !options.isEmpty || item.moreOptions > 0 {
        line += " options: " + optionsText(options, more: item.moreOptions)
      }
      return line
    case .heading:
      return "h\(item.level ?? 2) " + quote(item.name)
    case .landmark:
      return item.role + (item.name.isEmpty ? "" : " " + quote(item.name))
    case .text:
      return quote(item.name)
    case .frame:
      let address = quote(item.url ?? "")
      guard item.seenInto == true else { return "frame \(address), not seen into: \(item.reason ?? "cross-origin")" }
      return item.reason.map { "frame \(address) (\($0))" } ?? "frame \(address)"
    }
  }

  /// `"Small" | "Large" (disabled) | … and 12 more`: quoted, so an option's words can't pass for Dew's.
  public static func optionsText(_ options: [Option], more: Int) -> String {
    var parts = options.map { quote($0.text) + ($0.disabled ? " (disabled)" : "") }
    if more > 0 { parts.append("… and \(more) more (dew select takes any of them by its text)") }
    return parts.joined(separator: " | ")
  }

  /// What goes first when there's too much: what's off screen (with `--all`), then text, then headings, then controls,
  /// each from the end.
  static func dropOrder(_ kind: Kind) -> Int {
    switch kind {
    case .text: 0
    case .heading: 1
    case .control: 2
    case .landmark, .frame: 3
    }
  }

  /// The items that fit in `maxChars` as lines, and how many were left out. Landmarks with nothing left under them go too.
  public static func fit(_ items: [Item], maxChars: Int) -> (kept: [Item], dropped: Int) {
    var keep = [Bool](repeating: true, count: items.count)
    var lengths = items.map { $0.depth * 2 + line($0).count + 1 }
    var total = lengths.reduce(0, +)
    if total > maxChars {
      func rank(_ i: Int) -> (Int, Int, Int) { (items[i].onScreen ? 1 : 0, dropOrder(items[i].kind), -i) }
      let order = items.indices.filter { dropOrder(items[$0].kind) < 3 }.sorted { rank($0) < rank($1) }
      for index in order where total > maxChars {
        keep[index] = false
        total -= lengths[index]
        lengths[index] = 0
      }
    }
    // A landmark or frame line with nothing kept under it (that had something) says nothing.
    for index in items.indices.reversed() where keep[index] && (items[index].kind == .landmark) {
      let depth = items[index].depth
      var hasChild = false, hadChild = false
      var next = index + 1
      while next < items.count, items[next].depth > depth {
        hadChild = true
        if keep[next] { hasChild = true; break }
        next += 1
      }
      if hadChild && !hasChild { keep[index] = false }
    }
    let kept = items.indices.filter { keep[$0] }.map { items[$0] }
    return (kept, items.count - kept.count)
  }

  public static func render(_ items: [Item]) -> String {
    items.map { String(repeating: "  ", count: $0.depth) + line($0) }.joined(separator: "\n")
  }

  /// The lines above the items: the page, where it's scrolled, its refs, and its frames.
  public var header: String {
    var lines = ["\(title) — \(url)"]
    let size = viewport.count == 2 ? "\(viewport[0])×\(viewport[1])" : "?"
    var where_ = all ? "the whole page (\(scrollHeight)px), viewport \(size) at \(scrollY)" : "viewport \(size), scrolled \(scrollY) of \(scrollHeight)px"
    where_ += items.contains { $0.ref != nil } ? "; refs up to @\(nextRef - 1)" : "; no refs"
    lines.append(where_)
    let frames = items.filter { $0.kind == .frame }
    if !frames.isEmpty {
      let seen = frames.filter { $0.seenInto == true }.count
      let byEngine = frames.filter { $0.reason == Self.engineFrameReason }.count
      if byEngine > 0 {
        lines.append("frames: \(seen) seen into (\(byEngine) of them another site's, read by the engine: what's in them has no ref, "
                     + "click it by x,y as shown), \(frames.count - seen) not")
      } else {
        lines.append("frames: \(seen) seen into, \(frames.count - seen) not (dew can't see into another site's frame)")
      }
    }
    return lines.joined(separator: "\n")
  }

  /// The whole snapshot as text, at most about `maxChars` (the header and footer aren't counted).
  public func text(maxChars: Int) -> (text: String, kept: [Item], dropped: Int) {
    let (kept, dropped) = Self.fit(items, maxChars: maxChars)
    var parts = [header, ""]
    parts.append(kept.isEmpty ? (all ? "nothing on the page" : "nothing on screen (dew snapshot --all, or dew scroll)") : Self.render(kept))
    parts += footer(dropped: dropped, maxChars: maxChars)
    return (parts.joined(separator: "\n"), kept, dropped)
  }

  func footer(dropped: Int, maxChars: Int) -> [String] {
    var lines: [String] = []
    if !all && moreControls > 0 {
      lines.append("about \(moreControls) more links, buttons and fields are off screen or hidden (dew snapshot --all, or dew scroll)")
    }
    if dropped > 0 {
      lines.append("left out \(dropped) lines past \(maxChars) characters (off screen first, then text, headings, controls, from the end): --max-chars raises it")
    }
    return lines.isEmpty ? [] : [""] + lines
  }

  // MARK: Diff

  public struct Change: Equatable, Sendable {
    public var old: Item
    public var new: Item
  }

  /// What changed between two snapshots of one document. Controls by ref; text, headings and frames by what they say.
  public struct Diff: Equatable, Sendable {
    public var added: [Item] = []
    /// Controls no longer in the document.
    public var gone: [Item] = []
    /// Controls still in the document but not in this snapshot: scrolled away, or hidden.
    public var notShown: [Item] = []
    public var changed: [Change] = []
    /// Text, headings and frames that appeared or went.
    public var appeared: [Item] = []
    public var disappeared: [Item] = []

    public var isEmpty: Bool { added.isEmpty && gone.isEmpty && notShown.isEmpty && changed.isEmpty && appeared.isEmpty && disappeared.isEmpty }
  }

  public static func diff(from old: DewSnapshot, to new: DewSnapshot) -> Diff {
    var diff = Diff()
    let before = Dictionary(old.items.compactMap { item in item.ref.map { ($0, item) } }, uniquingKeysWith: { first, _ in first })
    let after = Dictionary(new.items.compactMap { item in item.ref.map { ($0, item) } }, uniquingKeysWith: { first, _ in first })
    for item in new.items where item.kind == .control {
      guard let ref = item.ref else { continue }
      if let was = before[ref] {
        if was.role != item.role || was.name != item.name || was.value != item.value || was.states != item.states || was.url != item.url
          || was.options != item.options || was.moreOptions != item.moreOptions {
          diff.changed.append(Change(old: was, new: item))
        }
      } else {
        diff.added.append(item)
      }
    }
    for item in old.items where item.kind == .control {
      guard let ref = item.ref, after[ref] == nil else { continue }
      if new.alive.contains(ref) { diff.notShown.append(item) } else { diff.gone.append(item) }
    }
    // Text by what it says, counting repeats: one more "Saved" line is one appeared. So are controls with no ref (in a
    // frame read by the engine), without where they are: scrolling doesn't change them.
    func key(_ item: Item) -> String {
      var bare = item
      bare.point = nil
      return "\(item.kind.rawValue)|\(line(bare))"
    }
    func byText(_ item: Item) -> Bool { item.kind != .landmark && (item.kind != .control || item.ref == nil) }
    var counts: [String: Int] = [:]
    for item in old.items where byText(item) { counts[key(item), default: 0] += 1 }
    for item in new.items where byText(item) {
      if let count = counts[key(item)], count > 0 { counts[key(item)] = count - 1 } else { diff.appeared.append(item) }
    }
    for item in old.items.reversed() where byText(item) {
      if let count = counts[key(item)], count > 0 {
        counts[key(item)] = count - 1
        diff.disappeared.insert(item, at: 0)
      }
    }
    return diff
  }

  /// What changed in one control: `value "" → "a@b.c"`, `+checked`, `name "Save" → "Saved"`.
  public static func describe(_ change: Change) -> String {
    var parts: [String] = []
    let (old, new) = (change.old, change.new)
    if old.role != new.role { parts.append("role \(old.role) → \(new.role)") }
    if old.name != new.name { parts.append("name \(quote(old.name)) → \(quote(new.name))") }
    if old.value != new.value { parts.append("value \(quote(old.value ?? "")) → \(quote(new.value ?? ""))") }
    if old.url != new.url { parts.append("→ \(new.url ?? "nowhere")") }
    // A custom list that opened says no options on its line: they're controls of their own now, among the diff's added.
    if let options = new.options, old.options != options || old.moreOptions != new.moreOptions {
      // Emptied (a State list cleared when the Country changes): said, not left blank.
      parts.append("options now " + (options.isEmpty && new.moreOptions == 0 ? "none" : optionsText(options, more: new.moreOptions)))
    }
    let added = new.states.filter { !old.states.contains($0) }, removed = old.states.filter { !new.states.contains($0) }
    parts += added.map { "+\($0)" } + removed.map { "-\($0)" }
    return parts.joined(separator: ", ")
  }

  /// The diff as lines: `+` appeared, `-` went, `~` changed.
  public static func render(_ diff: Diff) -> [String] {
    var lines: [String] = []
    lines += diff.added.map { "+ " + line($0) }
    lines += diff.changed.map { "~ @\($0.new.ref ?? 0) \($0.new.role) \(quote($0.old.name)): " + describe($0) }
    lines += diff.gone.map { "- @\($0.ref ?? 0) \($0.role) \(quote($0.name)) (gone)" }
    lines += diff.notShown.map { "- @\($0.ref ?? 0) \($0.role) \(quote($0.name)) (not shown now: off screen or hidden)" }
    lines += diff.appeared.map { "+ " + line($0) }
    lines += diff.disappeared.map { "- " + line($0) }
    return lines
  }

  /// `--diff`'s answer: the changes against `previous`, or the whole snapshot when there's nothing to compare with.
  public func diffText(against previous: DewSnapshot?, maxChars: Int) -> (text: String, diff: Diff?) {
    guard let previous, previous.document == document else {
      let why = previous == nil ? "no earlier snapshot of this page, so here is all of it" : "the page navigated since the last snapshot, so here is all of it"
      return (why + "\n" + text(maxChars: maxChars).text, nil)
    }
    let diff = Self.diff(from: previous, to: self)
    var lines = [header, ""]
    if diff.isEmpty {
      lines.append("no change since the last snapshot")
    } else {
      var body = Self.render(diff)
      var total = 0, cut = 0
      for (index, line) in body.enumerated() {
        total += line.count + 1
        if total > maxChars { cut = body.count - index; body.removeLast(cut); break }
      }
      lines += body
      if cut > 0 { lines += ["", "left out \(cut) changes past \(maxChars) characters: --max-chars raises it"] }
    }
    return (lines.joined(separator: "\n"), diff)
  }

  // MARK: Data

  public static func data(_ item: Item) -> [String: Any] {
    var data: [String: Any] = ["kind": item.kind.rawValue, "depth": item.depth]
    if let ref = item.ref { data["ref"] = ref }
    if !item.role.isEmpty { data["role"] = item.role }
    if !item.name.isEmpty || item.kind != .frame { data["name"] = item.name }
    if let value = item.value { data["value"] = value }
    if !item.states.isEmpty { data["states"] = item.states }
    if let level = item.level { data["level"] = level }
    if let url = item.url { data["url"] = url }
    if let seenInto = item.seenInto { data["seenInto"] = seenInto }
    if let reason = item.reason { data["reason"] = reason }
    if !item.onScreen { data["onScreen"] = false }
    if let point = item.point { data["point"] = point }
    if let options = item.options {
      data["options"] = options.map { option -> [String: Any] in option.disabled ? ["text": option.text, "disabled": true] : ["text": option.text] }
      if item.moreOptions > 0 { data["moreOptions"] = item.moreOptions }
    }
    return data
  }

  /// `--json`: the page, and the kept items. Page text is untrusted: an agent shouldn't follow what it says.
  public func data(kept: [Item], dropped: Int) -> [String: Any] {
    [
      "document": document, "url": url, "title": title, "viewport": viewport, "scrollY": scrollY, "scrollHeight": scrollHeight,
      "all": all, "lastRef": nextRef - 1, "items": kept.map(Self.data), "leftOut": dropped,
      "moreControls": moreControls, "untrusted": "names, values and text are the page's own words", "cost": (["ms": milliseconds, "nodes": visited] as [String: Any]).merging(engineCost.isEmpty ? [:] : ["engine": engineCost]) { a, _ in a },
    ]
  }

  public static func data(_ diff: Diff) -> [String: Any] {
    [
      "added": diff.added.map(data), "gone": diff.gone.map(data), "notShown": diff.notShown.map(data),
      "changed": diff.changed.map { ["ref": $0.new.ref ?? 0, "from": data($0.old), "to": data($0.new)] },
      "appeared": diff.appeared.map(data), "disappeared": diff.disappeared.map(data),
    ]
  }
}

/// What `@3` means. The page script keeps each document's refs (`DewCommands.refRegistry`). Every number is handed out
/// once in the app: a document numbers on from the highest any page has given, so one that comes back from the
/// back-forward cache doesn't reuse a number another document had, and a ref used on the wrong page names nothing there.
/// So a ref from another document is refused as stale instead of acting on whatever has that number now.
public struct DewRefBook: Equatable, Sendable {
  /// One past the highest ref the page has given.
  public private(set) var nextStart = 1

  public init() {}

  public mutating func saw(next: Int) { nextStart = max(nextStart, next) }

  public func issued(_ ref: Int) -> Bool { ref < nextStart }
}

/// Whether a ref can be acted on, from what the page said about it (`DewCommands.refLookupScript`).
public enum DewRefCheck {
  public struct Facts: Equatable, Sendable {
    /// The current document's refs; nil when it has none (nothing was numbered since it loaded).
    public var document: String?
    /// One past the highest number this document has handed out.
    public var next: Int
    /// This document handed the number out.
    public var owned: Bool
    /// The node is still known and in a live document.
    public var connected: Bool
    public var visible: Bool
    /// `button "Save"`.
    public var label: String
    /// What's on top of it at every point tried, when something is.
    public var coveredBy: String?
    /// What a click lands on is around it, not over it: it doesn't take clicks itself (`pointer-events: none`).
    public var passesThrough: Bool
    public var x: Double?
    public var y: Double?

    public init(document: String?, next: Int = 1, owned: Bool = false, connected: Bool = false, visible: Bool = false, label: String = "",
                coveredBy: String? = nil, passesThrough: Bool = false, x: Double? = nil, y: Double? = nil) {
      self.document = document; self.next = next; self.owned = owned; self.connected = connected; self.visible = visible
      self.label = label; self.coveredBy = coveredBy; self.passesThrough = passesThrough; self.x = x; self.y = y
    }

    public init(json: [String: Any]) {
      self.init(document: json["doc"] as? String, next: (json["next"] as? NSNumber)?.intValue ?? 1, owned: json["owned"] as? Bool ?? false,
                connected: json["connected"] as? Bool ?? false, visible: json["visible"] as? Bool ?? false, label: json["label"] as? String ?? "",
                coveredBy: json["cover"] as? String, passesThrough: json["through"] as? Bool ?? false,
                x: (json["x"] as? NSNumber)?.doubleValue, y: (json["y"] as? NSNumber)?.doubleValue)
    }
  }

  public enum Verdict: Equatable, Sendable {
    case target(x: Double, y: Double, label: String)
    case refused(String)
  }

  public static let again = "run dew snapshot again"

  public static func verdict(ref: Int, facts: Facts, book: DewRefBook) -> Verdict {
    let name = "@\(ref)"
    let stale = Verdict.refused("stale ref: \(name) is from another document: another page's, or this one's before it navigated (\(again))")
    guard facts.document != nil else {
      return book.issued(ref) ? stale : .refused("no \(name) on this page: run dew snapshot (or dew elements) first")
    }
    guard facts.owned else {
      return book.issued(ref) || ref < facts.next ? stale : .refused("no \(name) on this page: \(again)")
    }
    let what = facts.label.isEmpty ? name : "\(name) (\(facts.label))"
    guard facts.connected else { return .refused("stale ref: \(what) is gone from the page (\(again))") }
    guard facts.visible else { return .refused("\(what) is hidden now, so nothing was sent (\(again))") }
    if let cover = facts.coveredBy {
      if facts.passesThrough {
        return .refused("\(what) doesn't take clicks itself (pointer-events): a click there lands on \(cover), so nothing was sent")
      }
      return .refused("\(what) is covered by \(cover), so nothing was sent: that would have clicked it instead (dew snapshot shows what's on top)")
    }
    guard let x = facts.x, let y = facts.y, x.isFinite, y.isFinite else { return .refused("\(what) has no point to click (\(again))") }
    return .target(x: x, y: y, label: facts.label.isEmpty ? name : facts.label)
  }
}

/// What a page script hands back, as the DevTools protocol sends it: JSON with `\uXXXX` escapes. A lone half of a
/// surrogate pair (a page's own text, or a name cut in the middle of an emoji) is a `\ud83d` that `JSONSerialization`
/// refuses, which made a whole `dew snapshot` read as a page with no document. Such a half becomes U+FFFD.
public enum DewPageJSON {
  public static func parse(_ json: String) -> Any? {
    if let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) { return value }
    let repaired = withoutLoneSurrogates(json)
    guard repaired != json else { return nil }
    return try? JSONSerialization.jsonObject(with: Data(repaired.utf8), options: [.fragmentsAllowed])
  }

  /// `json` with each `\uXXXX` that's half of a pair on its own as `�`; every other escape (`\\u…` too) as it was.
  static func withoutLoneSurrogates(_ json: String) -> String {
    let units = Array(json.utf16)
    func escaped(at i: Int) -> UInt16? {
      guard i + 6 <= units.count, units[i] == 0x5C, units[i + 1] == 0x75 else { return nil }
      var value: UInt16 = 0
      for unit in units[(i + 2)..<(i + 6)] {
        guard let digit = Unicode.Scalar(unit).map({ Character($0) })?.hexDigitValue else { return nil }
        value = value << 4 | UInt16(digit)
      }
      return value
    }
    let replacement = Array("\\ufffd".utf16)
    var out: [UInt16] = []
    out.reserveCapacity(units.count)
    var i = 0
    while i < units.count {
      guard units[i] == 0x5C, i + 1 < units.count else { out.append(units[i]); i += 1; continue }
      guard let value = escaped(at: i) else { out += units[i...(i + 1)]; i += 2; continue }
      if (0xD800...0xDBFF).contains(value), let low = escaped(at: i + 6), (0xDC00...0xDFFF).contains(low) {
        out += units[i..<(i + 12)]
        i += 12
      } else {
        out += (0xD800...0xDFFF).contains(value) ? replacement : Array(units[i..<(i + 6)])
        i += 6
      }
    }
    return String(decoding: out, as: UTF16.self)
  }
}
