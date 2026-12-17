import AppKit
import Darwin
import Foundation

// `dew`: drives a running Dew from the command line. A thin pipe: the arguments go to the app over
// its profile's socket (`DewWire`) and the app does the work and says what to print. Only finding the app, starting it
// in the background, and installing this tool on the PATH happen here.

let usage = """
  usage: dew [--profile DIR] [--json] [--timeout SECONDS] <command> [arguments]

  Drives Dew from the command line, once \(switchPlace) is on. Every command but these few
  runs in the app; while Dew is running, `dew help` lists them all.

    dew launch [--foreground]   start Dew (behind the app you're using unless --foreground) and wait until it's ready
    dew install [DIR] [--force] put `dew` on your PATH (a link in /usr/local/bin, else ~/.local/bin); --force replaces
                                a different `dew` already there
    dew where                   the app, profile and socket this dew talks to
    dew connect [<agent>…]      connect your AI agents (Claude Code, Codex…) to Dew: Dew's skill where they read it;
                                shows the plan and asks first. dew disconnect undoes it
    dew mcp                     Dew as an MCP server on stdin and stdout (dew connect sets it up)
    dew mcp --config            the settings to add by hand instead

  Options:
    --profile DIR     a profile other than the app's own (a dev instance: build/dev-app/<name>); also DEW_PROFILE
    --session NAME    an agent session's name or id (dew session start); also DEW_SESSION
    --app PATH        the Dew.app to start (default: the one this dew is in, else the installed Dew)
    --json            machine-readable output
    --timeout S       how long to wait for an answer (default 120)
    --no-launch       don't start Dew when it isn't running
  """

func fail(_ message: String, code: Int32 = 1) -> Never {
  FileHandle.standardError.write(Data(("dew: " + message + "\n").utf8))
  exit(code)
}

// MARK: Options

var args = Array(CommandLine.arguments.dropFirst())
var profileOption = ProcessInfo.processInfo.environment["DEW_PROFILE"].flatMap { $0.isEmpty ? nil : $0 }
var appOption: String?
var json = false
var timeout: TimeInterval = 120
var noLaunch = false
/// `--session` before the command; after it, it goes to the app with the rest.
var sessionOption: String?

/// A `--timeout`'s seconds, or the usage error.
func seconds(_ text: String) -> TimeInterval {
  guard let value = TimeInterval(text), value.isFinite, value > 0, value <= 86_400 else { fail("--timeout needs a number of seconds, up to a day", code: 2) }
  return value
}

/// The tool's own options count wherever they are, up to a `--` (`dew launch --profile DIR` mustn't start the user's real
/// Dew); everything else goes to the app untouched. A `--timeout` after the command is the command's, and the tool waits
/// longer than it.
var commandArgs: [String] = []
var plainText = false
var index = 0
while index < args.count {
  let arg = args[index]
  func value() -> String {
    if let eq = arg.firstIndex(of: "=") { return String(arg[arg.index(after: eq)...]) }
    index += 1
    guard index < args.count else { fail("\(arg) needs a value", code: 2) }
    return args[index]
  }
  if plainText {
    commandArgs.append(arg)
  } else if arg == "--" {
    plainText = true
    commandArgs.append(arg)
  } else if arg == "--profile" || arg.hasPrefix("--profile=") {
    profileOption = value()
  } else if arg == "--app" || arg.hasPrefix("--app=") {
    appOption = value()
  } else if arg == "--timeout" || arg.hasPrefix("--timeout=") {
    let given = value()
    if commandArgs.isEmpty {
      timeout = seconds(given)
    } else {
      timeout = max(timeout, seconds(given) + 10)
      commandArgs += ["--timeout", given]
    }
  } else if commandArgs.isEmpty, arg == "--session" || arg.hasPrefix("--session=") {
    sessionOption = value()
  } else if arg == "--json" {
    json = true
  } else if arg == "--no-launch" {
    noLaunch = true
  } else if commandArgs.isEmpty, arg == "-h" || arg == "--help" {
    commandArgs = ["help"]
  } else if commandArgs.isEmpty, arg == "--version" {
    commandArgs = ["version"]
  } else {
    commandArgs.append(arg)
  }
  index += 1
}
// `picked --wait` and `replies --wait` wait for the person (5 minutes unless their own --timeout says, which the loop
// above covers).
if commandArgs.first == "picked" || commandArgs.first == "replies", commandArgs.contains(where: { $0 == "--wait" || $0 == "--pick" }),
   !commandArgs.contains("--timeout") {
  timeout = max(timeout, 310)
}

