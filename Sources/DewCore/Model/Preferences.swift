import Foundation
import Observation

/// User preferences, stored as native plist values in an injected `UserDefaults` under camelCase keys (`Keys`: most
/// keep their original names; the few renamed move from them at launch, `moveLegacyKeys`).
///
/// Every `AppPreference` maps to a property here (`bool(_:)` / `setBool(_:_:)` are exhaustive): a preference can't be
/// stored without the app being able to read it.
///
/// Each account has its own (`defaults` is the account's settings, in its folder).
@MainActor
@Observable
public final class Preferences {
  @ObservationIgnored private let defaults: UserDefaults
  /// The settings store these preferences are kept in (the open account's): features keep their own small records beside
  /// them (`WebKitRouting`'s saved failures and once-only notes).
  public var store: UserDefaults { defaults }

  @ObservationIgnored public let historyRecording: HistoryRecording
  public var savesBrowsingHistory: Bool {
    didSet {
      historyRecording.setEnabled(savesBrowsingHistory)
      defaults.set(savesBrowsingHistory, forKey: Keys.savesBrowsingHistory)
    }
  }

  public var colorScheme: ColorSchemeSetting { didSet { defaults.set(colorScheme.rawValue, forKey: Keys.colorScheme) } }
  /// The Custom theme's colors (the theme picker), kept when another theme is picked so going back finds them.
  public var customTheme: CustomTheme {
    didSet { if let data = try? JSONEncoder().encode(customTheme) { defaults.set(data, forKey: Keys.customTheme) } }
  }
  /// Saved custom homepage background filename under `<dataDirectory>/HomepageBackground/`, if uploaded.
  public var customHomepageBackgroundFile: String? {
    didSet { defaults.set(customHomepageBackgroundFile, forKey: Keys.customHomepageBackgroundFile) }
  }
  /// Display filename shown in Settings for the uploaded homepage background (e.g. `"mountains.jpg"`).
  public var customHomepageBackgroundName: String? {
    didSet { defaults.set(customHomepageBackgroundName, forKey: Keys.customHomepageBackgroundName) }
  }
  /// Whether the homepage uses the uploaded custom image instead of the daily default backdrop.
  public var usesCustomHomepageBackground: Bool {
    didSet { defaults.set(usesCustomHomepageBackground, forKey: Keys.usesCustomHomepageBackground) }
  }
  /// "Allow Animations" (default on).
  public var enableAnimations: Bool { didSet { defaults.set(enableAnimations, forKey: Keys.enableAnimations) } }
  /// Pinned tabs are kept ahead of unpinned ones within each sibling group (default off). Only while Classic sidebar is on:
  /// otherwise the Pinned section does it (`PinnedSection`).
  public var orderedPinnedTabList: Bool { didSet { defaults.set(orderedPinnedTabList, forKey: Keys.orderedPinnedTabList) } }
  /// "Only Color Loaded Page Icons" (Advanced): unloaded tabs render faded, desaturated favicons (default on).
  public var onlyColorLoadedTabIcons: Bool { didSet { defaults.set(onlyColorLoadedTabIcons, forKey: Keys.onlyColorLoadedTabIcons) } }
  public var enableAutomaticPageSuspension: Bool { didSet { defaults.set(enableAutomaticPageSuspension, forKey: Keys.enableAutomaticPageSuspension) } }
  /// Settings › Advanced "Unload after": how long a page you left stays loaded before automatic suspension frees it
  /// (`PageUnloadDelay`; unless picked, 12 hours, or 1 hour on a Mac with 8 GB or less). This Mac's own, as the switch is.
  public var pageUnloadDelay: PageUnloadDelay { didSet { defaults.set(pageUnloadDelay.rawValue, forKey: Keys.pageUnloadDelay) } }
  /// Settings › Advanced "Ask before using Keep loaded": "Keep loaded" warns first (`BrowserActions.setKeepLoaded`);
  /// off once the person chooses "Keep loaded and don't ask again" in the warning's ⌄. This Mac's own, as the mark is.
  public var askBeforeKeepingLoaded: Bool { didSet { defaults.set(askBeforeKeepingLoaded, forKey: Keys.askBeforeKeepingLoaded) } }
  /// Settings › Advanced › Performance: preload top Lazy Search website matches in Dew's hidden spare browser while
  /// typing (default on; always off in private browsing).
  public var preloadTopSites: Bool { didSet { defaults.set(preloadTopSites, forKey: Keys.preloadTopSites) } }
  /// Put the address under the navigation controls when a sidebar is docked.
  public var addressBarInSidebar: Bool { didSet { defaults.set(addressBarInSidebar, forKey: Keys.addressBarInSidebar) } }
  /// Reveal the window controls from the top left when the address is in the right sidebar.
  public var stoplightIsland: Bool { didSet { defaults.set(stoplightIsland, forKey: Keys.stoplightIsland) } }
  /// Title bar shows the URL instead of the page title.
  public var showURLInTitleBar: Bool { didSet { defaults.set(showURLInTitleBar, forKey: Keys.showURLInTitleBar) } }
  /// "Always show top bar" unchecked.
  public var enableAutoHideTopBar: Bool { didSet { defaults.set(enableAutoHideTopBar, forKey: Keys.enableAutoHideTopBar) } }
  /// "Reduce informational hints" (default off): fewer toasts and shortcut hints.
  public var reduceHints: Bool { didSet { defaults.set(reduceHints, forKey: Keys.reduceHints) } }
  /// "Page previews" (default on): resting the pointer on a page's row in the sidebar shows its card (`PageHoverCard`);
  /// off, the row shows a cut-off title's tooltip instead, as before.
  public var pagePreviews: Bool { didSet { defaults.set(pagePreviews, forKey: Keys.pagePreviews) } }
  /// "Dew is here" in Mission Control (default off): with "Group windows by application" off, Dew's windows show its icon
  /// and "Dew is here" while Mission Control is open (`MissionControlOverlays`). This Mac's only, as Mission Control is.
  public var missionControlOverlay: Bool { didSet { defaults.set(missionControlOverlay, forKey: Keys.missionControlOverlay) } }
  /// "Preview URL": hovering a link shows its address (default off).
  public var showLinksOnHover: Bool { didSet { defaults.set(showLinksOnHover, forKey: Keys.showLinksOnHover) } }
  public var automaticPageWidthFit: Bool {
    didSet {
      defaults.set(automaticPageWidthFit, forKey: Keys.automaticPageWidthFit)
      if oldValue != automaticPageWidthFit { onAutomaticPageWidthFitChange?() }
    }
  }
  @ObservationIgnored public var onAutomaticPageWidthFitChange: (() -> Void)?
  /// Settings › Pages & Links › "Automatic Picture in Picture" (default on): a video playing with sound floats when the
  /// person leaves its page, and comes back with it (`AutoPictureInPicture`).
  public var automaticPictureInPicture: Bool {
    didSet { defaults.set(automaticPictureInPicture, forKey: Keys.automaticPictureInPicture) }
  }
  /// Settings › Pages & Links › "Remember Side Page per workspace" (default on): restores each workspace's loose
  /// Side Page open state on switch (`WorkspaceSidePageMemory`). Off collapses loose Side Pages when switching workspaces.
  public var rememberSidePagePerWorkspace: Bool {
    didSet { defaults.set(rememberSidePagePerWorkspace, forKey: Keys.rememberSidePagePerWorkspace) }
  }
  /// Settings › Pages & Links › "Open new pages at" (`NewPagePosition`; default `.top`): where newly opened pages
  /// appear in their list (top under the hairline or bottom of the list). Synced across Macs.
  public var newPagePosition: NewPagePosition {
    didSet { defaults.set(newPagePosition.rawValue, forKey: Keys.newPagePosition) }
  }
  /// Whether "Open new pages at" was ever set in this data (by the person, or by sync); never set, it reads `.top`
  /// (`LiveSyncRecords.takeNewPagePositionAnOlderBuildKept`).
  public var newPagePositionIsSet: Bool { defaults.object(forKey: Keys.newPagePosition) != nil }
  /// How many rows of favorites a set may fill (`BrowserLibrary.favoriteRowChoices`; default
  /// `BrowserLibrary.defaultFavoriteRows`): what the person adds stops at `favoriteRows` rows of
  /// `BrowserLibrary.favoritesPerRow`. Fewer rows never take a favorite away (`BrowserLibrary.favoriteLimit`). Changed only
  /// by asking Dew Agent; synced across Macs.
  public var favoriteRows: Int {
    didSet {
      defaults.set(favoriteRows, forKey: Keys.favoriteRows)
      if oldValue != favoriteRows { onFavoriteRowsChange?() }
    }
  }
  /// Called after "Favorite rows" changes (here, by Dew Agent or `dew`, or by sync): Go to favorite's keys follow it
  /// (`BrowserActions`, `ShortcutStore.favoritePlaces`).
  @ObservationIgnored public var onFavoriteRowsChange: (() -> Void)?
  /// Whether "Favorite rows" was ever set in this data (by Dew Agent, or by sync); never set, it reads the default
  /// (`LiveSyncRecords.takeFavoriteRowsAnOlderBuildKept`).
  public var favoriteRowsIsSet: Bool { defaults.object(forKey: Keys.favoriteRows) != nil }
  /// Settings › Pages & Links › "When switching workspaces" (`WorkspaceSwitchLanding`; default `.lastVisited`): whether
  /// switching to another workspace lands on its last visited page or opens a fresh New Page ready to search (Esc stays
  /// in that workspace and returns to the last visited page). Synced across Macs.
  public var workspaceSwitchLanding: WorkspaceSwitchLanding {
    didSet { defaults.set(workspaceSwitchLanding.rawValue, forKey: Keys.workspaceSwitchLanding) }
  }
  /// Whether "When switching workspaces" was ever set in this data (by the person, or by sync); never set, it reads
  /// `.lastVisited` (`LiveSyncRecords.takeWorkspaceSwitchLandingAnOlderBuildKept`).
  public var workspaceSwitchLandingIsSet: Bool { defaults.object(forKey: Keys.workspaceSwitchLanding) != nil }
  /// "File download location": the folder downloads are saved to, or `nil` for "Ask me first". The default is the
  /// user's Downloads folder; "Ask me first" is stored as an empty path.
  public var downloadsFolder: URL? { didSet { defaults.set(downloadsFolder?.path ?? "", forKey: Keys.downloadsFolder) } }
  /// Settings › Advanced › Experimental › "Classic sidebar": on, the sidebar stays as it was before
  /// the changes still being tried out (`enableWorkspaceRow`); off brings them in. Its default is
  /// `classicSidebarDefault` (off for a new account in the app).
  /// Only an account with the switch (`classicSidebarShown`) has it on; for everyone else it reads off and setting it
  /// does nothing.
  public var classicSidebar: Bool {
    get { classicSidebarShown && classicSidebarChoice }
    set {
      guard classicSidebarShown else {
        if newValue { Self.droppedClassicSidebarOns += 1 }
        return
      }
      classicSidebarChoice = newValue
    }
  }
  /// How many times Classic sidebar was turned on while its switch was hidden, which does nothing. E2E fails the test
  /// that did it (`E2ERunner`): a test of the old sidebar shows the switch first, or it tests the new one. Not stored.
  public private(set) static var droppedClassicSidebarOns = 0
  /// A switch as settings sync carries it: Classic sidebar's stored choice, kept while hidden (a Mac without the switch
  /// neither sends its off nor drops another Mac's choice); every other switch as it reads.
  public func syncedBool(_ key: AppPreference) -> Bool { key == .classicSidebar ? classicSidebarChoice : bool(key) }
  public func setSyncedBool(_ key: AppPreference, _ value: Bool) {
    if key == .classicSidebar { classicSidebarChoice = value } else { setBool(key, value) }
  }
  /// The switch as stored: the choice of an account that has it.
  private var classicSidebarChoice: Bool {
    didSet {
      defaults.set(classicSidebarChoice, forKey: Keys.classicSidebar)
      if classicSidebarChoice != oldValue, classicSidebarShown { onClassicSidebarChange?() }
    }
  }
  /// The account has Classic sidebar's switch (through the server's test cohorts, `DewFlag.classicSidebar`). Without
  /// it the switch is hidden and Classic sidebar off, whatever is stored, so
  /// adding someone to the cohort later gives them their own choice back. The app sets it from the signed-in account
  /// (`classicSidebarShownDefault` at launch, then every check-in); not stored.
  public var classicSidebarShown: Bool {
    didSet { if classicSidebarShown != oldValue, classicSidebarChoice { onClassicSidebarChange?() } }
  }
  /// `classicSidebarShown` when a `Preferences` is made. The app sets it from the cached account at launch; hidden
  /// otherwise, as for an account without the flag: automated runs and tests that try the switch show it themselves.
  public static var classicSidebarShownDefault = false
  /// Told of every flip, however it's made (Settings, `dew settings`, a test setting `enableWorkspaceRow`, the account
  /// gaining or losing the switch): the app switches the Pinned section with it (`AppServices.pinnedSectionSwitched`).
  @ObservationIgnored public var onClassicSidebarChange: (() -> Void)?
  /// Classic sidebar when nothing is stored: off, as a new account has it (`AppServices` also keeps someone who already
  /// used Dew before the switch on the sidebar they have). Automated runs and tests about the old sidebar turn it on.
  public static var classicSidebarDefault = false
  /// The workspace row, with Classic sidebar off: the sidebar's workspace column gives way to a row of
  /// workspaces that drops under the workspace's title on hover or while ⌘ is held (`WorkspaceRowController`).
  public var enableWorkspaceRow: Bool {
    get { !classicSidebar }
    set { classicSidebar = !newValue }
  }
  /// The sidebar's Pinned section, with Classic sidebar off. Observable like the switch; a flip also reaches
  /// `AppState.preferenceDidChange(.classicSidebar)`.
  public var pinnedSectionEnabled: Bool { pinnedSectionForTests ?? !classicSidebar }
  /// E2E only: the Pinned section on or off whatever the switch says (nil: the switch decides), so the sidebar suites
  /// try it with the workspace column, as they did before the switch brought the workspace row in with it. Not stored.
  public var pinnedSectionForTests: Bool? = nil {
    didSet { if pinnedSectionForTests != oldValue { onClassicSidebarChange?() } }
  }
  /// The same from `defaults` before a `Preferences` is made (the library loads first, and its tidy-up must know):
  /// off without the switch (`classicSidebarShownDefault`); else the switch, else the default.
  public static func pinnedSectionEnabled(in defaults: UserDefaults) -> Bool {
    guard classicSidebarShownDefault else { return true }
    if let classic = defaults.object(forKey: Keys.classicSidebar) as? Bool { return !classic }
    return !classicSidebarDefault
  }
  /// Classic sidebar's title in Settings, Settings search and Help's directions: "Classic sidebar", or the build's own
  /// (Info.plist `DewClassicSidebarTitle`, from `DEW_CLASSIC_SIDEBAR_TITLE`), which official builds set so the flagged
  /// accounts see the switch under the name they know it by.
  public static func classicSidebarTitle(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
    AppVersion.value("DewClassicSidebarTitle", in: info) ?? "Classic sidebar"
  }
  /// The app's own launches (`AppServices`), before a `Preferences` is made: Classic sidebar is off for a new account
  /// (the Pinned section and the workspace row come with it), and its switch is only the accounts' with the flag
  /// (`DewFlag.classicSidebar`), from the account as the Mac last stored it (`flags`) until the check-in says
  /// (`BackendWiring`). Flags not known yet: shown, so a sidebar kept as it was isn't rearranged before the check-in.
  /// With nothing stored, someone who already finished setup, or has the flag, keeps the sidebar they have: on. A new
  /// account's off is stored at once, or its next launch (setup finished, nothing stored) would read it as such a
  /// someone.
  public static func prepareLaunch(in defaults: UserDefaults, flags: Set<String>?, setupFinished: () -> Bool) {
    let flagged = flags?.contains(DewFlag.classicSidebar.rawValue)
    classicSidebarDefault = false
    classicSidebarShownDefault = flagged ?? true
    if defaults.object(forKey: Keys.classicSidebar) == nil {
      defaults.set(flagged == true || setupFinished(), forKey: Keys.classicSidebar)
    }
  }
  /// Settings › Advanced › "Developer mode" (QA tools: the Developer menu and the command bar's Developer section,
  /// `DeveloperMode`). This Mac's alone, never synced (`LiveSyncRecords.perMacSwitches`). Only with its switch
  /// (`developerModeShown`): without it, it reads off and setting it does nothing, whatever is stored.
  public var developerMode: Bool {
    get { developerModeShown && developerModeChoice }
    set {
      guard developerModeShown else { return }
      developerModeChoice = newValue
      // Turned off: its Speed goes back to Normal (`DeveloperSpeed`), so turning it on again starts there.
      if !newValue, developerSpeedStored != 1 { developerSpeedStored = 1 }
    }
  }
  /// The switch as stored.
  private var developerModeChoice: Bool { didSet { defaults.set(developerModeChoice, forKey: Keys.developerMode) } }
  /// The switch shows: a Debug build or a dev bundle id, or an account with the server's `developer` flag
  /// (`DewFlag.developer`). The app sets it from the cached account at launch, then every check-in; not stored. Lost, its
  /// Speed goes back to Normal (as turning developer mode off does), so a flag given back doesn't bring old ones.
  public var developerModeShown: Bool {
    didSet {
      guard !developerModeShown else { return }
      if developerSpeedStored != 1 { developerSpeedStored = 1 }
    }
  }
  /// `developerModeShown` when a `Preferences` is made (the app's own launches set it: `AppServices`). Off otherwise:
  /// automated runs and tests turn developer mode on themselves.
  public static var developerModeShownDefault = false
  /// Developer mode when nothing is stored: on in Debug builds and dev ids (`DeveloperMode.isDevBuild`, set by the
  /// app's own launches), off otherwise.
  public static var developerModeDefault = false
  /// Developer mode's Speed (`DeveloperSpeed`): this Mac's alone, never synced (not in
  /// `LiveSyncRecords.preferencesRecord`). How much longer moves take, 2× faster (0.5) to 100× slower, a choice's or the
  /// Developer menu's slider's. Normal (1) while developer mode is off (turning it off stores Normal), and only Normal is
  /// taken then.
  public var developerSpeedFactor: Double {
    get { developerMode ? developerSpeedStored : 1 }
    set {
      let factor = min(max(newValue, DeveloperSpeed.factors.lowerBound), DeveloperSpeed.factors.upperBound)
      if (developerMode || factor == 1), factor != developerSpeedStored { developerSpeedStored = factor }
    }
  }
  /// Speed as a choice: the one its factor is exactly, nil between two (the slider's). Setting a choice sets the factor.
  public var developerSpeed: DeveloperSpeed? {
    get { DeveloperSpeed.matching(developerSpeedFactor) }
    set { if let newValue { developerSpeedFactor = newValue.lengthFactor } }
  }
  /// "Slow the whole clock" (on by default): Speed slows Dew's windows and pages, not just Dew's own moves
  /// (`DeveloperSpeed`). On while developer mode is off; only taken while it's on.
  public var developerSlowsWholeClock: Bool {
    get { developerMode ? developerSlowsWholeClockStored : true }
    set { if developerMode, newValue != developerSlowsWholeClockStored { developerSlowsWholeClockStored = newValue } }
  }
  /// Dew's moves' length (`Motion.developerFactor`): Speed's factor while it slows only those, else 1.
  public var developerMovesFactor: Double { developerSlowsWholeClock ? 1 : developerSpeedFactor }
  /// The whole clock's rate (Dew's windows' layers, the pages' playback): 1 / Speed's factor while it slows the whole
  /// clock, else 1.
  public var developerClockRate: Double { developerSlowsWholeClock ? 1 / developerSpeedFactor : 1 }
  /// Speed's factor as stored: the number.
  private var developerSpeedStored: Double {
    didSet { defaults.set(developerSpeedStored, forKey: Keys.developerSpeed) }
  }
  private var developerSlowsWholeClockStored: Bool {
    didSet { defaults.set(developerSlowsWholeClockStored, forKey: Keys.developerSlowsWholeClock) }
  }
  /// Speed and "Slow the whole clock" as stored, else as the two settings before them left them (Animation speed, Slow
  /// motion, each a choice's name: Slow motion's wins when both were set, and slows the whole clock), which then go.
  private static func storedDeveloperSpeed(_ defaults: UserDefaults) -> (factor: Double, wholeClock: Bool) {
    let wholeClock = defaults.object(forKey: Keys.developerSlowsWholeClock) as? Bool ?? true
    if let stored = defaults.object(forKey: Keys.developerSpeed) as? Double {
      return (DeveloperSpeed.factors.contains(stored) ? stored : 1, wholeClock)
    }
    let old = [Keys.oldDeveloperSlowMotion, Keys.oldDeveloperAnimationSpeed]
    let factors = old.map { defaults.string(forKey: $0).flatMap(DeveloperSpeed.init(rawValue:))?.lengthFactor ?? 1 }
    guard old.contains(where: { defaults.object(forKey: $0) != nil }) else { return (1, wholeClock) }
    let carried: (factor: Double, wholeClock: Bool) = factors[0] != 1 || factors[1] == 1 ? (factors[0], true) : (factors[1], false)
    defaults.set(carried.factor, forKey: Keys.developerSpeed)
    defaults.set(carried.wholeClock, forKey: Keys.developerSlowsWholeClock)
    for key in old { defaults.removeObject(forKey: key) }
    return carried
  }
  /// "Third-party cookies" (Advanced). Off by default.
  public var allowThirdPartyCookies: Bool { didSet { defaults.set(allowThirdPartyCookies, forKey: Keys.allowThirdPartyCookies) } }
  /// "Sign-in prompts" (Websites): sites may offer to sign you in with Google and the like on their own (FedCM's
  /// passive prompt, One Tap). On by default. A sign-in button you click works either way.
  public var allowSignInPrompts: Bool { didSet { defaults.set(allowSignInPrompts, forKey: Keys.allowSignInPrompts) } }
  /// Settings › Advanced "High refresh rate": Off, Always or When plugged in (the default for anyone who never chose,
  /// `storedHighRefreshRate`). Kept beside the old switch's key (`Keys.highRefreshRate`, true only for Always): the
  /// oldest supported build (the server's minimum build, `MinimumBuild`) reads the choice only while that key agrees
  /// with it, so both are written.
  public var highRefreshRate: HighRefreshRate {
    didSet {
      defaults.set(highRefreshRate.rawValue, forKey: Keys.highRefreshRateMode)
      defaults.set(highRefreshRate == .on, forKey: Keys.highRefreshRate)
    }
  }
  /// Tips ("Enable / Disable tips" command).
  public var enableNudges: Bool { didSet { defaults.set(enableNudges, forKey: Keys.enableNudges) } }
  /// Where the sidebar sits (`SidebarPlacement`): app-wide, this Mac's only (live sync doesn't carry it).
  public var sidebarPlacement: SidebarPlacement { didSet { defaults.set(sidebarPlacement.rawValue, forKey: Keys.sidebarPlacement) } }
  /// Vertical spacing of page rows in the sidebar (`SidebarSpacing`): app-wide, this Mac's only (live sync doesn't carry it).
  public var sidebarSpacing: SidebarSpacing { didSet { defaults.set(sidebarSpacing.rawValue, forKey: Keys.sidebarSpacing) } }
  /// How big Dew's own text is (`TextSize`): app-wide, this Mac's only (live sync doesn't carry it).
  public var textSize: TextSize { didSet { defaults.set(textSize.rawValue, forKey: Keys.textSize) } }
  /// Settings › Passwords & AutoFill "Ask for your Mac password" (`PasswordsUnlockLimit`): this Mac's only (live sync doesn't
  /// carry it).
  public var passwordsUnlock: PasswordsUnlockLimit { didSet { defaults.set(passwordsUnlock.rawValue, forKey: Keys.passwordsUnlock) } }
  /// "Notifications — From webpages" (default: show all).
  public var notificationSetting: WebNotificationSetting { didSet { defaults.set(notificationSetting.rawValue, forKey: Keys.notificationSetting) } }
  /// Settings › Advanced › Experimental "Play protected video with WebKit": pages on Dew's
  /// DRM list open in a WebKit page (FairPlay) with a Safari-shaped user agent, with the fallback to Chromium and to
  /// Safari or Chrome (`WebKitRouting`). On by default; off, nothing of it runs and WebKit never loads.
  /// This Mac's only.
  public var playProtectedVideoWithWebKit: Bool {
    didSet { defaults.set(playProtectedVideoWithWebKit, forKey: Keys.playProtectedVideoWithWebKit) }
  }
  /// Settings › Advanced › Experimental "Per-page profiles": a page can have a profile of its own (`BrowserTab.profileID`),
  /// set from its menu; the others use their workspace's. Off by default. Synced with the account, so every Mac loads a
  /// page in the same profile. Every flip, however it's made (Settings, `dew settings`, another Mac), reaches
  /// `onPerPageProfilesChange`.
  public var perPageProfiles: Bool {
    didSet {
      defaults.set(perPageProfiles, forKey: Keys.perPageProfiles)
      if oldValue != perPageProfiles { onPerPageProfilesChange?() }
    }
  }
  /// Told of every flip of `perPageProfiles`: the app tells the library (`BrowserLibrary.perPageProfiles`).
  @ObservationIgnored public var onPerPageProfilesChange: (() -> Void)?
  /// Experimental "Hardware video on YouTube" (`YouTubeVideoCodec`; default on for now).
  public var preferHardwareVideoOnYouTube: Bool {
    didSet { defaults.set(preferHardwareVideoOnYouTube, forKey: Keys.preferHardwareVideoOnYouTube) }
  }
  /// Preferences › External links "Peek links from favorites" / "… from pinned pages" (default on): a link
  /// a favorite or a pinned page opens as a new page shows in Peek over it instead (`TabRuntime.opensInPeek`).
  public var peekFavoriteLinks: Bool { didSet { defaults.set(peekFavoriteLinks, forKey: Keys.peekFavoriteLinks) } }
  public var peekPinnedPageLinks: Bool { didSet { defaults.set(peekPinnedPageLinks, forKey: Keys.peekPinnedPageLinks) } }
  /// Settings › Pages and Links "Show the project behind local pages": on a page served from
  /// this Mac, Dew reads which process and folder serve it. On by default; off, nothing is read and what was kept goes.
  public var localProjects: Bool { didSet { defaults.set(localProjects, forKey: Keys.localProjects) } }
  /// Settings › Pages and Links "Keep dev servers running when Dew quits": off by
  /// default, so servers Dew started stop when it quits.
  public var localProjectsKeepServers: Bool { didSet { defaults.set(localProjectsKeepServers, forKey: Keys.localProjectsKeepServers) } }
  /// Settings › AI "Allow agents": the `dew` tool (and agents run with it) can use the pages,
  /// settings and shortcuts (`DewControlServer`). Off by default; dev and test launches register it on. Sealed
  /// (`installAgentSwitchSeals`).
  public var allowCommandLineControl: Bool {
    didSet { storeAgentSwitch(\.allowCommandLineControl, key: Keys.allowCommandLineControl, sealKey: Keys.allowCommandLineControlSeal,
                              seal: agentSwitchSeals?.commandLine) }
  }
  /// "Continue agents after restarts" (default on; this Mac's and this account's, never synced): an agent cut off by an
  /// update, a quit or a crash carries on by itself when Dew opens again: Settings ›
  /// AI, read by the launch pass.
  public var continueAgentsAfterRestarts: Bool {
    didSet { defaults.set(continueAgentsAfterRestarts, forKey: Keys.continueAgentsAfterRestarts) }
  }
  /// Settings › AI › Dew Agent "Auto-collapse Ask Dew" (default off): closes the Ask Dew panel when switching pages,
  /// opening a new page or changing workspace (`AskDewAutoCollapse`).
  public var autoCollapseAskDew: Bool {
    didSet { defaults.set(autoCollapseAskDew, forKey: Keys.autoCollapseAskDew) }
  }
  /// Settings › AI "Full access" (default off; this account's, never synced): outside agents may change settings, answer
  /// Dew's permission questions, go past certificate warnings and read cookies (`OutsideAgentAccess`). Never changed
  /// through `dew`. Sealed (`installAgentSwitchSeals`).
  public var agentsFullAccess: Bool {
    didSet { storeAgentSwitch(\.agentsFullAccess, key: Keys.agentsFullAccess, sealKey: Keys.agentsFullAccessSeal, seal: agentSwitchSeals?.fullAccess) }
  }

