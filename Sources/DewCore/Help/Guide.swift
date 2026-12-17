import Foundation

/// A guide: Dew pointing at its own controls, step by step, and waiting for the person to do each step. Only Dew Agent
/// plays them: its Show me. The
/// bundled ones are `Resources/Help/guide-<id>.json`; each step names a UI anchor (`UIAnchors.catalog`), maybe a
/// command that first brings it on screen, a note, and the condition Dew checks to move on.
public struct Guide: Codable, Sendable, Equatable, Identifiable {
  public var id: String
  public var title: String
  /// More words Help's search finds it by.
  public var keywords: String
  public var steps: [Step]
  /// What the last card says once it's done, as well as "Done".
  public var done: String?
  /// It can't finish in an incognito workspace (its profile can't change there): Dew Agent answers in words instead.
  public var notInIncognito: Bool?
  /// What Dew Agent would do if the person chose Do it for me ("Lock this page"), with its own tools and cards; nil
  /// when a guide is for finding something, not doing it. The card offers Do it for me only with it.
  public var doItForMe: String?
  /// The one Dew command Do it for me runs itself, straight away, with no turn of Dew Agent's in between ("pinMainPage"):
  /// through Dew Agent's own `run`, so the chat's refusal, `DewAgentAppTiers` and `DewAgentPolicy` check it, and the step gets
  /// its line with Undo in the chat. Only bundled guides have one, of tier 1 or Show (`problems`). Nil: Do it for me
  /// hands the guide back to Dew Agent, which does it with its tools (a workspace needs a name, a side page a page).
  public var run: String?

  public struct Step: Codable, Sendable, Equatable {
    /// The anchor it points at: an id from `UIAnchors.catalog`, where `{front}` is the page in front's id
    /// (`tabRow.lock.{front}`).
    public var point: String
    /// A command run first (one the person sees happen, that brings the anchor on screen: Settings at a section, a
    /// workspace's settings). Runs when the step starts, or when Next comes to it.
    public var open: String?
    /// What the card says: plain text, ≤ 140 characters once `{keys:<command>}` is the person's keys for it and
    /// `{overrideKey}` the key they hold to give Dew the keys, as set now (`overrideKeyName`).
    public var note: String
    /// When the step is done (`GuideCondition`). Checked as the step starts too: one that already holds is skipped.
    public var until: String
    /// What the card says instead when the step's condition already holds as it starts, or would (a page already pinned
    /// isn't asked to be pinned: that click would unlock it). The card shows it with its ✓, then moves on.
    public var already: String?

    public init(point: String, open: String? = nil, note: String, until: String, already: String? = nil) {
      self.point = point; self.open = open; self.note = note; self.until = until; self.already = already
    }
  }

  public init(id: String, title: String, keywords: String = "", steps: [Step], done: String? = nil, doItForMe: String? = nil,
              run: String? = nil) {
    self.id = id; self.title = title; self.keywords = keywords; self.steps = steps; self.done = done; self.doItForMe = doItForMe
    self.run = run
  }

  /// A guide Dew Agent wrote: its JSON, decoded with Dew's own names checked. The id is Dew's.
  /// It never carries `doItForMe` or `run` (whatever Dew Agent sent): Do it for me is only on reviewed, bundled guides, so
  /// Dew Agent's own words never come back to it as the person's request, nor run as their press.
  public static func written(_ json: Data, id: String) throws -> Guide {
    struct Written: Decodable {
      var title: String
      var steps: [Step]
      var done: String?
    }
    let written = try JSONDecoder().decode(Written.self, from: json)
    return Guide(id: id, title: written.title, steps: written.steps, done: written.done)
  }

  /// A guide Dew Agent wrote, not a reviewed, bundled one.
  public var isWritten: Bool { id.hasPrefix("dew-agent-") }

  public static let noteLimit = 140

  /// Why the guide can't play in a workspace (nil when it can): one that changes the workspace's profile can't finish in
  /// an incognito workspace, whose profile can't change.
  public func refusal(incognito: Bool) -> String? {
    // A written guide can't say so itself: one that waits for the profile to change is the same.
    let changesProfile = notInIncognito == true || steps.contains { $0.until.trimmingCharacters(in: .whitespaces) == "workspace.profileChanged" }
    guard changesProfile, incognito else { return nil }
    return "This workspace is incognito, so its profile can't change and \"\(title)\" can't finish here. Answer in words instead."
  }