// MARK: The app and its profile

@MainActor func expand(_ path: String) -> URL {
  let expanded = (path as NSString).expandingTildeInPath
  let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded)
    : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(expanded)
  return url.standardizedFileURL
}

/// The Dew.app this tool is inside (`Dew.app/Contents/Helpers/dew`, also through a link on the PATH).
@MainActor func enclosingApp() -> URL? {
  guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
  let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  return app.pathExtension == "app" ? app : nil
}

let appURL: URL? = appOption.map(expand) ?? enclosingApp()
  ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: DewWire.productionBundleIdentifier)
let bundleID = appURL.flatMap { Bundle(url: $0)?.bundleIdentifier } ?? DewWire.productionBundleIdentifier

/// A dev instance folder (`build/dev-app/<name>`) means its `profile` folder.
@MainActor func resolveProfile(_ path: String) -> URL {
  let url = expand(path)
  let inner = url.appendingPathComponent("profile", isDirectory: true)
  var isDirectory: ObjCBool = false
  if !FileManager.default.fileExists(atPath: url.appendingPathComponent(DewWire.socketName).path),
     FileManager.default.fileExists(atPath: inner.path, isDirectory: &isDirectory), isDirectory.boolValue {
    return inner
  }
  return url
}

let usesDefaultProfile = profileOption == nil
let profile = profileOption.map(resolveProfile) ?? DewWire.defaultProfile(bundleIdentifier: bundleID)

let target: DewTarget = {
  var target = DewTarget(appURL: appURL, bundleID: bundleID, profile: profile, usesDefaultProfile: usesDefaultProfile, noLaunch: noLaunch)
  if let cliExtras {
    target.switchPlace = cliExtras.switchPlace
    target.allowed = cliExtras.allowed
  }
  return target
}()
let socketPath = target.socketPath

/// The tool's own failures print and exit with their status.
@MainActor func attempt<Value>(_ body: () throws -> Value) -> Value {
  do { return try body() } catch let failure as DewTarget.Failure { fail(failure.message, code: failure.code) } catch { fail("\(error)") }
}

// MARK: Local commands

@MainActor func install(_ arguments: [String]) -> Never {
  guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { fail("can't find this dew") }
  let directories = arguments.first { !$0.hasPrefix("--") }.map { [expand($0)] } ?? DewInstaller.defaultDirectories()
  let link: URL
  do {
    link = try DewInstaller.install(executable, into: directories, force: arguments.contains("--force"))
  } catch DewInstaller.Failure.notDews(let path) {
    fail("there's already a different dew at \(path). Move it, install somewhere else (dew install DIR), or replace it (dew install --force)")
  } catch {
    fail("\(error)")
  }
  print("\(link.path) → \(executable.path)")
  let directory = link.deletingLastPathComponent()
  if !DewInstaller.isOnPATH(directory, path: ProcessInfo.processInfo.environment["PATH"] ?? "") {
    print("\(directory.path) isn't on your PATH yet. Add this to your shell profile, then open a new terminal:")
    print("  \(DewInstaller.pathLine(for: directory))")
  }
  if target.commandLineControlIsOff() { print("Next: run dew launch, then dew status, and allow it when Dew asks.") }
  exit(0)
}

if let command = commandArgs.first, ["connect", "disconnect"].contains(command), connectInTerminal() { exit(0) }

switch commandArgs.first {
case nil:
  print(usage)
  exit(0)
case "install":
  install(Array(commandArgs.dropFirst()))
case "mcp":
  mcpCommand()
case "where":
  print("app      \(appURL?.path ?? "not found")")
  print("profile  \(profile.path)")
  print("socket   \(socketPath)")
  print("running  \(target.runningPID().map { "yes (pid \($0))" } ?? "no")")
  exit(0)
case "launch":
  if let fd = target.connectSocket() { close(fd); print("Dew is already running."); exit(0) }
  // Restarting to install an update: the new Dew is waited for, never opened here; a mark that goes with none leaves the
  // launch to decide as usual (`DewTarget.waitThroughUpdate`).
  if let fd = attempt({ try target.waitThroughUpdate() }) {
    close(fd)
    print("Dew is running.")
    exit(0)
  }
  let wasRunning = target.runningPID() != nil
  // A mark written since the first look (the old Dew quit meanwhile): its wait, never an open.
  if !wasRunning, let fd = attempt({ try target.waitThroughUpdate() }) {
    close(fd)
    print("Dew is running.")
    exit(0)
  }
  // With the switch off, Dew comes to the front: that's where it asks the person to turn it on.
  let isOff = target.commandLineControlIsOff()
  if !wasRunning { attempt { try target.launch(foreground: isOff || commandArgs.contains("--foreground")) } }
  close(attempt { try target.connectOrLaunch(justLaunched: !wasRunning) })
  print(isOff ? "Dew is running. AI agents are off in it, so your next command asks the person to allow them." : "Dew is running.")
  exit(0)
default:
  break
}

