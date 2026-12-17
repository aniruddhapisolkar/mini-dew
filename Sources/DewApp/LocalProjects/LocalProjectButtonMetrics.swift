import AppKit
import DewCore

/// The title pill's project button's measures, for `LocalProjectChip`: its font, insets and room.
@MainActor
enum LocalProjectButtonMetrics {
  static var font: NSFont { DewType.font(12, weight: .medium) }
  static let horizontalPadding: CGFloat = 6
  static let dotRoom: CGFloat = 11
  static let markRoom: CGFloat = 14
  /// Between the mark, the words and the dot.
  static let spacing: CGFloat = 5
  /// Longest label before it's cut: the pill's title keeps its room.
  static let maxWidth: CGFloat = 200
  static let height: CGFloat = Metrics.topBarButtonHeight
  static let cornerRadius: CGFloat = Metrics.topBarButtonCornerRadius

  /// The button's width in the pill, from its label (the pill adds up its buttons' room before laying them out).
  static func width(_ label: LocalProjectButton) -> CGFloat {
    let text = label.text.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) + spacing } ?? 0
    return max(Metrics.topBarButtonMaxWidth, min(maxWidth, markRoom + text + horizontalPadding * 2 + (label.dot ? dotRoom : 0)))
  }

  /// The button's width with the server Dew runs for it (its dot before the mark).
  static func width(_ label: LocalProjectChipLabel) -> CGFloat {
    let base = width(label.button)
    return label.server != nil ? max(Metrics.topBarButtonMaxWidth, base + dotRoom) : base
  }

  /// A watched page's errors on the button: a red "2 errors" after the label, 11 pt semibold in white, 5 pt across,
  /// 16 pt tall.
  static var badgeFont: NSFont { DewType.font(11, weight: .semibold) }
  static func errorsText(_ count: Int) -> String { count == 1 ? "1 error" : "\(count) errors" }
  /// What VoiceOver reads for the button: its label, then its page's errors when it shows them.
  static func accessibility(_ label: LocalProjectChipLabel, errors: Int) -> String {
    errors > 0 ? "\(label.accessibility), \(errorsText(errors))" : label.accessibility
  }
  static func badgeWidth(_ errors: Int) -> CGFloat {
    errors > 0 ? ceil((errorsText(errors) as NSString).size(withAttributes: [.font: badgeFont]).width) + 10 + spacing : 0
  }

  /// The button's width with its errors' badge.
  static func width(_ label: LocalProjectChipLabel, errors: Int) -> CGFloat { width(label) + badgeWidth(errors) }

  /// The mark's point size (balanced with the unified toolbar's 16 pt regular glyphs).
  static func markSize(_ mark: LocalProjectButton.Mark) -> CGFloat { mark == .branch ? 13 : 12 }
}

/// The project button's label: its mark and state (`LocalProjectButton`: never the project's name), and the server Dew
/// runs for it, for `LocalProjectChip`.
struct LocalProjectChipLabel: Equatable {
  enum ServerMark: Equatable { case running, failed }

  var button: LocalProjectButton
  /// A server Dew runs for it: running (green) or ended with an error (red).
  var server: ServerMark?
  var mark: LocalProjectButton.Mark { button.mark }
  var text: String? { button.text }
  var dot: Bool { button.dot }
  var help: String { button.help }
  var accessibility: String { button.accessibility }
  /// Its mark alone (and the server's dot), for a pill short of room (`ProjectFold.icon`): no words, no changed-files dot.
  var iconOnly: LocalProjectChipLabel {
    var label = self
    label.button.text = nil
    label.button.dot = false
    return label
  }

  /// What the button shows for `state` (and the server Dew runs for it). Nil: no button.
  @MainActor
  static func make(_ state: LocalProjectState, run: DevServers.Run? = nil) -> LocalProjectChipLabel? {
    guard var button = LocalProjectButton.make(state) else { return nil }
    let mark: ServerMark? = switch run?.phase {
    case .running?, .stopping?: .running
    case .exited(let code)?: code == 0 ? nil : .failed
    case nil: nil
    }
    if case .notRunning(let remembered) = state {
      // Dew started it and it isn't listening yet, or it ended: the tooltip and VoiceOver say the same as the label.
      let words: String? = switch run?.phase {
      case .running?, .stopping?: "starting"
      case .exited(let code?)? where code != 0: "exited \(code)"
      default: nil
      }
      if let words {
        button.text = words
        button.help = words == "starting" ? "\(remembered.name) is starting" : "\(remembered.name) \(words)"
        button.accessibility = "Project \(remembered.name), \(words)"
      }
    }
    return LocalProjectChipLabel(button: button, server: mark)
  }
}

/// What the project's card (`LocalProjectCard`) lists besides its buttons.
enum LocalProjectCardContent {
  struct Link: Equatable {
    var title: String
    var detail: String
    var icon: String
    var url: URL
  }

  /// The repository, its pull requests for the branch, and its site.
  static func links(_ project: LocalProject) -> [Link] {
    var out: [Link] = []
    if let repo = project.repository {
      let host = repo.host() ?? ""
      let name = host == "github.com" ? "GitHub" : host == "gitlab.com" ? "GitLab" : host == "bitbucket.org" ? "Bitbucket" : host
      out.append(Link(title: String(repo.path.dropFirst()), detail: name, icon: "book.closed", url: repo))
    }
    if let pulls = project.pullRequestsForBranch, let branch = project.branch {
      out.append(Link(title: "Pull requests for \(branch)", detail: "GitHub", icon: "arrow.triangle.pull", url: pulls))
    }
    if let home = project.homepage {
      out.append(Link(title: home.host() ?? home.absoluteString, detail: "Its site", icon: "globe", url: home))
    }
    return out
  }

  /// The page's own address with the Mac's network address for its host: its scheme, port, path and query kept.
  static func phoneURL(_ url: URL?, host: String) -> String {
    guard let url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "http://\(host)" }
    components.host = host
    components.fragment = nil
    return components.string ?? "http://\(host)"
  }

  /// Privacy & Security › Files and Folders, where a guarded place refused once can be allowed.
  static let filesAndFoldersSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")

  /// The AirPlay Receiver setting (port 5000 or 7000 taken by Control Center).
  static let airPlaySettings = URL(string: "x-apple.systempreferences:com.apple.AirDrop-Handoff-Settings.extension")
}