  /// The commands a guide Dew Agent writes may run as a step's `open`: ones that only bring something on screen (Lazy
  /// Search, a Settings section, a workspace's settings, Help), never one that changes anything. Bundled guides are
  /// reviewed; Dew Agent's are held to this, and to `DewAgentPolicy` on top. (None of these is person-only today, so the
  /// policy check changes nothing yet; it's there so adding a command here can never let a person-only one through.)
  public static let showingCommands: Set<String> = [
    "lazySearch", "lazySearchInSide", "lazySearchHistory", "lazySearchCommands", "editWorkspaceSettings", "showAllWorkspaces",
    "showShortcutsSettings", "showSiteSearchSettings", "showWebsiteSettings", "showTweaks", "showAccountInformation", "showReports",
    "showHelp", "showWhatsNew",
  ]

  /// Stands for the override key in a note: the one key set now, never both (naming both, as in "fn (or Control)",
  /// confuses). A guide can't know ahead which it is (Dew Agent writes it before the person might flip it), so it says this.
  public static let overrideKeyToken = "{overrideKey}"

  /// The override key as a note names it: fn, the Globe key, unless Control is set.
  public static func overrideKeyName(_ modifier: OverrideModifier) -> String {
    modifier == .control ? "Control" : "fn (Globe)"
  }

  /// `note` with `{keys:<command>}` as the person's keys (`keys` gives them, nil when the command has none: then the
  /// words in brackets around it go too, "(press {keys:x})" → "") and `{overrideKey}` as `overrideKey`.
  public static func note(_ note: String, overrideKey: String = overrideKeyName(.function), keys: (String) -> String?) -> String {
    // The token as one character that's neither a bracket nor a brace while the keys are filled in, so "(hold
    // {overrideKey} and press {keys:x})" is still one bracketed part ("fn (Globe)" has brackets of its own), then the key.
    let mark = "\u{E000}"
    let note = note.replacingOccurrences(of: overrideKeyToken, with: mark)
    let pattern = try! NSRegularExpression(pattern: #"( ?\((?:[^(){}]*)\{keys:([A-Za-z0-9._-]+)\}(?:[^(){}]*)\))|\{keys:([A-Za-z0-9._-]+)\}"#)
    var out = note
    for match in pattern.matches(in: note, range: NSRange(note.startIndex..., in: note)).reversed() {
      guard let whole = Range(match.range, in: out) else { continue }
      if let bracketed = Range(match.range(at: 1), in: note), let command = Range(match.range(at: 2), in: note) {
        let text = String(note[bracketed])
        if let shown = keys(String(note[command])) {
          out.replaceSubrange(whole, with: text.replacingOccurrences(of: "{keys:\(note[command])}", with: shown))
        } else {
          out.replaceSubrange(whole, with: "")
        }
      } else if let command = Range(match.range(at: 3), in: note) {
        out.replaceSubrange(whole, with: keys(String(note[command])) ?? "")
      }
    }
    return out.replacingOccurrences(of: mark, with: overrideKey)
  }

  /// `note` as Dew shows it to the person, on the guide's card in the chat and on the player's: their keys from `env`,
  /// and the one override key set there now.
  @MainActor
  public static func shown(_ note: String, env: CommandEnvironment?) -> String {
    Self.note(note, overrideKey: overrideKeyName(env?.settings.settings.overrideModifier ?? .function)) {
      env?.shortcuts.glyphs(for: CommandID($0))
    }
  }

  /// Words a title can add to a control's name and still be only its name ("The Lazy Search field").
  static let nameFiller: Set<String> = ["the", "a", "an", "your", "its", "button", "field", "text", "switch", "toggle",
                                        "row", "control", "option", "setting", "settings", "menu", "icon"]

  /// Whether `title` is only `name`: the same words once case, punctuation, "'s" and `nameFiller` are gone. "Find Tidy"
  /// isn't Tidy: it says what the guide does.
  static func namesControl(_ title: String, _ name: String) -> Bool {
    func words(_ text: String) -> [String] {
      text.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "'s", with: "")
        .components(separatedBy: CharacterSet.alphanumerics.inverted)
        .filter { !$0.isEmpty && !nameFiller.contains($0) }
    }
    let named = words(name)
    return !named.isEmpty && words(title) == named
  }

  /// The anchor `point` names, with `{front}` as `front` (the page in front's id).
  public static func anchor(_ point: String, front: String?) -> String? {
    guard point.contains("{front}") else { return point }
    guard let front else { return nil }
    return point.replacingOccurrences(of: "{front}", with: front)
  }

  /// The anchor the checks read for `point`: its name now (`UIAnchors.renamed`: a guide written before a rename still
  /// plays), `{front}` as some page.
  @MainActor
  static func checked(_ point: String) -> String {
    let point = UIAnchors.current(point).id
    return anchor(point, front: "00000000-0000-0000-0000-000000000000") ?? point
  }

