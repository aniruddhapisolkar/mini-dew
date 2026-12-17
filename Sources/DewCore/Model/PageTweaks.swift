import Foundation

/// Page tweaks: how a site looks, from a fixed vocabulary of steps that Dew turns into its
/// own CSS and one fixed script (`PageTweakScript`). The recipe is data: the script is Dew's, the same for every tweak,
/// and reads the steps as JSON. Nothing a tweak says becomes code, and the script runs in Dew's own isolated world, where
/// the page can't see it.
///
/// Steps (each `{"verb": arguments}`):
/// - `hide`: a target (below): hidden.
/// - `style`: a target and `set`, CSS properties from `PageTweakStep.styleProperties` with values `PageTweakCheck` allows.
/// - `zoom`: the page's zoom, 0.5–3 (a number, or `{"level": n}`).
/// - `dark`: the page in dark colors (Dew inverts it, pictures and video back as they were).
/// - `font`: the page's text in one font family (a string, or `{"family": …}`): `serif`, `sans-serif`, `monospace`,
///   `system-ui`, or a font's name.
///
/// A target is a role and name, as `dew snapshot` gives them (`"role": "region", "name": "Shorts"`), with a CSS selector
/// as the fallback (`"selector"` or `"fallback"`), since class names churn: the role and name are tried first, the
/// selector when they find nothing. A role needs a name, so a step never hides every link of a page.
public enum PageTweakStep: Equatable, Sendable {
  case hide(PageTweakTarget)
  case style(PageTweakTarget, [String: String])
  case zoom(Double)
  case dark
  case font(String)

  public static let verbs: Set<String> = ["hide", "style", "zoom", "dark", "font"]
  /// What `style` may set: color, font, size, width, spacing, display, and nothing that loads anything.
  public static let styleProperties: Set<String> = [
    "color", "background-color", "font-family", "font-size", "font-weight", "font-style", "line-height", "letter-spacing",
    "text-align", "text-decoration", "text-transform", "width", "max-width", "min-width", "height", "max-height", "min-height",
    "margin", "margin-top", "margin-bottom", "margin-left", "margin-right", "padding", "padding-top", "padding-bottom",
    "padding-left", "padding-right", "gap", "display", "opacity", "border-radius",
  ]
  public static let zoomRange: ClosedRange<Double> = 0.5...3

  /// The step from its recipe form; nil when it isn't one (`PageTweakCheck.problem` says why).
  public init?(_ value: LiveValue) {
    guard case .ok(let step) = PageTweakCheck.parse(value) else { return nil }
    self = step
  }

  /// Whether it acts on elements it has to find (and so can stop finding them).
  public var target: PageTweakTarget? {
    switch self {
    case .hide(let t), .style(let t, _): t
    default: nil
    }
  }

  /// As the page script reads it (`PageTweakScript`).
  var plan: [String: Any] {
    switch self {
    case .hide(let t): ["op": "hide", "target": t.plan]
    case .style(let t, let set): ["op": "style", "target": t.plan, "set": set]
    case .zoom(let level): ["op": "zoom", "level": level]
    case .dark: ["op": "dark"]
    case .font(let family): ["op": "font", "family": family]
    }
  }
}

/// What a `hide` or `style` step acts on.
public struct PageTweakTarget: Equatable, Sendable {
  public var role: String?
  public var name: String?
  public var selector: String?
  /// How many elements the selector found where it was kept (a target that's only a selector): on a page where it finds
  /// more, it's finding something else, and hides nothing there. Nil: no limit.
  public var count: Int?

  public init(role: String? = nil, name: String? = nil, selector: String? = nil, count: Int? = nil) {
    self.role = role
    self.name = name
    self.selector = selector
    self.count = count
  }

  public var value: [String: LiveValue] {
    var out: [String: LiveValue] = [:]
    if let role { out["role"] = .string(role) }
    if let name { out["name"] = .string(name) }
    if let selector { out["fallback"] = .string(selector) }
    if let count { out["count"] = .number(Double(count)) }
    return out
  }

  var plan: [String: Any] {
    var out: [String: Any] = [:]
    if let role { out["role"] = role }
    if let name { out["name"] = name }
    if let selector { out["selector"] = selector }
    if let count { out["count"] = count }
    return out
  }
}

/// A page tweak's steps, checked (`TweakCheck` asks this for every page tweak).
public enum PageTweakCheck {
  public enum Parsed: Equatable { case ok(PageTweakStep), problem(String) }

  public static let maxSelector = 300
  public static let maxName = 120

  /// Each step's problem, by index.
  public static func problems(_ steps: [LiveValue]) -> [(index: Int, why: String)] {
    steps.enumerated().compactMap { i, step in
      if case .problem(let why) = parse(step) { return (i, why) }
      return nil
    }
  }

