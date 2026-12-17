import Foundation

/// Dew's overlay on Chrome's installed extensions: where each is active and pinned, and the default password manager and
/// ad blocker. Chrome's profile stays the source of truth for what is installed; this decides where
/// each extension is active and pinned. A SigmaOS import adds its places here (`ExtensionsModel.takeSigmaOSPlaces`).
public struct ExtensionSettings: Codable, Equatable, Sendable {
  /// "Active everywhere".
  public var globalActiveIDs: [String] = []
  /// Pinned in every workspace (used for globally active extensions).
  public var globalPinnedIDs: [String] = []
  /// "Active in <workspace>" per workspace id.
  public var workspaceActiveIDs: [String: [String]] = [:]
  /// Pinned in a workspace (used for workspace-scoped extensions).
  public var workspacePinnedIDs: [String: [String]] = [:]
  /// `"dew"` (the built-in one), `"off"` or an extension id.
  public var defaultPasswordManager: String = ExtensionDefaults.builtIn
  /// `"dew"` (the built-in one), `"off"` or an extension id.
  public var defaultAdBlocker: String = ExtensionDefaults.builtIn
  /// Extension ids seen so far: new ids that Dew didn't install itself are made active everywhere once.
  public var knownIDs: [String] = []
  /// A password manager / ad blocker picked as the default and waiting for its install, by `ExtensionDefaultKind`'s raw
  /// value: kept, so a launch tries an install that didn't finish again.
  public var pendingDefaults: [String: String] = [:]
  /// The account's Web Store extensions as this Mac knows them (live sync's `webext` records, `SyncedExtension`): each
  /// one installed here that syncs, and the other Macs' not installed here yet. A record goes with each, so an install
  /// that hasn't landed (or failed) is never taken for an uninstall; an uninstall here (or on another Mac) takes it out.
  public var account: [String: SyncedExtension] = [:]
  /// The account's extensions uninstalled here (by the person: Dew's Uninstall, dew://extensions): the only way a
  /// `webext` record is deleted. One missing from `account` otherwise (a lost or unreadable file) deletes nothing.
  /// Forgotten once the server has the delete, or when it's the account's again.
  public var removedHere: [String] = []
  /// Another Mac's uninstalls not done here yet (Chrome refused, the data closed, Dew quit): tried again at the next
  /// launch, and never taken back into the account meanwhile.
  public var pendingUninstalls: [String] = []
  /// When each pin was made, by `"<workspace id or *>/<extension id>"` (`*`: pinned everywhere): a counter, so the top
  /// bar keeps pins in the order they were made, a new one last. Pins from before it was kept have none and come first, in
  /// their lists' order. This Mac's own: not synced.
  public var pinStamps: [String: Int] = [:]
  /// Extensions the person lets agents debug (`AgentDebugExtensions`): their own menu's Let agents debug. This Mac's own,
  /// not synced (unpacked extensions aren't).
  public var agentDebugIDs: [String] = []
  /// Extensions Dew has asked about making the default password manager after they turned the browser's own password
  /// saving off (`PasswordDefaultAsk`): either answer, or their install's question when they did it as they came in.
  /// Never asked again. This Mac's own, not synced.
  public var passwordDefaultAsked: [String] = []
  /// The "connect its Mac app" cards the person ended here (`PasswordAppCard.key`: Done, Not now or its ✕), each never
  /// shown again. This Mac's own, not synced: the app and its trust in Dew are this Mac's.
  public var passwordAppCardDismissed: [String] = []

  public init() {}

