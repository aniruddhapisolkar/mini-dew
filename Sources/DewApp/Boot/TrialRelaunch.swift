import Foundation

/// `scripts/permission-trial.sh`'s copy, "Dew Trial", opened without its trial arguments — macOS's own "Quit & Reopen",
/// as a privacy switch goes on, reopens an app with none — opens again with them (its profile, the mock backend and
/// keychain) and this launch ends before touching any data. The script leaves the arguments next to the copy
/// (`launch-args`, one per line). Only for the trial's bundle ids (a new one every run: `bundleIDPrefix` and a time): the
/// app and the dev build never look.
enum TrialRelaunch {
  static let bundleIDPrefix = "com.dewbrowser.macos.dev.permission-trial."

  static func reopenWithTrialArgumentsIfNeeded() {
    guard Bundle.main.bundleIdentifier?.hasPrefix(bundleIDPrefix) == true,
          !CommandLine.arguments.contains(where: { $0.hasPrefix("--user-data-dir") }) else { return }
    let file = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("launch-args")
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
    let arguments = text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    // Never a bare launch again (it would reopen itself forever).
    guard arguments.contains(where: { $0.hasPrefix("--user-data-dir") }) else { return }
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["-n", Bundle.main.bundleURL.path, "--args"] + arguments
    guard (try? open.run()) != nil else { return }
    open.waitUntilExit()
    exit(0)
  }
}
