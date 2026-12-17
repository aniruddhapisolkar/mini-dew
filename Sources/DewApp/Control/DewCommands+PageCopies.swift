import AppKit
import DewCore

/// The person's pages under an agent's commands: a recognized agent reads them as they are, and a command that would
/// change one acts on a copy of it in the agent's chat's folder in Agents (`ownCopy`, `AgentPageCopy`), unless it passes
/// `--in-place`. What the answer says of the copy.
extension DewCommands {
  /// What a copy adds to a command's answer as data (`--json`): the person's page, and the copy it acted on.
  func copyData(_ caller: DewCaller) -> [String: Any]? {
    guard let copied = caller.copied else { return nil }
    let number = sessionThreadPages()?.firstIndex { $0.id == copied.copy }.map { $0 + 1 }
    return ["from": copied.source.uuidString, "id": copied.copy.uuidString, "number": orNull(number), "reused": copied.reused]
  }

  /// What a command that acted on a copy says beside its answer (`AgentPageCopy.note`): on stderr, which `dew mcp` adds
  /// to the tool's answer, so a command's own output (`js`'s value) stays as it was.
  func copyNote(_ caller: DewCaller, failed: Bool) -> String? {
    guard let copied = caller.copied else { return nil }
    let number = sessionThreadPages()?.firstIndex { $0.id == copied.copy }.map { $0 + 1 }
    return AgentPageCopy.note(title: copied.title, number: number, id: Self.shortID(copied.copy), reused: copied.reused, failed: failed)
  }

  /// `response` with the copy's note, when the command acted on one: after a good answer's own note, before a failure's
  /// message (a stale ref says why there).
  func notingCopy(_ response: DewResponse, _ caller: DewCaller, command: String) -> DewResponse {
    guard let note = copyNote(caller, failed: response.exitCode != 0) else { return response }
    var response = response
    let line = "dew \(command): \(note)"
    if response.exitCode == 0 {
      response.stderr = response.stderr.isEmpty ? line : response.stderr + "\n" + line
    } else {
      response.stderr = response.stderr.isEmpty ? line : line + "\n" + response.stderr
    }
    return response
  }
}