  /// What's wrong with the guide in this build, empty when nothing: every anchor is in `UIAnchors.catalog`, every
  /// command and condition exists, every note fits and has no link. Dew checks a guide before it plays (the bundled ones
  /// in a unit test, so a rename breaks the build, not a guide).
  /// `writtenByDewAgent`: a guide Dew Agent wrote, whose `open`s must only show something (`showingCommands`).
  /// `commandTitle` and `workspaceName` name the row a step points at in Settings › Shortcuts or All workspaces, given
  /// the command's or workspace's id (`UIAnchors.names`).
  @MainActor
  public func problems(commands: Set<String>, settings: Set<String> = Set(DewSettings.all.map(\.key)), writtenByDewAgent: Bool = false,
                       commandTitle: (String) -> String? = { _ in nil },
                       workspaceName: (String) -> String? = { _ in nil }) -> [String] {
    var problems: [String] = []
    if steps.isEmpty { problems.append("\(id) has no steps") }
    if writtenByDewAgent {
      // Dew Agent's own words on Dew's card and overlay: held to a note's rules, the title a few words.
      if title.count > 60 { problems.append("\(id)'s title is \(title.count) characters (60 at most)") }
      // The card shows the title on every step: one that's a step's control's name reads as pointing at that control
      // while a later step's box is on another. Any control a step points at, and its name with a
      // word like "the" or "button" more or less ("The Lazy Search field"), or another name it goes by: "Lock" for a
      // page's lock, a command's title for its row in Settings › Shortcuts. A guide whose every step boxes the same
      // control may have its name: no box is ever on another ("Find on page" over Find).
      let anchors = steps.map { Self.checked($0.point) }
      for (i, anchor) in anchors.enumerated() where Set(anchors).count > 1 {
        let names = UIAnchors.names(anchor, commandTitle: commandTitle, workspaceName: workspaceName)
        guard let name = names.first(where: { Self.namesControl(title, $0) }) else { continue }
        problems.append("\(id)'s title is the name of the control step \(i + 1) points at (\(name)): the card shows the title on every step, so name what the guide shows them")
      }
      for (what, text) in [("title", title), ("done", done)].compactMap({ pair in pair.1.map { (pair.0, $0) } }) {
        if text.count > Self.noteLimit { problems.append("\(id)'s \(what) is \(text.count) characters (\(Self.noteLimit) at most)") }
        if text.contains("://") || text.contains("www.") { problems.append("\(id)'s \(what) has a link") }
      }
    }
    if steps.count > 6 { problems.append("\(id) has \(steps.count) steps: a guide is 1–6") }
    if let run {
      // The press runs it with no card of its own: only a command Dew Agent runs without one (tier 1, or Show), that isn't
      // the person's, on a reviewed guide whose button says what it does.
      let tier = DewAgentAppTiers.command(CommandID(run))?.tier
      if writtenByDewAgent { problems.append("\(id) runs \(run): only Dew's own guides run a command") }
      if !commands.contains(run) { problems.append("\(id) runs \(run), which isn't a command") }
      if DewAgentPolicy.isPersonOnly(CommandID(run)) || !(tier == .one || tier == .show) {
        problems.append("\(id) runs \(run): Do it for me runs only a command Dew Agent runs without a card (tier 1 or Show)")
      }
      if doItForMe == nil { problems.append("\(id) runs \(run) with no doItForMe: the button says what it does") }
    }
    for (i, step) in steps.enumerated() {
      let n = "\(id) step \(i + 1)"
      let anchor = Self.checked(step.point)
      if UIAnchors.describe(anchor) == nil { problems.append("\(n) points at \(step.point), which isn't in UIAnchors.catalog") }
      if writtenByDewAgent, let why = Self.personsOwn(anchor) { problems.append("\(n) points at \(step.point): \(why)") }
      if let open = step.open, !commands.contains(open) { problems.append("\(n) opens \(open), which isn't a command") }
      if writtenByDewAgent, let open = step.open, !Self.showingCommands.contains(open) || DewAgentPolicy.isPersonOnly(CommandID(open)) {
        problems.append("\(n) opens \(open): a guide's open only brings something on screen (\(Self.showingCommands.sorted().joined(separator: ", ")))")
      }
      for command in Self.keysCommands(step.note) where !commands.contains(command) {
        problems.append("\(n)'s note names the keys of \(command), which isn't a command")
      }
      for (what, text) in [("note", step.note), ("already note", step.already)].compactMap({ pair in pair.1.map { (pair.0, $0) } }) {
        let longest = Self.note(text) { _ in "⌥⇧⌘W" }
        if longest.count > Self.noteLimit { problems.append("\(n)'s \(what) is \(longest.count) characters (\(Self.noteLimit) at most)") }
        if longest.contains("://") || longest.contains("www.") { problems.append("\(n)'s \(what) has a link") }
      }
      switch GuideCondition.parse(step.until) {
      case .failure(let why): problems.append("\(n): \(why)")
      case .success(let condition):
        for problem in condition.problems(commands: commands, settings: settings) { problems.append("\(n): \(problem)") }
        if writtenByDewAgent {
          if case .settingChanged(let key) = condition, let why = Self.personsOwn("settings.\(key)") { problems.append("\(n) waits for \(key): \(why)") }
          if case .shown(let shown) = condition, let why = Self.personsOwn(Self.checked(shown)) {
            problems.append("\(n) waits for \(shown): \(why)")
          }
        }
      }
    }
    return problems
  }

