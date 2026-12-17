import Foundation

/// Copy and icons of the page prompts (JS dialogs, permissions, media capture, external apps).
///
/// A page prompt is a tab-modal alert: title = tab title or the site's second-level domain, icon = favicon (fallback
/// `exclamationmark.circle.fill`). Permission prompts other than notifications and screen sharing follow the
/// notification prompt's sentence ("This website would like to show alerts in Notification Center.").
public enum PromptCopy {
  public static let fallbackAlertTitle = "This website wants to tell you something."
  public static let fallbackAlertIcon = "exclamationmark.circle.fill"

  /// Tab-modal alert title: tab title → site → fallback. A tab title that is just the
  /// origin host is shortened to the second-level domain.
  public static func alertTitle(tabTitle: String?, origin: URL?) -> String {
    if let tabTitle, !tabTitle.isEmpty, tabTitle != origin?.host() { return tabTitle }
    return SiteName.secondLevelDomain(of: origin) ?? fallbackAlertTitle
  }

  /// A permission row: SF Symbol + what the site wants to do, and a line saying what that usually means when the
  /// label alone doesn't (Chrome's "Access other apps and services on this device" told people nothing).
  public struct Row: Hashable, Sendable {
    public var icon: String
    public var label: String
    public var detail: String?
    public init(icon: String, label: String, detail: String? = nil) { self.icon = icon; self.label = label; self.detail = detail }
  }

  /// Stable display order of permission kinds.
  public static let permissionOrder: [PermissionKind] = [
    .camera, .microphone, .screenCapture, .geolocation, .notifications, .clipboard, .midi, .idleDetection,
    .multipleDownloads, .storageAccess, .localNetwork, .loopbackNetwork, .sensors, .localFonts, .windowManagement,
    .protocolHandler, .other
  ]

  public static func row(for kind: PermissionKind) -> Row {
    switch kind {
    case .camera: return .init(icon: "camera.fill", label: "Use your camera")
    case .microphone: return .init(icon: "mic.fill", label: "Use your microphone")
    case .screenCapture: return .init(icon: "rectangle.inset.filled.on.rectangle", label: "Share your screen")
    case .geolocation: return .init(icon: "location.fill", label: "Know your location")
    case .notifications: return .init(icon: "bell.badge.fill", label: "Show alerts in Notification Center")
    case .clipboard: return .init(icon: "doc.on.clipboard.fill", label: "See text and images copied to the clipboard")
    case .midi: return .init(icon: "pianokeys", label: "Use your MIDI devices")
    case .idleDetection: return .init(icon: "hourglass", label: "Know when you're actively using this device")
    case .multipleDownloads: return .init(icon: "arrow.down.circle.fill", label: "Download multiple files")
    case .storageAccess: return .init(icon: "externaldrive.fill", label: "Use its cookies and site data on other sites")
    case .localFonts: return .init(icon: "textformat", label: "Use the fonts installed on your Mac")
    case .windowManagement: return .init(icon: "macwindow.on.rectangle", label: "Manage windows on all your displays")
    case .protocolHandler: return .init(icon: "link", label: "Open links of a certain type")
    case .localNetwork:
      return .init(icon: "network", label: "Find and connect to devices on your network",
                   detail: "Like printers, speakers and smart-home devices")
    case .loopbackNetwork:
      return .init(icon: "laptopcomputer", label: "Connect to apps running on your Mac",
                   detail: "Usually its own app, to check whether you have it")
    case .sensors: return .init(icon: "gyroscope", label: "Use your motion sensors")
    case .other: return .init(icon: "exclamationmark.circle.fill", label: "Use a feature of your Mac")
    }
  }

  public static func rows(for kinds: Set<PermissionKind>) -> [Row] {
    permissionOrder.filter(kinds.contains).map(row(for:))
  }

  /// The rows for a page's request: a frame's storage access names the site it's on ("Use its cookies and site data on
  /// fancode.com").
  public static func rows(for kinds: Set<PermissionKind>, pageURL: URL?) -> [Row] {
    rows(for: kinds).map { row in
      guard row == Self.row(for: .storageAccess), let host = SiteMatching.host(of: pageURL) else { return row }
      let site = SiteMatching.registrableSite(of: host)
      return Row(icon: row.icon, label: "Use its cookies and site data on \(site)", detail: row.detail)
    }
  }