// Help never starts Dew: the full list, and a command's own `--help`, come from a Dew that's running. Without one, the
// tool's own usage says where to start.
let options = commandArgs.prefix { $0 != "--" }
if commandArgs.first == "help" || options.contains("--help") {
  guard let fd = target.connectSocket() else {
    print(usage)
    print(target.runningPID() == nil ? "\n  Dew isn't running, so that's the short list: `dew launch`, then `dew help`."
          : "\n  Dew isn't taking commands, so that's the short list: turn on \(switchPlace).")
    exit(0)
  }
  close(fd)
}

// A lone "-" stands for what's piped in (`echo 'document.title' | dew js -`).
// It's plain text whatever it starts with, so it goes after a `--`.
if let dash = commandArgs.prefix(while: { $0 != "--" }).firstIndex(of: "-"), isatty(STDIN_FILENO) == 0 {
  commandArgs.remove(at: dash)
  if !commandArgs.contains("--") { commandArgs.append("--") }
  commandArgs.append(String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self))
}

// `dew batch FILE`, or with no file what's piped in: the steps go to the app as text, read here, where the shell's
// access to the file is (Dew, an app, may be asked for permission to read from Documents or Desktop).
if commandArgs.first == "batch", !options.contains("--help") {
  var files: [Int] = []
  var at = 1
  while at < commandArgs.count, commandArgs[at] != "--" {
    let arg = commandArgs[at]
    if ["--timeout", "--max-chars", "--offset"].contains(arg) { at += 1 } else if arg == "-" || !arg.hasPrefix("-") { files.append(at) }
    at += 1
  }
  if files.count == 1, commandArgs[files[0]] != "-", !commandArgs.contains("--") {
    let file = expand(commandArgs[files[0]])
    guard let data = FileManager.default.contents(atPath: file.path) else { fail("can't read \(file.path)", code: 2) }
    commandArgs.remove(at: files[0])
    commandArgs += ["--", String(decoding: data, as: UTF8.self)]
  } else if files.isEmpty, !commandArgs.contains("--"), isatty(STDIN_FILENO) == 0 {
    commandArgs += ["--", String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)]
  }
}

// A question to the person says it's waiting every 20 s (`DewNotice`): each read waits at least a bit longer than that,
// however short a --timeout before the command (the command's own --timeout is how long the person has).
if commandArgs.first == "ask-human" || commandArgs.first == "ask" { timeout = max(timeout, 30) }

let fd = attempt { try target.connectOrLaunch() }
var lastNotice: String?
let request = DewRequest.fromTool(commandArgs, cwd: FileManager.default.currentDirectoryPath, json: json, timeout: timeout, session: sessionOption)
let response = attempt { try target.send(request, over: fd, timeout: timeout) { line in
  switch line {
  case .notice(let text):
    // Once each: the same one again (a wait that keeps saying it's waiting) only keeps the read alive.
    if text != lastNotice { FileHandle.standardError.write(Data(("dew: " + text + "\n").utf8)) }
    lastNotice = text
  case .stream(let text): FileHandle.standardOutput.write(Data((text.hasSuffix("\n") ? text : text + "\n").utf8))
  }
} }
close(fd)
if !response.stdout.isEmpty {
  FileHandle.standardOutput.write(Data((response.stdout.hasSuffix("\n") ? response.stdout : response.stdout + "\n").utf8))
}
if !response.stderr.isEmpty {
  FileHandle.standardError.write(Data((response.stderr.hasSuffix("\n") ? response.stderr : response.stderr + "\n").utf8))
}
exit(response.exitCode)