  /// Why a guide Dew Agent wrote may not point at `anchor`, nil when it may: a setting only the person changes (Help can't
  /// put it on a card: agents' access, AI, cookies…), or a control that closes pages. Dew Agent's words beside them, which a
  /// page could have steered ("turn this on to go on"), would sit in Dew's own overlay.
  @MainActor
  public static func personsOwn(_ anchor: String) -> String? {
    if anchor.hasPrefix("settings.") {
      let key = String(anchor.dropFirst("settings.".count))
      return DewSettings.helpAccess(key) == .card ? nil : "that setting is the person's to change, not a guide's to point at"
    }
    if anchor == "sidebar.cleanUp" || anchor.hasPrefix("tabRow.done.") { return "it closes pages: a guide doesn't point at that" }
    // Settings' search rows of AI (Auto mode, its sign-ins, the agents' rows) and of the person's account and passwords,
    // as UIAnchors.personOnly keeps them from agents' pointing.
    // Agent access too, wherever its host tab is (`agentAccessHost`).
    if anchor.hasPrefix("preferences.find."), let row = SettingsSearch.entries().first(where: { $0.anchor == anchor }),
       row.tab.isSameTab(as: .dewAgent) || row.opens == .agentAccess || UIAnchors.personsSections.contains(row.tab.name) {
      return "that row is the person's to change, not a guide's to point at"
    }
    return nil
  }

  static func keysCommands(_ note: String) -> [String] {
    let pattern = try! NSRegularExpression(pattern: #"\{keys:([A-Za-z0-9._-]+)\}"#)
    return pattern.matches(in: note, range: NSRange(note.startIndex..., in: note)).compactMap {
      Range($0.range(at: 1), in: note).map { String(note[$0]) }
    }
  }
}

/// When a guide's step is done: a fact about Dew that Dew reads itself (`GuideState`), never a model. Each compares the
/// state now with the state when the step started, so "a workspace was added" means added during this step, in the
/// guide's own window.
public enum GuideCondition: Equatable, Sendable {
  /// Lazy Search (the command bar) is open.
  case commandBarOpen
  /// A row was run from Lazy Search during the step, which has closed, with another page in front or another address
  /// (not just a `#` part): a page was opened from it, not by the page itself (even one that went elsewhere while Lazy
  /// Search was open and then Esc closed it).
  case pageOpened
  /// The side page is open, and when `filled`, it shows a page.
  case sidePageOpen(filled: Bool)
  /// The window switched to a workspace that didn't exist when the step started (not one added elsewhere).
  case workspaceAdded
  /// The workspace in front, unnamed when the step started, has a name now (not a switch to a named one).
  case workspaceNamed
  /// The workspace in front's profile changed.
  case profileChanged
  /// The page in front became pinned during the step.
  case pagePinned
  /// The anchor is on screen (`{front}` allowed): for what shows on hover, like a row's lock.
  case shown(String)
  /// A setting's value changed (`DewSettings` key).
  case settingChanged(String)
  /// Some shortcut changed in Settings › Shortcuts.
  case shortcutChanged
  /// Only Next moves on: a step that shows something and asks nothing.
  case next

