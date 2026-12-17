import Foundation

/// Converts EasyList / Adblock Plus / uBlock Origin filter lists and dynamic `webRequestBlocking` rules into
/// WebKit Content Blocker JSON (`WKContentRuleList`), enabling native network & cosmetic ad blocking for
/// MV2 extensions (uBlock Origin, Privacy Badger, etc.) without a blocking `webRequest` IPC path.
public enum AdBlockRuleConverter {
  public struct Rule: Sendable {
    public let trigger: [String: AnySendableValue]
    public let action: [String: AnySendableValue]

    public func toJSONObject() -> [String: Any] {
      [
        "trigger": trigger.mapValues(\.foundationValue),
        "action": action.mapValues(\.foundationValue),
      ]
    }
  }

  public enum AnySendableValue: Sendable, Equatable {
    case string(String)
    case bool(Bool)
    case stringArray([String])

    var foundationValue: Any {
      switch self {
      case .string(let s): return s
      case .bool(let b): return b
      case .stringArray(let arr): return arr
      }
    }
  }

  public static let maxRulesPerChunk = 140_000

  /// Discovers default-enabled filter list files in an extension directory (supporting uBlock Origin's
  /// `assets/assets.json` layout as well as generic filter list folders).
  public static func collectDefaultFilterTexts(in extensionDir: URL) -> [String] {
    let assetsDir = extensionDir.appendingPathComponent("assets", isDirectory: true)
    let assetsJSON = assetsDir.appendingPathComponent("assets.json")
    var paths: [URL] = []

    if let data = try? Data(contentsOf: assetsJSON),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      for (key, rawEntry) in json {
        guard let entry = rawEntry as? [String: Any],
              (entry["content"] as? String) == "filters" else { continue }
        if (entry["off"] as? Bool) == true { continue }
        // Look for local bundled asset in extensionDir (`contentURL` local entries or `assets/<key>`).
        if let contentURLs = entry["contentURL"] as? [Any] {
          for rawPath in contentURLs {
            if let rel = rawPath as? String, !rel.contains("://") {
              let file = extensionDir.appendingPathComponent(rel)
              if FileManager.default.fileExists(atPath: file.path), !paths.contains(file) {
                paths.append(file)
              }
            }
          }
        }
        let directKeyFile = assetsDir.appendingPathComponent(key)
        if FileManager.default.fileExists(atPath: directKeyFile.path), !paths.contains(directKeyFile) {
          paths.append(directKeyFile)
        }
      }
    }

    if paths.isEmpty {
      let candidates = [
        "assets/ublock/filters.min.txt",
        "assets/ublock/privacy.min.txt",
        "assets/ublock/badware.min.txt",
        "assets/ublock/quick-fixes.min.txt",
        "assets/ublock/unbreak.min.txt",
        "assets/thirdparties/easylist/easylist.txt",
        "assets/thirdparties/easylist/easyprivacy.txt",
        "assets/thirdparties/pgl.yoyo.org/as/serverlist",
        "assets/thirdparties/urlhaus-filter/urlhaus-filter-online.txt",
        "filters.txt",
        "easylist.txt",
      ]
      for rel in candidates {
        let url = extensionDir.appendingPathComponent(rel)
        if FileManager.default.fileExists(atPath: url.path) {
          paths.append(url)
        }
      }
    }

