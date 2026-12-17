import DewCore
import Foundation

/// What a permission's "Quit & Reopen" left to go on with: after the relaunch Dew says the permission is on and where to
/// pick up (a site sharing the screen: share again; the page itself comes back with the session). Taken once; ignored
/// after 10 minutes. The import keeps its own (`PendingImport`).
struct PermissionResume: Codable, Equatable {
  enum Permission: String, Codable { case screenRecording }
  var permission: Permission
  /// The site that asked ("meet.google.com"), for the note after the relaunch.
  var site: String?
  var date = Date()

  /// The Mac's, never the account's: the move into account folders keeps it (`MachineSettings.isMachineKey`).
  private static let key = MachineSettings.permissionResumeKey

  func save(in defaults: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
  }

  static func clear(in defaults: UserDefaults = .standard) { defaults.removeObject(forKey: key) }

  static func take(from defaults: UserDefaults = .standard) -> PermissionResume? {
    defer { clear(in: defaults) }
    return load(from: defaults)
  }

  /// What is kept, without taking it.
  static func load(from defaults: UserDefaults = .standard) -> PermissionResume? {
    guard let data = defaults.data(forKey: key), let resume = try? JSONDecoder().decode(PermissionResume.self, from: data),
          Date().timeIntervalSince(resume.date) < 600 else { return nil }
    return resume
  }
}