  public static func parse(_ text: String) -> Result<GuideCondition, GuideConditionError> {
    let text = text.trimmingCharacters(in: .whitespaces)
    func argument(_ name: String) -> String? {
      guard text.hasPrefix(name + "("), text.hasSuffix(")") else { return nil }
      let inner = text.dropFirst(name.count + 1).dropLast()
      return inner.isEmpty ? nil : String(inner)
    }
    switch text {
    case "commandBar.open": return .success(.commandBarOpen)
    case "page.opened": return .success(.pageOpened)
    case "sidePage.open": return .success(.sidePageOpen(filled: false))
    case "sidePage.filled": return .success(.sidePageOpen(filled: true))
    case "workspace.added": return .success(.workspaceAdded)
    case "workspace.named": return .success(.workspaceNamed)
    case "workspace.profileChanged": return .success(.profileChanged)
    case "page.locked": return .success(.pagePinned)
    case "shortcut.changed": return .success(.shortcutChanged)
    case "next": return .success(.next)
    default: break
    }
    if let anchor = argument("shown") { return .success(.shown(anchor)) }
    if let key = argument("setting.changed") { return .success(.settingChanged(key)) }
    return .failure(GuideConditionError(text: text))
  }

  /// A condition naming what this build doesn't have.
  @MainActor
  func problems(commands: Set<String>, settings: Set<String>) -> [String] {
    switch self {
    case .shown(let anchor):
      let id = Guide.checked(anchor)
      return UIAnchors.describe(id) == nil ? ["until shown(\(anchor)), which isn't in UIAnchors.catalog"] : []
    case .settingChanged(let key):
      return settings.contains(key) ? [] : ["until setting.changed(\(key)), which isn't a setting"]
    default: return []
    }
  }
}

public struct GuideConditionError: Error, Equatable, CustomStringConvertible {
  public var text: String
  public var description: String {
    "until \"\(text)\" isn't a condition (commandBar.open, page.opened, sidePage.open, sidePage.filled, workspace.added, "
      + "workspace.named, workspace.profileChanged, page.locked, shown(<anchor>), setting.changed(<key>), shortcut.changed, next)"
  }
}

/// What a guide's conditions read, in the guide's own window: taken when a step starts and again as Dew's state changes.
public struct GuideState: Equatable, Sendable {
  public var commandBarOpen = false
  public var frontPage: String?
  public var frontPageAddress: String?
  public var frontPagePinned = false
  public var sidePageOpen = false
  public var sidePageFilled = false
  public var workspaceCount = 0
  /// Every workspace's id.
  public var workspaceIDs: Set<String> = []
  public var workspace: String?
  public var workspaceName: String?
  public var workspaceProfile: String?
  public var settings: [String: String] = [:]
  /// Bumps with every shortcut change (`ShortcutStore.revision`).
  public var shortcutsRevision = 0
  /// Lazy Search was open at some point since the step started (the player keeps it).
  public var commandBarSeenOpen = false
  /// Rows run from the guide's window's Lazy Search so far (`CommandEnvironment.lazySearchChoices`).
  public var commandBarChoices = 0

  public init() {}

  /// Whether `condition` holds now, against `start` (the state when the step started). `shown` asks `isShown`.
  public func holds(_ condition: GuideCondition, since start: GuideState, isShown: (String) -> Bool) -> Bool {
    switch condition {
    case .commandBarOpen: return commandBarOpen
    case .pageOpened:
      guard commandBarChoices > start.commandBarChoices, !commandBarOpen, frontPage != nil else { return false }
      func page(_ address: String?) -> String? { address.map { $0.components(separatedBy: "#")[0] } }
      return frontPage != start.frontPage || page(frontPageAddress) != page(start.frontPageAddress)
    case .sidePageOpen(let filled): return sidePageOpen && (!filled || sidePageFilled)
    case .workspaceAdded: return workspace.map { !start.workspaceIDs.contains($0) && workspaceIDs.contains($0) } ?? false
    case .workspaceNamed:
      guard workspace == start.workspace, start.workspaceName?.isEmpty ?? true, let name = workspaceName else { return false }
      return !name.isEmpty
    case .profileChanged: return workspace == start.workspace && workspaceProfile != start.workspaceProfile
    case .pagePinned: return frontPagePinned && !start.frontPagePinned && frontPage == start.frontPage
    case .shown(let anchor): return isShown(anchor)
    case .settingChanged(let key): return settings[key] != start.settings[key]
    case .shortcutChanged: return shortcutsRevision != start.shortcutsRevision
    case .next: return false
    }
  }

  /// Whether a step needs doing at all: true when its condition already holds as it starts (it's skipped). Only states,
  /// not changes: a change can't have happened before the step began.
  public func alreadyDone(_ condition: GuideCondition, isShown: (String) -> Bool) -> Bool {
    switch condition {
    case .commandBarOpen: return commandBarOpen
    case .sidePageOpen(let filled): return sidePageOpen && (!filled || sidePageFilled)
    case .shown(let anchor): return isShown(anchor)
    // A page already pinned still gets the step (Next goes on): locking can't have happened before it began.
    default: return false
    }
  }
}