  /// The seals on "Allow agents" and "Full access", as on auto mode's switches (`DewAgentAutoModeSeal`, each with its own
  /// token): an "on" written outside Dew (`defaults write`, an agent's shell) reads as off, as does an on whose seal is
  /// missing or doesn't hold. Nil until `installAgentSwitchSeals`.
  public struct AgentSwitchSeals: Sendable {
    public var commandLine: DewAgentAutoModeSeal
    public var fullAccess: DewAgentAutoModeSeal
    public init(commandLine: DewAgentAutoModeSeal, fullAccess: DewAgentAutoModeSeal) { self.commandLine = commandLine; self.fullAccess = fullAccess }
  }
  @ObservationIgnored public private(set) var agentSwitchSeals: AgentSwitchSeals?
  /// Set while `installAgentSwitchSeals` reads the switches back: nothing is written or sealed then.
  @ObservationIgnored private var readingAgentSwitches = false

  /// Checks both switches' stored "on" against their seals, once the Keychain is at hand (`AppDelegate.openAccountData`).
  /// `commandLineWithoutSeal`: the launch lets agents in unasked (`LaunchOptions.letsAgentsInUnasked`: a test run or a
  /// dev copy in a profile of its own, in a build with the test harness), so "Let agents control Dew" reads on
  /// without a seal unless it was turned off. Only that launch condition stands in for the seal: nothing
  /// written to the defaults does, and Full access always needs its seal.
  public func installAgentSwitchSeals(_ seals: AgentSwitchSeals, commandLineWithoutSeal: Bool = false) {
    agentSwitchSeals = seals
    readingAgentSwitches = true
    defer { readingAgentSwitches = false }
    let commandLineStored = defaults.object(forKey: Keys.allowCommandLineControl) as? Bool
    allowCommandLineControl = commandLineWithoutSeal
      ? commandLineStored != false
      : commandLineStored == true && seals.commandLine.holds(defaults.string(forKey: Keys.allowCommandLineControlSeal))
    agentsFullAccess = defaults.bool(forKey: Keys.agentsFullAccess) && seals.fullAccess.holds(defaults.string(forKey: Keys.agentsFullAccessSeal))
  }

