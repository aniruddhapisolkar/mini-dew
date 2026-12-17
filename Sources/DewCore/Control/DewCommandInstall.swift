import Darwin
import Foundation

/// What Settings' AI agents rows need from outside the app (`DewConnectModel`): where `dew` goes in an E2E run, and the
/// variables a new Terminal would have.
public enum DewCommandInstall {
  /// Where `dew` goes in an E2E run, instead of the person's own folders.
  @MainActor public static var directoriesOverride: [URL]?

  /// `names` as a new Terminal would have them (`dew connect` in Settings reads where agents keep their settings this
  /// way). Output goes to a file: something a profile leaves running can't hold it open. Unset ones are left out.
  public static func loginShellVariables(_ names: [String]) async -> [String: String]? {
    await Task.detached(priority: .utility) { () -> [String: String]? in
      let output = FileManager.default.temporaryDirectory.appendingPathComponent("dew-path-\(UUID().uuidString)")
      guard FileManager.default.createFile(atPath: output.path, contents: nil), let handle = try? FileHandle(forWritingTo: output) else { return nil }
      defer { try? FileManager.default.removeItem(at: output) }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
      let formats = names.map { _ in "%s" }.joined(separator: pathMarker)
      let values = names.map { "\"$\($0)\"" }.joined(separator: " ")
      process.arguments = ["-lic", "printf '\(pathMarker)\(formats)\(pathMarker)' \(values)"]
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = handle
      process.standardError = FileHandle.nullDevice
      do { try process.run() } catch { return nil }
      let pid = process.processIdentifier
      DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { kill(pid, SIGKILL) } }
      process.waitUntilExit()
      try? handle.close()
      guard let found = parseVariables(String(decoding: (try? Data(contentsOf: output)) ?? Data(), as: UTF8.self), count: names.count) else { return nil }
      return Dictionary(uniqueKeysWithValues: zip(names, found).filter { !$0.1.isEmpty })
    }.value
  }

  private static let pathMarker = "__DEW_PATH__"

  /// `count` values between the markers.
  static func parseVariables(_ output: String, count: Int) -> [String]? {
    let parts = output.components(separatedBy: pathMarker)
    // Text a profile prints, the values, then more text: the values are the last `count` before the last marker.
    guard parts.count >= count + 2 else { return nil }
    return Array(parts[(parts.count - 1 - count)..<(parts.count - 1)])
  }
}