  public static func rows(for kinds: Set<MediaCaptureKind>) -> [Row] {
    var result: [Row] = []
    if kinds.contains(.camera) { result.append(row(for: .camera)) }
    if kinds.contains(.microphone) { result.append(row(for: .microphone)) }
    if kinds.contains(.screenVideo) || kinds.contains(.screenAudio) { result.append(row(for: .screenCapture)) }
    return result
  }

  /// Prompt sentence: the notification sentence for a single notification request, otherwise
  /// "This website would like to:" followed by the rows.
  public static func permissionText(for kinds: Set<PermissionKind>) -> String {
    if kinds == [.notifications] { return "This website would like to show alerts in Notification Center." }
    return "This website would like to:"
  }

  /// Icon when the page has no favicon: the first requested kind's symbol.
  public static func permissionIcon(for kinds: Set<PermissionKind>) -> String {
    rows(for: kinds).first?.icon ?? fallbackAlertIcon
  }

  public static func mediaCaptureIcon(for kinds: Set<MediaCaptureKind>) -> String {
    rows(for: kinds).first?.icon ?? fallbackAlertIcon
  }

  /// `getDisplayMedia` goes through the "Share your screen?" prompt.
  public static func isScreenShare(_ kinds: Set<MediaCaptureKind>) -> Bool {
    kinds.contains(.screenVideo) || kinds.contains(.screenAudio)
  }

  /// A permission prompt's two answers and what each keeps. With "Remember for this site" (`asksRemember`), what is kept
  /// follows the toggle: off, an Allow lasts this visit (Chrome's "Allow this time") and a refusal asks again next time.
  /// Without it, Chrome keeps an Allow for the site, so the buttons say "Always allow" and the refusal is "Not now".
  public struct Answers: Equatable, Sendable {
    public var allowTitle: String
    public var refuseTitle: String
    public var asksRemember: Bool

    /// The `remember` an answer sends: the toggle's, or without it, kept for an Allow and not for a Not now.
    public func remember(allow: Bool, toggle: Bool) -> Bool { asksRemember ? toggle : allow }
    /// A site prompt's refusal: Don't allow (kept with the toggle on), or Not now (a dismissal: asked again).
    public var refusal: PermissionDecision { asksRemember ? .deny : .dismiss }
  }

  /// Location and other kinds Chrome can grant once (`PermissionRequest.canAllowOnce`), or notifications / clipboard.
  public static func permissionAnswers(canAllowOnce: Bool) -> Answers {
    canAllowOnce ? Answers(allowTitle: "Allow", refuseTitle: "Don't allow", asksRemember: true)
                 : Answers(allowTitle: "Always allow", refuseTitle: "Not now", asksRemember: false)
  }

  /// Camera / microphone (`MediaCaptureRequest.canAllowOnce`), or screen sharing (asked every time, nothing kept: it
  /// needs a source picked each time). On an engine that can't grant once, a private page's Allow lasts as long as its
  /// pages.
  public static func mediaAnswers(screenShare: Bool, canAllowOnce: Bool, isPrivate: Bool) -> Answers {
    if screenShare { return Answers(allowTitle: "Allow", refuseTitle: "Don't allow", asksRemember: false) }
    if canAllowOnce { return Answers(allowTitle: "Allow", refuseTitle: "Don't allow", asksRemember: true) }
    return Answers(allowTitle: isPrivate ? "Allow" : "Always allow", refuseTitle: "Not now", asksRemember: false)
  }

  /// Host shown in prompts: host without a leading "www.", or "This website".
  public static func host(_ url: URL?) -> String {
    guard var host = url?.host(), !host.isEmpty else { return "This website" }
    if host.hasPrefix("www.") { host.removeFirst(4) }
    return host
  }

  /// External app name as Finder shows it (`FileManager.displayName(atPath:)`, without ".app"), else the bundle's file
  /// name. Not the bundle's `CFBundleExecutable`, which for many apps is
  /// no name at all: "steam_osx", "Code" for Visual Studio Code, "com.docker.backend".
  public static func appName(displayName: String?, bundleURL: URL?) -> String? {
    if var name = displayName {
      if name.lowercased().hasSuffix(".app") { name.removeLast(4) }
      if !name.isEmpty { return name }
    }
    guard let bundleURL else { return nil }
    let name = bundleURL.deletingPathExtension().lastPathComponent
    return name.isEmpty ? nil : name
  }

  /// The name of the app at `bundleURL`, as Finder shows it.
  public static func appName(at bundleURL: URL?) -> String? {
    appName(displayName: bundleURL.map { FileManager.default.displayName(atPath: $0.path) }, bundleURL: bundleURL)
  }
}
