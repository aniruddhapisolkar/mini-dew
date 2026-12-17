import Foundation

/// When a WebKit page saves instead of showing: Chromium's rules, so a WebKit page saves what a Chromium page saves
/// (`WebKitBrowserHandle`'s navigation policy, `WebKitDownload`).
public enum WebKitDownloadPolicy {
  public enum Response: Equatable, Sendable { case show, download, cancel }

  /// A response WebKit asks about (main frame or a frame's: Chromium saves both). Saved: an attachment, a type WebKit
  /// can't show, or a text type Chromium doesn't show (`savedTextTypes`). Never an HTTP error's body (Chromium doesn't
  /// save one either): shown when WebKit can show it, else left as it is now.
  public static func response(canShowMIMEType: Bool, mimeType: String?, contentDisposition: String?, statusCode: Int?) -> Response {
    let saves = isAttachment(contentDisposition) || !canShowMIMEType || savedTextTypes.contains(mimeType?.lowercased() ?? "")
    guard saves else { return .show }
    if let statusCode, !(200..<300).contains(statusCode) { return canShowMIMEType ? .show : .cancel }
    return .download
  }

  /// `Content-Disposition`'s type as Chromium reads it (`net::HttpContentDisposition`): `inline`, no type or a
  /// filename-only header shows; `attachment` or any other type saves (RFC 6266: an unknown type is an attachment).
  public static func isAttachment(_ contentDisposition: String?) -> Bool {
    guard let header = contentDisposition else { return false }
    let type = header.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
    let token = type.trimmingCharacters(in: .whitespaces)
    if token.isEmpty || token.contains("=") { return false }
    return token.lowercased() != "inline"
  }

  /// Text types Chromium saves rather than shows (Blink's unsupported text types), where WebKit may show them as text.
  public static let savedTextTypes: Set<String> = [
    "text/calendar", "text/x-calendar", "text/x-vcalendar", "text/vcalendar", "text/vcard", "text/x-vcard", "text/directory",
    "text/ldif", "text/qif", "text/x-qif", "text/x-csv", "text/x-vcf", "text/rtf", "text/comma-separated-values", "text/csv",
    "text/tab-separated-values", "text/tsv", "text/ofx", "text/vnd.sun.j2me.app-descriptor",
  ]

  /// A navigation that saves without asking the page's response: one the page marks as a download (`<a download>`,
  /// blob: and data: exports: WebKit's `shouldPerformDownload`), or a left click on a link with ⌥ alone (Chromium's
  /// ⌥-click, `OpenDisposition.saveToDisk`; ⌘⌥ is Peek's). `button` is WebKit's `buttonNumber` (1: the left button).
  public static func actionSaves(shouldPerformDownload: Bool, isLinkClick: Bool, button: Int, option: Bool, command: Bool, shift: Bool,
                                 control: Bool) -> Bool {
    if shouldPerformDownload { return true }
    return isLinkClick && button == 1 && option && !command && !shift && !control
  }
}

/// Where a download is saved: the rules `DewEngineCore` uses for Chromium's, for the WebKit engine's.
public enum DownloadNaming {
  /// The suffix a download in progress has (Chromium's): the file takes its name once complete.
  public static let partialSuffix = ".crdownload"

  /// The name a download shows (its toasts, the downloads list): the one it's saved under, which the "(1)" rule may
  /// have changed from the one the site offered; the offered one until it has a place.
  public static func shownName(suggested: String, destination: URL?) -> String {
    guard let name = destination?.lastPathComponent, !name.isEmpty else { return suggested }
    return name
  }

  /// A free name for `name` in `directory`: "name.ext", then "name (1).ext", "name (2).ext"… The base is split at the
  /// first "." (as `DewEngineCore` does), kept to 230 characters; a name is taken when `taken` says so for it or for
  /// it with `partialSuffix` (a download in progress). No name: "download".
  public static func uniqueDestination(in directory: URL, name: String, taken: (String) -> Bool) -> URL {
    let name = name.isEmpty ? "download" : name
    var base = name
    var ext = ""
    if let dot = name.firstIndex(of: "."), dot != name.startIndex {
      base = String(name[..<dot])
      ext = String(name[dot...])
    }
    if base.count > 230 { base = String(base.prefix(230)) }
    var candidate = directory.appendingPathComponent(base + ext)
    var n = 1
    while taken(candidate.path) || taken(candidate.path + partialSuffix) {
      candidate = directory.appendingPathComponent("\(base) (\(n))\(ext)")
      n += 1
    }
    return candidate
  }
}

/// Chrome's limit on downloads a page starts by itself (`DownloadRequestLimiter`), for a WebKit page, which has none of
/// its own: its first is allowed; one more after each click or key press on the page; another with none between asks
/// (Dew's "Download multiple files" question). Allow lets the page's next ones through, Don't allow turns them down,
/// until the page goes to another site; dismissed, the next one asks again. Downloads the person starts from Dew (the
/// context menu, the PDF viewer's save) don't count.
public struct AutomaticDownloadLimit: Equatable, Sendable {
  public enum Status: Equatable, Sendable { case allowOne, askBefore, allowAll, notAllowed }
  public enum Verdict: Equatable, Sendable { case allow, ask, refuse }
  public private(set) var status: Status = .allowOne

  public init() {}

  /// The page starts a download. `remembered`: the site's kept answer (Remember for this site), asked only when it would
  /// ask.
  public mutating func downloadStarting(remembered: Bool? = nil) -> Verdict {
    switch status {
    case .allowOne:
      status = .askBefore
      return .allow
    case .askBefore:
      guard let remembered else { return .ask }
      status = remembered ? .allowAll : .notAllowed
      return remembered ? .allow : .refuse
    case .allowAll: return .allow
    case .notAllowed: return .refuse
    }
  }

  /// A click or key press on the page: one more download may start (an answer stands).
  public mutating func userInteracted() {
    if status == .askBefore { status = .allowOne }
  }

  /// The question's answer: allowed or not; nil: dismissed (the next one asks again).
  public mutating func answered(allow: Bool?) {
    guard let allow else { return }
    status = allow ? .allowAll : .notAllowed
  }

  /// The page went to another site: it starts again.
  public mutating func leftSite() { status = .allowOne }
}