  public static func parse(_ value: LiveValue) -> Parsed {
    guard let o = value.object, o.count == 1, let (verb, args) = o.first else { return .problem("isn't one step") }
    switch verb {
    case "hide":
      return target(args).map { .ok(.hide($0)) } ?? .problem("needs a role and name, or a selector, to hide")
    case "style":
      guard let t = target(args) else { return .problem("needs a role and name, or a selector, to style") }
      guard let set = args.object?["set"]?.object, !set.isEmpty, set.count <= 12 else { return .problem("sets 1 to 12 properties") }
      var props: [String: String] = [:]
      for (prop, v) in set {
        guard PageTweakStep.styleProperties.contains(prop) else { return .problem("can't set “\(prop)”") }
        guard let s = v.string ?? v.number.map({ String($0) }), isValue(s, for: prop) else { return .problem("can't set \(prop) to that") }
        props[prop] = s.trimmingCharacters(in: .whitespaces)
      }
      return .ok(.style(t, props))
    case "zoom":
      guard let level = args.number ?? args.object?["level"]?.number, PageTweakStep.zoomRange.contains(level) else {
        return .problem("zooms from 50% to 300%")
      }
      return .ok(.zoom(level))
    case "dark":
      return .ok(.dark)
    case "font":
      guard let family = (args.string ?? args.object?["family"]?.string)?.trimmingCharacters(in: .whitespaces), isFamily(family) else {
        return .problem("names one font")
      }
      return .ok(.font(family))
    default:
      return .problem("“\(verb)” isn't a page step")
    }
  }

  /// A target from a step's arguments: a role with a name, a selector, or both.
  static func target(_ args: LiveValue) -> PageTweakTarget? {
    guard let o = args.object else { return nil }
    let role = o["role"]?.string?.trimmingCharacters(in: .whitespaces).lowercased()
    let name = o["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
    let selector = (o["selector"]?.string ?? o["fallback"]?.string)?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let role, role.range(of: "^[a-z]{1,30}$", options: .regularExpression) == nil { return nil }
    if let name, name.isEmpty || name.count > maxName { return nil }
    if let selector, !isSelector(selector) { return nil }
    let count = o["count"]?.number.map { Int($0) }
    if let count, !(1...100).contains(count) { return nil }
    let byRole = role != nil && name != nil
    guard byRole || selector != nil, role == nil || name != nil else { return nil }
    return PageTweakTarget(role: role, name: name, selector: selector, count: count)
  }

  /// A selector's shape: no braces, at-rules, comments, markup or statement ends, so it can't be anything but a selector
  /// (the page script also only ever hands it to `querySelectorAll`).
  static func isSelector(_ s: String) -> Bool {
    // `:has(` can make every change to the page re-check the whole document: left out.
    guard !s.isEmpty, s.count <= maxSelector, !s.contains("/*"), !s.lowercased().contains(":has(") else { return false }
    return s.rangeOfCharacter(from: CharacterSet(charactersIn: "{};@<\n\r\0")) == nil
  }

  /// A selector that names the element itself by a real anchor: its last part (the element) has an id or an attribute
  /// (`#promo`, `section#news`, `[data-testid=…]`, `div[aria-label=…]`), and nothing positional (`:nth-`) or `:has(`
  /// anywhere. Hide This keeps the picker's selector only then. A path (`body > main > section > div`) or one anchored
  /// only on an ancestor (`#contents > div > div`) names a place in this page's layout, and matches other things on other
  /// pages of the site.
  public static func isAnchored(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespaces)
    guard isSelector(t), !t.contains(":nth-") else { return false }
    let last = t.split(whereSeparator: { " >+~".contains($0) }).last.map(String.init) ?? ""
    let tag = last.prefix { $0.isLetter || $0.isNumber || $0 == "-" }.lowercased()
    guard tag != "body", tag != "html" else { return false }
    return last.contains("#") || last.contains("[")
  }

  /// A value a style step may set: short, plain, and nothing that loads (`url(`, `image-set(`, `@import`) or runs.
  static func isValue(_ s: String, for prop: String) -> Bool {
    let v = s.trimmingCharacters(in: .whitespaces).lowercased()
    guard !v.isEmpty, v.count <= 60, v.range(of: "^[a-z0-9#%.,() \\-\"']+$", options: .regularExpression) != nil else { return false }
    if prop == "display" { return ["none", "block", "inline", "inline-block", "flex", "inline-flex", "grid", "contents"].contains(v) }
    // Functions: colors and arithmetic only.
    if v.contains("(") {
      let allowed = ["rgb(", "rgba(", "hsl(", "hsla(", "calc(", "min(", "max(", "clamp("]
      var rest = v
      for f in allowed { rest = rest.replacingOccurrences(of: f, with: "") }
      if rest.contains("(") { return false }
    }
    return true
  }

  static func isFamily(_ s: String) -> Bool {
    s.range(of: "^[A-Za-z0-9 \\-]{1,40}$", options: .regularExpression) != nil
  }
}

/// The plan the page script reads, as JSON: a page's active page tweaks, each with its site, made again and sent when
/// the page starts a new document. The script still checks each against where it is, since a document can move on
/// before its next plan comes (and a platform's own site, `exact`, matches only its host).
public enum PageTweakPlan {
  /// The plan for one page: the active page tweaks for its site, and for its workspace when a tweak is only for one.
  /// Nothing for a private page (an incognito tab or workspace): tweaks are the account's, and nothing of private
  /// browsing touches them.
  public static func plan(_ tweaks: [Tweak], host: String?, workspaceID: UUID?, isPrivate: Bool) -> [[String: Any]] {
    guard !isPrivate else { return [] }
    return plan(tweaks.filter { t in
      applies(t, toHost: host) && (t.recipe.scope.workspaceID == nil || t.recipe.scope.workspaceID == workspaceID)
    })
  }