  enum CodingKeys: String, CodingKey, CaseIterable {
    case globalActiveIDs, globalPinnedIDs, workspaceActiveIDs, workspacePinnedIDs, defaultPasswordManager, defaultAdBlocker
    case knownIDs, pendingDefaults, account, removedHere, pendingUninstalls, pinStamps, agentDebugIDs
    case passwordDefaultAsked, passwordAppCardDismissed
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    globalActiveIDs = try c.decodeIfPresent([String].self, forKey: .globalActiveIDs) ?? []
    globalPinnedIDs = try c.decodeIfPresent([String].self, forKey: .globalPinnedIDs) ?? []
    workspaceActiveIDs = try c.decodeIfPresent([String: [String]].self, forKey: .workspaceActiveIDs) ?? [:]
    workspacePinnedIDs = try c.decodeIfPresent([String: [String]].self, forKey: .workspacePinnedIDs) ?? [:]
    defaultPasswordManager = ExtensionDefaults.normalizedBuiltIn(try c.decodeIfPresent(String.self, forKey: .defaultPasswordManager) ?? ExtensionDefaults.builtIn)
    defaultAdBlocker = ExtensionDefaults.normalizedBuiltIn(try c.decodeIfPresent(String.self, forKey: .defaultAdBlocker) ?? ExtensionDefaults.builtIn)
    knownIDs = try c.decodeIfPresent([String].self, forKey: .knownIDs) ?? []
    pendingDefaults = try c.decodeIfPresent([String: String].self, forKey: .pendingDefaults) ?? [:]
    account = c.lenient([String: SyncedExtension].self, forKey: .account, in: decoder) ?? [:]
    removedHere = c.lenient([String].self, forKey: .removedHere, in: decoder) ?? []
    pendingUninstalls = c.lenient([String].self, forKey: .pendingUninstalls, in: decoder) ?? []
    pinStamps = c.lenient([String: Int].self, forKey: .pinStamps, in: decoder) ?? [:]
    agentDebugIDs = c.lenient([String].self, forKey: .agentDebugIDs, in: decoder) ?? []
    passwordDefaultAsked = c.lenient([String].self, forKey: .passwordDefaultAsked, in: decoder) ?? []
    passwordAppCardDismissed = c.lenient([String].self, forKey: .passwordAppCardDismissed, in: decoder) ?? []
  }
}

public protocol ExtensionSettingsPersistence: Sendable {
  func load() -> ExtensionSettings?
  func save(_ settings: ExtensionSettings)
}

/// `<user-data-dir>/extensions.json`.
public struct JSONFileExtensionSettingsPersistence: ExtensionSettingsPersistence {
  public let url: URL
  public init(url: URL) { self.url = url }
  public func load() -> ExtensionSettings? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(ExtensionSettings.self, from: data)
  }
  /// Keeps what the file holds that this build can't read (a newer Dew's settings, `KeptJSONFile`).
  public func save(_ settings: ExtensionSettings) {
    try? KeptJSONFile.save(settings, to: url, knownKeys: Set(ExtensionSettings.CodingKeys.allCases.map(\.rawValue)))
  }
}

public final class InMemoryExtensionSettingsPersistence: ExtensionSettingsPersistence, @unchecked Sendable {
  private let lock = NSLock()
  private var stored: ExtensionSettings?
  public init(_ settings: ExtensionSettings? = nil) { stored = settings }
  public func load() -> ExtensionSettings? { lock.lock(); defer { lock.unlock() }; return stored }
  public func save(_ settings: ExtensionSettings) { lock.lock(); stored = settings; lock.unlock() }
}

/// Which default a password manager / ad blocker pick is for.
public enum ExtensionDefaultKind: String, Sendable, Hashable, CaseIterable { case passwordManager, adBlocker }

/// Built-in defaults and well-known extensions.
public enum ExtensionDefaults {
  /// An ad blocker switch (setup's Browse in peace): what to set, and what to keep for the next time it goes on. Off
  /// keeps the blocker it replaces; on brings that one back (an extension stays the extension), Dew's own the first time.
  public static func adBlocker(on: Bool, current: String, before: String?) -> (set: String, keep: String?) {
    if on { return (before ?? builtIn, before) }
    return (off, current == off ? before : current)
  }

  /// An import's list has uBlock Origin Lite turned on in the browser it comes from.
  public static func bringsAdBlockerOn(_ extensions: [ImportedExtension]) -> Bool {
    extensions.contains { $0.id == recommendedAdBlockerID && $0.isEnabled }
  }

  /// Browse in peace starts with the ad blocker on when the setup's import brought uBlock Origin Lite turned on and it's
  /// the blocker (Dew's own while that copy downloads, then the copy): the person has it already. Otherwise it starts
  /// off, so they can turn it on and watch the ad go.
  public static func setupAdBlockerStartsOn(importBroughtIt: Bool, current: String) -> Bool {
    importBroughtIt && (current == builtIn || current == recommendedAdBlockerID)
  }

  public static let builtIn = "dew"

