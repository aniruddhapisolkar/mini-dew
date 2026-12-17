import Foundation
import Observation
import os

/// Where an installed extension is active (old manager sections).
public enum ExtensionScope: Equatable, Hashable, Sendable {
  case global
  case workspace(UUID)
  case disabled
}

/// Title-row cluster layout (its compact rule).
public struct ExtensionTitleRowLayout: Equatable, Sendable {
  /// ⋮ overflow menu instead of the gear.
  public var showsMenu: Bool
  /// Pinned icons shown inline (the first `inlineCount` of the pinned list, drawn right-to-left).
  public var inlineCount: Int
  /// Pinned extensions only reachable from the ⋮ menu.
  public var overflowCount: Int

  public static let gearWidth: Double = 32

  public static func make(rowWidth: Double, pinnedCount: Int) -> ExtensionTitleRowLayout {
    let isSmall = rowWidth < 220 - Double(3 - min(pinnedCount, 3)) * gearWidth
    let showsMenu = (isSmall && pinnedCount >= 1) || pinnedCount > 3
    let inline = isSmall ? 0 : min(pinnedCount, 3)
    return ExtensionTitleRowLayout(showsMenu: showsMenu, inlineCount: inline, overflowCount: pinnedCount - inline)
  }
}

/// The workspace's extensions at the trailing edge of the main page's controls (`ExtensionPillCluster`):
/// `[ghost] [pinned (up to 3, newest leftmost, oldest nearest puzzle)] [puzzle]`. The persistent puzzle sits at the
/// trailing end whenever extensions are installed and does not consume one of the 3 pinned slots; unpinned and folded
/// popups anchor to the puzzle so opening them never shifts the bar.
public struct ExtensionPillLayout: Equatable, Sendable {
  /// Shown as icons, right to left from the trailing puzzle: the first pinned sits nearest the puzzle so pinning or
  /// folding newest-first at the outer left edge never shifts surviving pins.
  public var inline: [String]
  /// Pinned ids folded past `inline` into the puzzle's popover (in pin order).
  public var hidden: [String]
  /// Whether the trailing puzzle piece shows (true whenever any extension is installed).
  public var showPuzzle: Bool
  /// Legacy open-unpinned slot (nil while the persistent puzzle anchors unpinned popups).
  public var temporary: String?
  /// A just-installed extension's grayed icon, which the "New extension!" popover points at: leftmost, so it moves nothing.
  public var ghost: String?

  public static let maxPlaces = 3

  /// Slots the cluster makes room for: inline pinned icons, the trailing puzzle (when shown), temporary (if any), and ghost.
  public var places: Int { inline.count + (showPuzzle ? 1 : 0) + (temporary == nil ? 0 : 1) + (ghost == nil ? 0 : 1) }

  public init(pinned: [String], open: String?, newlyInstalled: String?, maxInline: Int = Self.maxPlaces, hasInstalled: Bool? = nil) {
    let show = hasInstalled ?? (!pinned.isEmpty || open != nil || newlyInstalled != nil)
    showPuzzle = show
    let limit = max(0, min(maxInline, Self.maxPlaces))
    inline = Array(pinned.prefix(limit))
    hidden = Array(pinned.dropFirst(limit))
    temporary = show ? nil : open.flatMap { pinned.contains($0) ? nil : $0 }
    ghost = newlyInstalled.flatMap { pinned.contains($0) || $0 == open ? nil : $0 }
  }
}

/// Activation / pin model over the engine's installed extensions.
@MainActor
@Observable
public final class ExtensionsModel {
  @ObservationIgnored public let controller: any ExtensionsController
  @ObservationIgnored private let persistence: any ExtensionSettingsPersistence
  /// An extension uninstalled (here, or from another Mac), or gone from Chrome's list otherwise: the app forgets what it
  /// kept for it (its camera and microphone row).
  @ObservationIgnored public var onUninstalled: (String) -> Void = { _ in }
  public private(set) var installed: [ExtensionInfo] = [] { didSet { revision &+= 1 } }
  /// Goes up with every change to `installed` or `settings` (an install, an update, Chrome turning one off, a scope or
  /// pin change, a synced change): what was worked out from them before is current while it's unchanged.
  @ObservationIgnored public private(set) var revision = 0
  /// `controller.isInstalledListCurrent` as of the last `reloadInstalled()`, observable: until the engine's first listing
  /// after launch (and after a failed one) `installed` is empty, not "nothing installed", so views say nothing about it.
  public private(set) var isInstalledListCurrent = false

