import Foundation

/// A page asking for a permission (the camera, notifications, the location…) while `dew` drives it. The person decides
/// what a site may have: from `dew` a prompt is turned down or put to the
/// person (`dew dialog ask`), never allowed, whoever runs it (Dew can't tell the person at a terminal from an agent in it).
/// What the person already decided for the site (Website settings) never reaches a prompt.
public enum DewPermissionPrompts {
  /// Exit status of an Allow from `dew`: only the person can allow it.
  public static let personOnlyCode: Int32 = 15
  /// Exit status when the person, asked through `dew dialog ask`, didn't allow it (as `ask-human`'s Can't).
  public static let notAllowedCode: Int32 = 11

  /// What a `dew dialog` verb does to a permission prompt.
  public enum Ruling: Equatable, Sendable {
    /// No verb: shows what's asking.
    case show
    /// Refused, with `personOnlyCode`.
    case personOnly
    /// Turned down; nothing is kept.
    case deny
    /// Put to the person, over the page (`ask`).
    case ask
    case unknown
  }

  /// `button`: the question's own button by its title, so "Don't allow" turns it down.
  public static func ruling(for verb: String?, button: String? = nil) -> Ruling {
    guard let verb = verb?.lowercased() else { return .show }
    switch verb {
    case "button":
      let title = (button ?? "").lowercased().replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .whitespaces)
      return ["don't allow", "not now", "deny", "block"].contains(title) ? .deny : .personOnly
    case "accept", "allow", "ok", "yes": return .personOnly
    case "dismiss", "deny", "cancel", "no": return .deny
    case "ask", "ask-human": return .ask
    default: return .unknown
    }
  }

  /// What a page asks for, as the person reads it: "your camera and microphone", "to send notifications".
  public static func wants(_ kinds: Set<PermissionKind>) -> String {
    phrase(kinds.map(name(of:)))
  }

  public static func wants(_ kinds: Set<MediaCaptureKind>) -> String {
    if kinds.isSuperset(of: [.screenVideo, .screenAudio]) {
      return phrase(kinds.subtracting([.screenVideo, .screenAudio]).map(name(of:)) + ["to share your screen and its sound"])
    }
    return phrase(kinds.map(name(of:)))
  }

  /// What a site's question about files asks for: "to see files in “Project”", "to change files in “Project”", "to save
  /// “setup.exe”, a type of file that can harm your Mac".
  @MainActor public static func wants(fileAccess q: any FileAccessQuestion) -> String {
    let name = q.files.first?.name ?? "a file"
    let isFolder = q.files.first?.isDirectory ?? q.isDirectory
    switch q.kind {
    case .access, .restore:
      let write = q.files.contains { $0.access != .read }
      let names = q.files.count > 1 ? "\(q.files.count) files and folders" : "“\(name)”"
      if isFolder || q.files.count > 1 { return write ? "to change files in \(names)" : "to see files in \(names)" }
      return write ? "to save changes to \(names)" : "to see \(names)"
    case .restrictedFolder: return "a \(q.isDirectory ? "folder" : "file") with system files"
    case .dangerousFile: return "to save “\(name)”, a type of file that can harm your Mac"
    }
  }

  /// The banner's question when an agent puts a prompt to the person.
  public static func question(wants: String) -> String { "This page wants \(wants)" }

  /// What the command says and exits with once the person has answered the prompt.
  public enum Outcome: Equatable, Sendable {
    case allowed
    case denied
    /// Closed without an answer (a click beside it, the page left the screen).
    case closed
  }

  public static func report(_ outcome: Outcome, wants: String) -> (text: String, code: Int32) {
    switch outcome {
    case .allowed: return ("the person allowed it (the page wanted \(wants))", 0)
    case .denied: return ("the person didn't allow it (the page wanted \(wants))", notAllowedCode)
    case .closed: return ("the person closed the question without allowing it (the page wanted \(wants))", notAllowedCode)
    }
  }

  /// The refusal of an Allow from `dew`. `tab`: the asking page's id, for the commands it names.
  public static func personOnlyMessage(wants: String, tab: String? = nil) -> String {
    "only the person can allow this, in Dew (the page wants \(wants)): \(ways(tab, them: true))"
  }

  /// The refusal of `dew ui` input and `dew press` while a permission question is up: a click or a key there could press
  /// its Allow.
  public static func questionOpenMessage(wants: String, tab: String? = nil) -> String {
    "a page's permission question is open (it wants \(wants)) and only the person answers it, in Dew: \(ways(tab, them: true))"
  }

  /// The note a command adds while a page it acted on is asking.
  public static func note(wants: String, tab: String? = nil) -> String {
    "the page wants \(wants): \(ways(tab, them: false))"
  }

  /// "dew dialog ask --tab 1a2b3c4d puts it to the person, dew dialog deny --tab 1a2b3c4d turns it down": with the page
  /// named, so an agent never answers another page's (the person's) question.
  static func ways(_ tab: String?, them: Bool) -> String {
    let page = tab.map { " --tab \($0)" } ?? ""
    return "dew dialog ask\(page) puts it to \(them ? "them" : "the person"), dew dialog deny\(page) turns it down"
  }

  // MARK: Names

  /// In the order they're joined; the camera before the microphone.
  static let order = ["your camera", "your microphone", "to share your screen", "to share your screen's sound",
                      "to share your screen and its sound", "your location",
                      "to send notifications"]

  static func name(of kind: PermissionKind) -> String {
    switch kind {
    case .camera: return "your camera"
    case .microphone: return "your microphone"
    case .screenCapture: return "to share your screen"
    case .geolocation: return "your location"
    case .notifications: return "to send notifications"
    case .clipboard: return "to see your clipboard"
    case .midi: return "full control of your MIDI devices"
    case .idleDetection: return "to know when you're away"
    case .multipleDownloads: return "to download several files"
    case .storageAccess: return "to use its cookies on other sites"
    case .localFonts: return "your fonts"
    case .windowManagement: return "to place windows on your screens"
    case .protocolHandler: return "to open a kind of link"
    case .localNetwork: return "to reach devices on your network"
    case .loopbackNetwork: return "to reach apps on this Mac"
    case .sensors: return "your motion sensors"
    case .other: return "a permission"
    }
  }

  static func name(of kind: MediaCaptureKind) -> String {
    switch kind {
    case .camera: return "your camera"
    case .microphone: return "your microphone"
    case .screenVideo: return "to share your screen"
    case .screenAudio: return "to share your screen's sound"
    }
  }

  /// "your camera and microphone", "your location and to send notifications".
  static func phrase(_ names: [String]) -> String {
    let sorted = Array(Set(names)).sorted { a, b in
      let (i, j) = (order.firstIndex(of: a) ?? order.count, order.firstIndex(of: b) ?? order.count)
      return i != j ? i < j : a < b
    }
    guard !sorted.isEmpty else { return "a permission" }
    // "your camera and microphone": one "your" for the lot.
    let mine = sorted.filter { $0.hasPrefix("your ") }
    var parts = mine.isEmpty ? [] : ["your " + list(mine.map { String($0.dropFirst(5)) })]
    parts += sorted.filter { !$0.hasPrefix("your ") }
    return list(parts)
  }

  static func list(_ items: [String]) -> String {
    items.count <= 2 ? items.joined(separator: " and ") : items.dropLast().joined(separator: ", ") + " and " + items.last!
  }
}
