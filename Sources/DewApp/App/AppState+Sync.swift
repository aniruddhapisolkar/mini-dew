import AppKit
import DewCore

/// Sync: the app's side of `SyncService` and live sync (in DewCore) — what only the app can do around the other
/// Macs' changes: unload pages before they go, then refresh the shown pages, site settings and the
/// history index.
extension AppState {
  /// Builds sync for this profile and follows the account (called by `installBackend` before the account starts).
  func installCloudSync(backend: DewBackend, modals: ModalCenter, shortcuts: ShortcutStore, userDataDirectory: URL,
                        keyStore: any SyncKeyStore) {
    let sync = SyncService(backend: backend, defaults: defaults, modals: modals)
    backend.sync = sync
    sync.keyStore = keyStore
    installLiveSync(backend: backend, sync: sync, shortcuts: shortcuts, keyStore: keyStore)
    sync.start()
    // At launch the account's routing ran before sync existed (`installBackend`): a synced library on a new Mac turns
    // Workspaces & Pages on now, from the cached profile, not at the next check-in.
    syncLibraryOnNewMac(backend.account)
  }

  /// Live sync: the session store hands it each batch's changes, it unloads pages
  /// before the other Mac's changes take them away, and tidies up after.
  private func installLiveSync(backend: DewBackend, sync: SyncService, shortcuts: ShortcutStore, keyStore: any SyncKeyStore) {
    let sources = LiveSyncSources(library: library, preferences: preferences, dewAgent: backend.dewAgentSettings, shortcuts: shortcuts,
                                  tips: tips)
    let live = LiveSyncService(backend: backend, sources: sources, session: session, history: history)
    live.sync = sync
    live.cookies = LiveCookies(store: EngineCookieStore(engine: engine))
    // End-to-end encrypted history: sealed by this Mac only with
    // `sync.encryptedHistory` on, off for everyone until another Mac can approve a new one.
    live.keyStore = keyStore
    live.sealsHistory = defaults.bool(forKey: SyncService.Keys.encryptedHistory)
    live.willRemoveTabs = { [weak self] tabs in
      guard let self else { return }
      // Closed on the other Mac: not marked done here, so their pop-ups are closed as a closed page's are.
      for tab in tabs { PageCards.pageClosed(tab, app: self); self.effects.unload(tab) }
      self.dropUndoSteps(removedPages: Set(tabs.map(\.id)), pageWorkspaces: Set(tabs.compactMap { $0.workspace?.id }), deletedWorkspaces: [])
    }
    live.willRemoveWorkspaces = { [weak self] workspaces in
      self?.dropUndoSteps(removedPages: [], pageWorkspaces: [], deletedWorkspaces: Set(workspaces.map(\.id)))
    }
    live.didChangeWorkspaceProfiles = { [weak self] ids in
      guard let self else { return }
      for id in ids {
        if let workspace = self.library.workspace(withID: id) {
          // As for a local profile edit: the active window leaves a favorite from its old set. Other windows are
          // checked by BrowserWindows, and a favorite whose scope still matches stays open.
          if workspace === self.library.currentWorkspace, let favorite = self.library.activeFavorite,
             favorite.favoriteScope != workspace.favoriteScope { self.actions.leaveFavorite() }
          self.services.windows.workspaceProfileDidChange(workspace)
        }
      }
    }
    live.didApply = { [weak self] summary in self?.finishLiveSync(summary) }
    // Another Mac's Clear history: suggestions forget what they saw too (c1).
    live.onHistoryCleared = { [weak self] in self?.services.suggestions.clearLog() }
    // The account has another Mac: suggestions about other Macs may be offered (c2).
    live.onAnotherMac = { [weak self] in self?.services.suggestions.noteAnotherMac() }
    // The account syncs with a newer Dew: sync stops, said once here (Settings › Account has Update Dew).
    // A failure toast (design rule K27: something fails with no place on screen), its one step as the action
    // (design rule W9).
    live.onUpdateRequired = { [weak self] in
      self?.toasts.post(Toast(id: "sync.updateRequired", title: "Sync paused", text: LiveUpdateRequired().errorDescription ?? "",
                              icon: "exclamationmark.triangle.fill", iconColorRole: .failure,
                              action: Toast.Action(title: "Update Dew") { [weak self] in self?.checkForUpdates() }))
    }
    // A join where this Mac and the account both have a session asks how to join.
    live.asksJoin = { [weak sync] question in sync?.showJoinQuestion(question) }
    // Agents' threads on the account's other Macs: a chat row each in the hub, with no folder,
    // and gone with their pages when taken away there.
    live.openAgentThread = { [weak self] thread in self?.actions.openAgentThread(thread) }
    live.deleteAgentThread = { [weak self] id in self?.actions.deleteAgentThread(id, retire: false) }
    // One of this Mac's own threads archived or brought back on another Mac: as here (its run stopped, its pages
    // unloaded), at the time it was there.
    live.archiveAgentThread = { [weak self] id, at in
      guard let self else { return }
      if let at {
        actions.archiveAgentThreads([id], announce: false)
        library.updateAgentThread(id) { $0.archivedAt = at }
      } else {
        actions.unarchiveAgentThreads([id])
      }
    }
    // Another Mac's words for an agent here (`AgentChatExtras`): refused in a build without agents.
    live.onRemoteDewAgentQuestion = { [weak self] thread, event, still in
      guard let self else { return AgentDeliveryResult(.refused, note: "Dew closed before Dew Agent was asked") }
      guard let chat = AppExtras.appChat else {
        return AgentDeliveryResult(.refused, note: "Dew Agent isn't available on \(backend.config.deviceName)")
      }
      return await chat.askFromAnotherMac(thread, event, still: still, in: self)
    }
    // Another Mac's reply to an outside agent's thread here: the thread's one path.
    live.onRemoteOutsideReply = { thread, event, still in
      await AppExtras.appChat?.outsideReplyFromAnotherMac(thread, event, still: still) ?? AgentDeliveryResult(.refused)
    }
    live.onRemoteAnswer = { _, event in
      AppExtras.appChat?.answerFromAnotherMac(event) ?? AgentDeliveryResult(.refused)
    }
    liveSync = live
    services.watchJoinWait()
    sync.live = live
    sync.openRecoveryCodePage = { [weak self] in
      self?.commandSystem?.env.modals.dismiss()
      self?.openRecoveryCodePage()
    }
    connectExtensionsToLiveSync()
  }

