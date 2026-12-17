import Foundation

/// What an extension's manifest asks for, in Chrome's words (its install dialog's English messages,
/// `IDS_EXTENSION_PROMPT_WARNING_*`), for a manifest that isn't installed: Chrome only words those for extensions
/// (`chrome.management.getPermissionWarningsByManifest` isn't exposed to its own pages, the engine's way in). An import
/// compares the person's copy with the store's current version and Dew's prompt lists what's new.
///
/// The common permissions only, with Chrome's main merges: access to every site takes in what reading history through
/// tabs or navigation would say, full history takes in the tabs' line. A permission Chrome words that this doesn't still
/// gets asked about: the import asks whenever Chrome refused the copy, with no line if none is new here.
public enum ExtensionPermissionMessages {
  public static let allSites = "Read and change all your data on all websites"
  static let readHistory = "Read your browsing history"
  static let history = "Read and change your browsing history on all your signed-in devices"

  /// The lines for a manifest (JSON text); [] when it doesn't parse.
  public static func lines(forManifest manifest: String) -> [String] {
    guard let json = try? JSONSerialization.jsonObject(with: Data(manifest.utf8)) as? [String: Any] else { return [] }
    return lines(json)
  }

  static func lines(_ manifest: [String: Any]) -> [String] {
    let permissions = (manifest["permissions"] as? [Any] ?? []).compactMap { $0 as? String }
    var patterns = (manifest["host_permissions"] as? [Any] ?? []).compactMap { $0 as? String }
    patterns += permissions.filter { $0.contains("://") || $0 == "<all_urls>" }
    for script in manifest["content_scripts"] as? [[String: Any]] ?? [] {
      patterns += (script["matches"] as? [Any] ?? []).compactMap { $0 as? String }
    }
    let apis = Set(permissions)
    let fullAccess = apis.contains("debugger") || apis.contains("proxy")
    var result: [String] = []
    let hosts = hostLine(patterns, all: fullAccess)
    if let hosts { result.append(hosts) }
    let allHosts = hosts == allSites
    if apis.contains("debugger") { result.append("Access the page debugger backend") }
    if apis.contains("history") {
      result.append(history)
    } else if !allHosts, !apis.isDisjoint(with: ["tabs", "webNavigation", "declarativeNetRequestFeedback"]) {
      result.append(readHistory)
    }
    for (permission, line) in apiLines where apis.contains(permission) && !result.contains(line) { result.append(line) }
    return result
  }

  /// Chrome's order for the rest.
  static let apiLines: [(String, String)] = [
    ("topSites", "Read a list of your most frequently visited websites"),
    ("bookmarks", "Read and change your bookmarks"),
    ("readingList", "Read and change entries in the reading list"),
    ("favicon", "Read the icons of the websites you visit"),
    ("clipboardRead", "Read data you copy and paste"),
    ("clipboardWrite", "Modify data you copy and paste"),
    ("downloads", "Manage your downloads"),
    ("downloads.open", "Open downloaded files"),
    ("declarativeNetRequest", "Block content on any page"),
    ("desktopCapture", "Capture content of your screen"),
    ("audioCapture", "Use your microphone"),
    ("videoCapture", "Use your camera"),
    ("geolocation", "Detect your physical location"),
    ("identity.email", "Know your email address"),
    ("management", "Manage your apps, extensions, and themes"),
    ("nativeMessaging", "Communicate with cooperating native applications"),
    ("notifications", "Display notifications"),
    ("privacy", "Change your privacy-related settings"),
    ("contentSettings",
     "Change your settings that control websites' access to features such as cookies, JavaScript, plugins, geolocation, microphone, camera etc."),
    ("system.storage", "Identify and eject storage devices"),
    ("ttsEngine", "Read all text spoken using synthesized speech"),
  ]

