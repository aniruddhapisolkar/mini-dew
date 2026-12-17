import Foundation

/// The words Dew puts on a local page: the refused page, and why the card can't name a
/// project.
public enum LocalProjectCopy {
  /// Dew's card for a local page whose connection is refused: the project that last served it, when Dew remembers one.
  public struct Refused: Equatable, Sendable {
    public var title: String
    public var text: String
    /// What starts it (`bun run dev`), for Copy.
    public var command: String?
    /// Where it runs, for Open in Terminal.
    public var folder: URL?
    /// What the card offers in Open in Terminal's place (`ErrorPageView`), when Dew can run the project: nil for Open in
    /// Terminal (with a folder) or nothing.
    public var server: Server? = nil

    /// Start (its own dev script, `DevServerPlan`), or the server Dew started for it (`DevServers.Run`): still running
    /// (Show log) or ended (Start again).
    public enum Server: Equatable, Sendable {
      case start, running, ended
    }
  }

  public static func refused(_ address: LocalAddress, remembered: RememberedProject?) -> Refused {
    guard let remembered else {
      return Refused(title: "Nothing's running on \(address.label)",
                     text: "Start its server and the page loads by itself.", command: nil, folder: nil)
    }
    let folder = remembered.folderURL
    return Refused(title: "\(remembered.name) isn't running",
                   text: "\(address.label) was served by \(remembered.tool) from \(ProjectReader.shortPath(folder)). It loads by itself once it's up.",
                   command: remembered.command, folder: folder)
  }

  /// The card's heading and line when it can't name the project.
  public static func cantTell(_ reason: CantTell, address: LocalAddress) -> (title: String, text: String) {
    switch reason {
    case .forwarded(let name):
      return ("\(name) serves \(address.label)", "Dew can't see which project is behind it. Choose its folder to link them.")
    case .airPlay:
      return ("AirPlay Receiver uses port \(address.port)",
              "macOS listens on \(address.port) for AirPlay. Turn it off in System Settings › General › AirDrop & Handoff, or use another port.")
    case .several:
      return ("More than one app listens on \(address.label)", "Choose the project's folder to link it.")
    case .noProjectFolder(let tool):
      return ("\(tool) serves \(address.label)", "It runs from no project folder. Choose the folder to link it.")
    case .hiddenFolder(let tool):
      return ("\(tool) serves \(address.label)", "Dew can't see its folder. Choose the folder to link it.")
    }
  }
}

/// The title pill's project button. One rule on every local page: a mark and the
/// project's state, never its name, which the page's title already shows on a template-titled page and the card and
/// tooltip carry. Found: the branch (`⑂ cart-drawer`, a dot while files are changed), or the project mark alone with no
/// git. Not running: the mark and "not running". Can't tell: who serves it ("Docker", "AirPlay").
public struct LocalProjectButton: Equatable, Sendable {
  public enum Mark: String, Sendable { case branch = "arrow.triangle.branch", project = "chevron.left.forwardslash.chevron.right" }
  public var mark: Mark
  /// Nil: the mark alone.
  public var text: String?
  /// Files are changed in its work tree.
  public var dot: Bool
  /// The tooltip, with the project's name.
  public var help: String
  /// What VoiceOver says.
  public var accessibility: String

  public init(mark: Mark, text: String?, dot: Bool, help: String, accessibility: String) {
    self.mark = mark; self.text = text; self.dot = dot; self.help = help; self.accessibility = accessibility
  }

  /// Nil: no button (looking, or nothing Dew can see).
  public static func make(_ state: LocalProjectState) -> LocalProjectButton? {
    switch state {
    case .found(let found):
      let name = found.project.name
      guard let raw = found.project.branch else {
        return LocalProjectButton(mark: .project, text: nil, dot: false, help: "\(name): this page's project", accessibility: "Project \(name)")
      }
      let branch = raw.hasPrefix("detached ") ? String(raw.dropFirst("detached ".count)) : raw
      let changed = (found.changed ?? 0) > 0
      return LocalProjectButton(mark: .branch, text: branch, dot: changed, help: "\(name) on \(branch): this page's project",
                                accessibility: "Project \(name), branch \(branch)" + (changed ? ", files changed" : ""))
    case .notRunning(let remembered):
      return LocalProjectButton(mark: .project, text: "not running", dot: false, help: "\(remembered.name) isn't running",
                                accessibility: "Project \(remembered.name), not running")
    case .cantTell(let reason):
      let who: String
      switch reason {
      case .forwarded(let name): who = name
      case .airPlay: who = "AirPlay"
      case .several: who = "Several apps"
      case .noProjectFolder(let tool), .hiddenFolder(let tool): who = tool
      }
      return LocalProjectButton(mark: .project, text: who, dot: false, help: "Who serves this page", accessibility: "Served by \(who)")
    case .looking, .nothing:
      return nil
    }
  }
}