  public static func plan(_ tweaks: [Tweak]) -> [[String: Any]] {
    tweaks.compactMap { t in
      guard t.recipe.knownKind == .page, let site = t.recipe.scope.site else { return nil }
      let steps = t.recipe.steps.compactMap(PageTweakStep.init).map(\.plan)
      guard !steps.isEmpty else { return nil }
      // A platform's own site is its own host only (`applies`), in the page script too: a page that follows a link from
      // substack.com to alice.substack.com still runs the plan it started with until it gets its own.
      var out: [String: Any] = ["id": t.id.uuidString, "site": site, "steps": steps]
      if TweakCheck.personalSiteSuffixes.contains(site) { out["exact"] = true }
      return out
    }
  }

  /// The page tweaks among `tweaks` that apply on `host`: the tweak's site or a subdomain of it.
  public static func applies(_ tweak: Tweak, toHost host: String?) -> Bool {
    guard tweak.recipe.knownKind == .page, let site = tweak.recipe.scope.site, var host = host?.lowercased() else { return false }
    if host.hasPrefix("www.") { host.removeFirst(4) }
    // A platform's own site (substack.com) isn't its people's sites (alice.substack.com): its own host only.
    if TweakCheck.personalSiteSuffixes.contains(site) { return host == site }
    return host == site || host.hasSuffix("." + site)
  }

  public static func json(_ plan: [[String: Any]]) -> String {
    (try? JSONSerialization.data(withJSONObject: plan, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
  }
}

/// A hide tweak from what the person pointed at ("Hide This", the pick overlay): named after what it hides, found by its
/// role and name as `PageTweakNaming` gives them (the page script finds things by the same function), with the picker's
/// selector as the fallback only when it's anchored: one with `:nth-` steps names a place in this page's layout, and
/// would hide something else on another page of the site. Nil when there's nothing to find it by safely.
public enum PageTweakFromPick {
  /// `matches`: how many elements the selector finds on this page (kept with a selector-only target, `PageTweakTarget.count`).
  public static func recipe(role: String, name: String, selector: String, tag: String, site: String, matches: Int = 1) -> TweakRecipe? {
    let trimmed = name.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    let named = !trimmed.isEmpty && trimmed.count <= PageTweakCheck.maxName && role.range(of: "^[a-z]{1,30}$", options: .regularExpression) != nil
    let anchored = PageTweakCheck.isAnchored(selector) ? selector : nil
    guard named || anchored != nil else { return nil }
    let target = PageTweakTarget(role: named ? role : nil, name: named ? trimmed : nil, selector: anchored,
                                 count: named || anchored == nil ? nil : max(1, min(matches, 100)))
    let label = named ? String(trimmed.prefix(40)) : (role.isEmpty ? tag : role)
    return TweakRecipe(name: "Hide \(label)", emoji: "🙈", kind: .page, scope: TweakWhere(site: site), steps: [.object(["hide": .object(target.value)])])
  }
}

/// Whether page tweaks still find what they act on, on this Mac (`BrowserLibrary.tweakTrouble`): from what the page
/// script reports after a page of their site loads (`PageTweakScript.report`). A tweak that found something works (and
/// is fine again). One that found nothing has stopped working when it missed on the very page it last worked on, or on
/// `missesBeforeTrouble` pages in a row (one page of a site often just doesn't have the thing). One on a page too slow
/// to watch is `tooSlow`.
public struct PageTweakHealth {
  public static let missesBeforeTrouble = 3
  /// Per tweak: the page it last found something on, and its misses since.
  var lastFound: [UUID: (path: String, misses: Int)] = [:]

  public init() {}

  /// A page's address as "where a tweak worked": without its query and fragment.
  public static func path(_ url: URL?) -> String {
    guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
    parts.query = nil
    parts.fragment = nil
    return parts.string ?? ""
  }

  /// Takes a report (`{id: {found, targeted, slow}}`) from the page at `path`, and sets or clears each tweak's trouble.
  public mutating func note(_ report: [String: Any], path: String, trouble: inout [UUID: TweakTrouble]) {
    for (key, value) in report {
      guard let id = UUID(uuidString: key), let r = value as? [String: Any] else { continue }
      if r["slow"] as? Bool == true {
        trouble[id] = .tooSlow
        continue
      }
      guard r["targeted"] as? Bool == true else { continue }
      if ((r["found"] as? NSNumber)?.intValue ?? 0) > 0 {
        lastFound[id] = (path, 0)
        if trouble[id] != nil { trouble[id] = nil }
        continue
      }
      var record = lastFound[id] ?? ("", 0)
      record.misses += 1
      lastFound[id] = record
      if record.path == path || record.misses >= Self.missesBeforeTrouble, trouble[id] == nil { trouble[id] = .stoppedMatching }
    }
  }
}
