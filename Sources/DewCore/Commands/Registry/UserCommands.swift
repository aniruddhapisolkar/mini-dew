import Foundation
import Observation

/// The person's own commands: each active command tweak is a command-bar row under "Yours",
/// with the id `tweak.<uuid>`, which shortcuts are set for like any of Dew's (`ShortcutStore`, Settings › Shortcuts).
/// Commands are made at run time from the library, so the registry stays Dew's own; `CommandEnvironment` looks here
/// after it. `dew run` doesn't: an agent can't run them.
@MainActor
public enum UserCommands {
  public nonisolated static let prefix = "tweak."

  public static func id(_ tweakID: UUID) -> CommandID { CommandID(prefix + tweakID.uuidString) }

  public static func tweakID(of id: CommandID) -> UUID? {
    guard id.rawValue.hasPrefix(prefix) else { return nil }
    return UUID(uuidString: String(id.rawValue.dropFirst(prefix.count)))
  }

  /// The active command tweaks as commands, in the library's order: those for the workspace in front (one with no
  /// workspace is for all; a site doesn't limit a command), and no AI command while Ask Dew is off (Settings › AI), as
  /// Dew's own AI commands' rows go.
  public static func definitions(_ library: BrowserLibrary?, workspaceID: UUID?, askDewOn: Bool = true) -> [CommandDefinition] {
    (library?.activeTweaks ?? []).filter { shows($0, workspaceID: workspaceID, askDewOn: askDewOn) }.map(definition)
  }

  public static func definition(for id: CommandID, in library: BrowserLibrary?, workspaceID: UUID?, askDewOn: Bool = true) -> CommandDefinition? {
    guard let tweakID = tweakID(of: id), let tweak = library?.tweak(withID: tweakID), library?.isTweakActive(tweak) == true,
          shows(tweak, workspaceID: workspaceID, askDewOn: askDewOn) else { return nil }
    return definition(tweak)
  }

  /// A command tweak's name and emoji from the library, whether or not its command can run here ("Your buttons": a button
  /// for one that can't is named, not shown as its id).
  public static func name(of id: CommandID, in library: BrowserLibrary?) -> (title: String, emoji: String)? {
    guard let tweakID = tweakID(of: id), let tweak = library?.tweak(withID: tweakID) else { return nil }
    return (tweak.recipe.name, tweak.recipe.emoji)
  }

  /// Why a command tweak isn't a command here now, in a few words after "Shown" ("while it's on", "only in Work"), or nil
  /// when it is (or isn't a command tweak).
  public static func whyHidden(_ id: CommandID, in library: BrowserLibrary?, workspaceID: UUID?, askDewOn: Bool) -> String? {
    guard let tweakID = tweakID(of: id), let library else { return nil }
    guard let tweak = library.tweak(withID: tweakID) else { return "once its command is back" }
    if let only = tweak.recipe.scope.workspaceID, only != workspaceID {
      let name = library.workspaces.first { $0.id == only }?.title
      return name.map { "only in \($0)" } ?? "only in its workspace"
    }
    if !tweak.isOn || library.tweaksAllOff { return "while it's on" }
    if tweak.recipe.isAICommand, !askDewOn { return "while Ask Dew is on" }
    return definition(for: id, in: library, workspaceID: workspaceID, askDewOn: askDewOn) == nil ? "when it can run here" : nil
  }

  static func shows(_ tweak: Tweak, workspaceID: UUID?, askDewOn: Bool) -> Bool {
    guard tweak.recipe.knownKind == .command else { return false }
    if let only = tweak.recipe.scope.workspaceID, only != workspaceID { return false }
    return askDewOn || !tweak.recipe.isAICommand
  }

  static func definition(_ tweak: Tweak) -> CommandDefinition {
    CommandDefinition(id(tweak.id), row: { _ in
      CommandRow(title: tweak.recipe.name, subtitle: subtitle(tweak.recipe), icon: .symbol(tweak.recipe.emoji), category: .yours,
                 keywords: "your commands yours tweak command" + (tweak.recipe.isAICommand ? " dew agent ai prompt" : ""), priority: .high)
    }) { inv in run(tweak.recipe, inv) }
  }

  /// A row's subtitle: what it does, in a few words.
  public static func subtitle(_ recipe: TweakRecipe) -> String {
    let steps = recipe.steps.compactMap(CommandTweakStep.init)
    if recipe.isAICommand { return "Ask Dew" }
    let opens = steps.filter { if case .open = $0 { true } else { false } }.count
    if opens == steps.count { return "Opens \(opens) \("page".pluralize(count: opens))" }
    return "\(steps.count) \("step".pluralize(count: steps.count))"
  }

  /// Runs a command tweak's steps in order, in the window it was run from.
  static func run(_ recipe: TweakRecipe, _ inv: CommandInvocation) {
    let context = inv.context
    for step in recipe.steps.compactMap(CommandTweakStep.init) {
      switch step {
      case .open(let url, let workspace, let side):
        var target: UUID?
        if let workspace {
          guard let found = workspaceID(workspace, in: context) else { return noWorkspace(workspace, context) }
          target = found
        }
        if let target, target != context.currentWorkspaceID { context.goToWorkspace(target, opensNewPage: false) }
        context.createTab(url: url, options: TabOpenOptions(inSide: side, switchToTab: true, createLast: true, workspaceID: target))
      case .workspace(let name):
        guard let target = workspaceID(name, in: context) else { return noWorkspace(name, context) }
        context.goToWorkspace(target, opensNewPage: false)
      case .run(let id):
        // Checked again here: only what `runnable` lists, whatever the recipe says.
        guard CommandTweakStep.runnable.contains(id), !DewAgentPolicy.isPersonOnly(id) else { continue }
        inv.env.run(id, keyboardShortcut: inv.keyboardShortcut)
      case .ask(let prompt):
        context.runAICommand(prompt, tabID: inv.tabID(.activeTab))
      }
    }
  }

  /// A workspace by its id, or its name (any case): not a private one. Two with the name: the first in the sidebar.
  static func workspaceID(_ name: String, in context: any CommandContext) -> UUID? {
    let open = context.workspaces.filter { !$0.isPrivate }
    if let id = UUID(uuidString: name), open.contains(where: { $0.id == id }) { return id }
    return open.first { $0.title.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }?.id
  }

  /// A step names a workspace that isn't there (renamed, gone, private): the command stops there and says so.
  private static func noWorkspace(_ name: String, _ context: any CommandContext) {
    context.showToast(ToastRequest(id: "userCommand.noWorkspace", title: "No workspace named \(name)", icon: "rectangle.stack",
                                   sentiment: .negative))
  }

  /// Keeps the user commands' shortcuts in the shortcut store: the ids of those that are commands now
  /// (`CommandEnvironment.followUserCommands`: active, for the workspace in front, no AI one with Ask Dew off) are
  /// remappable, so a shortcut set for one (Settings › Shortcuts) is matched, and one that isn't a command here lets go
  /// of its key, which goes to the page or to whatever has it otherwise. Kept current as tweaks, switches and workspaces
  /// change (`BrowserLibrary.tweaksDidChange`, called at once), and at each key press (`KeyEventPipeline`), which covers
  /// the workspace in front, the window and Settings › AI.
  public static func follow(_ library: BrowserLibrary, env: CommandEnvironment) {
    env.followUserCommands()
    library.tweaksDidChange.append { [weak env] in env?.followUserCommands() }
  }
}
