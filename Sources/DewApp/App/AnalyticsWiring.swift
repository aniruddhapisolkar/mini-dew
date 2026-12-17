import AppKit
import DewCore

/// Usage analytics in the app (docs/analytics.md): who sends, as whom, and the day's "who" snapshot. The events
/// themselves are reported where they happen (`Analytics.capture`).
extension AppDelegate {
  /// The client, once per process (it outlives account switches: its closures read the data open now). Only someone's own
  /// published Dew whose build names a project (`AnalyticsClient.Config.bundledProjectKey`) sends: not a dev copy, a test
  /// run or a build without the update feed (a fork's, a local one), unless `--analytics` asks for it (trying the events
  /// out against a test project, `DEW_POSTHOG_KEY` in the environment).
  func installAnalytics() {
    // `DO_NOT_TRACK` in the environment: no client at all for this launch, so nothing is queued or sent.
    guard Analytics.client == nil, !Self.isAutomatedRun, !AnalyticsClient.Config.doNotTrack() else { return }
    guard options.analytics || (!options.isDevOrTestLaunch && AppVersion.isPublished()) else { return }
    // Trying the events out sends to the test project it names, never to Dew's own: without a key, nothing.
    let key = options.analytics ? ProcessInfo.processInfo.environment["DEW_POSTHOG_KEY"] ?? "" : AnalyticsClient.Config.bundledProjectKey()
    guard !key.isEmpty else { return }
    let client = AnalyticsClient(config: .current(projectKey: key), defaults: Self.profileDefaults(options),
                                 queueFile: options.resolvedUserDataDirectory.appendingPathComponent(AnalyticsClient.queueFileName))
    client.isOn = { [weak self] in self?.appState?.preferences.shareUsageStats ?? false }
    client.accountID = { [weak self] in
      guard let account = self?.appState?.backend?.account, account.isSignedIn else { return nil }
      return account.profile?.userID
    }
    client.isPrivate = { [weak self] in self?.appState?.currentWorkspace?.isPrivate ?? false }
    client.who = { [weak self] in self?.analyticsWho() ?? AnalyticsWho() }
    // While a `dew` command runs (or its input is handled), what happens is the agent's doing, or Dew Agent's.
    client.actor = {
      if let caller = DewCommands.caller { return caller.key == AgentIdentity.dewAgentKey ? .dewAgent : .agent }
      return AgentInput.isActive ? .agent : .person
    }
    Analytics.client = client
  }

  /// Counts and fixed choices only: nothing the person named or opened.
  func analyticsWho() -> AnalyticsWho {
    var who = AnalyticsWho()
    guard let app = appState else { return who }
    // Private workspaces and their pages aren't counted.
    let workspaces = app.library.workspacesArray.filter { !$0.isPrivate }
    let pages = workspaces.flatMap(\.tabsArray)
    who.workspaces = workspaces.count
    who.pages = pages.count
    who.pinnedPages = pages.filter(\.pinned).count
    who.folders = workspaces.reduce(0) { $0 + $1.folders.count }
    who.favorites = app.library.allFavorites.count
    who.extensions = app.extensions?.model.installed.count ?? 0
    who.tweaks = app.library.tweaks.count
    who.profiles = app.library.profiles.count
    who.isDefaultBrowser = DefaultBrowser.status.isDew
    let preferences = app.preferences
    who.theme = preferences.colorScheme.rawValue
    who.highRefreshRate = preferences.highRefreshRate.rawValue
    who.linkPreviews = app.library.linkPreviewMode.rawValue
    who.agentsAllowed = preferences.allowCommandLineControl
    who.animations = preferences.bool(.enableAnimations)
    who.hints = !preferences.bool(.reduceHints)
    who.pagePreviews = preferences.bool(.pagePreviews)
    who.suggestions = preferences.bool(.suggestions)
    who.nightlyUpdates = NightlyUpdates.isOn()
    who.syncOn = app.backend?.sync?.autoSync.isEmpty == false
    who.aiOn = app.backend?.ai.enabled ?? false
    who.hindsightOn = app.services.hindsight?.isOn ?? false
    if let shortcuts = commandSystem?.env.settings {
      let settings = shortcuts.settings
      who.searchEngine = SearchEngine.allCases.contains(settings.preferredSearchEngine) ? settings.preferredSearchEngine.rawValue : "custom"
      who.shortcutStyle = settings.shortcutMappingMode.rawValue
      who.remappedShortcuts = settings.remappedCommands.count
    }
    return who
  }
}

extension AgentIdentity {
  /// The caller for `agent_active_day`: a known agent's key without who signed it ("claude-code", "cursor"), else its
  /// kind ("app", "unknown"). Never a program's name, id or path.
  var analyticsName: String {
    kind == .agent ? KnownAgent.agentKey(of: key) ?? String(key.split(separator: "@").first ?? "agent") : kind.rawValue
  }
}