  /// Names as Dew shows them (the catalog name for known extensions).
  static func withDisplayNames(_ infos: [ExtensionInfo]) -> [ExtensionInfo] {
    infos.map { info in
      var info = info
      info.name = ExtensionDefaults.displayName(id: info.id, installedName: info.name)
      return info
    }
  }
  public private(set) var settings: ExtensionSettings { didSet { revision &+= 1 } }
  /// Extension just installed through Dew: drives the "New extension!" pin popover.
  public var newlyInstalledID: String?
  /// Scope chosen in the install prompt, applied when the extension shows up in `installed`.
  @ObservationIgnored private var pendingScopes: [String: ExtensionScope] = [:]
  /// A password manager / ad blocker picked as the default and waiting for its install (`pickDefault`). Kept in the
  /// settings: an install that didn't finish is tried again at the next launch (`DefaultExtensionInstalls`).
  public private(set) var pendingDefaults: [ExtensionDefaultKind: String] {
    get {
      var picks: [ExtensionDefaultKind: String] = [:]
      for (key, id) in settings.pendingDefaults { if let kind = ExtensionDefaultKind(rawValue: key) { picks[kind] = id } }
      return picks
    }
    set { settings.pendingDefaults = Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.rawValue, $0.value) }) }
  }
  /// Installs Dew runs by itself for a pick (`beginSilentInstall`), by extension id: the kind and the pick they're for
  /// (`ExtensionDefaults.builtIn` for Dew's own ad blocker, else the id).
  @ObservationIgnored private var silentInstalls: [String: (kind: ExtensionDefaultKind, pick: String)] = [:]
  /// Silent installs whose pick moved on before they landed: they land off, and Dew uninstalls them (it put them there,
  /// unasked, and they weren't there before).
  @ObservationIgnored private var withdrawnInstalls: Set<String> = []
  /// The uninstall of withdrawn installs that landed (tests wait on it).
  public private(set) var withdrawnUninstall: Task<Void, Never>?
  /// Withdrawn installs that landed, while Dew uninstalls them: still listed, but on their way out. Picked again
  /// meanwhile, one waits for its install like any pick not installed (`pickDefault`), and the app installs it again
  /// once it's gone (`withdrawnRemoval`), so the pick never falls back to Dew's own when the uninstall ends.
  @ObservationIgnored private var withdrawnRemovals: [String: Task<Void, Never>] = [:]
  /// Tests: awaited before a withdrawn install's uninstall starts, to pick while it's on its way out.
  @ObservationIgnored public var beforeWithdrawnUninstall: (@MainActor () async -> Void)?
  /// None's uninstall of uBlock Origin Lite while it runs (`pickDefault`).
  public private(set) var adBlockerRemoval: Task<Void, Never>?
  /// An import is installing uBlock Origin Lite turned on (`importBrings`) and it isn't in yet: Dew's own ad blocker waits
  /// for that copy, which comes with the person's settings, rather than installing one beside it.
  @ObservationIgnored public private(set) var adBlockerComesWithImport = false
  /// `importBrings` turned the ad blocker from None to Dew's own for that copy: None again if it doesn't come.
  @ObservationIgnored private var adBlockerOnForImport = false
  /// Whether this run checked the saved defaults against Chrome's list (`reloadInstalled`).
  @ObservationIgnored private var checkedSavedDefaults = false
  /// Expected installs that don't become `newlyInstalledID` (an import's: no "New extension!" popover for each).
  @ObservationIgnored private var quietInstalls: Set<String> = []
  /// Apply workspace scoping to Chrome's enable state (a faithful mapping).
  @ObservationIgnored public var mapsWorkspaceScopeToChrome = true
  /// Called after every settings change (scope, pins, defaults) — e.g. to re-sync separate-cookies workspaces.
  @ObservationIgnored public var onSettingsChange: (@MainActor () -> Void)?
  /// Live sync brought extensions this Mac doesn't have (`syncedInstallsWanted`): the app installs them, quietly
  /// (`ExtensionsSystem.installSyncedExtensions`).
  @ObservationIgnored public var onSyncedInstallsWanted: (@MainActor () -> Void)?
  /// Live sync brought another default password manager / ad blocker: the app picks it as Settings would (installing
  /// one that isn't here, `ExtensionsSystem.takeSyncedDefault`). Unset (tests), `pickDefault` alone.
  @ObservationIgnored public var onSyncedDefault: (@MainActor (String, ExtensionDefaultKind) -> Void)?
  /// Extensions another Mac uninstalled, on their way out here: not taken back into the account meanwhile.
  @ObservationIgnored private var syncedRemovals: Set<String> = []
  /// The uninstalls another Mac's brought, one after another (tests wait on it).
  @ObservationIgnored public private(set) var syncedUninstall: Task<Void, Never>?
  /// Another Mac's uninstalls tried this run (one refused waits for the next launch).
  @ObservationIgnored private var triedUninstalls: Set<String> = []
  /// Another Mac's uninstalls under way in Chrome. Not cleared by the account taking the extension back meanwhile
  /// (`takeSynced`): its going then isn't this Mac's uninstall, so no removal goes up, and it installs again.
  @ObservationIgnored private var uninstallsRunning: Set<String> = []
  /// `extensions.json` wasn't there (or couldn't be read) at launch: live sync takes the account's defaults again
  /// (`LiveSyncService`), rather than sending the starting ones over them. Cleared once it has.
  @ObservationIgnored public private(set) var startedWithoutSettings = false
  /// The engine's profile was lost and the defaults wait for their extensions again (`keepDefaultsOfLostProfile`): the
  /// app installs them.
  @ObservationIgnored public var onDefaultsWaiting: (@MainActor () -> Void)?

  public init(controller: any ExtensionsController, persistence: any ExtensionSettingsPersistence) {
    self.controller = controller
    self.persistence = persistence
    let loaded = persistence.load()
    self.settings = loaded ?? ExtensionSettings()
    startedWithoutSettings = loaded == nil
    stampLegacyPins()
    reloadInstalled()
  }

  /// Pins from before `pinStamps` was kept get theirs now, in their lists' order (everywhere's, then each workspace's), so
  /// a synced record that rewrites the lists never reorders them. Saved with the next change.
  private func stampLegacyPins() {
    var next = (settings.pinStamps.values.max() ?? 0) + 1
    let scoped = [("*", settings.globalPinnedIDs)] + settings.workspacePinnedIDs.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    for (scope, ids) in scoped {
      for id in ids where settings.pinStamps["\(scope)/\(id)"] == nil {
        settings.pinStamps["\(scope)/\(id)"] = next
        next += 1
      }
    }
  }

  /// Live sync took the account's defaults in after a launch without `extensions.json`.
  public func tookAccountDefaults() { startedWithoutSettings = false }

  private func save() {
    refreshAccount()
    persistence.save(settings)
    onSettingsChange?()
    noteAgentDebugOpened()
  }

  /// The extensions agents could debug went down (turned off, chosen as the password manager, no longer unpacked,
  /// gone): the app ends what an agent may still hold of them (every `dew cdp` connection). One place for every way.
  @ObservationIgnored public var onAgentDebugNarrowed: (@MainActor () -> Void)?
  @ObservationIgnored private var lastAgentDebugOpened: Set<String> = []

  private func noteAgentDebugOpened() {
    let now = agentDebugOpened
    defer { lastAgentDebugOpened = now }
    if !lastAgentDebugOpened.subtracting(now).isEmpty { onAgentDebugNarrowed?() }
  }

  /// Re-reads `controller.installed` (call from `controller.onChange`).
  public func reloadInstalled() {
    installed = Self.withDisplayNames(controller.installed)
    isInstalledListCurrent = controller.isInstalledListCurrent
    var changed = false
    var withdrawn: [String] = []
    for info in installed where !settings.knownIDs.contains(info.id) {
      settings.knownIDs.append(info.id)
      changed = true
      if info.id == ExtensionDefaults.recommendedAdBlockerID {
        adBlockerComesWithImport = false
        adBlockerOnForImport = false
      }
      // An import's uBlock Origin Lite landing while the ad blocker is None (switched off in Setup while the import
      // downloaded, say): None holds, as for a copy that was there first (`removeDewAdBlocker`). The person's own Add
      // (announced) stays. (None from before an import that brings it turned on isn't None by now: `importBrings`.)
      let importedAfterNone = info.id == ExtensionDefaults.recommendedAdBlockerID && settings.defaultAdBlocker == ExtensionDefaults.off
        && pendingScopes[info.id] != nil && quietInstalls.contains(info.id)
      if withdrawnInstalls.remove(info.id) != nil || importedAfterNone {
        // Its pick moved on while it installed: it lands off, and goes.
        silentInstalls[info.id] = nil
        pendingScopes[info.id] = nil
        quietInstalls.remove(info.id)
        apply(.disabled, to: info.id)
        withdrawn.append(info.id)
        continue
      }
      silentInstalls[info.id] = nil
      if let scope = pendingScopes.removeValue(forKey: info.id) {
        apply(scope, to: info.id)
        if quietInstalls.remove(info.id) == nil { newlyInstalledID = info.id }
        if awaitedSigmaOSPlaces.ids.contains(info.id) { placeArrivedSigmaOS(info.id) }
      } else if let synced = settings.account[info.id], !info.isUnpacked {
        // The account's (another Mac's install, or this Mac's own back after its engine profile went): where it's on
        // and pinned there.
        place(info.id, as: synced)
      } else if info.isEnabled, scope(of: info.id, in: nil) == .disabled {
        // Installed outside Dew (first launch, import, engine default flow): active everywhere.
        settings.globalActiveIDs.append(info.id)
      }
      // Picked as the default before it was installed (this run or an earlier one): it takes over now.
      for (kind, id) in pendingDefaults where id == info.id {
        setDefault(id, kind: kind)
        pendingDefaults[kind] = nil
      }
    }
    if !withdrawn.isEmpty {
      let removal = Task { [weak self] in
        await self?.beforeWithdrawnUninstall?()
        for id in withdrawn {
          try? await self?.uninstall(id)
          self?.withdrawnRemovals[id] = nil
        }
      }
      withdrawnUninstall = removal
      for id in withdrawn { withdrawnRemovals[id] = removal }
    }
    // Uninstalled extensions leave every list, judged on Chrome's list only: before the engine's first listing (the
    // model starts at launch with an empty list) and after a failed one, every pin and scope was dropped and saved,
    // so restarts lost them.
    guard controller.isInstalledListCurrent else {
      if changed { save() }
      noteAgentDebugOpened()
      return
    }
    let ids = Set(installed.map(\.id))
    let before = settings
    // A default removed outside Dew (dew://extensions) hands back to Dew's own, as `uninstall` does; a pick not
    // installed yet (never known) waits for its install.
    let gone = Set(settings.knownIDs.filter { !ids.contains($0) })
    let lostProfile = noteAccountChanges(gone: gone)
    if lostProfile { keepDefaultsOfLostProfile(gone: gone) }
    // Gone from Chrome's list between two good listings (removed outside Dew, or by itself): its row goes, as with
    // Dew's Uninstall. Not when the whole profile was lost: those install again.
    if !lostProfile { for id in gone.sorted() { onUninstalled(id) } }
    // Once a run: a saved default that's neither installed nor waiting for its install hands back to Dew's own. Earlier
    // builds saved a pick before its install, so a declined or abandoned one stayed the default: no password manager at
    // all. An installed but disabled one stays.
    if !checkedSavedDefaults {
      checkedSavedDefaults = true
      func neverInstalled(_ id: String, _ kind: ExtensionDefaultKind) -> Bool {
        id != ExtensionDefaults.builtIn && id != ExtensionDefaults.off && !ids.contains(id) && pendingDefaults[kind] != id
      }
      if neverInstalled(settings.defaultPasswordManager, .passwordManager) {
        settings.defaultPasswordManager = ExtensionDefaults.builtIn
      }
      if neverInstalled(settings.defaultAdBlocker, .adBlocker) { settings.defaultAdBlocker = ExtensionDefaults.builtIn }
    }
    if gone.contains(settings.defaultPasswordManager) { settings.defaultPasswordManager = ExtensionDefaults.builtIn }
    if gone.contains(settings.defaultAdBlocker) {
      // Dew's own (uBlock Origin Lite) removed: ads show, as after Dew's Uninstall (Dew's own would install it again).
      settings.defaultAdBlocker = settings.defaultAdBlocker == ExtensionDefaults.recommendedAdBlockerID ? ExtensionDefaults.off : ExtensionDefaults.builtIn
    }
    // An uninstalled extension is forgotten too: installed again, it's a new install (the prompt's choice applies;
    // otherwise a reinstalled extension would keep no scope at all and reach no workspace, nor any other profile).
    settings.knownIDs.removeAll { !ids.contains($0) }
    settings.globalActiveIDs.removeAll { !ids.contains($0) }
    settings.globalPinnedIDs.removeAll { !ids.contains($0) }
    for key in settings.workspaceActiveIDs.keys { settings.workspaceActiveIDs[key]?.removeAll { !ids.contains($0) } }
    for key in settings.workspacePinnedIDs.keys { settings.workspacePinnedIDs[key]?.removeAll { !ids.contains($0) } }
    // Let agents debug goes off for one that went, or stopped being one the person may open (no longer unpacked).
    let debuggable = AgentDebugExtensions.eligible(installed: installed, chosenPasswordManager: settings.defaultPasswordManager)
    settings.agentDebugIDs.removeAll { !debuggable.contains($0) }
    if changed || before != settings { save() }
    noteAgentDebugOpened()
    if lostProfile {
      onDefaultsWaiting?()
      onSyncedInstallsWanted?()
    }
  }

  public func info(_ id: String) -> ExtensionInfo? { installed.first { $0.id == id } }

  // MARK: Let agents debug (`AgentDebugExtensions`)

  /// The extensions agents may debug now (`ExtensionFrames`' `opened`): turned on, installed, and still eligible.
  public var agentDebugOpened: Set<String> {
    AgentDebugExtensions.opened(settings.agentDebugIDs, installed: installed, chosenPasswordManager: settings.defaultPasswordManager)
  }

  /// The ones the person could turn on, on or not (a refusal at one says where).
  public var agentDebugEligible: Set<String> {
    AgentDebugExtensions.eligible(installed: installed, chosenPasswordManager: settings.defaultPasswordManager)
  }

  public func canLetAgentsDebug(_ id: String) -> Bool { agentDebugEligible.contains(id) }

  public func letsAgentsDebug(_ id: String) -> Bool { agentDebugOpened.contains(id) }

  /// The person's menu item (the caller refuses an agent's click first). Only an eligible extension goes on.
  public func setLetsAgentsDebug(_ id: String, _ on: Bool) {
    if on {
      guard canLetAgentsDebug(id), !settings.agentDebugIDs.contains(id) else { return }
      settings.agentDebugIDs.append(id)
    } else {
      guard settings.agentDebugIDs.contains(id) else { return }
      settings.agentDebugIDs.removeAll { $0 == id }
    }
    save()
  }

  // MARK: The account's extensions (live sync)

  /// Whether an installed extension goes with the account (`webext` records): one from the Web Store, not unpacked, and
  /// not a known ad blocker (the ad blocker choice decides those, `extdefaults`). Chrome's own "from the store" location
  /// isn't in the engine's list: an install that isn't unpacked came from the store (the engine installs no other CRX).
  public nonisolated static func syncs(_ info: ExtensionInfo) -> Bool { !info.isUnpacked && syncs(id: info.id) }

  public nonisolated static func syncs(id: String) -> Bool { ExtensionDefaults.isWebStoreID(id) && !ExtensionDefaults.isAdBlocker(id) }

  /// The account's extensions as live sync's records carry them: every one of `settings.account`, but one this Mac has
  /// unpacked under the same id (its folder's path gave it a store-shaped id: never sent, never taken).
  public var syncedExtensions: [String: SyncedExtension] {
    settings.account.filter { id, _ in Self.syncs(id: id) && info(id)?.isUnpacked != true }
  }

  /// The account's extensions this Mac hasn't got: what the app installs (`onSyncedInstallsWanted`). Not one whose install
  /// can't succeed here (until its record changes), nor a default's pick waiting for its own install.
  public var syncedInstallsWanted: [String] {
    guard isInstalledListCurrent else { return [] }
    let waiting = Set(pendingDefaults.values)
    return syncedExtensions.filter { id, synced in info(id) == nil && !synced.wontInstall && !waiting.contains(id) }.keys.sorted()
  }

  /// Its install can't succeed here (not on the store, Chrome refused it): not tried again until its record changes.
  public func markWontInstall(_ id: String) {
    guard settings.account[id]?.wontInstall == false else { return }
    settings.account[id]?.wontInstall = true
    save()
  }

  /// Another Mac's record of an extension, whole (its fields merged over this Mac's by live sync, this Mac's places in
  /// workspaces it keeps unsynced included): it's the account's, placed as it says here when it's installed, else kept
  /// until it lands (`onSyncedInstallsWanted` installs it). Returns false when the place here isn't the record's `on`
  /// (held, not sent back over the account's): the default password manager / ad blocker stays on everywhere
  /// (`activateDefaultsEverywhere`), a private workspace's place stays, and an extension on only in workspaces this Mac
  /// can't see is off here. One unpacked here isn't taken.
  @discardableResult
  public func takeSynced(_ id: String, _ synced: SyncedExtension) -> Bool {
    guard Self.syncs(id: id), info(id)?.isUnpacked != true else { return true }
    syncedRemovals.remove(id)
    forgetRemoval(id)
    // The account has it again (installed again on another Mac): an uninstall of it still waiting here is dropped, or
    // the next launch would uninstall it (its data with it) and install it again.
    settings.pendingUninstalls.removeAll { $0 == id }
    var synced = synced
    synced.wontInstall = false
    settings.account[id] = synced
    var taken = true
    if info(id) != nil {
      var placed = synced
      if isDefault(id), synced.on != .everywhere {
        placed.on = .everywhere
      }
      place(id, as: placed)
      taken = placement(of: id).on == synced.on
    }
    save()
    if info(id) == nil { onSyncedInstallsWanted?() }
    return taken
  }

  /// Another Mac uninstalled it: it leaves the account here, and Chrome. `union` (this Mac joining the account): one
  /// installed here stays, and goes up again (a new Mac's extensions join the account's, over an uninstall elsewhere):
  /// returns true then. An uninstall that doesn't go through here (Chrome refused, the data closed, Dew quit) is kept
  /// (`pendingUninstalls`) and tried again at the next launch; the extension isn't taken back into the account meanwhile.
  @discardableResult
  public func takeSyncedRemoval(_ id: String, union: Bool) -> Bool {
    guard Self.syncs(id: id), info(id)?.isUnpacked != true else { return false }
    if union, info(id) != nil { return true }
    let had = settings.account.removeValue(forKey: id) != nil
    forgetRemoval(id)
    guard info(id) != nil else {
      if had { save() }
      return false
    }
    if !settings.pendingUninstalls.contains(id) { settings.pendingUninstalls.append(id) }
    save()
    uninstallForAnotherMac(id)
    return false
  }

  /// Another Mac's uninstall, here: after the ones before it. Done, it's forgotten; refused, it waits for the next launch.
  private func uninstallForAnotherMac(_ id: String) {
    guard !syncedRemovals.contains(id) else { return }
    syncedRemovals.insert(id)
    triedUninstalls.insert(id)
    let earlier = syncedUninstall
    syncedUninstall = Task { [weak self] in
      await earlier?.value
      guard let self else { return }
      // The account took it back meanwhile (`takeSynced`): it stays.
      guard settings.pendingUninstalls.contains(id) else {
        syncedRemovals.remove(id)
        return
      }
      uninstallsRunning.insert(id)
      do {
        try await uninstall(id)
      } catch {
        Self.log.error("extensions: couldn't uninstall \(id, privacy: .public) as another Mac did: \(String(describing: error), privacy: .public)")
      }
      uninstallsRunning.remove(id)
      syncedRemovals.remove(id)
      if info(id) == nil, settings.pendingUninstalls.contains(id) {
        settings.pendingUninstalls.removeAll { $0 == id }
        save()
      }
      // The account took it back while Chrome uninstalled it: it installs again.
      if info(id) == nil, settings.account[id] != nil { onSyncedInstallsWanted?() }
    }
  }

  /// The removals the server has (its row deleted, or it never had one): forgotten.
  public func forgetRemovals(_ ids: Set<String>) {
    guard !ids.isDisjoint(with: settings.removedHere) else { return }
    settings.removedHere.removeAll { ids.contains($0) }
    save()
  }

  private func forgetRemoval(_ id: String) {
    settings.removedHere.removeAll { $0 == id }
  }

  /// The default password manager / ad blocker as live sync carries it (`extdefaults`): the pick, the one waiting for
  /// its install included (so a Mac installing the account's pick never sends its old one back over it). Dew's own ad
  /// blocker is "dew" whether uBlock Origin Lite is in yet or not. Nil: this Mac's own (an unpacked extension), not sent.
  public func syncedDefault(_ kind: ExtensionDefaultKind) -> String? {
    let pick: String
    switch kind {
    case .passwordManager: pick = pendingDefaults[kind] ?? settings.defaultPasswordManager
    case .adBlocker: pick = pendingDefaults[kind] ?? settings.defaultAdBlocker
    }
    if kind == .adBlocker, pick == ExtensionDefaults.recommendedAdBlockerID { return ExtensionDefaults.builtIn }
    if info(pick)?.isUnpacked == true { return nil }
    return pick
  }

  /// Another Mac's default: picked here as Settings picks it (`onSyncedDefault`). A value that isn't "dew", "off" or a
  /// Web Store id isn't taken.
  public func takeSyncedDefault(_ value: String, kind: ExtensionDefaultKind) {
    guard value != syncedDefault(kind) else { return }
    guard value == ExtensionDefaults.builtIn || value == ExtensionDefaults.off || ExtensionDefaults.isWebStoreID(value) else { return }
    if let onSyncedDefault { onSyncedDefault(value, kind) } else { pickDefault(value, kind: kind) }
  }

  /// Where an extension is on and pinned, as the account has it (main's scopes: everywhere, some workspaces, off). A place
  /// in a workspace this Mac keeps unsynced (in `synced.workspaces` whatever its `on`) stays: alongside everywhere it
  /// waits in that workspace's list (everywhere decides while it lasts), and off leaves it on there alone.
  private func place(_ id: String, as synced: SyncedExtension) {
    let pinnedBefore = pinnedScopes(id)
    defer {
      // Its pins' order (`pinStamps`): a place it's newly pinned in puts it last there, one it left forgets it; where it
      // stays pinned it keeps its place (a replayed record moves nothing).
      let pinnedNow = pinnedScopes(id)
      for scope in pinnedBefore.subtracting(pinnedNow) { settings.pinStamps["\(scope)/\(id)"] = nil }
      for scope in pinnedNow.subtracting(pinnedBefore) { settings.pinStamps["\(scope)/\(id)"] = (settings.pinStamps.values.max() ?? 0) + 1 }
    }
    settings.globalActiveIDs.removeAll { $0 == id }
    settings.globalPinnedIDs.removeAll { $0 == id }
    for key in settings.workspaceActiveIDs.keys { settings.workspaceActiveIDs[key]?.removeAll { $0 == id } }
    for key in settings.workspacePinnedIDs.keys { settings.workspacePinnedIDs[key]?.removeAll { $0 == id } }
    if synced.on == .everywhere {
      settings.globalActiveIDs.append(id)
      if synced.pinned { settings.globalPinnedIDs.append(id) }
    }
    for (workspace, pinned) in synced.workspaces.sorted(by: { $0.key < $1.key }) {
      settings.workspaceActiveIDs[workspace, default: []].append(id)
      if pinned { settings.workspacePinnedIDs[workspace, default: []].append(id) }
    }
  }

  /// An installed extension's place, from its lists (the workspaces it's in kept beside everywhere: `place`).
  private func placement(of id: String) -> SyncedExtension {
    let name = info(id)?.name ?? settings.account[id]?.name ?? ""
    var workspaces: [String: Bool] = [:]
    for (workspace, ids) in settings.workspaceActiveIDs where ids.contains(id) {
      workspaces[workspace] = settings.workspacePinnedIDs[workspace]?.contains(id) == true
    }
    if settings.globalActiveIDs.contains(id) {
      return SyncedExtension(name: name, on: .everywhere, pinned: settings.globalPinnedIDs.contains(id), workspaces: workspaces)
    }
    return SyncedExtension(name: name, on: workspaces.isEmpty ? .off : .workspaces, workspaces: workspaces)
  }

  /// The account's installed extensions keep their place up to date (what live sync sends), once Chrome's list is in.
  private func refreshAccount() {
    guard isInstalledListCurrent else { return }
    for id in settings.account.keys where info(id).map({ Self.syncs($0) }) == true {
      let place = placement(of: id)
      if settings.account[id] != place { settings.account[id] = place }
    }
  }

  /// Chrome's list is in: a new install that syncs joins the account (this Mac's own, or one installed before this
  /// build: live sync sends it), and one that's gone leaves it (uninstalled here: dew://extensions's Remove, or Dew's
  /// Uninstall), noted for live sync's delete (`removedHere`). Unless every extension Dew knew went at once: that's the
  /// engine's profile lost (wiped, reset), not the person's uninstalls, so they stay the account's and install again.
  /// Another Mac's uninstall waiting here isn't taken back in; one refused earlier is tried again, once a launch.
  /// Returns whether the profile was lost.
  private func noteAccountChanges(gone: Set<String>) -> Bool {
    let waiting = Set(settings.pendingUninstalls)
    for info in installed where Self.syncs(info) && settings.account[info.id] == nil && !syncedRemovals.contains(info.id)
      && !waiting.contains(info.id) {
      settings.account[info.id] = placement(of: info.id)
      forgetRemoval(info.id)
    }
    let ids = Set(installed.map(\.id))
    settings.pendingUninstalls.removeAll { !ids.contains($0) && !syncedRemovals.contains($0) }
    for id in settings.pendingUninstalls where !triedUninstalls.contains(id) { uninstallForAnotherMac(id) }
    let lostProfile = gone.count >= 2 && gone.count == settings.knownIDs.count
    if lostProfile {
      Self.log.error("extensions: all \(gone.count, privacy: .public) known extensions went at once: kept as the account's")
      return true
    }
    // Gone by another Mac's uninstall (the account took it back meanwhile, or not): not this Mac's; one the account has
    // again stays its, and installs again.
    for id in gone where !uninstallsRunning.contains(id) && settings.account.removeValue(forKey: id) != nil && !waiting.contains(id) {
      if !settings.removedHere.contains(id) { settings.removedHere.append(id) }
    }
    return false
  }

  /// The engine's profile was lost: the defaults stay the account's. One whose extension went waits for its install again
  /// (Dew Keychain fills meanwhile, as for a pick), and Dew's own ad blocker (uBlock Origin Lite) is Dew's own again, so
  /// it installs again; neither is sent to the other Macs as a change.
  private func keepDefaultsOfLostProfile(gone: Set<String>) {
    let manager = settings.defaultPasswordManager
    if gone.contains(manager), pendingDefaults[.passwordManager] == nil {
      pendingDefaults[.passwordManager] = manager
      settings.defaultPasswordManager = ExtensionDefaults.builtIn
    }
    let blocker = settings.defaultAdBlocker
    if gone.contains(blocker) {
      if blocker == ExtensionDefaults.recommendedAdBlockerID {
        settings.defaultAdBlocker = ExtensionDefaults.builtIn
      } else if pendingDefaults[.adBlocker] == nil {
        pendingDefaults[.adBlocker] = blocker
        settings.defaultAdBlocker = ExtensionDefaults.builtIn
      }
    }
  }

  // MARK: Queries

  private func key(_ workspace: UUID) -> String { workspace.uuidString }

  public func scope(of id: String, in workspace: UUID?) -> ExtensionScope {
    if settings.globalActiveIDs.contains(id) { return .global }
    if let workspace, settings.workspaceActiveIDs[key(workspace)]?.contains(id) == true { return .workspace(workspace) }
    return .disabled
  }

  public func isActive(_ id: String, in workspace: UUID?) -> Bool { scope(of: id, in: workspace) != .disabled }

  /// `chrome.action.openPopup()` needs no click, so it may show a popup only where nothing of the person's is in the
  /// way, as Chrome shows it only in the window in front with no popup showing: Dew in front, the extension active in
  /// the workspace, the asking page the one in front, and no popup (shown or opening), modal or page question up.
  public func allowsRequestedPopup(_ id: String, in workspace: UUID?, appActive: Bool, pageInFront: Bool,
                                   popupShowing: Bool, popupOpening: Bool, somethingAsked: Bool) -> Bool {
    appActive && pageInFront && isActive(id, in: workspace) && !popupShowing && !popupOpening && !somethingAsked
  }

  /// Old pin rule: globally active → the global pin list; else the workspace's.
  public func isPinned(_ id: String, in workspace: UUID?) -> Bool {
    if settings.globalActiveIDs.contains(id) { return settings.globalPinnedIDs.contains(id) }
    guard let workspace else { return false }
    return settings.workspacePinnedIDs[key(workspace)]?.contains(id) == true
  }

  /// Global ∪ workspace-active, sorted by (pinned, name) — unpinned first, each alphabetical.
  public func activeExtensions(in workspace: UUID?) -> [ExtensionInfo] {
    installed.filter { isActive($0.id, in: workspace) }.sorted { a, b in
      let pa = isPinned(a.id, in: workspace) ? 1 : 0, pb = isPinned(b.id, in: workspace) ? 1 : 0
      return pa != pb ? pa < pb : a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }
  }

  /// Ids a workspace with separate cookies should have in its own profile: global ∪ that workspace's scope.
  public func isolatedProfileExtensionIDs(for workspace: UUID) -> Set<String> {
    Set(installed.map(\.id).filter { isActive($0, in: workspace) })
  }

  /// Ids a profile other than Personal should have (`BrowserProfile`): global ∪ the scope of each of its workspaces; the
  /// global ones alone for a profile no workspace is on (its favorites).
  public func isolatedProfileExtensionIDs(forWorkspaces workspaces: [UUID]) -> Set<String> {
    let scopes: [UUID?] = workspaces.isEmpty ? [nil] : workspaces
    return Set(installed.map(\.id).filter { id in scopes.contains { isActive(id, in: $0) } })
  }

  /// Pinned extensions of a workspace, in the order they were pinned (`ExtensionSettings.pinStamps`), on everywhere or
  /// here alike, so one pinned later goes after the others and never moves them in the top bar. Pins from before the
  /// order was kept come first, in their lists' order.
  public func pinnedExtensions(in workspace: UUID?) -> [ExtensionInfo] {
    let legacy = settings.globalPinnedIDs + (workspace.flatMap { settings.workspacePinnedIDs[key($0)] } ?? [])
    func rank(_ id: String) -> (Int, Int) {
      if let stamp = settings.pinStamps[pinStampKey(id, in: workspace)] { return (1, stamp) }
      return (0, legacy.firstIndex(of: id) ?? .max)
    }
    return activeExtensions(in: workspace).filter { isPinned($0.id, in: workspace) }
      .enumerated().sorted { a, b in
        let ra = rank(a.element.id), rb = rank(b.element.id)
        return ra != rb ? ra < rb : a.offset < b.offset
      }
      .map(\.element)
  }

  /// The places an extension's pins are kept, as `pinStamps` keys them: `*` while it's on and pinned everywhere, and the
  /// workspaces whose own list pins it (kept beside everywhere too, for when everywhere ends).
  private func pinnedScopes(_ id: String) -> Set<String> {
    var scopes = Set(settings.workspacePinnedIDs.filter { $0.value.contains(id) }.map(\.key))
    if settings.globalActiveIDs.contains(id), settings.globalPinnedIDs.contains(id) { scopes.insert("*") }
    return scopes
  }

  /// Where a pin's stamp is kept: `*` for one on everywhere, else the workspace's.
  private func pinStampKey(_ id: String, in workspace: UUID?) -> String {
    let scope = settings.globalActiveIDs.contains(id) ? "*" : workspace.map(key) ?? "*"
    return "\(scope)/\(id)"
  }

  /// Stamps the pin as made now (a new pin goes last); nil drops its stamp.
  private func stampPin(_ id: String, in workspace: UUID?, _ stamp: Int? = nil, drop: Bool = false) {
    let key = pinStampKey(id, in: workspace)
    if drop { settings.pinStamps[key] = nil; return }
    settings.pinStamps[key] = stamp ?? (settings.pinStamps.values.max() ?? 0) + 1
  }

  public func globallyActive() -> [ExtensionInfo] {
    installed.filter { settings.globalActiveIDs.contains($0.id) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  public func workspaceOnlyActive(in workspace: UUID) -> [ExtensionInfo] {
    installed.filter { scope(of: $0.id, in: workspace) == .workspace(workspace) }
      .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  /// Installed extensions active neither globally nor in `workspace`.
  public func disabled(in workspace: UUID?) -> [ExtensionInfo] {
    installed.filter { !isActive($0.id, in: workspace) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  public func isDefault(_ id: String) -> Bool {
    settings.defaultPasswordManager == id || settings.defaultAdBlocker == id
  }

  // MARK: Mutations

  public func setPinned(_ id: String, in workspace: UUID?, pinned: Bool) {
    // Pinned again where it's pinned: nothing moves (a repeated write, a replayed record).
    if pinned != isPinned(id, in: workspace) { stampPin(id, in: workspace, drop: !pinned) }
    if settings.globalActiveIDs.contains(id) {
      settings.globalPinnedIDs.removeAll { $0 == id }
      if pinned { settings.globalPinnedIDs.append(id) }
    } else if let workspace {
      settings.workspacePinnedIDs[key(workspace), default: []].removeAll { $0 == id }
      if pinned { settings.workspacePinnedIDs[key(workspace), default: []].append(id) }
    }
    save()
  }

  /// Manager drag & drop / context menu: moves an extension between sections, preserving its pinned state.
  public func move(_ id: String, to scope: ExtensionScope, from workspace: UUID?) {
    let wasPinned = isPinned(id, in: workspace)
    let stampKey = pinStampKey(id, in: workspace)
    let stamp = settings.pinStamps[stampKey]
    apply(scope, to: id)
    settings.pinStamps[stampKey] = nil
    if scope != .disabled, wasPinned {
      let there = scope.workspaceID ?? workspace
      setPinned(id, in: there, pinned: true)
      // Moved, not pinned anew: it keeps its place among the pins.
      if let stamp { stampPin(id, in: there, stamp) }
    }
    save()
  }

  private func apply(_ scope: ExtensionScope, to id: String) {
    // Leaving a list also unpins there.
    settings.globalActiveIDs.removeAll { $0 == id }
    settings.globalPinnedIDs.removeAll { $0 == id }
    for key in settings.workspaceActiveIDs.keys { settings.workspaceActiveIDs[key]?.removeAll { $0 == id } }
    for key in settings.workspacePinnedIDs.keys { settings.workspacePinnedIDs[key]?.removeAll { $0 == id } }
    switch scope {
    case .global: settings.globalActiveIDs.append(id)
    case .workspace(let workspace): settings.workspaceActiveIDs[key(workspace), default: []].append(id)
    case .disabled: break
    }
    save()
  }

  /// The default password manager / ad blocker extension is active in every workspace (extension choices are
  /// activated everywhere). A default scoped to one workspace — installed as the default through
  /// the install prompt's main button "Only add to <workspace>" — was disabled in Chrome whenever another workspace was
  /// current, and its content scripts died in pages kept open across a workspace round trip.
  /// Returns the ids it moved to the global scope (pins kept).
  @discardableResult
  public func activateDefaultsEverywhere() -> [String] {
    var moved: [String] = []
    for id in [settings.defaultPasswordManager, settings.defaultAdBlocker]
    where !moved.contains(id) && info(id) != nil && !settings.globalActiveIDs.contains(id) {
      let from = settings.workspaceActiveIDs.first { $0.value.contains(id) }.flatMap { UUID(uuidString: $0.key) }
      move(id, to: .global, from: from)
      moved.append(id)
    }
    return moved
  }

  /// Old click on a disabled tile: enable in the current workspace.
  public func enableInWorkspace(_ id: String, workspace: UUID) { move(id, to: .workspace(workspace), from: workspace) }

  /// Chrome refused an uninstall, or still lists the extension after it.
  public struct UninstallError: Error, CustomStringConvertible {
    public var description: String
  }

  /// Uninstalls from Chrome; throws when Chrome refused or still lists it (nothing in Dew changes then). Once gone it
  /// leaves every list, Dew forgets it was ever installed (installed again later, it's a new install: its prompt's scope
  /// and, chosen as the default, its pin), and a default password manager / ad blocker goes back to Dew's own.
  public func uninstall(_ id: String) async throws {
    // Chrome's list decides, not the call's answer: an error can come with the extension gone (the confirmation dialog
    // answered late), and Chrome may list it a moment longer.
    var failure: (any Error)?
    do { try await controller.uninstall(id) } catch { failure = error }
    for _ in 0..<10 where controller.installed.contains(where: { $0.id == id }) {
      try? await Task.sleep(nanoseconds: 300_000_000)
      await controller.refresh()
    }
    reloadInstalled()
    guard !controller.installed.contains(where: { $0.id == id }) else {
      throw UninstallError(description: failure.map { "\($0)" } ?? "still installed")
    }
    apply(.disabled, to: id)
    settings.knownIDs.removeAll { $0 == id }
    onUninstalled(id)
    Analytics.capture(.extensionRemoved)
    if settings.defaultPasswordManager == id { settings.defaultPasswordManager = ExtensionDefaults.builtIn }
    // Dew's own blocker (uBlock Origin Lite) removed: ads show (Dew's own again would install it again); another
    // blocker: Dew's own takes over.
    if settings.defaultAdBlocker == id {
      settings.defaultAdBlocker = id == ExtensionDefaults.recommendedAdBlockerID ? ExtensionDefaults.off : ExtensionDefaults.builtIn
    }
    pendingScopes[id] = nil
    awaitedSigmaOSPlaces = awaitedSigmaOSPlaces.filtered([id], keep: false)
    if newlyInstalledID == id { newlyInstalledID = nil }
    save()
  }

  /// Scope to apply once an install approved in the Dew prompt completes. `announce`: it becomes `newlyInstalledID` (the
  /// "New extension!" popover, a default's setup); an import's extensions come in quietly.
  /// An install the person asked for (the install prompt, an import) is theirs: a silent install of the same extension
  /// whose pick moved on no longer decides where it lands, and it isn't uninstalled.
  public func expectInstall(_ id: String, scope: ExtensionScope, announce: Bool = true) {
    silentInstalls[id] = nil
    withdrawnInstalls.remove(id)
    setExpected(id, scope: scope, announce: announce)
  }

  /// An import starts installing `extensions` (`fresh`: not one resumed after a quit). One bringing uBlock Origin Lite
  /// turned on keeps the ad blocker on: at None it's Dew's own again (not when it waits for another blocker's install), so
  /// that copy becomes the blocker when it lands rather than going (`reloadInstalled`); None picked while it downloads
  /// still withdraws it. A resumed run leaves the setting as it is: None may have been picked since. Another blocker stays.
  public func importBrings(_ extensions: [ImportedExtension], fresh: Bool) {
    // Already in (it landed just before a quit that kept its record): nothing to wait for.
    guard ExtensionDefaults.bringsAdBlockerOn(extensions), info(ExtensionDefaults.recommendedAdBlockerID) == nil else { return }
    adBlockerComesWithImport = true
    guard fresh, settings.defaultAdBlocker == ExtensionDefaults.off, pendingDefaults[.adBlocker] == nil else { return }
    pickDefault(ExtensionDefaults.builtIn, kind: .adBlocker)
    adBlockerOnForImport = true
  }

  /// The import's uBlock Origin Lite didn't come in (declined, failed, or its store page opened instead). Turned on from
  /// None only for that copy: None again (Dew's own isn't installed in its place). A pick since then stays.
  public func importedAdBlockerDidNotLand() {
    adBlockerComesWithImport = false
    guard adBlockerOnForImport else { return }
    adBlockerOnForImport = false
    if settings.defaultAdBlocker == ExtensionDefaults.builtIn, pendingDefaults[.adBlocker] == nil {
      setDefaultAdBlocker(ExtensionDefaults.off)
    }
  }

  /// A SigmaOS import's extension places (`SigmaOSImportService.Summary.extensions`), added to this Mac's: the workspaces
  /// SigmaOS's became get SigmaOS's places, and nothing here is turned off, unpinned or moved.
  /// - Extensions installed here, as every list here holds (`reloadInstalled` drops the others); before Chrome's first
  ///   listing, any (that listing drops the ones not installed). `awaiting`: the ones the import is installing
  ///   (`ImportExtensionInstaller`): theirs wait, this run, until each comes in (`placeArrivedSigmaOS`), or doesn't
  ///   (`cancelExpectedInstall`). Any other not installed here goes nowhere.
  /// - On: on in each of those workspaces SigmaOS had it on in (everywhere: every one of them). One on everywhere here is
  ///   on there already; one off here, or on only in some of this Mac's other workspaces, stays so in those.
  /// - Pinned: each pin SigmaOS showed (pinned everywhere, or in that workspace, and on there) is made as Dew's Pin makes
  ///   one (`setPinned`), after the pins already here: in that workspace, or, for one on everywhere here, everywhere (Dew
  ///   pins those in every workspace at once: the one change this Mac's other workspaces can see, a pin added). One
  ///   pinned there already stays where it is.
  /// Returns whether anything changed now.
  @discardableResult
  public func takeSigmaOSPlaces(_ places: SigmaOSExtensionPlaces, awaiting: Set<String> = []) -> Bool {
    let waiting = Set(awaiting.filter { info($0) == nil })
    if !waiting.isEmpty { awaitedSigmaOSPlaces = awaitedSigmaOSPlaces.merging(places.filtered(waiting)) }
    guard mergeSigmaOSPlaces(places.filtered(waiting, keep: false)) else { return false }
    save()
    return true
  }

  /// A SigmaOS import's places waiting for their extensions' installs (`takeSigmaOSPlaces`): this run's only.
  @ObservationIgnored private var awaitedSigmaOSPlaces = SigmaOSExtensionPlaces()
  /// How many awaited extensions came in and were placed (the app follows with Chrome's enable state).
  @ObservationIgnored public private(set) var sigmaOSArrivals = 0

  /// An awaited extension came in (`reloadInstalled`, after its landing scope): it lands where SigmaOS had it. On
  /// everywhere there, it stays on everywhere; on in workspaces the import placed, it's on only there, not everywhere as
  /// an import's other extensions land (unless it's the default password manager or ad blocker, on everywhere). On only
  /// in a workspace the import doesn't place (Workspaces unticked, SigmaOS's Shared with me), it stays as it landed, as
  /// the other browsers' do: on everywhere.
  private func placeArrivedSigmaOS(_ id: String) {
    let places = awaitedSigmaOSPlaces.filtered([id])
    awaitedSigmaOSPlaces = awaitedSigmaOSPlaces.filtered([id], keep: false)
    if !places.globalActive.contains(id), places.workspaces.contains(where: { $0.active.contains(id) }), !isDefault(id),
       !pendingDefaults.values.contains(id), settings.globalActiveIDs.contains(id) {
      settings.globalActiveIDs.removeAll { $0 == id }
      settings.globalPinnedIDs.removeAll { $0 == id }
      settings.pinStamps["*/\(id)"] = nil
    }
    mergeSigmaOSPlaces(places)
    sigmaOSArrivals += 1
  }

  /// `takeSigmaOSPlaces`' merge, unsaved; whether anything changed.
  @discardableResult
  private func mergeSigmaOSPlaces(_ places: SigmaOSExtensionPlaces) -> Bool {
    let listed = isInstalledListCurrent
    func here(_ id: String) -> Bool { !listed || info(id) != nil }
    let before = settings
    for place in places.workspaces {
      for id in places.globalActive + place.active where here(id) && !settings.globalActiveIDs.contains(id)
        && settings.workspaceActiveIDs[key(place.id)]?.contains(id) != true {
        settings.workspaceActiveIDs[key(place.id), default: []].append(id)
      }
    }
    func pin(_ id: String, in workspace: UUID?) {
      guard here(id), isActive(id, in: workspace), !isPinned(id, in: workspace) else { return }
      stampPin(id, in: workspace)
      if settings.globalActiveIDs.contains(id) {
        settings.globalPinnedIDs.append(id)
      } else if let workspace {
        settings.workspacePinnedIDs[key(workspace), default: []].append(id)
      }
    }
    // Pinned where SigmaOS showed it pinned: on there, and pinned everywhere or in that workspace.
    for id in places.globalPinned where places.globalActive.contains(id) { pin(id, in: nil) }
    for place in places.workspaces {
      for id in places.globalPinned + place.pinned where places.globalActive.contains(id) || place.active.contains(id) {
        pin(id, in: place.id)
      }
    }
    return settings != before
  }

  private func setExpected(_ id: String, scope: ExtensionScope, announce: Bool) {
    pendingScopes[id] = scope
    if announce { quietInstalls.remove(id) } else { quietInstalls.insert(id) }
  }

  /// Dew installs `id` by itself for the `kind` pick `pick`: on everywhere when it lands, with no "New extension!"
  /// popover, unless the pick moves on first (`pickDefault`).
  public func beginSilentInstall(_ id: String, kind: ExtensionDefaultKind, forPick pick: String) {
    withdrawnInstalls.remove(id)
    setExpected(id, scope: .global, announce: false)
    silentInstalls[id] = (kind, pick)
  }

  /// A silent install whose pick moved on (it would land off and go).
  public func isWithdrawn(_ id: String) -> Bool { withdrawnInstalls.contains(id) }

  /// The uninstall of `id`'s withdrawn copy while it runs (it landed after its pick moved on): an install for a pick of
  /// it again waits for it.
  public func withdrawnRemoval(_ id: String) -> Task<Void, Never>? { withdrawnRemovals[id] }

  /// A silent install that reported it didn't come in. Declined ("Don't allow"): forgotten. Failed: kept, since the
  /// engine can still finish it (`DefaultExtensionInstaller`'s late landing), and then it still follows the pick.
  public func silentInstallDidNotLand(_ id: String, declined: Bool) {
    guard declined else { return }
    silentInstalls[id] = nil
    if withdrawnInstalls.remove(id) != nil { cancelExpectedInstall(id) }
  }

  /// An expected install that won't happen (declined, or it failed): a later install of it is an ordinary one.
  public func cancelExpectedInstall(_ id: String) {
    pendingScopes[id] = nil
    quietInstalls.remove(id)
    // A SigmaOS import's places for it go too: installed later, it's an ordinary install.
    awaitedSigmaOSPlaces = awaitedSigmaOSPlaces.filtered([id], keep: false)
    guard pendingDefaults.values.contains(id) else { return }
    for (kind, pending) in pendingDefaults where pending == id { pendingDefaults[kind] = nil }
    save()
  }

  /// A password manager / ad blocker picked as the default (Setup, Settings, the choosers). One that's installed (or
  /// Dew's own, or none) is the default at once; one that isn't waits for its install (`pendingDefaults`) and the
  /// default stays what it was until then, so a declined or abandoned install leaves Dew Keychain filling and saving
  /// (before, the pick switched at once: no password manager at all until it was installed). Returns whether it's the
  /// default now.
  @discardableResult
  public func pickDefault(_ id: String, kind: ExtensionDefaultKind) -> Bool {
    if kind == .adBlocker { adBlockerOnForImport = false }
    if let waiting = pendingDefaults.removeValue(forKey: kind), waiting != id { cancelExpectedInstall(waiting) }
    // A silent install for another pick of this kind is withdrawn (it lands off and goes); one for this pick, picked
    // again before it landed, lands on everywhere again.
    for (installID, install) in silentInstalls where install.kind == kind {
      let forThisPick = install.pick == id || installID == id
      if forThisPick { withdrawnInstalls.remove(installID) } else { withdrawnInstalls.insert(installID) }
      pendingScopes[installID] = forThisPick ? .global : .disabled
      quietInstalls.insert(installID)
    }
    // Installed, unless it's a withdrawn copy on its way out: that one waits for its install again.
    guard id == ExtensionDefaults.builtIn || id == ExtensionDefaults.off || info(id) != nil && withdrawnRemovals[id] == nil else {
      pendingDefaults[kind] = id
      expectInstall(id, scope: .global)
      save()
      return false
    }
    setDefault(id, kind: kind)
    if kind == .adBlocker, id == ExtensionDefaults.off { removeDewAdBlocker() }
    return true
  }

  /// None (show ads): uBlock Origin Lite goes, whoever installed it (Dew, an import, the store); picked again, Dew installs
  /// it again. Off first, so ads show at once, and stay shown if Chrome refuses the uninstall (None again tries again).
  /// One still on its way in lands off and goes (withdrawn above).
  private func removeDewAdBlocker() {
    let id = ExtensionDefaults.recommendedAdBlockerID
    guard adBlockerRemoval == nil, info(id) != nil else { return }
    apply(.disabled, to: id)
    adBlockerRemoval = Task { [weak self] in
      guard let self else { return }
      do {
        try await uninstall(id)
      } catch {
        Self.log.error("extensions: None couldn't uninstall uBlock Origin Lite: \(String(describing: error), privacy: .public)")
      }
      adBlockerRemoval = nil
    }
  }

  private func setDefault(_ id: String, kind: ExtensionDefaultKind) {
    switch kind {
    case .passwordManager: setDefaultPasswordManager(id)
    case .adBlocker: setDefaultAdBlocker(id)
    }
  }

  public func dismissNewExtension() { newlyInstalledID = nil }

  /// Dew asked about making these the default password manager (`ExtensionSettings.passwordDefaultAsked`).
  public func notePasswordDefaultAsked(_ ids: some Sequence<String>) {
    let new = ids.filter { !settings.passwordDefaultAsked.contains($0) }
    guard !new.isEmpty else { return }
    settings.passwordDefaultAsked += new
    save()
  }

  /// Tests: Dew hasn't asked about `id` (`notePasswordDefaultAsked`).
  public func forgetPasswordDefaultAsked(_ id: String) {
    guard settings.passwordDefaultAsked.contains(id) else { return }
    settings.passwordDefaultAsked.removeAll { $0 == id }
    save()
  }

  /// The person ended a connect card here (`PasswordAppCard.key`, `ExtensionSettings.passwordAppCardDismissed`).
  public func notePasswordAppCardDismissed(_ key: String) {
    guard !settings.passwordAppCardDismissed.contains(key) else { return }
    settings.passwordAppCardDismissed.append(key)
    save()
  }

  /// Tests: extension `id`'s connect cards may show again (`notePasswordAppCardDismissed`).
  public func forgetPasswordAppCardDismissed(_ id: String) {
    guard settings.passwordAppCardDismissed.contains(where: { $0.hasPrefix("\(id).") }) else { return }
    settings.passwordAppCardDismissed.removeAll { $0.hasPrefix("\(id).") }
    save()
  }

  /// Sets the value as it is; picks go through `pickDefault`.
  public func setDefaultPasswordManager(_ value: String) {
    settings.defaultPasswordManager = value
    save()
  }

  public func setDefaultAdBlocker(_ value: String) {
    settings.defaultAdBlocker = value
    save()
  }

  /// Replaces every activation / pin / default setting at once (E2E state restore, settings import). Call
  /// `syncChromeEnabledState(for:)` afterwards.
  public func replaceSettings(_ newValue: ExtensionSettings) {
    settings = newValue
    stampLegacyPins()
    save()
  }

  /// Removes a deleted workspace's lists.
  public func workspaceDeleted(_ workspace: UUID) {
    settings.workspaceActiveIDs[key(workspace)] = nil
    settings.workspacePinnedIDs[key(workspace)] = nil
    save()
  }

  // MARK: Chrome enable state

  /// Ids Chrome should have enabled while `workspace` is current (global ∪ workspace-active); all active ids when
  /// workspace scoping isn't mapped.
  public func chromeEnabledIDs(for workspace: UUID?) -> Set<String> {
    guard mapsWorkspaceScopeToChrome else {
      return Set(settings.globalActiveIDs).union(settings.workspaceActiveIDs.values.flatMap { $0 })
    }
    return Set(installed.map(\.id).filter { isActive($0, in: workspace) })
  }

  /// The running sync's number (0: none; -1: handed to the next, which hasn't started yet); the next ones wait for
  /// it, in order.
  @ObservationIgnored private var chromeSyncHolder = 0
  @ObservationIgnored private var chromeSyncCount = 0
  @ObservationIgnored private var chromeSyncWaiters: [CheckedContinuation<Void, Never>] = []
  @ObservationIgnored private var chromeSyncWatchdog: Task<Void, Never>?
  /// How long the next sync waits for one that hasn't finished (a Chrome call that never returns: the management
  /// page's evaluate has no timeout) before it runs anyway.
  @ObservationIgnored var chromeSyncTimeout: Duration = .seconds(10)

  /// Enables/disables extensions in Chrome to match the current workspace (call on workspace switch and after edits).
  /// One at a time: each switch and edit starts its own, and two running at once (two quick workspace switches) each
  /// worked from the list as it was before the other's changes, so the older one could finish last and leave Chrome
  /// matching the workspace before (a workspace's own extension off there, its content scripts gone).
  /// An extension Chrome turned off for new permissions stays off until the user accepts them
  /// (`acceptNewPermissions`): only Chrome's own dialog could turn it on otherwise.
  public func syncChromeEnabledState(for workspace: UUID?) async {
    if chromeSyncHolder != 0 { await withCheckedContinuation { chromeSyncWaiters.append($0) } }
    chromeSyncCount += 1
    let sync = chromeSyncCount
    chromeSyncHolder = sync
    chromeSyncWatchdog = Task { [weak self, timeout = chromeSyncTimeout] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, let self, chromeSyncHolder == sync else { return }
      Self.log.error("extensions: a Chrome enable sync is still running after \(timeout, privacy: .public); the next runs")
      releaseChromeSync(sync)
    }
    defer { releaseChromeSync(sync) }
    let wanted = chromeEnabledIDs(for: workspace)
    // An extension Chrome turned off for new permissions is never turned on here (only acceptNewPermissions does).
    for info in installed where info.isEnabled != wanted.contains(info.id) && !(info.needsPermissionApproval && !info.isEnabled) {
      // Passed over by the watchdog: the rest of this plan is an old workspace's, and the next sync has the list now.
      // (The call in flight when it fired can still land late; stopping it would need canceling Chrome's calls.)
      guard chromeSyncHolder == sync else { return }
      try? await controller.setEnabled(info.id, enabled: wanted.contains(info.id))
    }
    installed = Self.withDisplayNames(controller.installed)
  }

  /// Ends `sync`'s turn (once: finishing after its watchdog let the next one run does nothing).
  private func releaseChromeSync(_ sync: Int) {
    guard chromeSyncHolder == sync else { return }
    chromeSyncWatchdog?.cancel()
    chromeSyncWatchdog = nil
    if chromeSyncWaiters.isEmpty {
      chromeSyncHolder = 0
    } else {
      chromeSyncHolder = -1  // handed straight to the next one
      chromeSyncWaiters.removeFirst().resume()
    }
  }

  private static let log = Logger(subsystem: "com.dewbrowser.macos", category: "extensions")

  /// Installed extensions Chrome turned off until the user accepts their new permissions.
  public var needingPermissionApproval: [ExtensionInfo] { installed.filter(\.needsPermissionApproval) }

  /// The user accepted an extension's new permissions: Chrome grants them and turns it on, then its Dew scope applies
  /// for the current `workspace` (off again there when it isn't active in it). `activate`: it was in the Disabled section
  /// (a click there turns an extension on in the workspace). `version`: the one whose permissions the user saw (refused
  /// when it's another by now).
  public func acceptNewPermissions(_ id: String, version: String? = nil, in workspace: UUID?, activate: Bool) async throws {
    try await controller.acceptNewPermissions(id, version: version)
    reloadInstalled()
    if activate, let workspace, !isActive(id, in: workspace) { enableInWorkspace(id, workspace: workspace) }
    await syncChromeEnabledState(for: workspace)
  }
}

public extension ExtensionScope {
  var workspaceID: UUID? {
    if case .workspace(let id) = self { return id }
    return nil
  }
}