  /// A switch turned on or off in Dew: stored, and with a seal, sealed (a new token) or unsealed (its token deleted). A
  /// Keychain that won't take the token leaves it off.
  private func storeAgentSwitch(_ path: ReferenceWritableKeyPath<Preferences, Bool>, key: String, sealKey: String, seal: DewAgentAutoModeSeal?) {
    guard !readingAgentSwitches else { return }
    let on = self[keyPath: path]
    defaults.set(on, forKey: key)
    guard let seal else { return }
    if on, let digest = seal.turnOn() {
      defaults.set(digest, forKey: sealKey)
      return
    }
    seal.turnOff()
    defaults.removeObject(forKey: sealKey)
    if on {
      readingAgentSwitches = true
      self[keyPath: path] = false
      readingAgentSwitches = false
      defaults.set(false, forKey: key)
    }
  }
  /// Settings › General "Suggestions" (default on): Dew offers a change when the person repeats something (`Suggestions`).
  public var suggestions: Bool { didSet { defaults.set(suggestions, forKey: Keys.suggestions) } }
  public var fillCardsAndAddresses: Bool { didSet { defaults.set(fillCardsAndAddresses, forKey: Keys.fillCardsAndAddresses) } }
  /// Settings › General "Share usage stats" (default on): Dew tells PostHog which features are used
  /// (`AnalyticsClient`, docs/analytics.md). Off: nothing is queued or sent.
  public var shareUsageStats: Bool { didSet { defaults.set(shareUsageStats, forKey: Keys.shareUsageStats) } }
  /// Whether "Share usage stats" was ever set in this data (by the person, or by sync); never set, it reads on
  /// (`LiveSyncRecords.takeUsageStatsAnOlderBuildKept`).
  public var shareUsageStatsIsSet: Bool { defaults.object(forKey: Keys.shareUsageStats) != nil }
  /// "Preferred Language — Default language for translation" (default: the system language, English → English (US)).
  public var preferredLanguage: String { didSet { defaults.set(preferredLanguage, forKey: Keys.preferredLanguage) } }
  /// The translator popover's "Don't show for <Language>" switches: page languages (ISO 639 codes) it no longer opens
  /// for by itself (default none).
  public var languagesWithTranslationDisabled: [String] {
    didSet { defaults.set(languagesWithTranslationDisabled, forKey: Keys.languagesWithTranslationDisabled) }
  }
  /// "Always allow opening <App>" (the "Open <App>?" question): the apps pages open without asking, by bundle id.
  public var appsOpenedWithoutAsking: [String] {
    didSet { defaults.set(appsOpenedWithoutAsking, forKey: Keys.appsOpenedWithoutAsking) }
  }
  /// "Your buttons": the top bar's and the title bar's (`ButtonLayout`; "Edit buttons…"). Nothing stored is the
  /// default buttons, and so is a layout set back to them ("Reset to default" stores nothing).
  public var buttonLayout: ButtonLayout {
    didSet {
      guard buttonLayout != oldValue else { return }
      if buttonLayout.isStandard { defaults.removeObject(forKey: Keys.buttonLayout) } else { defaults.set(buttonLayout.storage, forKey: Keys.buttonLayout) }
      // The person's icons (`CommandIcons`): surfaces that don't observe the layout redraw on this.
      if buttonLayout.icons != oldValue.icons { NotificationCenter.default.post(name: CommandIcons.changed, object: self) }
    }
  }

