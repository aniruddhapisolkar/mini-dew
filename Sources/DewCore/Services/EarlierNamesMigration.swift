import Foundation

extension EarlierNames {
  /// At launch, before anything reads them (`main.swift`, right after the profile lock): the AI switches' settings, kept
  /// under their keys from before sync format 2, move to their keys now, in the Mac's defaults and each account's. An
  /// earlier key found beside a key now was written after a move (an earlier build run since), so it's the newer value
  /// and takes the key. Builds from before 0.0.220 moved Dew Agent's other settings, files and the Mac's sign-in settings
  /// themselves: they update through 0.0.220 first (`Config/update-floor`).
  @MainActor
  public static func migrate(dataRoot: URL, machineDefaults: UserDefaults) {
    let folders = AccountDataFolders(root: dataRoot)
    let accountFolders = ((try? FileManager.default.contentsOfDirectory(at: folders.accountsDirectory, includingPropertiesForKeys: nil)) ?? [])
      .filter { $0.hasDirectoryPath && ![AccountDataFolders.websiteDataDirectoryName, AccountDataFolders.removedDirectoryName].contains($0.lastPathComponent) }
    moveAgentDefaults(in: machineDefaults)
    for folder in accountFolders {
      let settings = folder.appendingPathComponent(AccountDataFolders.settingsFileName)
      guard let defaults = UserDefaults(suiteName: settings.standardizedFileURL.path) else { continue }
      moveAgentDefaults(in: defaults)
    }
  }

  /// The AI switches' settings under their earlier keys move to their keys now (`agentSwitches`, by digest).
  static func moveAgentDefaults(in defaults: UserDefaults, names: [String: String] = EarlierNames.agentSwitches) {
    for old in defaults.dictionaryRepresentation().keys {
      guard let new = now(old, in: names), let value = defaults.object(forKey: old) else { continue }
      defaults.set(value, forKey: new)
      defaults.removeObject(forKey: old)
    }
  }

  /// `data`, a JSON file Dew wrote, with the names in `names` (digest to name now) renamed, object keys and string
  /// values alike: one written by an earlier build reads as one written now. As it is when it holds none of them, or
  /// isn't JSON.
  public static func renamed(json data: Data, _ names: [String: String]) -> Data {
    guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return data }
    var changed = false
    func name(_ string: String) -> String {
      guard let new = now(string, in: names) else { return string }
      changed = true
      return new
    }
    func rename(_ value: Any) -> Any {
      switch value {
      case let string as String: return name(string)
      case let array as [Any]: return array.map(rename)
      case let object as [String: Any]:
        return Dictionary(object.map { (name($0.key), rename($0.value)) }) { _, newer in newer }
      default: return value
      }
    }
    let renamed = rename(object)
    guard changed else { return data }
    return (try? JSONSerialization.data(withJSONObject: renamed, options: [.fragmentsAllowed])) ?? data
  }
}
