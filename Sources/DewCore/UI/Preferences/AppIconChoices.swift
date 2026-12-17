import AppKit

/// Dew's Dock icons: Dew's own and the icon set's alternates, by the id Settings' cards,
/// `dew settings app-icon` and the Mac's settings (`MachineSettings.appIconKey`) use. The app puts the pick on the Dock
/// (`AppIconController`); `CommandContext.appIcon` reads and changes it from here.
public enum AppIconChoice: String, CaseIterable, Sendable {
  case dew, luna, nebula, neptune, mars

  public var title: String {
    switch self {
    case .dew: return "Dew"
    case .luna: return "Luna"
    case .nebula: return "Nebula"
    case .neptune: return "Neptune"
    case .mars: return "Mars"
    }
  }

  public var detail: String {
    switch self {
    case .dew: return "Default"
    case .luna: return "Paper moon"
    case .nebula: return "Hexflame sun"
    case .neptune: return "Deep Sky sun"
    case .mars: return "Persimmon sun"
    }
  }
}

/// Finder's and Spotlight's picture of Dew: the pick put on the app's own bundle, as Finder's Get Info does
/// (`AppIconController`). Dew only ever changes or clears a picture it put there itself, so one pasted in Get Info
/// stays, even over Dew's; and only on a bundle this person owns and can write. An update brings a clean bundle; the
/// next launch puts the pick back.
public enum AppIconBundleIcon {
  public enum Step: Equatable, Sendable {
    case none
    /// Put this picture (`name`) on the bundle and remember it.
    case set(String)
    /// Take Dew's picture off the bundle, back to the app's own icon, and forget it.
    case clear
    /// Forget Dew's picture: it's gone (an update replaced the bundle) or someone pasted theirs over it.
    case forget
  }

  /// The picture on the bundle now.
  public enum Picture: Equatable, Sendable {
    case none
    /// The one Dew put there: its fingerprint is the remembered one.
    case dews
    /// Anyone else's (pasted in Get Info), or Dew's with another pasted over it.
    case someoneElses
  }

  /// What Dew put on one bundle: the picture's name and a fingerprint of the picture's file as written, stored per
  /// bundle path in `MachineSettings.appIconOnBundleKey` ("luna-dark <fingerprint>").
  public struct Remembered: Equatable, Sendable {
    public var name: String
    public var fingerprint: String
    public init(name: String, fingerprint: String) {
      self.name = name
      self.fingerprint = fingerprint
    }
    public init?(stored: String?) {
      let parts = (stored ?? "").split(separator: " ", maxSplits: 1).map(String.init)
      guard parts.count == 2 else { return nil }
      self.init(name: parts[0], fingerprint: parts[1])
    }
    public var stored: String { "\(name) \(fingerprint)" }
  }

  /// The picture for `choice` in the Mac's mode: "luna-dark". Nil for Dew's own icon, which is the bundle's.
  public static func name(_ choice: AppIconChoice, dark: Bool) -> String? {
    choice == .dew ? nil : "\(choice.rawValue)-\(dark ? "dark" : "light")"
  }

  /// What Dew remembers for the bundle at `path`, and the record (by path) tidied. A bundle moved or renamed with Dew's
  /// picture on it is found by the picture's fingerprint, and its entry goes with it to the new path (a copy, whose old
  /// path is still there, keeps both); entries for paths that no longer exist go.
  public static func remembered(at path: String, fingerprint: String?, in record: [String: String],
                                exists: (String) -> Bool) -> (Remembered?, [String: String]) {
    var tidied = record.filter { $0.key == path || exists($0.key) }
    if let here = Remembered(stored: record[path]) { return (here, tidied) }
    guard let fingerprint,
          let (from, stored) = record.first(where: { Remembered(stored: $0.value)?.fingerprint == fingerprint })
    else { return (nil, tidied) }
    if !exists(from) { tidied[from] = nil }
    tidied[path] = stored
    return (Remembered(stored: stored), tidied)
  }

  /// Whose picture the bundle shows: `fingerprint` is the current picture's, nil when it has none.
  public static func picture(fingerprint: String?, remembered: Remembered?) -> Picture {
    guard let fingerprint else { return .none }
    return fingerprint == remembered?.fingerprint ? .dews : .someoneElses
  }

  /// - Parameters:
  ///   - want: the picture the bundle should show (`name`), nil for Dew's own icon.
  ///   - remembered: the picture Dew last put on this bundle, nil when none.
  ///   - picture: the bundle's picture now.
  ///   - writable: the bundle is this person's and they can write it.
  public static func step(want: String?, remembered: String?, picture: Picture, writable: Bool) -> Step {
    if picture == .someoneElses { return remembered == nil ? .none : .forget }
    guard let want else {
      guard remembered != nil else { return .none }
      guard picture == .dews else { return .forget }
      return writable ? .clear : .none
    }
    if picture == .dews && remembered == want { return .none }
    return writable ? .set(want) : .none
  }
}

/// Settings › General › Look's App icon choices, from the app (`AppIconController`): the Dew icon set's default and its
/// alternates, each a picture for Light mode and one for Dark mode.
public struct AppIconChoices {
  public struct Option: Identifiable {
    public let id: String
    public let title: String
    /// One short line under the title.
    public let detail: String
    public let light: NSImage?
    public let dark: NSImage?

    public init(id: String, title: String, detail: String, light: NSImage?, dark: NSImage?) {
      self.id = id
      self.title = title
      self.detail = detail
      self.light = light
      self.dark = dark
    }
  }

  public var options: [Option]
  /// The picked option's id.
  public var selected: () -> String
  public var select: (String) -> Void

  public init(options: [Option], selected: @escaping () -> String, select: @escaping (String) -> Void) {
    self.options = options
    self.selected = selected
    self.select = select
  }
}