    var texts: [String] = []
    for url in paths {
      if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
        texts.append(text)
      }
    }
    return texts
  }

  /// Compiles EasyList / uBO filter text lines into chunked JSON Data payloads ready for `WKContentRuleListStore`.
  /// Exception (`@@` / `ignore-previous-rules`) rules are placed last in each chunk so they properly override earlier blocks.
  public static func compileContentBlockerChunks(fromFilterTexts texts: [String]) -> [Data] {
    var blockRules: [Rule] = []
    var cosmeticRules: [Rule] = []
    var exceptionRules: [Rule] = []

    blockRules.reserveCapacity(60_000)
    cosmeticRules.reserveCapacity(30_000)
    exceptionRules.reserveCapacity(10_000)

    for text in texts {
      text.enumerateLines { line, _ in
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("!"), !trimmed.hasPrefix("[") else { return }
        if trimmed.hasPrefix("!") || trimmed.hasPrefix("# ") || trimmed == "#" { return }

        if let rule = parseLine(trimmed) {
          switch rule.kind {
          case .block:
            blockRules.append(rule.rule)
          case .cosmetic:
            cosmeticRules.append(rule.rule)
          case .exception:
            exceptionRules.append(rule.rule)
          }
        }
      }
    }

    let combinedBlockAndCosmetic = cosmeticRules + blockRules
    guard !combinedBlockAndCosmetic.isEmpty || !exceptionRules.isEmpty else { return [] }

    // Fit everything into one chunk when <= maxRulesPerChunk so all @@ exceptions cover all block rules cleanly.
    let total = combinedBlockAndCosmetic.count + exceptionRules.count
    if total <= maxRulesPerChunk {
      let json = (combinedBlockAndCosmetic + exceptionRules).map { $0.toJSONObject() }
      guard let data = try? JSONSerialization.data(withJSONObject: json) else { return [] }
      return [data]
    }

    // Split across chunks while duplicating high-value short exception rules if space allows.
    let excBudget = min(exceptionRules.count, 25_000)
    let perChunkMain = max(10_000, maxRulesPerChunk - excBudget)
    let sharedExceptions = Array(exceptionRules.prefix(excBudget))
    var chunks: [Data] = []
    var idx = 0
    while idx < combinedBlockAndCosmetic.count {
      let end = min(combinedBlockAndCosmetic.count, idx + perChunkMain)
      let slice = combinedBlockAndCosmetic[idx..<end]
      let json = (Array(slice) + sharedExceptions).map { $0.toJSONObject() }
      if let data = try? JSONSerialization.data(withJSONObject: json) {
        chunks.append(data)
      }
      idx = end
    }
    return chunks
  }

  /// Creates a single WebKit Content Blocker rule blocking or redirecting-ignored URL patterns learned dynamically.
  public static func dynamicURLRuleJSON(
    urlString: String,
    initiatorHost: String?,
    isThirdParty: Bool,
    isAllow: Bool
  ) -> [String: Any]? {
    guard urlString.allSatisfy(\.isASCII), let parsed = URL(string: urlString), let host = parsed.host?.lowercased(),
          !host.isEmpty else {
      return nil
    }
    // Build a targeted URL filter matching scheme + host + exact path prefix (without overly fragile query tokens).
    var pattern = "^https?://([^/]*\\.)?" + escapeRegexLiteral(host)
    let path = parsed.path
    if !path.isEmpty && path != "/" {
      pattern += escapeRegexLiteral(path)
    } else {
      pattern += "([:/?#].*)?$"
    }
    var trigger: [String: Any] = ["url-filter": pattern]
    if isThirdParty {
      trigger["load-type"] = ["third-party"]
    }
    if let initiatorHost, initiatorHost.allSatisfy(\.isASCII), !initiatorHost.isEmpty {
      trigger["if-domain"] = ["*" + initiatorHost.lowercased()]
    }
    let action: [String: Any] = ["type": isAllow ? "ignore-previous-rules" : "block"]
    return ["trigger": trigger, "action": action]
  }

  // MARK: Line Parser

  private enum ParsedKind { case block, cosmetic, exception }
  private struct ParsedRule {
    let kind: ParsedKind
    let rule: Rule
  }

  private static func parseLine(_ line: String) -> ParsedRule? {
    // Reject non-ASCII lines early since WKContentRuleList requires pure ASCII patterns & domains.
    guard line.allSatisfy(\.isASCII) else { return nil }

    // Extended/cosmetic syntax: check before network rules.
    if let range = line.range(of: "##") {
      // Skip scriptlets (+js), procedural filters (:has-text, :upward, :xpath, etc.), and HTML filtering (##^).
      let domainsPart = String(line[..<range.lowerBound])
      let selector = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
      guard !domainsPart.contains("#@#"),
            !selector.isEmpty,
            !selector.hasPrefix("+js("),
            !selector.hasPrefix("^"),
            !isProceduralSelector(selector) else { return nil }
      return parseCosmeticRule(domainsPart: domainsPart, selector: selector)
    }
    if line.contains("#@#") || line.contains("#?#") || line.contains("#$#") {
      return nil
    }

    var body = line
    var isException = false
    if body.hasPrefix("@@") {
      isException = true
      body.removeFirst(2)
    }
    guard !body.isEmpty else { return nil }

    var rawPattern = body
    var optionsList: [String] = []
    if let dollarIdx = body.lastIndex(of: "$") {
      let after = String(body[body.index(after: dollarIdx)...])
      // Only treat as options if it doesn't contain slashes (otherwise `$` is inside a regex/path).
      if !after.contains("/") {
        rawPattern = String(body[..<dollarIdx])
        optionsList = after.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
      }
    }

    // Parse options.
    var resourceTypes: [String] = []
    var negatedResourceTypes: Set<String> = []
    var ifDomains: [String] = []
    var unlessDomains: [String] = []
    var hasPositiveDomainOption = false
    var hasNegatedDomainOption = false
    var loadType: String?
    var matchCase = false
    var requiresChildFrame = false

    for opt in optionsList where !opt.isEmpty {
      let lower = opt.lowercased()
      if lower == "important" { continue }
      if lower == "match-case" { matchCase = true; continue }
      if lower == "third-party" || lower == "3p" { loadType = "third-party"; continue }
      if lower == "~third-party" || lower == "first-party" || lower == "1p" { loadType = "first-party"; continue }
      if lower.hasPrefix("domain=") || lower.hasPrefix("from=") {
        let val = String(opt.split(separator: "=", maxSplits: 1).dropFirst().first ?? "")
        for part in val.split(separator: "|") {
          var dom = String(part).trimmingCharacters(in: .whitespaces).lowercased()
          if dom.isEmpty { continue }
          if dom.hasPrefix("~") {
            hasNegatedDomainOption = true
            dom.removeFirst()
            if !dom.hasPrefix("/"), isValidDomain(dom) { unlessDomains.append("*" + dom) }
          } else {
            hasPositiveDomainOption = true
            if !dom.hasPrefix("/"), isValidDomain(dom) { ifDomains.append("*" + dom) }
          }
        }
        continue
      }
      if let mapped = mapResourceOption(lower) {
        if mapped.negated {
          negatedResourceTypes.formUnion(mapped.types)
        } else {
          if lower == "subdocument" || lower == "frame" {
            requiresChildFrame = true
          }
          resourceTypes.append(contentsOf: mapped.types)
        }
        continue
      }
      // Unsupported option (csp, redirect, removeparam, badfilter, header, elemhide, generichide, etc.) -> skip rule safely.
      return nil
    }

    // Never drop all domain constraints from a domain-scoped rule (e.g. `domain=foo.*`), which would turn it global.
    if hasPositiveDomainOption && ifDomains.isEmpty { return nil }
    if hasNegatedDomainOption && !hasPositiveDomainOption && unlessDomains.isEmpty { return nil }

    // WebKit allows only one of `if-domain` OR `unless-domain` per trigger.
    if !ifDomains.isEmpty && !unlessDomains.isEmpty {
      // Targeted `if-domain` takes priority if both exist (unless it's rare edge).
      unlessDomains.removeAll()
    }

    // Ignore document/elemhide exception rules (@@||site^$document) from network blocks if not raw/doc.
    guard let urlRegex = convertPatternToRegex(rawPattern) else { return nil }
    guard urlRegex.count <= 2048 else { return nil }

    // Never allow an unrestricted wildcard catch-all blocking rule without domain scope or specific non-document URL filter.
    let isCatchAllPattern = (urlRegex == ".*" || urlRegex == "[:/?#&=]")
    if !isException && isCatchAllPattern && ifDomains.isEmpty {
      return nil
    }

    var trigger: [String: AnySendableValue] = ["url-filter": .string(matchCase ? urlRegex : urlRegex.lowercased())]
    if matchCase {
      trigger["url-filter-is-case-sensitive"] = .bool(true)
    }
    if let loadType {
      trigger["load-type"] = .stringArray([loadType])
    }
    if requiresChildFrame && resourceTypes == ["document"] {
      trigger["load-context"] = .stringArray(["child-frame"])
    }
    if !ifDomains.isEmpty {
      trigger["if-domain"] = .stringArray(Array(ifDomains.prefix(100)))
    } else if !unlessDomains.isEmpty {
      trigger["unless-domain"] = .stringArray(Array(unlessDomains.prefix(100)))
    }
    if !resourceTypes.isEmpty {
      let deduped = Array(Set(resourceTypes))
      trigger["resource-type"] = .stringArray(deduped)
    } else if !negatedResourceTypes.isEmpty {
      let allSupported = ["document", "image", "style-sheet", "script", "font", "raw", "svg-document", "media", "popup"]
      let remaining = allSupported.filter { !negatedResourceTypes.contains($0) }
      guard !remaining.isEmpty else { return nil }
      trigger["resource-type"] = .stringArray(remaining)
    }

    let actionType = isException ? "ignore-previous-rules" : "block"
    let rule = Rule(trigger: trigger, action: ["type": .string(actionType)])
    return ParsedRule(kind: isException ? .exception : .block, rule: rule)
  }

  private static func parseCosmeticRule(domainsPart: String, selector: String) -> ParsedRule? {
    // WebKit Content Blocker `css-display-none` supports standard CSS selectors cleanly (avoid overly exotic commas if broken).
    guard selector.count <= 512, !selector.contains("\\") else { return nil }
    var ifDomains: [String] = []
    var unlessDomains: [String] = []
    if !domainsPart.isEmpty {
      for raw in domainsPart.split(separator: ",") {
        var dom = String(raw).trimmingCharacters(in: .whitespaces).lowercased()
        guard !dom.isEmpty, !dom.contains("*") else { return nil }
        if dom.hasPrefix("~") {
          dom.removeFirst()
          if isValidDomain(dom) { unlessDomains.append("*" + dom) }
        } else if isValidDomain(dom) {
          ifDomains.append("*" + dom)
        }
      }
      if ifDomains.isEmpty && unlessDomains.isEmpty { return nil }
    }
    var trigger: [String: AnySendableValue] = ["url-filter": .string(".*")]
    if !ifDomains.isEmpty {
      trigger["if-domain"] = .stringArray(Array(ifDomains.prefix(100)))
    } else if !unlessDomains.isEmpty {
      trigger["unless-domain"] = .stringArray(Array(unlessDomains.prefix(100)))
    }
    let rule = Rule(trigger: trigger, action: [
      "type": .string("css-display-none"),
      "selector": .string(selector),
    ])
    return ParsedRule(kind: .cosmetic, rule: rule)
  }

  private static func isProceduralSelector(_ s: String) -> Bool {
    let bad = [":has-text(", ":matches-css", ":upward(", ":xpath(", ":nth-ancestor(", ":remove(", ":style(", ":-abp-", ":watch-attr("]
    let lower = s.lowercased()
    if bad.contains(where: { lower.contains($0) }) { return true }
    // Safari Content Blocker CSS selector validator rejects `:has()` in older engines or unbalanced brackets.
    return false
  }

  private static func mapResourceOption(_ opt: String) -> (types: [String], negated: Bool)? {
    let negated = opt.hasPrefix("~")
    let clean = negated ? String(opt.dropFirst()) : opt
    switch clean {
    case "script": return (["script"], negated)
    case "image": return (["image", "svg-document"], negated)
    case "stylesheet", "css": return (["style-sheet"], negated)
    case "font": return (["font"], negated)
    case "media": return (["media"], negated)
    case "subdocument", "frame": return (["document"], negated)
    case "popup": return (["popup"], negated)
    case "xmlhttprequest", "xhr", "fetch", "websocket", "ping", "beacon", "object", "other":
      return (["raw"], negated)
    default:
      return nil
    }
  }

  private static func isValidDomain(_ d: String) -> Bool {
    guard !d.isEmpty, d.contains(".") else { return false }
    return d.unicodeScalars.allSatisfy {
      ($0.value >= 0x61 && $0.value <= 0x7A) || ($0.value >= 0x30 && $0.value <= 0x39) || $0 == "-" || $0 == "."
    }
  }

  /// Translates Adblock/uBO wildcard patterns (`||domain^`, `|https://...`, `*`, `^`) to WebKit Content Blocker regex.
  private static func convertPatternToRegex(_ raw: String) -> String? {
    // Reject explicit `/regex/` rules here because PCRE lookaheads/quantifiers inside them frequently fail WKContentRuleList compilation.
    if raw.hasPrefix("/") && raw.hasSuffix("/") && raw.count >= 2 {
      return nil
    }
    var p = raw
    var anchoredHost = false
    var anchoredStart = false
    var anchoredEnd = false

    if p.hasPrefix("||") {
      anchoredHost = true
      p.removeFirst(2)
    } else if p.hasPrefix("|") {
      anchoredStart = true
      p.removeFirst(1)
    }
    if p.hasSuffix("|") && !p.hasSuffix("||") {
      anchoredEnd = true
      p.removeLast(1)
    }

    // Trim leading/trailing wildcards.
    while p.hasPrefix("*") {
      anchoredHost = false
      anchoredStart = false
      p.removeFirst()
    }
    while p.hasSuffix("*") {
      anchoredEnd = false
      p.removeLast()
    }

    if p.isEmpty {
      return anchoredHost ? nil : ".*"
    }

    var out = ""
    if anchoredHost {
      out += "^[^:]+://+([^:/]+\\.)?"
    } else if anchoredStart {
      out += "^"
    }

    for ch in p {
      switch ch {
      case "*":
        out += ".*"
      case "^":
        // Separator character in ABP (`[^a-zA-Z0-9_.-%]` or end). Keep WebKit-safe charset without backslash-escaping errors.
        out += "[:/?#&=]"
      case ".", "+", "?", "$", "(", ")", "[", "]", "{", "}", "\\", "|":
        out += "\\" + String(ch)
      default:
        out.append(ch)
      }
    }

    if anchoredEnd {
      out += "$"
    }
    return out.isEmpty ? nil : out
  }

  private static func escapeRegexLiteral(_ literal: String) -> String {
    var out = ""
    for ch in literal {
      switch ch {
      case ".", "+", "?", "$", "(", ")", "[", "]", "{", "}", "\\", "|", "*", "^":
        out += "\\" + String(ch)
      default:
        out.append(ch)
      }
    }
    return out
  }
}
