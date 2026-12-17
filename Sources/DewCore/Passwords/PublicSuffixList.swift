import Foundation

/// The Public Suffix List: which part of a host is a public suffix, so logins are shared only within one
/// registrable domain ("login.example.com" and "example.com"), never across tenants of a shared host
/// ("alice.github.io" and "evil.github.io").
///
/// Source: Mozilla's list, `Resources/public_suffix_list.dat`, fetched unchanged from
/// https://publicsuffix.org/list/public_suffix_list.dat on 2026-10-08 (`VERSION: 2026-10-07_07-28-19_UTC`,
/// `COMMIT: 3929462652695bad04f0a27afb600974014a3c8b`, SHA-256
/// `ba7d836c0ea57a8bcf9f1fcb868066a7554bed029b441ecc6204ad8494a32612`). ICANN and private sections both apply.
/// Refresh by replacing the file and these lines.
///
/// `hostingAdditions` adds hosting domains that give each user a subdomain but are not on the list, so the list alone
/// would let one tenant's page receive another's logins (`*.wordpress.com`, for one).
///
/// Algorithm (publicsuffix.org): an exception rule wins; otherwise the matching rule with the most labels; otherwise
/// "*" (the last label). The registrable domain is the public suffix plus one label. Hosts are compared in ASCII
/// (IDNA) form: rules and hosts with non-ASCII labels are lowercased, NFC-normalized and Punycode-encoded.
public final class PublicSuffixList: Sendable {
  /// Multi-tenant hosting domains missing from the list (checked absent in the 2026-10-07 list).
  public static let hostingAdditions = ["wordpress.com", "wpcomstaging.com", "substack.com", "tumblr.com", "medium.com",
                                     "weebly.com", "squarespace.com", "glitch.me"]

  /// The bundled list plus `hostingAdditions`. Loaded on first use (about 10,000 rules).
  public static let bundled: PublicSuffixList = bundledList ?? PublicSuffixList(rules: "", additions: hostingAdditions)

  /// Password matching must fall back to the exact host when the bundle can't supply the registry rules.
  static let bundledList: PublicSuffixList? = {
    guard let url = Bundle(for: PublicSuffixList.self).url(forResource: "public_suffix_list", withExtension: "dat"),
          let text = try? String(contentsOf: url, encoding: .utf8) else {
      return nil
    }
    return PublicSuffixList(rules: text, additions: hostingAdditions)
  }()

  private let rules: Set<String>
  /// "*.ck" is stored as "ck".
  private let wildcards: Set<String>
  /// "!www.ck" is stored as "www.ck".
  private let exceptions: Set<String>

  public var ruleCount: Int { rules.count + wildcards.count + exceptions.count }

  /// Parses the list's text format: one rule per line, `//` comments, rules end at the first whitespace.
  public init(rules text: String, additions: [String] = []) {
    var rules = Set<String>()
    var wildcards = Set<String>()
    var exceptions = Set<String>()
    let lines: [Substring] = text.split(whereSeparator: \.isNewline) + additions.map { Substring($0) }
    for line in lines {
      guard let token = line.split(whereSeparator: \.isWhitespace).first, !token.hasPrefix("//") else { continue }
      if token.hasPrefix("!") {
        if let ascii = Self.asciiHost(String(token.dropFirst())) { exceptions.insert(ascii) }
      } else if token.hasPrefix("*.") {
        if let ascii = Self.asciiHost(String(token.dropFirst(2))) { wildcards.insert(ascii) }
      } else if let ascii = Self.asciiHost(String(token)) {
        rules.insert(ascii)
      }
    }
    self.rules = rules
    self.wildcards = wildcards
    self.exceptions = exceptions
  }

  /// The public suffix of an ASCII host ("co.uk" for "www.example.co.uk").
  public func publicSuffix(of host: String) -> String {
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    return labels.suffix(suffixLabelCount(labels) ?? 1).joined(separator: ".")
  }

  /// The registrable domain (eTLD+1) of an ASCII host, or nil when the host is itself a public suffix.
  public func registrableDomain(of host: String) -> String? { registrableDomain(of: host, requiresKnownSuffix: false) }

  func registrableDomain(of host: String, requiresKnownSuffix: Bool) -> String? {
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard !labels.contains(where: \.isEmpty) else { return nil }
    guard let count = suffixLabelCount(labels) ?? (requiresKnownSuffix ? nil : 1) else { return nil }
    guard labels.count > count else { return nil }
    return labels.suffix(count + 1).joined(separator: ".")
  }

  private func suffixLabelCount(_ labels: [Substring]) -> Int? {
    let suffixes = (0..<labels.count).map { labels[$0...].joined(separator: ".") }
    if let index = suffixes.firstIndex(where: exceptions.contains) { return labels.count - index - 1 }
    for index in suffixes.indices {
      if rules.contains(suffixes[index]) { return labels.count - index }
      if index + 1 < suffixes.count, wildcards.contains(suffixes[index + 1]) { return labels.count - index }
    }
    return nil
  }

  /// Lowercased ASCII (IDNA) form of a host: non-ASCII labels become "xn--…" (Punycode, RFC 3492). Nil if a label
  /// cannot be encoded.
  public static func asciiHost(_ host: String) -> String? {
    let lowered = host.precomposedStringWithCanonicalMapping.lowercased()
    guard !lowered.unicodeScalars.allSatisfy(\.isASCII) else { return lowered }
    var labels: [String] = []
    for label in lowered.split(separator: ".", omittingEmptySubsequences: false) {
      if label.unicodeScalars.allSatisfy(\.isASCII) {
        labels.append(String(label))
      } else {
        guard let encoded = Punycode.encode(String(label)) else { return nil }
        labels.append("xn--" + encoded)
      }
    }
    return labels.joined(separator: ".")
  }
}

/// Punycode encoding (RFC 3492), for IDNA labels.
enum Punycode {
  private static let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700, initialBias = 72, initialN = 128

  static func encode(_ input: String) -> String? {
    let points = input.unicodeScalars.map { Int($0.value) }
    var output = String(String.UnicodeScalarView(input.unicodeScalars.filter(\.isASCII)))
    let basicCount = output.unicodeScalars.count
    var handled = basicCount
    if basicCount > 0 { output.append("-") }
    var n = initialN, delta = 0, bias = initialBias
    while handled < points.count {
      guard let next = points.filter({ $0 >= n }).min() else { return nil }
      let (step, overflow) = (next - n).multipliedReportingOverflow(by: handled + 1)
      guard !overflow else { return nil }
      delta += step
      n = next
      for point in points {
        if point < n { delta += 1 }
        guard point == n else { continue }
        var q = delta
        var k = base
        while true {
          let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
          if q < t { break }
          output.append(digit(t + (q - t) % (base - t)))
          q = (q - t) / (base - t)
          k += base
        }
        output.append(digit(q))
        bias = adapt(delta, handled + 1, handled == basicCount)
        delta = 0
        handled += 1
      }
      delta += 1
      n += 1
    }
    return output
  }

  private static func digit(_ value: Int) -> Character {
    Character(UnicodeScalar(UInt8(value < 26 ? 97 + value : 22 + value)))
  }

  private static func adapt(_ delta: Int, _ points: Int, _ first: Bool) -> Int {
    var delta = first ? delta / damp : delta / 2
    delta += delta / points
    var k = 0
    while delta > ((base - tMin) * tMax) / 2 {
      delta /= base - tMin
      k += base
    }
    return k + (base - tMin + 1) * delta / (delta + skew)
  }
}
