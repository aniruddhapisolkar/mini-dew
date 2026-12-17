import Foundation

/// What teaches an agent to use Dew well: the skill `dew skill install` writes for Claude Code and
/// Codex, the `AGENTS.md` lines `dew skill agents-md` prints, and the instructions `dew mcp` gives its clients. Made from
/// the running app's catalog, so it names the commands this Dew has: a `snapshot`, a `wait --settled` or an
/// `ask-human` is mentioned once the app has it.
public enum DewAgentGuide {
  public enum Agent: String, CaseIterable, Sendable {
    case claude, codex

    public var displayName: String { self == .claude ? "Claude Code" : "Codex" }
  }

  /// In every file Dew writes, so a second install knows the file is its own (and anything else is left alone).
  public static let marker = "generated-by: dew skill install"

  // MARK: Where

  /// `~/.claude/skills/dew` (Claude Code), `~/.agents/skills/dew` (Codex, which reads `.agents/skills` from the home folder
  /// and from each folder up to the repository's root); a project's own with `project`.
  public static func skillFolder(for agent: Agent, home: URL, project: URL? = nil) -> URL {
    let base = project ?? home
    return base.appendingPathComponent(agent == .claude ? ".claude/skills/dew" : ".agents/skills/dew", isDirectory: true)
  }

  /// The skill's one copy for `dew connect`'s links: `<profile>/agent-skills/dew`, which the app rewrites at each launch, so
  /// every linked agent reads what the running Dew can do. In the profile, so a dev instance never rewrites the person's.
  public static let skillCopyFolder = "agent-skills"
  /// Where `dew connect` keeps the agents' settings files and skills it replaced (`DewConnect.Dew.backups`), in the
  /// profile too.
  public static let agentBackupsFolder = "agent-backups"

  public static func skillCopy(in profile: URL) -> URL {
    profile.appendingPathComponent("\(skillCopyFolder)/dew", isDirectory: true)
  }

  /// The agents this person seems to have: Claude Code with `~/.claude`, Codex with `~/.codex` or `~/.agents`. Claude Code
  /// when it's neither.
  public static func agentsPresent(home: URL, fileManager: FileManager = .default) -> [Agent] {
    var found: [Agent] = []
    if fileManager.fileExists(atPath: home.appendingPathComponent(".claude").path) { found.append(.claude) }
    if [".codex", ".agents"].contains(where: { fileManager.fileExists(atPath: home.appendingPathComponent($0).path) }) { found.append(.codex) }
    return found.isEmpty ? [.claude] : found
  }

  /// The repository `folder` is in (the nearest with a `.git`), else `folder` itself.
  public static func projectRoot(from folder: URL, fileManager: FileManager = .default) -> URL {
    var candidate = folder.standardizedFileURL.path
    while true {
      if fileManager.fileExists(atPath: (candidate as NSString).appendingPathComponent(".git")) { return URL(fileURLWithPath: candidate, isDirectory: true) }
      // `URL.deletingLastPathComponent()` makes "/.." of "/", and this would never end.
      let parent = (candidate as NSString).deletingLastPathComponent
      if parent == candidate || parent.isEmpty { return folder.standardizedFileURL }
      candidate = parent
    }
  }

  public enum InstallResult: Equatable, Sendable {
    case wrote(URL), updated(URL), unchanged(URL)
    /// A `SKILL.md` that isn't Dew's: left as it is (`force` replaces it).
    case notOurs(URL)
  }

