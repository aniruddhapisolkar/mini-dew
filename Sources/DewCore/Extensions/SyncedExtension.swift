import Foundation

/// A Web Store extension of the account, as live sync carries it (`webext` records, `LiveExtensions.swift`): its name,
/// and where it's on and pinned. Kept per Mac in
/// `ExtensionSettings.account` for every extension of the account, installed here or not: an installed one's state
/// follows its lists (`ExtensionsModel.save`), and one not installed here yet keeps the account's until it lands.
public struct SyncedExtension: Codable, Equatable, Sendable {
  /// Main's scope (`ExtensionScope`): on everywhere, on in some workspaces, or off.
  public enum On: String, Codable, Sendable { case everywhere, workspaces, off }

  public var name: String
  public var on: On
  /// Pinned while it's on everywhere (`ExtensionSettings.globalPinnedIDs`).
  public var pinned: Bool
  /// While it's on in some workspaces: each workspace's id (`UUID.uuidString`) → pinned there. Also this Mac's place in
  /// a workspace it keeps unsynced (private, incognito, Agents), whatever the account's `on`: never another Mac's to change.
  public var workspaces: [String: Bool]
  /// This Mac's only, never synced: its install can't succeed here (the store has no extension by this id, or Chrome
  /// refused it), so it isn't tried again until the account's record of it changes.
  public var wontInstall: Bool

  public init(name: String, on: On = .everywhere, pinned: Bool = false, workspaces: [String: Bool] = [:], wontInstall: Bool = false) {
    self.name = name
    self.on = on
    self.pinned = pinned
    self.workspaces = workspaces
    self.wontInstall = wontInstall
  }

  private enum CodingKeys: String, CodingKey { case name, on, pinned, workspaces, wontInstall }

  /// Tolerant: a value this build doesn't know (a newer one's `on`, after a downgrade) reads as on everywhere rather than
  /// failing the whole of `extensions.json`.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
    on = ((try? c.decodeIfPresent(String.self, forKey: .on)) ?? nil).flatMap(On.init(rawValue:)) ?? .everywhere
    pinned = (try? c.decodeIfPresent(Bool.self, forKey: .pinned)) ?? false
    workspaces = (try? c.decodeIfPresent([String: Bool].self, forKey: .workspaces)) ?? [:]
    wontInstall = (try? c.decodeIfPresent(Bool.self, forKey: .wontInstall)) ?? false
  }

  /// Where it's on and pinned, without the name and this Mac's own flag.
  public var placement: SyncedExtension {
    SyncedExtension(name: "", on: on, pinned: pinned, workspaces: workspaces)
  }
}
