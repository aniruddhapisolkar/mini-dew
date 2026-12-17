import AppKit
import DewCore

/// AppleScript's `command`: one of the command bar's commands, as `dew commands` lists them.
@MainActor
@objc(DewScriptCommandItem)
final class ScriptCommandItem: NSObject {
  nonisolated let id: String

  init(id: String) { self.id = id }

  /// The command bar's commands, in its order, without what only the person runs (`DewAgentPolicy`: settings, signing
  /// out, the clipboard, Hindsight, the person's own commands…), which `run command` refuses.
  static func all() -> [ScriptCommandItem] {
    guard let env = DewScripting.delegate?.commandSystem?.env else { return [] }
    return env.paletteCommands().filter { !DewAgentPolicy.isPersonOnly($0.id) }.map { ScriptCommandItem(id: $0.id.rawValue) }
  }

  nonisolated override var objectSpecifier: NSScriptObjectSpecifier? {
    DewScripting.specifier(key: "scriptCommands", id: id)
  }

  private var env: CommandEnvironment? { DewScripting.delegate?.commandSystem?.env }

  @objc var uniqueID: String { id }
  @objc var title: String { env?.row(CommandID(id))?.title ?? id }
  /// What a name specifier (`command "Tidy workspace"`) compares.
  @objc var name: String { title }
  @objc var shortcut: String {
    guard let env else { return "" }
    let id = CommandID(id)
    return env.shortcuts.displayShortcut(for: id)?.dewDescription ?? env.row(id)?.fixedShortcut.map(env.shortcuts.keycap)?.dewDescription ?? ""
  }
  @objc var isEnabled: Bool { env?.row(CommandID(id)).map { !$0.disabled } ?? false }
}

/// `run command "tidyWorkspace"` (an id or a title): what `dew run` runs, with the rules `dew run` has through `dew mcp`
/// (`DewCommands.runnableCommand` for the agent tool: not while it can't run, nor an AI command while AI is off, nor what
/// only the person runs). Any app the person let control Dew in macOS's Automation settings can send it, with no
/// setting in Dew, so it can't sign out, change settings or paste the clipboard into a page.
@objc(DewRunCommandScriptCommand)
final class RunCommandScriptCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    let text = (directParameter as? String) ?? ""
    // The title that ran, or why not (only strings cross out of the main actor's run).
    let outcome: (title: String?, refusal: String?) = MainActor.assumeIsolated {
      guard let commands = DewScripting.commands, let env = DewScripting.delegate?.commandSystem?.env else {
        return (nil, "Dew is still starting")
      }
      guard !text.trimmingCharacters(in: .whitespaces).isEmpty else {
        return (nil, "give run command a command's id or title (name of every command lists them)")
      }
      do {
        // What only the person runs (`DewAgentPolicy`), whatever Full access says: the sender is any app the person let
        // control Dew, with Let agents control Dew on or off.
        let named = try commands.command(text)
        if DewAgentPolicy.isPersonOnly(named) {
          return (nil, "only the person can run \(env.row(named)?.title ?? named.rawValue) (\(named.rawValue)): ask them to, in Dew")
        }
        let id = try DewCommands.$forAgentTool.withValue(true) { try commands.runnableCommand(text) }
        // Titles change with the state ("Open split screen" / "Close split screen"): the one that ran.
        let title = env.row(id)?.title ?? id.rawValue
        env.run(id, source: .agent)
        return (title, nil)
      } catch let failure as DewCommands.Failure {
        return (nil, failure.message)
      } catch {
        return (nil, "\(error)")
      }
    }
    if let refusal = outcome.refusal {
      scriptErrorNumber = DewScripting.failed
      scriptErrorString = refusal
      return nil
    }
    return outcome.title
  }
}

/// `dew {"tabs", "--all"}` (or one text, split as a shell would: `dew "tabs --all"`): any `dew` command, run for the app
/// that sent it exactly as the tool's are (`DewScripting.runAsDew`), answering with what it prints. `--json` among the
/// words asks for JSON, as the tool's own option does.
@objc(DewToolScriptCommand)
final class DewToolScriptCommand: NSScriptCommand {
  override func performDefaultImplementation() -> Any? {
    // Typed "any", it comes as AppleScript gave it: a list or text, or still their descriptor.
    var given = directParameter
    if let descriptor = given as? NSAppleEventDescriptor {
      given = descriptor.descriptorType == typeAEList
        ? (descriptor.numberOfItems > 0 ? (1...descriptor.numberOfItems).map { descriptor.atIndex($0)?.stringValue as Any } : [])
        : descriptor.stringValue
    }
    let words: (args: [String]?, refusal: String?) = {
      if let list = given as? [Any] {
        let args = list.compactMap { $0 as? String }
        return args.count == list.count ? (args, nil) : (nil, "give dew its words as text: {\"tabs\", \"--all\"}")
      }
      guard let text = given as? String else { return (nil, "give dew a command: dew {\"tabs\", \"--all\"} or dew \"tabs --all\"") }
      guard let steps = try? DewBatch.parse(text), steps.count == 1 else {
        return (nil, "give dew one command (dew batch runs several)")
      }
      return (steps[0].args, nil)
    }()
    guard var args = words.args, !args.isEmpty else {
      scriptErrorNumber = DewScripting.failed
      scriptErrorString = words.refusal ?? "give dew a command: dew {\"tabs\", \"--all\"}"
      return nil
    }
    // The tool's own options, up to a `--`: `--json` is the request's; the others (`--profile`, `--app`) are the tool's
    // and mean nothing here.
    let end = args.firstIndex(of: "--") ?? args.endIndex
    let jsonAt = args[..<end].firstIndex(of: "--json")
    if let jsonAt { args.remove(at: jsonAt) }
    let json = jsonAt != nil
    // A script gets one answer, as a tool call does (`DewCommands.notToolOptions`): `--follow` streams until it's stopped.
    if (try? DewArguments(parsing: Array(args.dropFirst())))?.has("follow") == true {
      scriptErrorNumber = DewScripting.failed
      scriptErrorString = "AppleScript gets one answer: leave out --follow (\(args[0]) without it gives what's there now)"
      return nil
    }
    // Cocoa Scripting handles it on the main thread, where it stays.
    nonisolated(unsafe) let command = self
    MainActor.assumeIsolated {
      DewScripting.runAsDew(args, json: json, for: command) { response in
        response.stdout.hasSuffix("\n") ? String(response.stdout.dropLast()) : response.stdout
      }
    }
    return nil
  }
}
