import Darwin
import Foundation

/// `dew connect` and `dew disconnect` (`DewConnect`, in the app) in a terminal: the plan, one question, then the same plan
/// done (`--expect`). Anything else goes to the app as it is, which wants --dry-run or --yes (false).
@MainActor
func connectInTerminal() -> Bool {
  let flags = commandArgs.prefix { $0 != "--" }
  guard isatty(STDIN_FILENO) != 0, isatty(STDOUT_FILENO) != 0, !json,
        !flags.contains(where: { ["--yes", "--dry-run", "--help", "-h"].contains($0) }) else { return false }
  let cwd = FileManager.default.currentDirectoryPath
  func ask(_ argv: [String], json: Bool) -> DewResponse {
    let fd = attempt { try target.connectOrLaunch() }
    defer { close(fd) }
    return attempt { try target.send(DewRequest.fromTool(argv, cwd: cwd, json: json), over: fd, timeout: timeout) }
  }
  let planned = ask(commandArgs + ["--dry-run"], json: true)
  guard planned.exitCode == 0, let data = try? JSONSerialization.jsonObject(with: Data(planned.stdout.utf8)) as? [String: Any] else {
    if !planned.stderr.isEmpty { FileHandle.standardError.write(Data((planned.stderr + "\n").utf8)) }
    exit(planned.exitCode == 0 ? 1 : planned.exitCode)
  }
  print(data["text"] as? String ?? "")
  guard data["status"] as? String == "planned", let fingerprint = data["fingerprint"] as? String else { exit(0) }
  print("\nGo ahead? [y/N] ", terminator: "")
  guard let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased(), ["y", "yes"].contains(answer) else {
    print("Nothing changed.")
    exit(0)
  }
  let done = ask(commandArgs + ["--yes", "--expect", fingerprint], json: false)
  if !done.stdout.isEmpty { print(done.stdout) }
  if !done.stderr.isEmpty { FileHandle.standardError.write(Data((done.stderr + "\n").utf8)) }
  exit(done.exitCode)
}
