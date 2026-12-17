import AppKit
import DewCore

/// Settings › Account › Sync's "Restore a previous version" (`VersionHistoryRow` and `VersionHistoryList`, in AppKit):
/// the row opens the list over Settings, a version's Restore asks first (the question replaces the list; Cancel brings
/// it back), and the list shows the restore going on, then closes with the toast. The state is DewCore's
/// `VersionHistoryModel`, one per sync service, so the app show the same.
@MainActor
enum VersionHistorySettings {
  private static let models = NSMapTable<SyncService, VersionHistoryModel>.weakToStrongObjects()

  private static func model(_ sync: SyncService) -> VersionHistoryModel {
    if let model = models.object(forKey: sync) { return model }
    let model = VersionHistoryModel()
    models.setObject(model, forKey: sync)
    return model
  }

  /// The row, under "Sync now"; unavailable while Workspaces & Pages doesn't sync on this Mac.
  static func row(sync: SyncService, env: CommandEnvironment, app: AppState) -> Settings.Row {
    // On an encrypted account, only a Mac with its key restores (`LiveSyncService.restoreNeedsKey`): the row says why.
    let needsKey = sync.live?.restoreNeedsKey == true
    return Settings.Row(title: "Restore a previous version",
                        subtitle: needsKey ? LiveRestoreNeedsKey.reason : "Your sidebar and Shelves, up to 7 days back.",
                        control: .link(value: nil, id: "sync.versions") { open(sync: sync, env: env, app: app, reload: true) },
                        unavailable: !sync.autoSync.contains(.session) || needsKey)
  }

  private static func open(sync: SyncService, env: CommandEnvironment, app: AppState, reload: Bool) {
    guard let sheets = PreferencesView.sheets(for: env) else { return }
    let model = model(sync)
    if reload { Task { await model.load(sync.live) } }
    let content = SettingsPage(app: app, id: "versions") {
      groups(model, sync: sync) { entry in confirm(entry, sync: sync, env: env, app: app) }
    }
    var sheet = SettingsSheet(id: "versions", kind: .panel(title: VersionHistoryModel.sheetTitle, content: content, footer: nil))
    sheet.subtitle = VersionHistoryModel.sheetSubtitle
    sheets.present(sheet: sheet)
  }

  private static func confirm(_ entry: VersionHistoryEntry, sync: SyncService, env: CommandEnvironment, app: AppState) {
    guard let sheets = PreferencesView.sheets(for: env) else { return }
    let model = model(sync)
    let context = env.context
    sheets.ask("versions.confirm", model.confirmation(entry, restore: {
      open(sync: sync, env: env, app: app, reload: false)
      Task { @MainActor in
        guard await model.restore(entry, live: sync.live) else { return }
        context.showToast(VersionHistoryModel.restoredToast(entry, clock: model.clock(entry)))
        PreferencesView.sheets(for: env)?.closeSheet()
      }
    }, cancel: { open(sync: sync, env: env, app: app, reload: false) }))
  }

  /// The list's groups from the model: a spinner while it loads, the error with Try again, why it's empty, or a row per
  /// version with Restore (a spinner on the one being restored).
  static func groups(_ model: VersionHistoryModel, sync: SyncService, restore: @escaping (VersionHistoryEntry) -> Void) -> [Settings.Group] {
    switch model.state {
    case .loading:
      return [Settings.Group(title: nil, footer: nil, rows: [Settings.Row(title: "", control: .spinner)])]
    case .failed(let message):
      return [Settings.Group(title: nil, footer: nil, rows: [
        Settings.Row(title: message, control: .button(title: "Try again", prominent: false, id: "versions.retry") {
          Task { await model.load(sync.live) }
        }, warning: true),
      ])]
    case .loaded(let entries) where entries.isEmpty:
      return [Settings.Group(title: nil, footer: nil, rows: [Settings.Row(title: VersionHistoryModel.empty)])]
    case .loaded(let entries):
      var groups: [Settings.Group] = []
      if let error = model.restoreError {
        groups.append(Settings.Group(title: nil, footer: nil, rows: [Settings.Row(title: error, warning: true)]))
      }
      let rows = entries.map { entry -> Settings.Row in
        var row = model.restoring == entry.id
          ? Settings.Row(title: model.title(entry), subtitle: model.subtitle(entry), control: .spinner)
          : Settings.Row(title: model.title(entry), subtitle: model.subtitle(entry),
                             control: .button(title: "Restore", prominent: false, id: "versions.restore.\(entry.id)") { restore(entry) })
        row.controlDisabled = model.restoring != nil
        row.frameID = "preferences.versions.row.\(entry.id)"
        return row
      }
      groups.append(Settings.Group(title: nil, footer: nil, rows: rows))
      return groups
    }
  }
}