  /// Live sync has run in a build that knows `buttonLayout` (`LiveSyncRecords.takeButtonsAnOlderBuildKept`). Not synced.
  public var liveSyncKnowsButtons: Bool {
    get { defaults.bool(forKey: Keys.liveSyncKnowsButtons) }
    set { defaults.set(newValue, forKey: Keys.liveSyncKnowsButtons) }
  }

  public init(defaults: UserDefaults = .standard) {
    let savesHistory = defaults.object(forKey: Keys.savesBrowsingHistory) as? Bool ?? true
    historyRecording = HistoryRecording(enabled: savesHistory)
    savesBrowsingHistory = savesHistory
    self.defaults = defaults
    Self.moveLegacyKeys(in: defaults)
    colorScheme = defaults.string(forKey: Keys.colorScheme).flatMap(ColorSchemeSetting.init(rawValue:)) ?? .magic
    customTheme = defaults.data(forKey: Keys.customTheme).flatMap { try? JSONDecoder().decode(CustomTheme.self, from: $0) } ?? .default
    customHomepageBackgroundFile = defaults.string(forKey: Keys.customHomepageBackgroundFile)
    customHomepageBackgroundName = defaults.string(forKey: Keys.customHomepageBackgroundName)
    usesCustomHomepageBackground = defaults.bool(forKey: Keys.usesCustomHomepageBackground)
    enableAnimations = defaults.object(forKey: Keys.enableAnimations) as? Bool ?? true
    orderedPinnedTabList = defaults.object(forKey: Keys.orderedPinnedTabList) as? Bool ?? false
    onlyColorLoadedTabIcons = defaults.object(forKey: Keys.onlyColorLoadedTabIcons) as? Bool ?? true
    enableAutomaticPageSuspension = defaults.object(forKey: Keys.enableAutomaticPageSuspension) as? Bool ?? true
    pageUnloadDelay = (defaults.object(forKey: Keys.pageUnloadDelay) as? Int).map(PageUnloadDelay.init(nearest:)) ?? .standardOnThisMac
    askBeforeKeepingLoaded = defaults.object(forKey: Keys.askBeforeKeepingLoaded) as? Bool ?? true
    preloadTopSites = defaults.object(forKey: Keys.preloadTopSites) as? Bool ?? true
    addressBarInSidebar = defaults.bool(forKey: Keys.addressBarInSidebar)
    stoplightIsland = defaults.bool(forKey: Keys.stoplightIsland)
    showURLInTitleBar = defaults.object(forKey: Keys.showURLInTitleBar) as? Bool ?? false
    enableAutoHideTopBar = defaults.object(forKey: Keys.enableAutoHideTopBar) as? Bool ?? false
    reduceHints = defaults.object(forKey: Keys.reduceHints) as? Bool ?? false
    pagePreviews = defaults.object(forKey: Keys.pagePreviews) as? Bool ?? true
    missionControlOverlay = defaults.object(forKey: Keys.missionControlOverlay) as? Bool ?? false
    showLinksOnHover = defaults.object(forKey: Keys.showLinksOnHover) as? Bool ?? false
    automaticPageWidthFit = defaults.object(forKey: Keys.automaticPageWidthFit) as? Bool ?? true
    automaticPictureInPicture = defaults.object(forKey: Keys.automaticPictureInPicture) as? Bool ?? true
    rememberSidePagePerWorkspace = defaults.object(forKey: Keys.rememberSidePagePerWorkspace) as? Bool ?? true
    newPagePosition = defaults.string(forKey: Keys.newPagePosition).flatMap(NewPagePosition.init(rawValue:)) ?? .top
    favoriteRows = (defaults.object(forKey: Keys.favoriteRows) as? Int).flatMap(BrowserLibrary.favoriteRows(_:)) ?? BrowserLibrary.defaultFavoriteRows
    workspaceSwitchLanding = defaults.string(forKey: Keys.workspaceSwitchLanding)
      .flatMap(WorkspaceSwitchLanding.init(rawValue:)) ?? .lastVisited
    downloadsFolder = Self.storedDownloadsFolder(defaults)
    classicSidebarChoice = defaults.object(forKey: Keys.classicSidebar) as? Bool ?? Self.classicSidebarDefault
    classicSidebarShown = Self.classicSidebarShownDefault
    developerModeChoice = defaults.object(forKey: Keys.developerMode) as? Bool ?? Self.developerModeDefault
    developerModeShown = Self.developerModeShownDefault
    (developerSpeedStored, developerSlowsWholeClockStored) = Self.storedDeveloperSpeed(defaults)
    allowThirdPartyCookies = defaults.object(forKey: Keys.allowThirdPartyCookies) as? Bool ?? false
    allowSignInPrompts = defaults.object(forKey: Keys.allowSignInPrompts) as? Bool ?? true
    highRefreshRate = Self.storedHighRefreshRate(defaults)
    enableNudges = defaults.object(forKey: Keys.enableNudges) as? Bool ?? true
    notificationSetting = defaults.string(forKey: Keys.notificationSetting).flatMap(WebNotificationSetting.init(rawValue:)) ?? .all
    sidebarPlacement = defaults.string(forKey: Keys.sidebarPlacement).flatMap(SidebarPlacement.init(rawValue:)) ?? .left
    sidebarSpacing = defaults.string(forKey: Keys.sidebarSpacing).flatMap(SidebarSpacing.init(rawValue:)) ?? .default
    textSize = defaults.string(forKey: Keys.textSize).flatMap(TextSize.init(rawValue:)) ?? .default
    passwordsUnlock = defaults.string(forKey: Keys.passwordsUnlock).flatMap(PasswordsUnlockLimit.init(rawValue:)) ?? .default
    preferHardwareVideoOnYouTube = defaults.object(forKey: Keys.preferHardwareVideoOnYouTube) as? Bool ?? true
    playProtectedVideoWithWebKit = defaults.object(forKey: Keys.playProtectedVideoWithWebKit) as? Bool ?? true
    perPageProfiles = defaults.object(forKey: Keys.perPageProfiles) as? Bool ?? false
    peekFavoriteLinks = defaults.object(forKey: Keys.peekFavoriteLinks) as? Bool ?? true
    peekPinnedPageLinks = defaults.object(forKey: Keys.peekPinnedPageLinks) as? Bool ?? true
    localProjects = defaults.object(forKey: Keys.localProjects) as? Bool ?? true
    localProjectsKeepServers = defaults.object(forKey: Keys.localProjectsKeepServers) as? Bool ?? false
    allowCommandLineControl = defaults.object(forKey: Keys.allowCommandLineControl) as? Bool ?? false
    continueAgentsAfterRestarts = defaults.object(forKey: Keys.continueAgentsAfterRestarts) as? Bool ?? true
    autoCollapseAskDew = defaults.object(forKey: Keys.autoCollapseAskDew) as? Bool ?? false
    agentsFullAccess = defaults.object(forKey: Keys.agentsFullAccess) as? Bool ?? false
    suggestions = defaults.object(forKey: Keys.suggestions) as? Bool ?? true
    fillCardsAndAddresses = defaults.object(forKey: Keys.fillCardsAndAddresses) as? Bool ?? true
    shareUsageStats = defaults.object(forKey: Keys.shareUsageStats) as? Bool ?? true
    preferredLanguage = defaults.string(forKey: Keys.preferredLanguage) ?? TranslationLanguage.defaultPreferred()
    languagesWithTranslationDisabled = defaults.stringArray(forKey: Keys.languagesWithTranslationDisabled) ?? []
    appsOpenedWithoutAsking = defaults.stringArray(forKey: Keys.appsOpenedWithoutAsking) ?? []
    buttonLayout = ButtonLayout(storage: defaults.dictionary(forKey: Keys.buttonLayout)) ?? .standard
    // Retired keys earlier builds wrote: the "Liquid Glass" setting (the glass is on wherever macOS has it), the
    // test builds' Liquid Glass slider and the Glass Window Background switch.
    for key in ["liquidGlass", "liquidGlassTint", "glassBackground"] where defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
  }