  /// The account's extensions and defaults sync once both exist (`LiveSyncService.attachExtensions`: the extensions are
  /// made after live sync at a launch, before it after an account switch).
  func connectExtensionsToLiveSync() {
    guard let live = liveSync, let extensions else { return }
    live.attachExtensions(extensions.model)
    live.onExtensionsJoined = { [weak extensions] in extensions?.accountExtensionsJoined() }
  }

  /// After the other Mac's changes: every window shows what's there now.
  func finishLiveSync(_ summary: LiveSyncApplySummary) {
    // Quick may have come from the other Mac with a pinned page (an earlier build): it lets go, and the other
    // Mac is told (recorded).
    actions.ensureQuick().settleQuick()
    // Agents isn't synced: put back as Dew has it, whatever came in, its chats and folders under Dew Agent's name.
    actions.ensureAgents(renamingFormerTitles: true)
    library.republish(summary.republish)
    _ = actions.ensureWorkspaceExists()
    for profile in summary.deletedProfiles { effects.deleteProfileData(profile.engineProfile) }
    actions.unloadUnshownFavorites()
    // A Mac on a build from before the Pinned section may have pinned a subpage where it is: it goes above the hairline.
    // (Folders are left as they come: theirs and their pages' changes can be in separate batches.)
    if !summary.isEmpty { actions.repairPinnedSections() }
    if summary.sitesChanged {
      runtime.sitePreferenceDidChange(host: nil)
      // Sites' Location and Notifications reach Chromium only through Dew: rows that came, changed or went.
      runtime.savedSiteSettings.refresh()
    }
    if summary.sitesChanged || summary.notificationSettingChanged { enginePreferences.applyDefaultContentSettings() }
    for key in AppPreference.allCases where summary.changedSwitches.contains(key) { syncedPreferenceDidChange(key) }
    let needsNotificationFilter = preferences.notificationSetting != .all
    if PageScripts.notificationFilterNeeded != needsNotificationFilter {
      PageScripts.notificationFilterNeeded = needsNotificationFilter
      if let passwords { passwords.onUserScriptsChanged() } else { engine.setUserScripts(PageScripts.all) }
    }
    updateNotificationMuting()
    for window in allWindows { window.refreshDisplayedTabs(immediately: true) }
    if summary.historyChanged { Task { await historyIndex.reload(from: history) } }
  }

  /// A switch another Mac changed: what changing it here does (`preferenceDidChange`), less what only the Mac where it
  /// was flipped should do. Usage stats' off is already followed (`AnalyticsClient.followSwitch`); pinned pages first
  /// arrives with the other Mac's page order; letting agents in answers a question only a person here can.
  func syncedPreferenceDidChange(_ key: AppPreference) {
    switch key {
    case .shareUsageStats, .orderedPinnedTabList: break
    case .allowCommandLineControl: services.commandLine?.update()
    default: preferenceDidChange(key)
    }
  }

  /// Another Mac's changes take pages or workspaces away here: only the Undo steps they break go (`UndoStack.drop`). A
  /// dropped step's toast goes too: its Undo would take back another step.
  func dropUndoSteps(removedPages: Set<UUID>, pageWorkspaces: Set<UUID>, deletedWorkspaces: Set<UUID>) {
    let topBefore = undoStack.actions.last?.id
    let dropped = undoStack.drop(removedPages: removedPages, pageWorkspaces: pageWorkspaces, deletedWorkspaces: deletedWorkspaces)
    guard !dropped.isEmpty else { return }
    let top = undoStack.actions.last
    let kept = top.map { "undo.\($0.title)" }
    for app in allWindows {
      if top?.id != topBefore {
        // The step on top went: every Undo toast but the new top's goes, also one titled otherwise than its step
        // ("Pinned “Work”" for "Folder pinned"), whose Undo would now take back the step under it.
        for toast in app.toasts.toasts where toast.id.hasPrefix("undo.") && toast.id != kept { app.toasts.dismiss(id: toast.id) }
      } else {
        // Steps under the top went: their toasts (a step with the same title still on top keeps its toast).
        for title in Set(dropped.map(\.title)) where "undo.\(title)" != kept { app.toasts.dismiss(id: "undo.\(title)") }
      }
    }
  }
}
