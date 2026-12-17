import CryptoKit
import Foundation

/// Names Dew's earlier builds kept on people's Macs and in what they synced, from the update floor on (`Config/update-floor`:
/// older builds update through that release first, which moved the rest): the one place they're listed. Everything else uses the names now and asks here when it has to know an
/// earlier one: a launch renames what it finds (`EarlierNames.migrate`), and readers take an earlier value as its value now.
///
/// Dew Agent's names from before its rename are known only by their SHA-256 (`digest`): each table maps a name's digest
/// to its name now, and a reader hashes what it finds.
public enum EarlierNames {
  // MARK: Matching by digest

  /// `name`'s SHA-256, in lowercase hex: how the tables below know a name from before Dew Agent's rename.
  /// Kept for the names asked about most (a few hundred ids and keys), so a reader asking again doesn't hash again.
  public static func digest(_ name: String) -> String {
    if !standIns.isEmpty, let digest = standIns[name] { return digest }
    if let known = digests.withLock({ $0[name] }) { return known }
    let hex = Array("0123456789abcdef".utf8)
    var out = [UInt8]()
    out.reserveCapacity(64)
    for byte in SHA256.hash(data: Data(name.utf8)) {
      out.append(hex[Int(byte >> 4)])
      out.append(hex[Int(byte & 0x0f)])
    }
    let digest = String(decoding: out, as: UTF8.self)
    digests.withLock {
      if $0.count >= 4096 { $0.removeAll() }
      $0[name] = digest
    }
    return digest
  }

  private static let digests = DigestCache()

  /// Digests by name, from any thread.
  private final class DigestCache: @unchecked Sendable {
    private let lock = NSLock()
    private var byName: [String: String] = [:]
    func withLock<T>(_ body: (inout [String: String]) -> T) -> T { lock.withLock { body(&byName) } }
  }

  /// Unit tests only: made-up names standing in for earlier ones, each with the digest it stands for, since the earlier
  /// names themselves are spelled nowhere. Empty in the app.
  nonisolated(unsafe) static var standIns: [String: String] = [:]

  /// `name`'s name now in `table` (digest to name now), or nil when it's none of the table's.
  public static func now(_ name: String, in table: [String: String]) -> String? {
    table.isEmpty ? nil : table[digest(name)]
  }

  /// Whether `name` is the one with this digest.
  public static func matches(_ name: String, _ digest: String) -> Bool { Self.digest(name) == digest }

  // MARK: Ids in stored data

  /// Command ids a saved or synced remap, button or step may still name, with their id now (`CommandID.aliases`). Those
  /// renamed with Dew's own name and Dew Agent's are known by their digests (`commandIDsByDigest`).
  public static let commandIDs = pinAndFavoriteCommandIDs
  /// Earlier command ids, by digest, with their id now: Dew's passwords' (`CommandID.viewDewPasswords`) and Set
  /// Up with Dew's (`CommandID.setUpWithDew`), as synced shortcuts, buttons and remaps name them.
  public static let commandIDsByDigest = [
    "96f542a1561f5a7b219151c953d4c21080c7125f8c883269a7236c038eb5aa8b": "viewDewPasswords",
    "10963486007bd06243f0fa418426661b306f471e954678d24841acafd314c1af": "setUpWithDew",
  ]
  /// The incognito hat's earlier name, as earlier workspaces store their icon (`Workspace.isIncognitoIcon`).
  public static let incognitoIcon = "e569909497b68147cb9409361bc0f3b9431eae784d44cb25ed68c4e30c4a7d7c"
  /// Extensions' built-in choice (password manager, ad blocker) as earlier builds saved it (`ExtensionSettings`).
  public static let builtInExtensionChoice = "9a01d681973e3a2dd08eb67760407b185719a969f7491143200c5889ea1a4889"
  /// The key an earlier build added to the native messaging hosts' manifests it copied (`NativeMessagingHosts`).
  public static let nativeHostImportedFromKey = "6227cc4c8e1b5ddec41fcdc06016d18092ae4f1e9afba91eb89d1b9d4a082a08"

  // MARK: Dew Agent's id and name before its rename

  /// Dew Agent's id: the synced AI settings record's (`LiveSyncRecords.dewAgentID` now), a thread's kind and title source
  /// (`AgentThread.Kind.dewAgent`, `AgentThread.TitleSource.dewAgent`), its button's token (`ButtonLayout.BuiltIn.dewAgent`),
  /// a drawn symbol's maker (`DrawnSymbol.agentMaker`) and its saved answers' agent (`AgentIdentity.dewAgentKey`).
  public static let agentID = "7e08a28a7ea5204da84c0370ff8a5940b38128aadb6154d211fb264e0a3d6ff8"
  /// Dew Agent's name, as its threads were saved with it (`AgentThread.ownAgentName` now).
  public static let agentName = "cc89ae63417e42858f4386e1d566f1fb1fd15c269defc4d6a19d3400628c43cc"

  // MARK: Dew Agent's things this build moves (the AI switches at launch: `EarlierNames.migrate`; the seals)

