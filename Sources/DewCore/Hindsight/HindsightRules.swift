import Foundation

/// Kinds of sites Hindsight leaves out unless the person adds them: mail, chat, banking and health are all off by
/// default.
public enum HindsightCategory: String, Codable, CaseIterable, Sendable {
  case mail, chat, banking, health
}

/// What Hindsight keeps and what it never does.
public enum HindsightRules {
  /// In front this long, summed, before a page counts as read.
  public static let readAfter: TimeInterval = 10
  /// Kept again at most this often while it stays in front (a page that grows as it's read).
  public static let keepEvery: TimeInterval = 60
  /// Less visible text than this isn't worth keeping (a sign-in page, a blank app shell).
  public static let minimumCharacters = 300
  /// More is cut: a page this long is a book or a log, and the first part says what it is.
  public static let maximumCharacters = 200_000

  /// Why a page isn't kept.
  public enum Skip: String, Equatable, Sendable {
    /// Hindsight is off.
    case off
    /// Paused by the person.
    case paused
    /// A site the person said not to keep.
    case excludedSite
    /// Not a web page (`dew://`, `chrome://`, a file, `about:`).
    case notWeb
    /// A private page or an incognito workspace.
    case privatePage
    /// An agent's session workspace, or a page an agent is acting on.
    case agent
    /// A password, card number or one-time-code field shows on it.
    case sensitive
    /// Mail, chat, banking or health, not added by the person.
    case category
    /// Too little text.
    case tooShort
  }

  /// Before reading the page: what its address and where it is say.
  public static func skip(url: URL?, settings: HindsightSettings, isPrivate: Bool, agent: Bool, now: Date = Date()) -> Skip? {
    guard settings.isOn else { return .off }
    if settings.isPaused(now: now) { return .paused }
    guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host?.isEmpty == false else {
      return .notWeb
    }
    if isPrivate { return .privatePage }
    if let site = AgentSite.site(of: url), settings.excludedSites.contains(site) { return .excludedSite }
    if agent { return .agent }
    if let kind = HindsightSites.category(of: url), !settings.alsoKeep.contains(kind) { return .category }
    return nil
  }

  /// After reading it: what's on it.
  public static func skip(sensitiveField: Bool, characters: Int) -> Skip? {
    if sensitiveField { return .sensitive }
    if characters < minimumCharacters { return .tooShort }
    return nil
  }
}

/// The sites of each `HindsightCategory`: a host (and its subdomains), with an optional path the page's must start with.
public enum HindsightSites {
  struct Rule: Sendable {
    var host: String
    var path: String?
    init(_ host: String, path: String? = nil) { self.host = host; self.path = path }
  }

  static let rules: [HindsightCategory: [Rule]] = [
    .mail: [
      Rule("mail.google.com"), Rule("inbox.google.com"), Rule("outlook.live.com"), Rule("outlook.office.com"),
      Rule("outlook.office365.com"), Rule("outlook.cloud.microsoft"), Rule("mail.yahoo.com"), Rule("mail.aol.com"), Rule("icloud.com", path: "/mail"),
      Rule("fastmail.com"), Rule("app.fastmail.com"), Rule("mail.proton.me"), Rule("mail.protonmail.com"), Rule("app.hey.com"),
      Rule("mail.superhuman.com"), Rule("mail.zoho.com"), Rule("mail.yandex.com"), Rule("mail.yandex.ru"), Rule("gmx.com"),
      Rule("gmx.net"), Rule("web.de"), Rule("tuta.com"), Rule("app.tuta.com"), Rule("mail.tutanota.com"), Rule("mail.qq.com"),
    ],
    .chat: [
      Rule("app.slack.com"), Rule("slack.com", path: "/client"), Rule("discord.com", path: "/channels"),
      Rule("web.whatsapp.com"), Rule("messenger.com"), Rule("facebook.com", path: "/messages"), Rule("web.telegram.org"),
      Rule("teams.microsoft.com"), Rule("teams.live.com"), Rule("teams.cloud.microsoft"), Rule("chat.google.com"), Rule("mail.google.com", path: "/chat"),
      Rule("messages.google.com"), Rule("instagram.com", path: "/direct"), Rule("x.com", path: "/messages"),
      Rule("twitter.com", path: "/messages"), Rule("linkedin.com", path: "/messaging"), Rule("app.element.io"),
      Rule("web.skype.com"), Rule("signal.org", path: "/chat"), Rule("app.intercom.com"),
    ],
    .banking: [
      Rule("chase.com"), Rule("bankofamerica.com"), Rule("wellsfargo.com"), Rule("citi.com"), Rule("capitalone.com"),
      Rule("usbank.com"), Rule("pnc.com"), Rule("schwab.com"), Rule("fidelity.com"), Rule("vanguard.com"),
      Rule("americanexpress.com"), Rule("discover.com"), Rule("ally.com"), Rule("sofi.com"), Rule("robinhood.com"),
      Rule("etrade.com"), Rule("tdameritrade.com"), Rule("merrilledge.com"), Rule("paypal.com"), Rule("venmo.com"),
      Rule("wise.com"), Rule("revolut.com"), Rule("monzo.com"), Rule("starlingbank.com"), Rule("barclays.co.uk"),
      Rule("hsbc.com"), Rule("hsbc.co.uk"), Rule("lloydsbank.com"), Rule("natwest.com"), Rule("santander.co.uk"),
      Rule("n26.com"), Rule("ing.com"), Rule("bnpparibas"), Rule("mint.intuit.com"), Rule("coinbase.com"), Rule("kraken.com"),
      Rule("mercury.com"), Rule("brex.com"), Rule("rho.co"), Rule("interactivebrokers.com"), Rule("wealthfront.com"),
      Rule("betterment.com"), Rule("monarchmoney.com"), Rule("ynab.com"), Rule("app.ynab.com"),
    ],
    .health: [
      Rule("mychart.org"), Rule("kp.org"), Rule("onemedical.com"), Rule("zocdoc.com"), Rule("teladoc.com"),
      Rule("followmyhealth.com"), Rule("myhealth.va.gov"), Rule("nhs.uk", path: "/nhs-app"),
      Rule("doctolib.fr"), Rule("doctolib.de"), Rule("labcorp.com"), Rule("questdiagnostics.com"), Rule("23andme.com"),
      Rule("ancestry.com", path: "/dna"), Rule("myquest.questdiagnostics.com"), Rule("healthvault.com"),
    ],
  ]

  /// The kind of site `url` is, if any. Besides the lists: a host with "bank" in a label is banking (most banks' names
  /// say so), and one with "mychart" in it is health (Epic's patient portal, on each hospital's own domain).
  public static func category(of url: URL) -> HindsightCategory? {
    guard let host = url.host?.lowercased() else { return nil }
    let path = url.path.lowercased()
    for kind in HindsightCategory.allCases {
      for rule in rules[kind] ?? [] where matches(host: host, rule.host) {
        if let prefix = rule.path { if path == prefix || path.hasPrefix(prefix + "/") { return kind } } else { return kind }
      }
    }
    let labels = host.split(separator: ".").dropLast()
    if labels.contains(where: { $0.contains("mychart") }) { return .health }
    if labels.contains(where: { $0.contains("bank") }) { return .banking }
    return nil
  }

  /// `host` is `rule` or one of its subdomains. A rule without a dot ("bnpparibas") is a name under any suffix.
  static func matches(host: String, _ rule: String) -> Bool {
    if !rule.contains(".") { return host.split(separator: ".").contains { $0 == rule } }
    return host == rule || host.hasSuffix("." + rule)
  }
}