  /// The user's Downloads folder (the default download location).
  public nonisolated static var defaultDownloadsFolder: URL {
    FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].resolvingSymlinksInPath()
  }

  private static func storedDownloadsFolder(_ defaults: UserDefaults) -> URL? {
    guard let path = defaults.string(forKey: Keys.downloadsFolder) else { return defaultDownloadsFolder }
    return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
  }

  // MARK: Bool preferences by key (commands, Preferences rows)

  public func bool(_ key: AppPreference) -> Bool {
    switch key {
    case .allowThirdPartyCookies: return allowThirdPartyCookies
    case .allowSignInPrompts: return allowSignInPrompts
    case .showLinksOnHover: return showLinksOnHover
    case .automaticPageWidthFit: return automaticPageWidthFit
    case .automaticPictureInPicture: return automaticPictureInPicture
    case .rememberSidePagePerWorkspace: return rememberSidePagePerWorkspace
    case .classicSidebar: return classicSidebar
    case .enableAutomaticPageSuspension: return enableAutomaticPageSuspension
    case .enableAutoHideTopbar: return enableAutoHideTopBar
    case .enableAnimations: return enableAnimations
    case .reduceHints: return reduceHints
    case .pagePreviews: return pagePreviews
    case .missionControlOverlay: return missionControlOverlay
    case .orderedPinnedTabList: return orderedPinnedTabList
    case .addressBarInSidebar: return addressBarInSidebar
    case .stoplightIsland: return stoplightIsland
    case .showUrlInTitleBar: return showURLInTitleBar
    case .enableNudges: return enableNudges
    case .onlyColorLoadedTabIcons: return onlyColorLoadedTabIcons
    case .preferHardwareVideoOnYouTube: return preferHardwareVideoOnYouTube
    case .preloadTopSites: return preloadTopSites
    case .askBeforeKeepingLoaded: return askBeforeKeepingLoaded
    case .playProtectedVideoWithWebKit: return playProtectedVideoWithWebKit
    case .perPageProfiles: return perPageProfiles
    case .peekFavoriteLinks: return peekFavoriteLinks
    case .peekPinnedPageLinks: return peekPinnedPageLinks
    case .localProjects: return localProjects
    case .localProjectsKeepServers: return localProjectsKeepServers
    case .allowCommandLineControl: return allowCommandLineControl
    case .continueAgentsAfterRestarts: return continueAgentsAfterRestarts
    case .autoCollapseAskDew: return autoCollapseAskDew
    case .agentsFullAccess: return agentsFullAccess
    case .suggestions: return suggestions
    case .fillCardsAndAddresses: return fillCardsAndAddresses
    case .shareUsageStats: return shareUsageStats
    case .developerMode: return developerMode
    }
  }

  public func setBool(_ key: AppPreference, _ value: Bool) {
    switch key {
    case .allowThirdPartyCookies: allowThirdPartyCookies = value
    case .allowSignInPrompts: allowSignInPrompts = value
    case .showLinksOnHover: showLinksOnHover = value
    case .automaticPageWidthFit: automaticPageWidthFit = value
    case .automaticPictureInPicture: automaticPictureInPicture = value
    case .rememberSidePagePerWorkspace: rememberSidePagePerWorkspace = value
    case .classicSidebar: classicSidebar = value
    case .enableAutomaticPageSuspension: enableAutomaticPageSuspension = value
    case .enableAutoHideTopbar: enableAutoHideTopBar = value
    case .enableAnimations: enableAnimations = value
    case .reduceHints: reduceHints = value
    case .pagePreviews: pagePreviews = value
    case .missionControlOverlay: missionControlOverlay = value
    case .orderedPinnedTabList: orderedPinnedTabList = value
    case .addressBarInSidebar: addressBarInSidebar = value
    case .stoplightIsland: stoplightIsland = value
    case .showUrlInTitleBar: showURLInTitleBar = value
    case .enableNudges: enableNudges = value
    case .onlyColorLoadedTabIcons: onlyColorLoadedTabIcons = value
    case .preferHardwareVideoOnYouTube: preferHardwareVideoOnYouTube = value
    case .preloadTopSites: preloadTopSites = value
    case .askBeforeKeepingLoaded: askBeforeKeepingLoaded = value
    case .playProtectedVideoWithWebKit: playProtectedVideoWithWebKit = value
    case .perPageProfiles: perPageProfiles = value
    case .peekFavoriteLinks: peekFavoriteLinks = value
    case .peekPinnedPageLinks: peekPinnedPageLinks = value
    case .localProjects: localProjects = value
    case .localProjectsKeepServers: localProjectsKeepServers = value
    case .allowCommandLineControl: allowCommandLineControl = value
    case .continueAgentsAfterRestarts: continueAgentsAfterRestarts = value
    case .autoCollapseAskDew: autoCollapseAskDew = value
    case .agentsFullAccess: agentsFullAccess = value
    case .suggestions: suggestions = value
    case .fillCardsAndAddresses: fillCardsAndAddresses = value
    case .shareUsageStats: shareUsageStats = value
    case .developerMode: developerMode = value
    }
  }

  /// Where earlier builds kept the preferences whose names changed. The others kept their original names, stored as
  /// before.
  static let legacyKeys: [(key: String, legacy: String)] =
    EarlierNames.settingFields.map { (key: $0.value, legacy: $0.key) }  // pinned pages and favorites, before sync format 1

  /// "High refresh rate" as stored: the choice, if the switch's key still agrees with it (true only for Always), else
  /// the switch's (on: Always; off: Off, kept for anyone who turned it off). Neither stored, so never chosen (a new
  /// Mac, or the switch never touched in an earlier build): When plugged in.
  public static func storedHighRefreshRate(_ defaults: UserDefaults) -> HighRefreshRate {
    let switchOn = defaults.object(forKey: Keys.highRefreshRate) as? Bool
    if let mode = defaults.string(forKey: Keys.highRefreshRateMode).flatMap(HighRefreshRate.init(rawValue:)),
       (mode == .on) == (switchOn ?? false) {
      return mode
    }
    guard let switchOn else { return .pluggedIn }
    return switchOn ? .on : .off
  }

  /// Earlier builds' values move to Dew's keys (once: the old keys go).
  static func moveLegacyKeys(in defaults: UserDefaults) {
    for (key, legacy) in legacyKeys {
      guard let value = defaults.object(forKey: legacy) else { continue }
      if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
      defaults.removeObject(forKey: legacy)
    }
  }

  public enum Keys {
    public static let colorScheme = "colorScheme"
    public static let customTheme = "customTheme"
    public static let customHomepageBackgroundFile = "customHomepageBackgroundFile"
    public static let customHomepageBackgroundName = "customHomepageBackgroundName"
    public static let usesCustomHomepageBackground = "usesCustomHomepageBackground"
    public static let enableAnimations = "enableAnimations"
    public static let orderedPinnedTabList = "orderedPinnedTabList"
    public static let onlyColorLoadedTabIcons = "onlyColorLoadedTabIcons"
    public static let enableAutomaticPageSuspension = "enableAutomaticPageSuspension"
    /// "Unload after"'s seconds (`PageUnloadDelay`).
    public static let pageUnloadDelay = "pageUnloadDelay"
    public static let addressBarInSidebar = "addressBarInSidebar"
    public static let stoplightIsland = "stoplightIsland"
    public static let showURLInTitleBar = "showUrlInTitleBar"
    public static let enableAutoHideTopBar = "enableAutoHideTopbar"
    public static let reduceHints = "reduceHints"
    public static let pagePreviews = "pagePreviews"
    public static let missionControlOverlay = "missionControlOverlay"
    public static let showLinksOnHover = "showLinksOnHover"
    public static let automaticPageWidthFit = "automaticPageWidthFit"
    public static let automaticPictureInPicture = "automaticPictureInPicture"
    public static let rememberSidePagePerWorkspace = "rememberSidePagePerWorkspace"
    public static let newPagePosition = "newPagePosition"
    public static let favoriteRows = "favoriteRows"
    public static let workspaceSwitchLanding = "workspaceSwitchLanding"
    public static let downloadsFolder = "downloadsFolder"
    public static let classicSidebar = "classicSidebar"
    public static let developerMode = "developerMode"
    public static let developerSpeed = "developerSpeed"
    public static let developerSlowsWholeClock = "developerSlowsWholeClock"
    /// Speed's two settings before it, carried over once (`storedDeveloperSpeed`).
    static let oldDeveloperAnimationSpeed = "developerAnimationSpeed"
    static let oldDeveloperSlowMotion = "developerSlowMotion"
    public static let allowThirdPartyCookies = "allowThirdPartyCookies"
    public static let allowSignInPrompts = "allowSignInPrompts"
    /// The old "High refresh rate (120 FPS)" switch's: true only for Always (`highRefreshRate`).
    public static let highRefreshRate = "highRefreshRate"
    /// "High refresh rate"'s choice (`HighRefreshRate`'s raw value), beside the switch's key.
    public static let highRefreshRateMode = "highRefreshRateMode"
    public static let enableNudges = "enableNudges"
    public static let notificationSetting = "notificationSetting"
    public static let sidebarPlacement = "sidebarPlacement"
    public static let sidebarSpacing = "sidebarSpacing"
    public static let textSize = "textSize"
    public static let passwordsUnlock = "passwordsUnlock"
    public static let preferHardwareVideoOnYouTube = "preferHardwareVideoOnYouTube"
    public static let savesBrowsingHistory = "savesBrowsingHistory"
    public static let preloadTopSites = "preloadTopSites"
    public static let askBeforeKeepingLoaded = "askBeforeKeepingLoaded"
    public static let playProtectedVideoWithWebKit = "playProtectedVideoWithWebKit"
    public static let perPageProfiles = "perPageProfiles"
    public static let peekFavoriteLinks = "peekFavoriteLinks"
    public static let peekPinnedPageLinks = "peekPinnedPageLinks"
    public static let localProjects = "localProjects"
    public static let localProjectsKeepServers = "localProjectsKeepServers"
    public static let allowCommandLineControl = DewWire.commandLineControlKey
    public static let continueAgentsAfterRestarts = "continueAgentsAfterRestarts"
    public static let autoCollapseAskDew = "autoCollapseAskDew"
    public static let agentsFullAccess = "agentsFullAccess"
    public static let allowCommandLineControlSeal = "allowCommandLineControlSeal"
    public static let agentsFullAccessSeal = "agentsFullAccessSeal"
    public static let suggestions = "suggestions"
    public static let fillCardsAndAddresses = "fillCardsAndAddresses"
    public static let shareUsageStats = "shareUsageStats"
    public static let preferredLanguage = "preferredLanguage"
    public static let languagesWithTranslationDisabled = "languagesWithTranslationDisabled"
    public static let appsOpenedWithoutAsking = "appsOpenedWithoutAsking"
    public static let buttonLayout = "buttonLayout"
    public static let liveSyncKnowsButtons = "liveSyncKnowsButtons"
  }
}