  /// Shaped like a Chrome Web Store id: 32 letters a to p. (An unpacked extension's id is shaped like one too: it comes
  /// from its folder's path, `ExtensionInfo.isUnpacked` tells them apart.)
  public static func isWebStoreID(_ id: String) -> Bool {
    id.utf8.count == 32 && id.utf8.allSatisfy { $0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "p") }
  }
  public static let off = "off"
  /// uBlock Origin Lite (MV3) — the recommended ad-blocker extension (uBlock Origin is MV2, unsupported in Chromium 154).
  public static let recommendedAdBlockerID = "ddkjiahejlhfcafbddmgiahcphecmpfh"

  public struct KnownExtension: Sendable, Hashable {
    public let id: String
    public let name: String
    /// Asset image name (`Password Managers/…`), if any.
    public let assetName: String?
    /// Vendor site (favicon when the extension isn't installed yet).
    public let site: String
    /// Its Mac app's bundle ids, any build (direct download, App Store, an older major): "On this Mac" beside it when one
    /// is installed (`ExtensionsSystem.desktopApp`). Empty for a manager with no Mac app.
    public var appBundleIDs: [String] = []
    /// Where to get its Mac app, for a manager whose extension fills only through that app and whose app must allow Dew
    /// before it does (Enpass trusts browsers from its own list, and Dew isn't on it): it gets the connect card
    /// (`PasswordAppCard`). nil for the others.
    public var appDownload: String?
    /// Listed only on a Mac with its app (or when it's already the default, or its extension is in): a less common
    /// manager the lists shouldn't offer everyone (Enpass). Picking it installs its extension as for the others.
    public var listedOnlyWithApp = false
  }

  /// The known password managers the lists offer here: all but the `listedOnlyWithApp` ones whose app isn't on this
  /// Mac, unless `kept` (the default, a pick still installing, an extension already in), so a pick never vanishes from
  /// its own list. The hidden list's (`hiddenPasswordManagers`) only when `kept`: one installed can be picked whatever the
  /// default is, and the lists stay short for everyone else. The ones whose app is on this Mac come first (right under
  /// Dew Keychain), each part in list order, the hidden list's after the pickers' own.
  public static func listedPasswordManagers(kept: (String) -> Bool, appFound: (KnownExtension) -> Bool) -> [KnownExtension] {
    let found = (passwordManagers + hiddenPasswordManagers.filter { kept($0.id) }).map { ($0, appFound($0)) }
    let listed = found.filter { known, here in !known.listedOnlyWithApp || here || kept(known.id) }
    return listed.filter(\.1).map(\.0) + listed.filter { !$0.1 }.map(\.0)
  }

  public static let passwordManagers: [KnownExtension] = [
    KnownExtension(id: "aeblfdkhhhdcdjpifhhbdiojplfjncoa", name: "1Password", assetName: "one-password", site: "1password.com",
                   appBundleIDs: ["com.1password.1password", "com.agilebits.onepassword7"]),
    KnownExtension(id: "fdjamakpfbbddfjaooikfcpapjohcfmg", name: "Dashlane", assetName: "dashlane", site: "dashlane.com",
                   appBundleIDs: ["com.dashlane.dashlanephonefinal"]),
    KnownExtension(id: "hdokiejnpimakedhajhdlcegeplioahd", name: "LastPass", assetName: "last-pass", site: "lastpass.com",
                   appBundleIDs: ["com.lastpass.LastPass", "com.lastpass.lastpassmacdesktop", "com.lastpass.lastpassforsafari"]),
    KnownExtension(id: "bfogiafebfohielmmehodmfbbebbbpei", name: "Keeper", assetName: "keeper", site: "keepersecurity.com",
                   appBundleIDs: ["com.keepersecurity.passwordmanager", "com.callpod.keepermac.lite"]),
    KnownExtension(id: "nngceckbapebfimnlniiiahkandclblb", name: "Bitwarden", assetName: "bitwarden", site: "bitwarden.com",
                   appBundleIDs: ["com.bitwarden.desktop"]),
    KnownExtension(id: "ghmbeldphafepmbegfdlkpapadhbakde", name: "Proton Pass", assetName: "proton-pass", site: "proton.me",
                   appBundleIDs: ["me.proton.pass.electron"]),
    KnownExtension(id: "kmcfomidfpdkfieipokbalgegidffkal", name: "Enpass", assetName: "enpass", site: "enpass.io",
                   appBundleIDs: ["in.sinew.Enpass-Desktop.App", "in.sinew.Enpass-Desktop"], appDownload: "https://www.enpass.io/downloads/",
                   listedOnlyWithApp: true),
  ]

  /// More password managers Dew knows by id, kept out of the pickers until installed (Setup's, Settings' and the chooser's
  /// lists offer one only once its extension is in, or it's the default or a pick: `listedPasswordManagers`):
  /// well-used Chrome Web Store managers that work on a Mac. Each is the vendor's own listing,
  /// a password manager first (not a security suite that also keeps passwords), with 20,000 users or more (the store's
  /// counts on 2026-12-04, beside each). Installing one asks at once whether to make it the default, as the pickers' do
  /// (`ExtensionsSystem.handleNewlyInstalledDefaultCandidate`), by its short name (`catalogNames`). Not here: Apple's iCloud
  /// Passwords, which works only where this Mac's helper accepts Dew (`ApplePasswordsHelperRoute`), and Enpass (100K),
  /// which is in `passwordManagers` and listed on a Mac with its app (`listedOnlyWithApp`).
  public static let hiddenPasswordManagers: [KnownExtension] = [
    KnownExtension(id: "eiaeiblijfjekdanodkjadfinkhbfgcd", name: "NordPass", assetName: nil, site: "nordpass.com"), // 10M
    KnownExtension(id: "caljgklbbfbcjjanaijlacgncafpegll", name: "Avira Password Manager", assetName: nil, site: "avira.com"), // 9M
    KnownExtension(id: "admmjipmmciaobhojoghlmleefbicajg", name: "Norton Password Manager", assetName: nil, site: "norton.com"), // 5M
    KnownExtension(id: "oboonakemofpalcgghocfoadofidjkkk", name: "KeePassXC", assetName: nil, site: "keepassxc.org"), // 800K
    KnownExtension(id: "pnlccmojcmeohlpggmfnbbiapkmbliob", name: "RoboForm", assetName: nil, site: "roboform.com"), // 600K
    KnownExtension(id: "didegimhafipceonhjepacocaffmoppf", name: "Passbolt", assetName: nil, site: "passbolt.com"), // 400K
    KnownExtension(id: "igkpcodhieompeloncfnbekccinhapdb", name: "Zoho Vault", assetName: nil, site: "zoho.com"), // 200K
    KnownExtension(id: "gcmahhkjkpigcpfpmdjnbiakmbdegfeh", name: "Bitdefender SecurePass", assetName: nil, site: "bitdefender.com"), // 100K
    KnownExtension(id: "bnfdmghkeppfadphbnkjcicejfepnbfe", name: "Sticky Password", assetName: nil, site: "stickypassword.com"), // 90K
    KnownExtension(id: "ekifnffalhhngejphianpodckfadgala", name: "Avast Password Manager", assetName: nil, site: "avast.com"), // 30K
    KnownExtension(id: "eljmjmgjkbmpmfljlmklcfineebidmlo", name: "Psono", assetName: nil, site: "psono.com"), // 20K
    KnownExtension(id: "njimencmbpfibibelblbbabiffimoajp", name: "Total Password", assetName: nil, site: "totalpassword.com"), // 20K
  ]

  /// Dew's own catalog name for extensions it knows ("Dashlane", not the store name "Dashlane — Password Manager"),
  /// the extension's own name otherwise. These are the extensions the app lists itself (password managers, ad
  /// blockers) and two more whose tiles keep their short names.
  public static let catalogNames: [String: String] = {
    var names: [String: String] = [
      "kbfnbcaeplbcioakkpcpgfkobkghlhen": "Grammarly",
      "eimadpbcbfnmbkopoojfekhnkhdbieeh": "Dark Reader",
    ]
    for known in passwordManagers + hiddenPasswordManagers + adBlockers { names[known.id] = known.name }
    return names
  }()

  public static func displayName(id: String, installedName: String) -> String {
    catalogNames[id] ?? installedName
  }

  public static let adBlockers: [KnownExtension] = [
    KnownExtension(id: recommendedAdBlockerID, name: "uBlock Origin Lite", assetName: "ublock-origin", site: "ublockorigin.com"),
  ]

  /// The built-in choice as earlier builds stored it, read as the current one.
  /// What earlier builds stored for the built-in one (`EarlierNames.builtInExtensionChoice`, by digest) reads as it now.
  public static func normalizedBuiltIn(_ raw: String) -> String {
    EarlierNames.matches(raw, EarlierNames.builtInExtensionChoice) ? builtIn : raw
  }

  /// One of the pickers' password managers (`passwordManagers`).
  public static func isPasswordManager(_ id: String) -> Bool { passwordManagers.contains { $0.id == id } }
  /// Any password manager Dew knows by id: the pickers' and the hidden list (`hiddenPasswordManagers`).
  public static func isKnownPasswordManager(_ id: String) -> Bool {
    isPasswordManager(id) || hiddenPasswordManagers.contains { $0.id == id }
  }
  public static func isAdBlocker(_ id: String) -> Bool { adBlockers.contains { $0.id == id } }
}
