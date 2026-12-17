import Foundation

/// User and AI commands: a command tweak is a named list of Dew's own actions, run from the
/// command bar under "Yours" or by a shortcut. An AI command is one step, a saved Dew Agent prompt with placeholders, sent to
/// Dew Agent with the page as it is when run. Steps (each `{"verb": arguments}`):
///
/// - `open`: an address (`"https://…"`, or `{"url": …, "workspace": "Work", "side": true}`): opened as a new page, in that
///   workspace (by name, or id) and on the right when asked.
/// - `workspace`: go to a workspace (its name, or id).
/// - `run`: one of Dew's commands from `CommandTweakStep.runnable` (split, focus, lock, zoom, panels…): none that deletes,
///   closes, clears, shares, signs in or out, or changes a setting.
/// - `ask`: a Dew Agent prompt (AI command), with `{page}`, `{selection}`, `{url}` filled in when run (`fill`). An AI
///   command has this one step.
public enum CommandTweakStep: Equatable, Sendable {
  case open(URL, workspace: String?, side: Bool)
  case workspace(String)
  case run(CommandID)
  case ask(String)

  public static let maxSteps = 20
  public static let maxPrompt = 2000

  /// What `run` may name: what makes sense without a person pressing a key, and nothing that closes, deletes, clears,
  /// archives, shares, changes a setting, signs in or out, imports or calls Dew Agent by itself. Most change only the window
  /// as it is now; two last: a new folder, and pinning the page as a favorite (both undone by hand, as when pressed).
  public static let runnable: Set<CommandID> = [
    .newPage, .newPageInSide, .reloadPage, .goBack, .goForward, .zoomIn, .zoomOut, .zoomReset, .fitPageWidth, .pinMainPage, .unpinMainPage,
    .toggleLeftPanel, .toggleRightPanel, .focusMode, .sendToSideView, .sendToMainView, .previousWorkspace, .nextWorkspace,
    .goToFirstPage, .goToLastPage, .previousPage, .nextPage, .mutePages, .toggleMainPagePopOut, .togglePipInMainPage,
    .findText, .toggleDownloadsManager, .toggleCheatSheet, .newFolder, .addPageToFavorites,
  ]

  public init?(_ value: LiveValue) {
    guard case .ok(let step) = CommandTweakCheck.parse(value) else { return nil }
    self = step
  }

  public var value: LiveValue {
    switch self {
    case .open(let url, let ws, let side):
      var o: [String: LiveValue] = ["url": .string(url.absoluteString)]
      if let ws { o["workspace"] = .string(ws) }
      if side { o["side"] = .bool(true) }
      return .object(["open": .object(o)])
    case .workspace(let ws): return .object(["workspace": .string(ws)])
    case .run(let id): return .object(["run": .string(id.rawValue)])
    case .ask(let prompt): return .object(["ask": .string(prompt)])
    }
  }

  /// The prompt with its placeholders naming what goes with it, never the page's words themselves (the page and its
  /// selection go separately, so a selection can't pose as the person's instruction). `{page}` is "this page", `{url}`
  /// "this page's address", `{selection}` "the selected text"; one that has nothing says so.
  public static func fill(_ prompt: String, hasPage: Bool, hasSelection: Bool) -> String {
    prompt.replacingOccurrences(of: "{url}", with: hasPage ? "this page's address" : "(no page)")
      .replacingOccurrences(of: "{selection}", with: hasSelection ? "the selected text" : "(nothing selected)")
      .replacingOccurrences(of: "{page}", with: hasPage ? "this page" : "(no page)")
  }
}

extension TweakRecipe {
  /// An AI command: a command whose one step asks Dew.
  public var isAICommand: Bool {
    guard knownKind == .command, steps.count == 1, case .ask = steps.first.flatMap(CommandTweakStep.init) else { return false }
    return true
  }
}

/// A command tweak's steps, checked (`TweakCheck` asks this for every command tweak).
public enum CommandTweakCheck {
  public enum Parsed: Equatable { case ok(CommandTweakStep), problem(String) }

  public static func problems(_ steps: [LiveValue]) -> [(index: Int, why: String)] {
    var out: [(Int, String)] = []
    var asks = 0
    for (i, step) in steps.enumerated() {
      switch parse(step) {
      case .problem(let why): out.append((i, why))
      case .ok(.ask): asks += 1
      case .ok: break
      }
    }
    if asks > 0 && steps.count > 1 { out.append((0, "asks Dew Agent, so it's the command's only step")) }
    // Past a tweak's own limit, `TweakCheck` says so already.
    if steps.count > CommandTweakStep.maxSteps, steps.count <= TweakCheck.maxSteps {
      out.append((CommandTweakStep.maxSteps, "is past \(CommandTweakStep.maxSteps) steps"))
    }
    return out
  }

  public static func parse(_ value: LiveValue) -> Parsed {
    guard let o = value.object, o.count == 1, let (verb, args) = o.first else { return .problem("isn't one step") }
    switch verb {
    case "open":
      let fields = args.object
      guard let text = args.string ?? fields?["url"]?.string, let url = webURL(text) else { return .problem("opens a website's address") }
      let ws = fields?["workspace"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
      if let ws, ws.isEmpty || ws.count > 60 { return .problem("names a workspace") }
      return .ok(.open(url, workspace: ws, side: fields?["side"]?.bool == true))
    case "workspace":
      guard let ws = args.string?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty, ws.count <= 60 else {
        return .problem("names a workspace")
      }
      return .ok(.workspace(ws))
    case "run":
      guard let raw = args.string else { return .problem("names a command") }
      let id = CommandID(raw)
      guard CommandTweakStep.runnable.contains(id), !DewAgentPolicy.isPersonOnly(id) else { return .problem("can't run “\(raw)”") }
      return .ok(.run(id))
    case "ask":
      // Line ends and tabs as plain spaces and newlines first: a prompt pasted from elsewhere has them.
      let normal = args.string.map { $0.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        .replacingOccurrences(of: "\t", with: " ") }
      guard let prompt = normal?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty,
            prompt.count <= CommandTweakStep.maxPrompt, TweakCheck.isPlainName(prompt.replacingOccurrences(of: "\n", with: " ")) else {
        return .problem("asks Dew in up to \(CommandTweakStep.maxPrompt) characters")
      }
      return .ok(.ask(prompt))
    default:
      return .problem("“\(verb)” isn't a command step")
    }
  }

  /// A website's address (http or https), at most 2,048 characters.
  static func webURL(_ text: String) -> URL? {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard t.count <= 2048, let url = URL(string: t), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          url.host() != nil else { return nil }
    return url
  }
}