  /// The AI switches' keys, in the account's settings and as fields of the synced Dew Agent settings record before sync
  /// format 2 (`AIFeature.key` now).
  public static let agentSwitches = [
    "7bfa56e74e8afdaa18eacd96bf611b47f367e2b174258750d55bf1fa18e93b76": "dewAgentChat",
    "c33400cbafc2767c7af6e46964477b715e6bc2858bc4e5a0f6dd822718ca9d47": "dewAgentVoice",
    "6fcac779cd05d71102e9b2e62513cbe1072273086d599c8e4bdfe8ff570f97c8": "dewAgentFiles",
    "18507f2e15d4066f1bf7e05949554b8d7db25190bb7ad756d3addbf7da0d06e0": "dewAgentAgents",
    "bd23fd63963c9bb6b87d01c4bac37e55421008f036d16e2fffa1e84154531380": "dewAgentSummaries",
    "cbffb044e2a6c052b6d2d01476676b03c38bd0aa1bc12183cb0508b0425f4d56": "dewAgentRewrite",
  ]
  /// Auto mode's seals' tokens (`DewAgentAutoModeSeal`): each earlier token's name by its digest, with the seal it is now.
  /// Its purpose then, part of its digest, is that name in camel case (`DewAgentAutoModeSeal.move`).
  public static let seals: [String: DewAgentAutoModeSeal.Name] = [
    "16980e33d59c3fb5ffecd90d07b699c1f4059e8a8622900c62f2bb26f7dce3f9": .autoMode,
    "deaaa93b170317fbec2b4a47995278d8549a714993ceda30a5b0e036964140d0": .agentHub,
    "f76ea17dde71608c4c2fb00f7f3905f8690de5ced5c93a26d77e91ccaa884c05": .signIns,
    "bc85f33fc248d97839e679fda803ecffb317b79decde9645d46c0c33e3d165d1": .sites,
  ]

  // MARK: The Mac's database (`AppDatabase`)

  /// Dew Agent's report column on pages and favorites before `v32-dew-agent-names` (`dewAgentReport` now).
  public static let agentReportColumn = "466c92c0bc4338bfdc1a4564929e21875cf457bbd89579ff2b5ec32ed50349ac"
  /// Dew Agent's run journals' table before `v32-dew-agent-names` (`AgentTables.runJournal` now).
  public static let agentRunJournalTable = "8a3d8c5ce66d40aae5e31814dfdfc427599b0462ad34d636c0750895d6d0d26d"
  /// Migrations an earlier build applied under the ids they had, with their ids now (`AppDatabase.adoptEarlierMigrationIDs`).
  public static let migrationIDs = [
    "16bf86cbc7ed00c8338ec4c0c63a09925d5bf307f1ef41cc2d7c2ba7a6028902": "v2-dew-agent-reports",
    "b7bd09617cc7d54553d79c878dd7731b19850cf1eafc07cb42cfa0bc9dc2db5c": "v11-dew-agent-reports-v1c",
    "9a560cd13f1894ecbc61ae838332bdcbb256955f9cdce50270d80cb01f9469a2": "v25-dew-agent-run-journal",
  ]

  // MARK: Favorites and pinned pages

  // Until sync format 1, pinned pages were "locked" and favorites "applets" in what Dew stored and synced.

  /// The command ids, with their id now (in `commandIDs`).
  public static let pinAndFavoriteCommandIDs: [String: String] = [
    "lockMainPage": "pinMainPage", "unlockMainPage": "unpinMainPage", "toggleLockPage": "togglePinPage",
    "lockSidePage": "pinSidePage", "unlockSidePage": "unpinSidePage", "editLockedUrl": "editPinnedUrl",
    "editSideLockedUrl": "editSidePinnedUrl", "goBackToMainLockedUrl": "goBackToMainPinnedUrl",
    "goBackToSideLockedUrl": "goBackToSidePinnedUrl", "pinPageAsApplet": "addPageToFavorites", "unpinApplet": "unfavorite",
    "addApplet": "addFavorite",
  ].merging((0..<20).map { ("goToApplet\($0)", "goToFavorite\($0)") }) { now, _ in now }
  /// The live sync collection of favorites (`LiveSyncRecords.favorite` now).
  public static let favoriteCollection = "applet"
  /// Fields of synced records: a page's, folder's or favorite's pin, and the account's settings (`LiveSyncNames`).
  public static let pinFields = ["locked": "pinned", "lockedUrl": "pinnedUrl"]
  public static let settingFields = ["orderedLockedTabList": "orderedPinnedTabList", "peekAppletLinks": "peekFavoriteLinks",
                                     "peekLockedPageLinks": "peekPinnedPageLinks"]
  /// The database's favorites table and the pin's columns, before `v35-favorite-and-pinned-names`.
  public static let favoriteTable = "applet"
  public static let pinColumns = ["locked": "pinned", "lockedURL": "pinnedURL"]
  /// Settings as `dew settings` named them (`DewSettings`), with their name now.
  public static let settingNames = ["locked-pages-first": "pinned-pages-first", "peek-applet-links": "peek-favorite-links",
                                    "peek-locked-page-links": "peek-pinned-page-links"]
}