  /// Writes `SKILL.md` into `folder`, unless one is there that Dew didn't write (and `force` isn't given).
  public static func install(_ text: String, in folder: URL, force: Bool, fileManager: FileManager = .default) throws -> InstallResult {
    let file = folder.appendingPathComponent("SKILL.md")
    let existing = try? String(contentsOf: file, encoding: .utf8)
    if let existing {
      if existing == text { return .unchanged(file) }
      if !existing.contains(marker) && !force { return .notOurs(file) }
    }
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file, options: .atomic)
    return existing == nil ? .wrote(file) : .updated(file)
  }

  // MARK: What

  struct Features {
    var reader: String
    var snapshot: Bool
    var settled: Bool
    var askHuman: Bool
    var sessions: Bool
    /// `dialog ask`: a page's permission goes to the person.
    var askPrompts: Bool
    /// `point`, and `ask-human --point`: showing the person where on the page.
    var point: Bool
    var askPoint: Bool
    /// `point --ui`: one of Dew's own controls.
    var pointUI: Bool
    /// `--in-place`: an agent's actions on the person's pages go to copies in its chat in Agents unless it's given.
    var inPlace: Bool

    init(_ commands: [DewCommandInfo]) {
      let names = Set(commands.map(\.name))
      snapshot = names.contains("snapshot")
      reader = snapshot ? "snapshot" : "elements"
      settled = commands.first { $0.name == "wait" }?.options.contains { $0.name == "settled" } ?? false
      askHuman = names.contains("ask-human")
      sessions = names.contains("session")
      askPrompts = commands.first { $0.name == "dialog" }?.usage.contains("ask") ?? false
      point = names.contains("point")
      askPoint = commands.first { $0.name == "ask-human" }?.options.contains { $0.name == "point" } ?? false
      pointUI = commands.first { $0.name == "point" }?.options.contains { $0.name == "ui" } ?? false
      inPlace = commands.first { $0.name == "click" }?.options.contains { $0.name == AgentPageCopy.inPlaceOption } ?? false
    }
  }

  /// The exit statuses the catalog knows, in order: "0 done · 1 failed …".
  static func exitStatuses(_ catalog: DewCatalog) -> String {
    let known = catalog.exitStatuses.compactMap { key, meaning in Int32(key).map { ($0, meaning) } }.sorted { $0.0 < $1.0 }
    return (["0 done"] + known.map { "\($0.0) \($0.1)" }).joined(separator: " · ")
  }

  /// The Claude Code / Codex skill.
  public static func skill(_ catalog: DewCatalog) -> String {
    let features = Features(catalog.commands)
    let look = features.snapshot
      ? "`dew snapshot` shows the page for an agent (`dew snapshot --help` says how); `dew elements` numbers the links, buttons and fields on screen (`@1`, `@2`…), and `--all` takes in those off screen."
      : "`dew elements` numbers the links, buttons and fields on screen (`@1`, `@2`…); `--all` takes in those off screen."
    var wait = "when an action loads another page, put `--wait` on the action itself (`dew click @5 --wait`): a `dew wait` after it can't see a navigation that hasn't begun yet."
    if features.settled { wait += " `dew wait --settled` waits until the page has stopped changing (`dew wait --help`)." }
    var person = "Exit 5 means Dew is signed out or in its setup: ask the person to finish it in Dew."
    person += " Changing Dew's settings, answering Dew's own confirmations, going past a certificate warning and reading cookies need \(OutsideAgentAccess.fullAccessTitle), which only the person turns on, in \(OutsideAgentAccess.fullAccessPlace): when one is refused, tell them. Signing in or out, Dew's passwords, cards and addresses, the recovery code, importing and pasting the clipboard are the person's alone, and Dew's Settings takes no clicks or keys from you: `dew settings set` changes a setting. Dew doesn't read `file://` pages for you: open the person's files with your own access. Dew's extension management page (dew://extensions) and Extensions from folders are the person's too; an extension's own pages go by what the person allowed, as any site does."
    if features.askHuman {
      person += " When a page needs them (a sign-in, a code, a CAPTCHA, a choice), `dew ask-human` asks them in Dew and waits for their answer (`dew ask-human --help`)."
      if features.askPoint { person += " Add `--point <target>` to show them where (the CAPTCHA, the field)." }
    } else {
      person += " When a page needs them (a sign-in, a code, a CAPTCHA), ask them in your chat, and carry on once they say it's done."
    }
    if features.point {
      person += " `dew point <target> \"label\"` points something out to them on the page (a box, a note, an arrow: `dew point --help`)."
      if features.pointUI { person += " `dew point --ui <control>` points at one of Dew's own controls (`dew point --ui` lists them)." }
    }
    if catalog.exitStatuses["7"] != nil {
      person += " The first time you read or act on a site, or use its tools, Dew asks the person whether you may: exit 7 means they said no (don't retry; ask them in your chat), exit 8 that they haven't answered yet (ask them to answer Dew's question, then try again)."
    }
    if catalog.exitStatuses["10"] != nil {
      person += " The person can stop you from Dew: exit 10 means they did (don't retry; ask them in your chat). Exit 11 means they answered `ask-human` with Can't, and 12 that a question to them is still open."
    }
    if catalog.exitStatuses["15"] != nil {
      person += " A page's permission (the camera, notifications…) is the person's to allow, in Dew: exit 15 means you tried to (`dew dialog ask` puts it to them; exit 11 means they said no)."
    }
    let prompts = features.askPrompts
      ? " A page asking for a permission (the camera, notifications, the location) isn't stopped: the command that made it ask (when it's up by the time it returns, or by `--settled`), and the next ones on that page, say what it wants. Only the person allows one: `dew dialog ask --tab <page>` puts it to them and waits for their answer, `dew dialog deny --tab <page>` turns it down (the page that asks, so you never answer someone else's)."
      : ""
    let sessions = features.sessions
      ? "\n- `dew session start \"<task>\"` gives your work a chat of its own for that task in Dew's Agents (otherwise your first page makes one named after you): your pages open in its folder, `dew say` posts updates there and `dew replies` reads what the person writes back. Your next commands go to it (`dew session --help`)."
      : ""
    let open = features.sessions
      ? "`dew open https://example.com --wait` opens a page in your chat in Dew's Agents, never switching the person's window to it. `dew navigate <url> --wait` loads your page in front instead. `dew go <page>` on one of yours takes the person to it, in your chat: only when they asked to see it or be taken there."
      : "`dew open https://example.com --wait` opens a new page and switches to it. `dew navigate <url> --wait` loads the active page instead."
    let front = features.sessions ? "your page in front" : "the active page"
    let yourPages = features.sessions ? """

      ## Your pages and the person's

      You work in your own chat in Dew's Agents, apart from the person's pages. Your first page there makes it, and from \
      then on `dew tabs`, page numbers and "active" mean your pages. Until you have one, commands that read (`dew \
      snapshot`, `dew text`, `dew screenshot --page`) read the person's page in front, so "look at this page" works; \
      `dew tabs --all` lists every page, and `--tab <id>` reads any of the person's at any time.\(features.inPlace ? " The person's pages are theirs to change. A command that would change one (click, type, key, press, select, scroll, js, navigate, reload) first copies it into your chat (the same address and sign-ins; not its back history, nor anything typed into it) and acts on the copy. Its answer says so, with the copy's id (`copied` in `--json`), and the copy is your page in front from then on. The person's page's id still reads their page, so name the copy by its id (or leave out `--tab`), and look again before acting by number: refs don't carry over to the copy. `dew back` and `dew forward` on a page of theirs you have no copy of are refused (a copy has no history), and `dew close` leaves their pages open.\n\nPass `--in-place` to act on the person's page itself only when they asked you to work in that page, or when the work needs what only that open page has: a half-filled form, a checkout step, a page reached through clicks that a fresh load won't reproduce." : "")

      """ : ""
    let reference = catalog.commands.filter(\.isTool).map { "- `dew \($0.usage)`: \($0.summary)" }.joined(separator: "\n")
    let personOnly = catalog.commands.flatMap { command in command.personOnly.map { "`\(command.name) \($0)`" } }
      + catalog.commands.filter { !$0.isTool && $0.name == "quit" }.map { "`\($0.name)`" }
    return """
      ---
      name: dew
      description: Use the Dew browser from the shell with the `dew` command, to open pages, read them, click and type by number, wait for pages to load, take screenshots and answer dialogs. Use it when a task needs a real browser (checking a site, trying a local web app, a page that needs the person's sign-in) and Dew is installed.
      metadata:
        \(marker)
        dew-version: "\(catalog.version)"
      ---

      # Dew

      Dew is the person's own web browser. `dew` drives the Dew that's running, in the background, without taking their \
      screen. Their sign-ins are there, so act as carefully as you would at their keyboard: don't buy, send, post or \
      delete anything they didn't ask for.

      Written by Dew \(catalog.version). Dew keeps the copies it installed up to date; if `dew --version` is newer, run \
      `dew skill install` again (with `--project` for a repository's copy).

      ## The loop

      1. Open: \(open)
      2. Look: \(look) `dew text` gives the page's text.
      3. Act by number: `dew click @3`, `dew type "hello" --into @2`, `dew type "query" --into @2 --submit`, \
      `dew key enter`. The numbers are from the last look: after the page changes, look again.
      4. Wait: \(wait)
      5. Check: `dew text`, `dew tab` (title and URL), or a screenshot.
      \(yourPages)
      ## Pages

      Commands work on \(front) unless given `--tab <page>`: a number from `dew tabs`, `main`, or an id (`dew open … \
      --json` prints the new page's). `dew open <url> --background` opens a page without putting it in front; name it \
      with `--tab` after that.\(sessions)
      - `--json` on any command gives data instead of text.
      - Text that starts with a dash goes after `--`: `dew type -- -5`.
      - `dew js '<script>'` runs JavaScript in the page and prints the result.
      - `dew run <command>` and `dew press <keys>` do what Dew's command bar and shortcuts do (`dew commands` lists them).

      ## Screenshots

      `dew screenshot` saves a PNG of the person's window and prints its path; `--page` takes \(front) alone, `--full` \
      all of it. `dew screenshot shot.png` saves it where you say. Open the file to look at it.

      ## Dialogs

      An alert, confirm or prompt stops its page: until it's answered, commands on that page say what it asks and do \
      nothing. `dew dialog` shows it; `dew dialog accept [text]` or `dew dialog dismiss` answers it.\(prompts)

      ## When the person is needed

      \(person)\(personOnly.isEmpty ? "" : " Leave \(personOnly.joined(separator: ", ")) to them unless they ask.")

      ## Exit statuses

      \(exitStatuses(catalog))

      ## This Dew's commands

      \(reference)

      """
  }

  /// A few lines for a project's `AGENTS.md` (or `CLAUDE.md`).
  public static func agentsSnippet(_ catalog: DewCatalog) -> String {
    let features = Features(catalog.commands)
    let look = features.snapshot ? "`dew snapshot` or `dew elements` (it numbers what can be clicked or typed into: `@3`),"
      : "`dew elements` (it numbers what can be clicked or typed into: `@3`),"
    let copies = features.inPlace
      ? " Your pages open in your own chat in Dew's Agents; what you do to the person's pages goes to copies there unless they asked you to work in theirs (`--in-place`)."
      : ""
    return """
      ## Browser: Dew

      Use the `dew` command to drive the Dew browser (the person's own, running in the background; their sign-ins are \
      there).\(copies) The loop: `dew open <url> --wait`, \(look) `dew click @3 --wait`, `dew type "text" --into @2 --submit`, then check with `dew text` or \
      `dew screenshot` (prints a PNG's path). Put `--wait` on the action that loads a page. `dew help` lists every \
      command and `dew <command> --help` explains one. Exit statuses: \(exitStatuses(catalog)). `dew connect` gives \
      each agent on this Mac Dew's skill.

      """
  }

  /// What `dew mcp` tells a client about the server as a whole.
  public static func mcpInstructions(_ commands: [DewCommandInfo]) -> String {
    let features = Features(commands)
    return """
      Each tool is a command of the Dew browser, the person's own (their sign-ins are there; don't buy, send, post or \
      delete what they didn't ask for). The loop: open (args: [url], wait: true) → \(features.reader) (elements numbers \
      what can be clicked or typed into: @3) → click (args: ["@3"], wait: true when it loads a page) or type (args: \
      [text], into: "@2") → text or screenshot to check. \(features.sessions ? "You work in your own chat in Dew's Agents, apart from the person's pages: open opens pages there, never switching the person's window (go on one of your pages takes the person to it: only when they asked to see it), and page tools work on your page in front unless given tab (a number from tabs, or an id from open with json: true). Until you have a page, reading tools read the person's page in front. " : "Page tools work on the active page unless given tab (a number from tabs, or an id from open with json: true). ")\
      \(features.inPlace ? "The person's pages are theirs to change: a tool that would change one (click, type, key, press, select, scroll, js, navigate, reload) acts on a copy of it in your chat (same address and sign-ins) and says so with the copy's id; the person's page's id still reads theirs, so use the copy's id (or no tab) from then on, and look again before using @numbers. back and forward on their page are refused until you have a copy. in_place: true acts on the person's page itself: only when they asked you to work in that page, or the work needs what only it has (a half-filled form, a checkout step). " : "")\
      A page with an alert open does nothing until dialog answers it. \
      \(features.askPrompts ? "A page's permission (the camera, notifications…) only the person allows: dialog with args [\"ask\"] and the asking page's tab puts it to them, [\"deny\"] turns it down. " : "")\
      The first time a tool reads or acts on a site, Dew may ask the person first: an error then says whether they said \
      no (don't retry) or haven't answered yet (ask them, then try again). \
      Long answers are cut at max_chars (20000 unless a call says; 0 for none) and say the offset to read on from.
      """
  }
}
