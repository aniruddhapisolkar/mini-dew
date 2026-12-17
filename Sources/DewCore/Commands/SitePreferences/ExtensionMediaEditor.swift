import Foundation

/// An extension's camera and microphone in Site settings: its row, keyed by its id (`SitePreferenceRules.isExtensionHost`),
/// whose settings go to the extension's own origin (`chrome-extension://<id>/`). Like a site's, the row is shared by every
/// workspace's profile (`SavedSiteContentSettings`) and synced; its card's "Always allow" / "Never allow" is that row
/// (`SitePreferenceRules.keepMediaAnswer`). An answer still kept by the engine alone (before the one-time merge) shows too.
/// Kept means not what the Default row gives. Chrome's "Allow this time" isn't kept, so it shows as Ask me first.
/// Nothing else of a site's settings applies to an extension: zoom, user agent and the other permissions are a page's.
@MainActor
public final class ExtensionMediaEditor {
  /// The settings an extension has here, in Site settings' order.
  public static let kinds: [SitePermissionKind] = [.camera, .microphone]

  /// The list key for an extension in Site settings, which never matches a host: its origin's text.
  public static func listKey(_ extensionID: String) -> String { "chrome-extension://\(extensionID.lowercased())/" }

  /// The extension whose key `listKey` made (nil for a site's host).
  public static func extensionID(ofListKey key: String) -> String? {
    key.hasPrefix("chrome-extension://") ? ExtensionFrames.extensionID(of: key) : nil
  }

  /// The installed extensions with a kept camera or microphone answer, by name (Site settings lists them after the
  /// sites). An extension not installed here isn't listed: it can't ask (its row may be another Mac's).
  public static func listed(_ installed: [ExtensionInfo], store: any SitePreferenceStore, engine: (any BrowserEngine)?) -> [ExtensionInfo] {
    guard let engine else { return [] }
    return installed
      .filter { ExtensionMediaEditor(extensionID: $0.id, name: $0.name, store: store, engine: engine).isKept }
      .sorted { ($0.name.localizedLowercase, $0.id) < ($1.name.localizedLowercase, $1.id) }
  }

  public let extensionID: String
  public let name: String
  /// Its row's editor (a site's, keyed by the id): Camera and Microphone only are offered.
  private let row: SitePreferenceEditor
  private let defaultPreference: PagePreference
  /// Whether the extension is still installed: once it's gone (its row and answers cleared with it), an edit would make
  /// its row again, and installed again it would start answered.
  private let isInstalled: () -> Bool

  public init(extensionID: String, name: String, store: any SitePreferenceStore, engine: any BrowserEngine, profile: ProfileKind = .shared,
              isInstalled: @escaping () -> Bool = { true }) {
    self.extensionID = extensionID.lowercased()
    self.name = name
    row = SitePreferenceEditor(host: self.extensionID, store: store, engine: engine, profile: profile)
    defaultPreference = store.defaultPreference
    self.isInstalled = isInstalled
  }

  /// Bumped on every edit (views re-read the values; observed through the row's editor).
  public var revision: Int { row.revision }
  public var title: String { "Settings for \(name)" }
  /// What a site's picker offers: Allow, Ask me first, Never.
  public func options(_ kind: SitePermissionKind) -> [PagePreference.Permission] { kind.options }

  public func permission(_ kind: SitePermissionKind) -> PagePreference.Permission { row.permission(kind) }

  /// Either answer is not what the Default row gives.
  public var isKept: Bool { Self.kinds.contains { permission($0) != Self.defaultValue($0, defaultPreference) } }
  /// Reset is enabled while either answer is kept.
  public var canReset: Bool { isKept }

  public func setPermission(_ kind: SitePermissionKind, _ value: PagePreference.Permission) {
    guard Self.kinds.contains(kind), isInstalled() else { return }
    row.setPermission(kind, value)
  }

  /// Both back to what the Default row gives (its row goes).
  public func reset() {
    guard isInstalled() else { return }
    row.reset()
  }

  /// What the Default row gives every site, as it acts (its camera / microphone "Allow" from an older build is Ask).
  private static func defaultValue(_ kind: SitePermissionKind, _ defaultPreference: PagePreference) -> PagePreference.Permission {
    kind.defaultRowValue(SitePreferenceRules.permission(kind, of: defaultPreference)) ?? .ask
  }
}