  /// The lines in a few words, for one line under an extension's name: "All sites · Native app · +1 more". The sites
  /// named stay names ("example.com, api.example.com"); `limit` phrases, then a count of the rest.
  public static func summary(_ lines: [String], limit: Int = 2) -> String {
    let sitesPrefix = "Read and change your data on "
    var seen = Set<String>()
    let phrases = lines.map { line -> String in
      if line == allSites { return "All sites" }
      if line == "Read and change your data on a number of websites" { return "Many sites" }
      if line.hasPrefix(sitesPrefix) {
        return String(line.dropFirst(sitesPrefix.count)).replacingOccurrences(of: ", and ", with: ", ")
          .replacingOccurrences(of: " and ", with: ", ")
      }
      if line.hasPrefix("Change your settings that control websites") { return "Site settings" }
      return shortPhrases[line] ?? line
    }.filter { seen.insert($0).inserted }
    guard !phrases.isEmpty else { return "Asks for no special access" }
    let shown = phrases.prefix(limit).joined(separator: " · ")
    let rest = phrases.count - min(limit, phrases.count)
    let line = rest > 0 ? "\(shown) · +\(rest) more" : shown
    // "all example.com sites" begins the line with a capital; site names keep theirs ("example.com").
    return line.hasPrefix("all ") ? "A" + line.dropFirst() : line
  }

  static let shortPhrases: [String: String] = [
    readHistory: "Your history", history: "Your history", "Access the page debugger backend": "Page debugger",
    "Read a list of your most frequently visited websites": "Top sites", "Read and change your bookmarks": "Bookmarks",
    "Read and change entries in the reading list": "Reading list", "Read the icons of the websites you visit": "Site icons",
    "Read data you copy and paste": "Clipboard", "Modify data you copy and paste": "Clipboard",
    "Manage your downloads": "Downloads", "Open downloaded files": "Downloads", "Block content on any page": "Blocks content",
    "Capture content of your screen": "Screen", "Use your microphone": "Microphone", "Use your camera": "Camera",
    "Detect your physical location": "Location", "Know your email address": "Your email",
    "Manage your apps, extensions, and themes": "Extensions", "Communicate with cooperating native applications": "Native app",
    "Display notifications": "Notifications", "Change your privacy-related settings": "Privacy settings",
    "Identify and eject storage devices": "Storage devices", "Read all text spoken using synthesized speech": "Speech",
  ]

  /// "Read and change all your data on all websites", or on the sites named (three at most), or "a number of websites".
  static func hostLine(_ patterns: [String], all: Bool) -> String? {
    var sites: [String] = []
    for pattern in patterns {
      guard let site = site(pattern) else { continue }
      if site == "*" { return allSites }
      if !sites.contains(site) { sites.append(site) }
    }
    if all { return allSites }
    switch sites.count {
    case 0: return nil
    case 1: return "Read and change your data on \(sites[0])"
    case 2: return "Read and change your data on \(sites[0]) and \(sites[1])"
    case 3: return "Read and change your data on \(sites[0]), \(sites[1]), and \(sites[2])"
    default: return "Read and change your data on a number of websites"
    }
  }

  /// A match pattern's site as Chrome names it: "*" for every site, "all example.com sites" for `*.example.com`,
  /// else the host; nil for what isn't a website (files, Chrome's own pages).
  static func site(_ pattern: String) -> String? {
    if pattern == "<all_urls>" { return "*" }
    guard let schemeEnd = pattern.range(of: "://") else { return nil }
    let scheme = pattern[..<schemeEnd.lowerBound]
    guard ["*", "http", "https", "ws", "wss", "ftp"].contains(scheme) else { return nil }
    let rest = pattern[schemeEnd.upperBound...]
    var host = String(rest.prefix { $0 != "/" })
    if let colon = host.lastIndex(of: ":"), !host.hasSuffix("]") { host = String(host[..<colon]) }
    if host == "*" || host.isEmpty { return "*" }
    if host.hasPrefix("*.") { return "all \(host.dropFirst(2)) sites" }
    return host
  }
}
