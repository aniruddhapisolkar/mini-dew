import AppKit
import DewCore
import LocalAuthentication
import Observation

/// "Import from other browsers":
/// the browser grid, the "Import from {Browser}" step with its profile / data-type options, the macOS permissions it
/// needs (Safari's folders, authorized in an open panel, else Full Disk Access; the "access data from …" prompt macOS 27
/// shows for Chrome, Brave, Edge and Firefox; the Keychain prompt for Chromium cookies and passwords), progress, the
/// result, and the same Web Store extensions installed by themselves (`installExtensions`).
///
/// `ImportFlow` is the state a UI shows (the modal, onboarding's page, the new setup); `ImportSystem` runs it:
/// `refreshBrowsers` → `select` → (`allowAccess`) → `startImport` → `retryDeclined` / `finishWithoutDeclined` /
/// `cancelImport`. Nothing is read from a protected browser before the user picks it, every macOS prompt is asked at
/// most once per import (the Keychain once per browser while the import UI is up), and every stop says why.
///
/// Wiring: create once after `CommandSystem` (and `ExtensionsSystem`), e.g.
/// ```
/// let importer = ImportSystem(commands: commandSystem, library: app.library, database: app.database, engine: engine)
/// importer.onImportApplied = { _ in Task { await app.historyIndex.load(from: app.historyStore); app.refreshDisplayedTabs(immediately: true) } }
/// importer.savePasswords = { await passwords.importRows($0) }
/// ```
/// and call `presentImport()` from a menu item ("Import from Browser"). The command bar's "Migrate browser" /
/// "Import bookmarks|cookies|history|extensions|pages" commands present the same flow through `.syncBrowserView`.
@MainActor
@Observable
final class ImportSystem {
  @ObservationIgnored let commands: CommandSystem
  @ObservationIgnored let library: BrowserLibrary
  @ObservationIgnored let database: AppDatabase
  @ObservationIgnored weak var engine: (any BrowserEngine)?
  @ObservationIgnored var locator = BrowserImportLocator()
  /// Keychain by default; the snapshot driver / tests swap it. Asked through `keys`, which keeps a "yes" while the
  /// import UI is up, so a retry or another profile doesn't ask again.
  @ObservationIgnored var keyProvider: any SafeStorageKeyProvider = KeychainSafeStorageKeyProvider() {
    didSet { keys = CachingSafeStorageKeyProvider(base: keyProvider) }
  }
  @ObservationIgnored private(set) var keys = CachingSafeStorageKeyProvider(base: KeychainSafeStorageKeyProvider())
  /// Resolve browser app icons through Launch Services (off for snapshots: symbols only).
  @ObservationIgnored var usesAppIcons = true
  /// The profile's preferences: an import left waiting by "Quit & Reopen".
  @ObservationIgnored var defaults: UserDefaults = .standard
  /// Opens a System Settings pane (E2E: recorded instead).
  @ObservationIgnored var openSystemSettings: (URL) -> Void = { NSWorkspace.shared.open($0) }
  /// Shows the open panel that authorizes a folder macOS keeps private (one of Safari's, a protected browser's data
  /// folder: `ImportFolderPanel`); true once the user chose Authorize on it (E2E: scripted instead).
  @ObservationIgnored var authorizeFolder: @MainActor (_ folder: URL, _ prompt: ImportFolderPanel.Prompt) async -> Bool = {
    await ImportFolderPanel.authorize($0, prompt: $1)
  }
  /// Closes that panel when the import it was for stops (Back, Later, another browser, signing out).
  @ObservationIgnored var cancelFolderPanel: @MainActor () -> Void = { ImportFolderPanel.cancel() }
  /// E2E: a fixture home's Chrome / Brave / Edge / Firefox folder counts as kept by macOS, like the real one.
  @ObservationIgnored var treatsFixtureHomeAsProtected = false
  /// The store behind an import's extension installs; nil: the engine's (`EngineWebStoreInstaller`). E2E: scripted.
  @ObservationIgnored var webStore: (any WebStoreInstalling)?
  /// The open account's data folder ("" where the Mac's data isn't divided): an import's unfinished extension installs
  /// resume only for it (`resumeExtensionInstalls`).
  @ObservationIgnored var accountKey = ""
  /// The data folder (the account's, or a `--user-data-dir` profile's): imported extensions' data is staged in it.
  @ObservationIgnored var dataDirectory: URL?
  /// The setup is on screen (`AppState.onboarding`): a resumed install run's prompt and toast wait for it to be done.
  @ObservationIgnored var setupIsShowing: () -> Bool = { false }
  /// The installs a launch picked up (`resumeExtensionInstalls`), kept until they're done.
  @ObservationIgnored var resumedInstaller: ImportExtensionInstaller?

  // MARK: App hooks

  /// Called after an import changed the library / history / shelves: reload the history index, refresh the sidebar.
  @ObservationIgnored var onImportApplied: (BrowserImportSummary) -> Void = { _ in }
  /// SigmaOS listed from this Mac's real home (`ImportBrowser.sigmaOS`): off for a dev copy or test run, which never
  /// read the real SigmaOS. A fixture home lists it whenever its store is there.
  @ObservationIgnored var offersSigmaOS = true
  /// SigmaOS's saved passwords (`SigmaOSPasswordImportFlow`): how many there are (no Touch ID, nil when unknown), and
  /// bringing them over (Touch ID first). Nil: SigmaOS's import has no passwords to count.
  @ObservationIgnored var countSigmaOSPasswords: (@MainActor () async -> Int?)?
  @ObservationIgnored var bringOverSigmaOSPasswords: (@MainActor () async -> SigmaOSPasswordImportFlow.ImportOutcome)?
  /// A SigmaOS account, listed as its own source (`ImportBrowser.sigmaOSAccount`) in setup only, and bringing it over.
  /// Only Dew's own build has one (`SigmaOSAccountExtras.importerMade`); nil lists none.
  @ObservationIgnored var sigmaOSAccount: (any SigmaOSAccountSource)?
  /// Reads SigmaOS's store off the main actor (E2E: a store built in code, read the same way past macOS's check).
  @ObservationIgnored var readSigmaOS: @Sendable (BrowserImportLocator) -> SigmaOSImportScanner.Result = {
    SigmaOSImportScanner(locator: $0).scan()
  }
  /// Saves imported logins to Dew Keychain (`PasswordsSystem.importRows`); returns how many were saved.
  @ObservationIgnored var savePasswords: (([ImportedPassword]) async -> Int)?

  /// The flow shown by the current `.syncBrowserView` presentation (views observe the flow itself).
  @ObservationIgnored private(set) var flow: ImportFlow?
  /// The modal's flow, also before its view asked for it.
  var currentFlow: ImportFlow? { flow ?? carriedFlow }
  @ObservationIgnored private var flowModalID: UUID?
  /// Carried into the next presentation.
  @ObservationIgnored private var carriedFlow: ImportFlow?

  var env: CommandEnvironment { commands.env }
  var context: any CommandContext { commands.env.context }

  init(commands: CommandSystem, library: BrowserLibrary, database: AppDatabase, engine: (any BrowserEngine)?) {
    self.commands = commands
    self.library = library
    self.database = database
    self.engine = engine
    commands.importer = self
    // Coming back from System Settings with a click on the window must not close the import that waits for it.
    commands.env.modals.keepsModalOnBackdropClick = { [weak self] modal in
      guard case .syncBrowserView = modal, let flow = self?.currentFlow else { return false }
      return [.checking, .waitingForBrowserData, .authorizingFolder, .waitingForFullDiskAccess].contains(flow.access)
    }
  }

  /// Onboarding's page flow (inline, not a modal).
  @ObservationIgnored weak var inlineFlow: ImportFlow?

  // MARK: Entry points

  /// Opens the import modal (all data types, or `types` only; a single type starts once a browser is confirmed).
  func presentImport(types: [ImportDataType]? = nil, browser: ImportBrowser? = nil) {
    loadAppIcons()
    let flow = ImportFlow(presetTypes: types)
    refreshBrowsers(flow)
    if let browser {
      select(browser, in: flow)
    } else if let first = SetupImport.sources(flow).first(where: \.hasData)?.browser ?? SetupImport.sources(flow).first?.browser {
      chooseBrowser(first, in: flow, checksAccess: false)
    }
    carriedFlow = flow
    env.modals.present(.syncBrowserView(importTypes: types?.map(\.migrationType)), keyboardShortcut: false)
  }

  /// The flow for a `.syncBrowserView` presentation (a fresh one per modal id, like Lazy Search).
  func flow(modalID: UUID, importTypes: [MigrationImportType]?) -> ImportFlow {
    if let flow, flowModalID == modalID { return flow }
    let next = carriedFlow ?? {
      loadAppIcons()
      let flow = ImportFlow(presetTypes: importTypes.map { $0.compactMap(ImportDataType.init) })
      refreshBrowsers(flow)
      if let first = SetupImport.sources(flow).first(where: \.hasData)?.browser ?? SetupImport.sources(flow).first?.browser {
        chooseBrowser(first, in: flow, checksAccess: false)
      }
      return flow
    }()
    carriedFlow = nil
    flow = next
    flowModalID = modalID
    return next
  }

  // MARK: Browsers

  /// Browsers offered for the flow (a single-type import only lists browsers supporting it —
  /// no Safari / Firefox for extensions, no Arc for bookmarks).
  func browsers(for flow: ImportFlow) -> [ImportBrowser] {
    guard let preset = flow.presetTypes else { return ImportBrowser.allCases }
    // SigmaOS only in the full import: its tags aren't bookmarks, its workspaces not open tabs.
    return ImportBrowser.allCases.filter { browser in browser.family != .sigmaOS && preset.allSatisfy(browser.supportedTypes.contains) }
  }

  /// True when reading this Mac's real home folder (not a synthetic fixture home used by tests or snapshots).
  var isRealHome: Bool {
    locator.homeDirectory.standardizedFileURL == BrowserImportLocator().homeDirectory.standardizedFileURL
  }

  /// Fills `flow.browsers`: on a real Mac, strictly the overlap of browsers installed on this Mac and supported by Dew
  /// (never uninstalled ghosts); on synthetic fixture homes (tests and snapshots), also includes browsers with fixture
  /// data. The system default comes first, each with what macOS will ask before it can be read and, when readable
  /// without asking, a short summary. Never brings up a prompt.
  func refreshBrowsers(_ flow: ImportFlow) {
    loadAppIcons()
    let defaultBrowser = DefaultBrowser.systemDefaultBrowser().flatMap { Bundle(url: $0)?.bundleIdentifier }.flatMap(ImportBrowser.forBundleIdentifier)
    let realHome = isRealHome
    var options: [ImportBrowserOption] = []
    for browser in browsers(for: flow) {
      // Listed by its own rule, below.
      if browser == .sigmaOSAccount { continue }
      if browser == .sigmaOS, !listsSigmaOS() { continue }
      let installed = appURLs[browser] != nil
      let hasData = browser == .safari ? installed : locator.hasData(for: browser)
      if browser != .sigmaOS {
        guard realHome ? installed : (installed || hasData) else { continue }
      }
      options.append(ImportBrowserOption(browser: browser, isInstalled: installed, hasData: hasData, isDefault: browser == defaultBrowser,
                                         permission: initialPermission(for: browser)))
    }
    // The SigmaOS account only in setup's import step (its inline flow): the import sheet never lists it.
    if flow.inline { options = listingSigmaOSAccount(options) }
    options.sort { $0.isDefault && !$1.isDefault }
    flow.browsers = options
    let importer = BrowserImporter(locator: locator, keyProvider: keys)
    // SigmaOS is counted once picked (`scanSigmaOS`): its store is read whole. Its account has nothing here to read.
    let readable = options.filter { $0.permission == nil && $0.hasData && $0.browser.family != .sigmaOS }.map(\.browser)
    Task { @MainActor [weak flow] in
      let summaries = await Task.detached(priority: .utility) { () -> [ImportBrowser: String] in
        var result: [ImportBrowser: String] = [:]
        for browser in readable { result[browser] = importer.scan(browser: browser, counting: false).summary }
        return result
      }.value
      guard let flow else { return }
      for index in flow.browsers.indices { flow.browsers[index].summary = summaries[flow.browsers[index].browser] ?? flow.browsers[index].summary }
    }
  }

  /// What `browser` can bring: its kinds, but the SigmaOS account's logins only when its listing brings them, and its
  /// passwords only once the helper counts some here (`scanSigmaOSAccount`).
  func importTypes(_ browser: ImportBrowser) -> [ImportDataType] {
    guard browser == .sigmaOSAccount else { return browser.supportedTypes }
    let logins = sigmaOSAccount?.listing?.bringsLogins == true
    return browser.supportedTypes.filter { $0 != .passwords && ($0 != .cookies || logins) }
  }

  /// The SigmaOS account the person found (`sigmaOSAccount`) next to this Mac's SigmaOS, by `SigmaOSSources`' rule: in
  /// place of it when this Mac has no store, beside it (newer first) when the account was used well after the store last
  /// changed. Each says which it is when both show.
  private func listingSigmaOSAccount(_ options: [ImportBrowserOption]) -> [ImportBrowserOption] {
    guard let found = sigmaOSAccount?.listing else { return options }
    var options = options
    let local = options.firstIndex { $0.browser == .sigmaOS }
    let changed = local == nil ? nil : locator.sigmaOS.storeLastChanged()
    // This Mac's store is looked at only when its SigmaOS is listed (never from a dev copy or test run on the real home).
    let listing = SigmaOSSources.listing(account: found, localListed: local != nil, localStore: local != nil && locator.hasData(for: .sigmaOS),
                                         localChanged: changed)
    guard listing.account else { return options }
    let account = ImportBrowserOption(browser: .sigmaOSAccount, isInstalled: false, hasData: true, isDefault: false, permission: nil,
                                      summary: Self.sigmaOSAccountLine(found))
    guard let local else { return options + [account] }
    guard listing.local else {
      options[local] = account
      return options
    }
    if let changed { options[local].summary = "On this Mac · last changed \(Self.shortDate(changed))" }
    options.insert(account, at: listing.accountFirst ? local : local + 1)
    return options
  }

  /// The SigmaOS account's line in the list: "Last used Mar 4". The device it was used on stays unsaid.
  static func sigmaOSAccountLine(_ found: SigmaOSAccountListing) -> String {
    found.lastUsed.map { "Last used \(shortDate($0))" } ?? "Your last SigmaOS session"
  }

  /// "Mar 4", with the year when it isn't this one ("Mar 4, 2025").
  static func shortDate(_ date: Date, now: Date = Date()) -> String {
    let calendar = Calendar.current
    let thisYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
    return thisYear ? date.formatted(.dateTime.month(.abbreviated).day()) : date.formatted(.dateTime.month(.abbreviated).day().year())
  }

  /// What macOS asks before anything of `browser` can be read (nil: nothing, or it already said yes). Safari: before its
  /// `types` (all it has) can be read.
  func initialPermission(for browser: ImportBrowser, types: Set<ImportDataType>? = nil) -> ImportPermission? {
    if browser.family == .safari { return canReadSafari(types ?? Set(browser.supportedTypes)) ? nil : .fullDiskAccess }
    // A browser with no data folder (installed, never opened) has nothing for macOS to keep, and no switch for it in
    // Files & Folders: no step, and the import says there's nothing to bring.
    // Whether macOS lets Dew in is what listing the folder says, once the user picks the browser (`select`) and again
    // when they go on (`allowAccess`): nothing is read before.
    if browser.dataFolderIsProtected, locator.hasData(for: browser),
       treatsFixtureHomeAsProtected || isRealHome {
      return .browserData
    }
    return nil
  }

  /// Installed browsers' app URLs (icons are put in the image cache once, outside view updates).
  @ObservationIgnored private var appURLs: [ImportBrowser: URL] = [:]
  /// Browsers shown with Dew's own copy of their icon (Chrome and SigmaOS, without their app, or in snapshots), by the key
  /// it's cached under.
  @ObservationIgnored private var bundledIconKeys: [ImportBrowser: URL] = [:]
  @ObservationIgnored private var appIconsLoaded = false

  /// The image cache's key for Dew's own copy of `browser`'s icon.
  static func bundledIconKey(_ browser: ImportBrowser) -> URL { URL(string: "dew-browser-icon:\(browser.rawValue)")! }

  /// SigmaOS is on the list of browsers (`refreshBrowsers`): its app, or only its store (the app gone, its data left),
  /// either way there's something to bring. Never from a dev copy or test run on this Mac's real home, not even whether
  /// its store is there.
  func listsSigmaOS() -> Bool {
    if isRealHome, !offersSigmaOS { return false }
    if !appIconsLoaded { loadAppIcons() }
    return appURLs[.sigmaOS] != nil || locator.hasData(for: .sigmaOS)
  }

  /// Resolves the installed browsers' app icons (Launch Services) into the command image cache, and Dew's own copies
  /// (`Browser icons` in the asset catalog) where there is one. Only two browsers show without their app: Chrome (Import
  /// your passwords' Chrome tab) and SigmaOS (listed from its data or its account), so only they have one. Snapshots
  /// (`usesAppIcons` off) use the copies, and the others' SF Symbol.
  func loadAppIcons() {
    appIconsLoaded = true
    for browser in ImportBrowser.allCases {
      if let appURL = browser.bundleIdentifiers.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
        let changed = appURLs[browser] != appURL
        appURLs[browser] = appURL
        if usesAppIcons {
          if changed || commands.imageCache.image(for: appURL) == nil {
            let image = NSWorkspace.shared.icon(forFile: appURL.path)
            image.size = NSSize(width: 64, height: 64)
            commands.imageCache.store(image, for: appURL)
          }
          continue
        }
      } else {
        appURLs.removeValue(forKey: browser)
      }
      guard bundledIconKeys[browser] == nil, let image = Self.bundledIcon(browser) else { continue }
      let key = Self.bundledIconKey(browser)
      commands.imageCache.store(image, for: key)
      bundledIconKeys[browser] = key
    }
  }

  /// Dew's own copy of the browser's icon (Chrome's and SigmaOS's).
  static func bundledIcon(_ browser: ImportBrowser) -> NSImage? {
    guard let image = NSImage(named: "browser-\(browser.rawValue)") else { return nil }
    image.size = NSSize(width: 64, height: 64)
    return image
  }

  /// The installed app's icon, else Dew's copy of it, else (last) its SF Symbol.
  func icon(for browser: ImportBrowser) -> IconSpec {
    if !appIconsLoaded { loadAppIcons() }
    // The SigmaOS account shows SigmaOS's own icon (setup badges it with a cloud).
    if browser == .sigmaOSAccount { return icon(for: .sigmaOS) }
    if usesAppIcons, let appURL = appURLs[browser] { return .image(appURL, fallback: browser.iconFallback) }
    if let key = bundledIconKeys[browser] { return .image(key, fallback: browser.iconFallback) }
    return .symbol(browser.iconFallback)
  }

  /// The icon as an image (setup's rows): the installed app's, else Dew's copy; nil leaves the symbol.
  func iconImage(for browser: ImportBrowser) -> NSImage? {
    guard case .image(let url, _) = icon(for: browser) else { return nil }
    return commands.imageCache.image(for: url)
  }

  func hasData(_ browser: ImportBrowser) -> Bool {
    // The SigmaOS account: not on this Mac.
    browser == .sigmaOSAccount ? sigmaOSAccount?.listing != nil : locator.hasData(for: browser)
  }

  /// Highlights `browser` on the picker step and starts counting it in the background (when readable without a prompt),
  /// staying on `.chooseBrowser` until the user clicks Continue.
  func chooseBrowser(_ browser: ImportBrowser, in flow: ImportFlow, checksAccess: Bool = true) {
    stopWaitingForAccess(flow)
    flow.continueRun = nil
    flow.browser = browser
    flow.profiles = []
    flow.profile = nil
    flow.excludedProfiles = []
    flow.profileScans = [:]
    flow.scan = nil
    flow.scanTask = nil
    flow.sigmaOS = nil
    flow.accessCheck = nil
    flow.scanning = false
    flow.panelFolders = []
    flow.refusedFiles = [:]
    flow.problem = nil
    flow.summary = nil
    flow.progress = nil
    flow.selectedTypes = Set(flow.presetTypes ?? flow.initialTypes ?? browser.supportedTypes).intersection(browser.supportedTypes)
    flow.kinds = importTypes(browser).map { ImportKindOption(type: $0, browser: browser) }
    flow.selectedTypes.formIntersection(importTypes(browser))
    flow.keychainAllowed = keys.hasPassword(for: browser)
    switch initialPermission(for: browser, types: flow.selectedTypes) {
    case .fullDiskAccess?: flow.access = .needsFullDiskAccess
    case .browserData?:
      flow.access = .needsBrowserData
      // SigmaOS's container is another app's data: listing it may bring up macOS's "access data from other apps"
      // before macOS 27, so it's listed at the pick only once macOS let Dew read it (`SigmaOSFolderAccess`); else
      // nothing of it before Bring it over (its heads-up comes first).
      if checksAccess, listsAtPick(browser) { checkBrowserDataAllowed(flow, browser: browser) }
    default:
      flow.access = .ready
      scan(flow)
    }
  }

  /// Picks `browser` and advances straight to What comes over (used by Setup, `presentImport(browser:)`, and scripted runs).
  func select(_ browser: ImportBrowser, in flow: ImportFlow, checksAccess: Bool = true) {
    chooseBrowser(browser, in: flow, checksAccess: checksAccess)
    flow.stage = .confirm
    if flow.singleImport { startImport(flow) }
  }

  /// Continue from the browser picker: waits for an in-flight profile scan so multi-profile browsers never skip
  /// "Pick your profiles", then routes to `.profiles` (2+ profiles) or `.confirm` (1 profile / protected folder).
  func continueFromChooseBrowser(_ flow: ImportFlow) async {
    guard let browser = flow.browser, flow.stage == .chooseBrowser, isLive(flow) else { return }
    let run = UUID()
    flow.continueRun = run
    if flow.access == .needsBrowserData, listsAtPick(browser) {
      let locator = locator
      let allowed = await Task.detached(priority: .userInitiated) { locator.refusedFolder(for: browser) == nil }.value
      if !allowed, browser == .sigmaOS { SigmaOSFolderAccess.noteRefused(in: defaults) }
      guard isLive(flow), flow.continueRun == run, flow.browser == browser, flow.stage == .chooseBrowser else { return }
      if allowed {
        flow.access = .ready
        scan(flow)
      }
    }
    if flow.scanning, let task = flow.scanTask {
      await task.value
    }
    guard isLive(flow), flow.continueRun == run, flow.browser == browser, flow.stage == .chooseBrowser else { return }
    flow.continueRun = nil
    if flow.showsProfiles {
      flow.stage = .profiles
    } else if flow.singleImport {
      flow.stage = .confirm
      startImport(flow)
    } else {
      flow.stage = .confirm
    }
  }

  /// Continue from Pick your profiles to What comes over.
  func continueFromProfiles(_ flow: ImportFlow) {
    guard flow.stage == .profiles, !flow.includedProfiles.isEmpty else { return }
    flow.stage = .confirm
    if flow.singleImport { startImport(flow) }
  }

  /// Back chevron inside the import modal.
  func goBack(_ flow: ImportFlow) {
    guard flow.stage != .importing else { return }
    flow.continueRun = nil
    stopWaitingForAccess(flow)
    flow.problem = nil
    if flow.stage == .confirm && flow.showsProfiles {
      flow.stage = .profiles
    } else {
      flow.stage = .chooseBrowser
    }
  }

  /// The browser's folder authorized before (the grant is Dew's, so a re-import or another account on this Mac has it),
  /// or its Files & Folders switch on: listing it, off the main actor, says so, and the browser is counted like one macOS
  /// doesn't protect, with no heads-up. Only for a pick the person made: it moves forward the listing going on does a
  /// moment later anyway, since a turned-down one may not be silent (`ImportBrowser.dataFolderIsProtected`). A go-on
  /// meanwhile (`allowAccess`) does its own check.
  private func checkBrowserDataAllowed(_ flow: ImportFlow, browser: ImportBrowser) {
    let locator = locator
    flow.accessCheck = Task { @MainActor [weak self, weak flow] in
      let allowed = await Task.detached(priority: .userInitiated) { locator.refusedFolder(for: browser) == nil }.value
      // Taken back since SigmaOS's last read: forgotten, its heads-up stays and Bring it over asks again.
      if !allowed, browser == .sigmaOS, let self { SigmaOSFolderAccess.noteRefused(in: self.defaults) }
      guard allowed, let self, let flow, flow.browser == browser, flow.access == .needsBrowserData else { return }
      flow.access = .ready
      self.scan(flow)
    }
  }

  /// Whether `browser`'s folder is listed when it's picked (before Bring it over): every protected folder, SigmaOS's only
  /// once macOS let Dew read it (`SigmaOSFolderAccess`).
  func listsAtPick(_ browser: ImportBrowser) -> Bool {
    browser != .sigmaOS || SigmaOSFolderAccess.wasRead(in: defaults)
  }

  /// Where `profile` lands, for its row: Personal's name (the default profile), the Dew profile of its name when there
  /// is one already, else nil ("Its own profile").
  func destination(of profile: ImportProfile, in flow: ImportFlow) -> String? {
    guard let browser = flow.browser else { return nil }
    if flow.goesToPersonal(profile) { return library.personalProfile.name }
    return BrowserImportApplier.existingDewProfile(source: profile.name, browser: browser, in: library)?.name
  }

  /// Only `profile` of the selected browser (the others unticked).
  func selectProfile(_ profile: ImportProfile, in flow: ImportFlow) {
    flow.excludedProfiles = Set(flow.profiles.map(\.id)).subtracting([profile.id])
    flow.recount()
  }

  /// Ticks or unticks one of the browser's profiles (all are ticked when it's picked): the kinds' counts become the
  /// ticked profiles' sum.
  func toggleProfile(_ profile: ImportProfile, in flow: ImportFlow) {
    if flow.excludedProfiles.contains(profile.id) { flow.excludedProfiles.remove(profile.id) } else { flow.excludedProfiles.insert(profile.id) }
    flow.recount()
  }

  func chooseOtherBrowser(_ flow: ImportFlow) {
    stopWaitingForAccess(flow)
    let previous = flow.browser
    flow.profiles = []
    flow.profile = nil
    flow.problem = nil
    flow.stage = .chooseBrowser
    loadAppIcons()
    refreshBrowsers(flow)
    if let previous, flow.browsers.contains(where: { $0.browser == previous }) {
      chooseBrowser(previous, in: flow, checksAccess: false)
    } else if let first = SetupImport.sources(flow).first(where: \.hasData)?.browser ?? SetupImport.sources(flow).first?.browser {
      chooseBrowser(first, in: flow, checksAccess: false)
    } else {
      flow.browser = nil
    }
  }

  func dismiss() {
    if let flow {
      flow.continueRun = nil
      stopWaitingForAccess(flow)
    }
    env.modals.dismiss()
    flow = nil
    flowModalID = nil
    keys.forget()
  }

  /// Counts every profile's data in the background (profiles, kinds, Arc / Zen spaces): the last used first, then the
  /// others, so the counts can follow the ticks without reading again. The flow keeps the count's task
  /// (`ImportFlow.scanTask`) for an import that starts before it lands.
  @discardableResult
  private func scan(_ flow: ImportFlow) -> Task<Void, Never>? {
    guard let browser = flow.browser else { return nil }
    if browser == .sigmaOS { return scanSigmaOS(flow) }
    if browser == .sigmaOSAccount { return scanSigmaOSAccount(flow) }
    let importer = BrowserImporter(locator: locator, keyProvider: keys)
    let run = UUID()
    flow.scanRun = run
    flow.scanning = true
    let task = Task { @MainActor [weak flow] in
      let scans = await Task.detached(priority: .userInitiated) { () -> [BrowserImportScan] in
        let first = importer.scan(browser: browser)
        guard first.profiles.count > 1 else { return [first] }
        return [first] + first.profiles.filter { $0 != first.profile }.map { importer.scan(browser: browser, profile: $0) }
      }.value
      guard let flow, flow.browser == browser, flow.scanRun == run, let scan = scans.first else { return }
      flow.scanning = false
      let refusedFiles = scans.reduce(into: [ImportDataType: String]()) { $0.merge($1.refusedFiles) { first, _ in first } }
      flow.refusedFiles = refusedFiles
      // Safari: a folder the selected kinds don't need may stay private (its kinds just aren't counted). Any other
      // browser: a file turned down on its own whose kind isn't ticked keeps nothing else out (its kind stays uncounted).
      let onlyUnticked = !refusedFiles.isEmpty && Set(refusedFiles.keys).isDisjoint(with: flow.selectedTypes)
      if scan.blocked, browser.family == .safari ? !self.canReadSafari(flow.selectedTypes) : !onlyUnticked {
        // Leave kind counts unknown (`nil`) rather than recording unreadable data as 0, so Bring it over asks for access.
        flow.scan = scan
        if flow.stage == .chooseBrowser {
          flow.access = browser.family == .safari ? .needsFullDiskAccess : .denied
        } else {
          self.blocked(flow, browser: browser)
        }
        return
      }
      flow.apply(scans)
    }
    flow.scanTask = task
    return task
  }

  // MARK: Access (macOS permissions)

  /// Gets what the selected browser needs before `types` (default: the selected ones) can be read, then runs `then`:
  /// - Safari: its folders, authorized in an open panel each (`authorizeSafariFolders`, at most two: `~/Library/Safari`
  ///   and Safari's container). Only when a pick doesn't let Dew in (or `viaSettings`): Full Disk Access, where System
  ///   Settings opens on its pane and the flow picks the grant up by itself (`waitForFullDiskAccess`).
  /// - Any other browser: the flow lists the folders its import reads (`BrowserImportLocator.accessFolders`); one that's
  ///   turned down (Chrome's, Brave's, Edge's, Firefox's data folder on macOS 27, or any folder macOS keeps) gets the
  ///   same open panel (`authorizeBrowserFolder`): Authorize lets Dew read every profile from then on. Only when the
  ///   panel is closed, or the pick still doesn't let Dew in, does the flow stop (`folderNotAuthorized`: Try again, or
  ///   `viaSettings`). Then System Settings › Privacy & Security › Files & Folders, where Dew may already have the
  ///   browser's switch (a turned-down read may add it: unverified on 27.2): the flow tries again when Dew comes back to
  ///   the front (`waitForBrowserData`), not on a timer, since a turned-down read may bring a notice (27.0.1 showed
  ///   "Data Access Blocked"; the 27.2 probe saw none).
  func allowAccess(_ flow: ImportFlow, types: Set<ImportDataType>? = nil, viaSettings: Bool = false, then: (@MainActor () -> Void)? = nil) {
    guard let browser = flow.browser else { return }
    let types = types ?? flow.selectedTypes
    switch flow.access {
    case .ready:
      then?()
    case .authorizingFolder:
      return
    case .needsFullDiskAccess where !viaSettings:
      let folders = unreadableSafariFolders(types)
      guard folders.isEmpty else {
        authorizeSafariFolders(folders, flow: flow, types: types, then: then)
        return
      }
      flow.access = .ready
      flow.problem = nil
      scan(flow)
      then?()
    case .needsFullDiskAccess, .waitingForFullDiskAccess:
      flow.promptLog.append(.fullDiskAccess)
      openSettings(for: .fullDiskAccess, flow: flow, types: types)
      waitForFullDiskAccess(flow, types: types, then: then)
    case .needsBrowserData, .denied, .checking, .waitingForBrowserData:
      guard flow.access != .checking else { return }
      // A try while Files & Folders is open checks again; a first try, or one after the panel or a turned-down read,
      // opens the panel (`viaSettings`: Files & Folders instead).
      let wasWaiting = flow.access == .waitingForBrowserData
      flow.access = .checking
      flow.activePrompt = .browserData
      let locator = locator
      Task { @MainActor [weak self, weak flow] in
        // Listing the folders the import reads is the read macOS decides on; the panel goes on the one it turns down.
        let refused = await Task.detached(priority: .userInitiated) { locator.refusedFolder(for: browser) }.value
        let allowed = refused == nil
        guard let self, let flow, flow.browser == browser else { return }
        flow.activePrompt = nil
        guard self.isLive(flow) else {
          // (`stopWaitingForAccess` sees `.checking` here: the guide goes explicitly.)
          PermissionGuide.shared.dismiss(.filesAndFolders(appName: browser.appName))
          self.stopWaitingForAccess(flow)
          flow.access = allowed ? .ready : .denied
          self.showStopped(browser: browser, reason: allowed ? nil : "macOS didn't let Dew see \(browser.appName)'s data.")
          return
        }
        if allowed, !wasWaiting, !viaSettings, let folder = self.fileFolderToAsk(flow, browser: browser, types: types) {
          // Every folder lists, but a file was turned down on its own: the panel on the folder holding it, once.
          self.authorizeBrowserFolder(folder, browser: browser, flow: flow, types: types, then: then)
        } else if allowed {
          self.browserDataAllowed(flow, then: then)
        } else if wasWaiting {
          flow.mayNeedRelaunch = true
          self.waitForBrowserData(flow, then: then)
        } else if viaSettings {
          flow.promptLog.append(.browserData)
          self.openSettings(for: .browserData, flow: flow)
          self.waitForBrowserData(flow, then: then)
        } else if let refused {
          self.authorizeBrowserFolder(refused, browser: browser, flow: flow, types: types, then: then)
        }
      }
    }
  }

  /// macOS lets Dew read the browser's folder: the wait (if any) ends and the import goes on.
  private func browserDataAllowed(_ flow: ImportFlow, then: (@MainActor () -> Void)?) {
    if let browser = flow.browser { PermissionGuide.shared.dismiss(.filesAndFolders(appName: browser.appName)) }
    stopWaitingForAccess(flow)
    flow.access = .ready
    flow.problem = nil
    flow.mayNeedRelaunch = false
    scan(flow)
    then?()
  }

  /// The open panel on each of `folders` in turn (`authorizeFolder`), with its guide's line (`prompts`). The first
  /// closed without Authorize ends the run (`notAuthorized`); all authorized, `authorized` checks whether macOS now
  /// lets Dew in. A run stopped meanwhile (the import went, another began) never goes on.
  private func authorizeFolders(_ folders: [URL], prompts: [ImportFolderPanel.Prompt], flow: ImportFlow,
                                notAuthorized: @escaping @MainActor (ImportFlow) -> Void,
                                authorized: @escaping @MainActor (ImportFlow) -> Void) {
    flow.access = .authorizingFolder
    flow.problem = nil
    let run = UUID()
    flow.folderPanelRun = run
    Task { @MainActor [weak self, weak flow] in
      for (folder, prompt) in zip(folders, prompts) {
        guard let authorize = self?.authorizeFolder else { return }
        let picked = await authorize(folder, prompt)
        guard let flow, flow.access == .authorizingFolder, flow.folderPanelRun == run else { return }
        if !picked {
          flow.folderPanelRun = nil
          notAuthorized(flow)
          return
        }
      }
      guard let flow, flow.access == .authorizingFolder, flow.folderPanelRun == run else { return }
      flow.folderPanelRun = nil
      authorized(flow)
    }
  }

  /// The open panel on a folder of the browser's that macOS turned down (`BrowserImportLocator.refusedFolder`): Chrome's,
  /// Brave's, Edge's and Firefox's data folder on macOS 27, or any browser's folder macOS keeps (Arc's and Ardia's app
  /// folder above it too). Authorize lets Dew read it (every profile, one made later too) from then on, through
  /// relaunches and restarts; macOS keeps that on the folder for Dew's bundle id and team (`ImportFolderPanel`). Then the
  /// folders are listed again: one still turned down that's had no panel yet in this run (an inner folder a rule of its
  /// own keeps) gets one too. Closed, or authorized but still kept: `folderNotAuthorized`. Also the folder holding a
  /// file turned down on its own (`finish`).
  private func authorizeBrowserFolder(_ folder: URL, browser: ImportBrowser, flow: ImportFlow, types: Set<ImportDataType>,
                                      then: (@MainActor () -> Void)?) {
    flow.panelFolders.insert(folder.standardizedFileURL.path)
    let prompt = ImportFolderPanel.Prompt(line: "Click **Authorize** to import from \(browser.appName)", step: nil)
    authorizeFolders([folder], prompts: [prompt], flow: flow, notAuthorized: { [weak self] flow in
      self?.folderNotAuthorized(flow, browser: browser, types: types)
    }, authorized: { [weak self] flow in
      guard let self else { return }
      flow.access = .checking
      let locator = self.locator
      Task { @MainActor [weak self, weak flow] in
        let refused = await Task.detached(priority: .userInitiated) { locator.refusedFolder(for: browser) }.value
        let allowed = refused == nil
        guard let self, let flow, flow.browser == browser, flow.access == .checking else { return }
        guard self.isLive(flow) else {
          flow.access = allowed ? .ready : .denied
          self.showStopped(browser: browser, reason: allowed ? nil : "Dew needs \(browser.appName)'s folder.")
          return
        }
        if let refused, !flow.panelFolders.contains(refused.standardizedFileURL.path) {
          self.authorizeBrowserFolder(refused, browser: browser, flow: flow, types: types, then: then)
        } else if allowed {
          self.browserDataAllowed(flow, then: then)
        } else {
          self.folderNotAuthorized(flow, browser: browser, types: types)
        }
      }
    })
  }

  /// The browser's folder panel was closed, or its pick didn't let Dew in: the flow stops and says so (Try again: the
  /// panel again; System Settings: Files & Folders, `allowInSettings`).
  private func folderNotAuthorized(_ flow: ImportFlow, browser: ImportBrowser, types: Set<ImportDataType>) {
    flow.panelFolders = []
    flow.access = .denied
    flow.problem = ImportProblem(kind: .folderNotAuthorized, kinds: BrowserImporter.readOrder.filter(types.contains), browser: browser,
                                 message: Self.folderNeededMessage(browser))
    if !isLive(flow) { showStopped(browser: browser, reason: "Dew needs \(browser.appName)'s folder.") }
  }

  /// The folder holding a file macOS turned down on its own (`ImportFlow.refusedFiles`) of one of `types`, the first in
  /// read order, when it's one of the browser's folders or inside one and has had no panel in this run: where the
  /// import's panel goes next. A file of a kind not imported asks for nothing.
  private func fileFolderToAsk(_ flow: ImportFlow, browser: ImportBrowser, types: Set<ImportDataType>) -> URL? {
    for type in BrowserImporter.readOrder where types.contains(type) {
      guard let file = flow.refusedFiles[type], let folder = locator.folderToAuthorize(forRefusedFile: file, browser: browser),
            !flow.panelFolders.contains(folder.path) else { continue }
      return folder
    }
    return nil
  }

  /// Safari: the open panel on each folder `types` need that's still private, one after the other (`authorizeFolders`).
  /// All authorized and readable: the import goes on. A panel closed without Authorize: the flow stops and says so (Try
  /// again, or Full Disk Access instead). Authorized but still private: Full Disk Access, as before the panel.
  private func authorizeSafariFolders(_ folders: [URL], flow: ImportFlow, types: Set<ImportDataType>, then: (@MainActor () -> Void)?) {
    let prompts = folders.enumerated().map { index, folder in
      folderPrompt(folder, types: types, step: folders.count > 1 ? (index + 1, folders.count) : nil)
    }
    authorizeFolders(folders, prompts: prompts, flow: flow, notAuthorized: { [weak self] flow in
      guard let self else { return }
      flow.access = .needsFullDiskAccess
      // A folder authorized before this one stays useful: "Continue without" imports what it holds.
      let wanted = BrowserImporter.readOrder.filter(types.contains)
      let left = wanted.filter { !self.canReadSafari([$0]) }
      flow.problem = ImportProblem(kind: .folderNotAuthorized, kinds: left.isEmpty ? wanted : left,
                                   canContinueWithout: !left.isEmpty && left.count < wanted.count, browser: .safari,
                                   message: "Dew needs Safari's folder to import.")
      if !self.isLive(flow) { self.showStopped(browser: .safari, reason: "Dew needs Safari's folder.") }
    }, authorized: { [weak self] flow in
      guard let self else { return }
      flow.access = .needsFullDiskAccess
      guard self.isLive(flow) else {
        self.showStopped(browser: .safari, reason: nil)
        return
      }
      self.allowAccess(flow, types: types, viaSettings: !self.canReadSafari(types), then: then)
    })
  }

  /// What the panel's guide says: "Click **Authorize** to import your bookmarks and history", and "1 of 2".
  private func folderPrompt(_ folder: URL, types: Set<ImportDataType>, step: (index: Int, count: Int)?) -> ImportFolderPanel.Prompt {
    let kinds = BrowserImporter.readOrder.filter { types.contains($0) && locator.safariFolder(for: $0) == folder }
    // Shorter than the kinds' titles: "tabs and logins" (cookies are what keep you logged in).
    let names = ListFormatter.localizedString(byJoining: kinds.map {
      switch $0 {
      case .session: "tabs"
      case .cookies: "logins"
      default: $0.title.lowercased()
      }
    })
    return ImportFolderPanel.Prompt(line: "Click **Authorize** to import your \(names)", step: step)
  }

  /// Files & Folders is open: try again each time Dew comes back to the front, and go on once the switch is on.
  private func waitForBrowserData(_ flow: ImportFlow, then: (@MainActor () -> Void)?) {
    flow.access = .waitingForBrowserData
    flow.problem = nil
    flow.stage = .confirm
    if let observer = flow.activationObserver { NotificationCenter.default.removeObserver(observer) }
    flow.activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                                     queue: .main) { [weak self, weak flow] _ in
      MainActor.assumeIsolated {
        guard let self, let flow, flow.access == .waitingForBrowserData else { return }
        self.allowAccess(flow, then: then)
      }
    }
  }

  /// macOS kept Dew out: say so, and offer System Settings.
  func blocked(_ flow: ImportFlow, browser: ImportBrowser) {
    flow.stage = .confirm
    if browser.family == .safari {
      flow.access = .needsFullDiskAccess
      flow.problem = ImportProblem(kind: .fullDiskAccessNeeded, kinds: Array(flow.selectedTypes),
                                   message: "Dew still can't read Safari's data.")
    } else {
      flow.access = .denied
      flow.problem = ImportProblem(kind: .browserDataDenied, kinds: Array(flow.selectedTypes), browser: browser,
                                   message: Self.folderNeededMessage(browser))
    }
  }

  /// The one message for a browser's folder macOS kept from Dew (after a read or the count, or a panel closed or not
  /// letting Dew in): Try again brings the panel, System Settings the Files & Folders switch. SigmaOS's container names
  /// no switch (`ImportProblem.settingsPermission`): Try again brings the panel on every macOS, with no second prompt
  /// after Don't Allow.
  nonisolated static func folderNeededMessage(_ browser: ImportBrowser) -> String {
    if browser == .sigmaOS { return "Dew needs SigmaOS's data to import it. Try again and click **Authorize**." }
    return "Dew needs \(browser.appName)'s folder to import. Try again and choose **Authorize**, or let Dew read it in System Settings › Privacy & Security › Files & Folders."
  }

  /// Whether this Mac can take Touch ID now (a sensor or a Touch ID keyboard, and a laptop's lid open). SigmaOS's
  /// passwords ask for it then, else for the password the Mac unlocks with, and the copy says which. Tests swap it.
  nonisolated(unsafe) static var canUseTouchID: @Sendable () -> Bool = {
    LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
  }

  /// The heads-up before SigmaOS's passwords (`ImportPermission.touchID`): Touch ID, or the Mac's password without it.
  nonisolated static func touchIDHeadsUp() -> (icon: String, title: String, detail: String) {
    canUseTouchID() ? ("touchid", "Your Mac will ask for Touch ID", "Or the password you unlock it with, for your passwords.")
      : ("key.fill", "Your Mac will ask for your password", "The one you unlock it with.")
  }

  /// The button while macOS asks before SigmaOS's passwords.
  nonisolated static func touchIDWaitTitle() -> String { canUseTouchID() ? "Waiting for Touch ID" : "Waiting" }

  /// What was canceled when SigmaOS's passwords didn't come in: Touch ID, or the Mac's password without it.
  nonisolated static func touchIDCancelled() -> String {
    canUseTouchID() ? "Touch ID was canceled" : "your Mac's password prompt was canceled"
  }

  /// The heads-up before the folder's Authorize panel. SigmaOS's container is another app's data: before macOS 27, macOS
  /// asks first ("access data from other apps"); Allow lets Dew read with no panel, and the panel comes only after Don't
  /// Allow. On 27 every read is turned down and the panel is the only way in.
  nonisolated static func browserDataHeadsUp(_ browser: ImportBrowser) -> String {
    browser == .sigmaOS && !ImportBrowser.macOSProtectsBrowserData
      ? "Click **Allow** when your Mac asks. If a window opens instead, click **Authorize**."
      : "Click **Authorize** in the window that opens."
  }

  /// Whether Safari's folders that `types` need can be read: authorized in the open panel, or Full Disk Access (never
  /// prompts).
  func canReadSafari(_ types: Set<ImportDataType>) -> Bool { unreadableSafariFolders(types).isEmpty }

  /// Safari's folders `types` need that macOS still keeps private.
  private func unreadableSafariFolders(_ types: Set<ImportDataType>) -> [URL] {
    locator.safariFolders(for: types).filter { !ImportFileAccess.canList($0) }
  }

  /// System Settings on the pane where the user turns `permission` on, with the permission guide beside it
  /// (`PermissionGuide`): Full Disk Access takes Dew dragged into its list and is seen by itself (the wait below goes on
  /// with the import); Files & Folders has the browser's switch under Dew, and the guide's "Done" brings Dew back, where
  /// the read is tried again (`waitForBrowserData`). Its "Quit & Reopen" keeps the import (`relaunchToContinue`).
  /// Full Disk Access counts as on once Safari's folders `types` need can be read (one authorized in the open panel
  /// alone isn't the grant).
  func openSettings(for permission: ImportPermission, flow: ImportFlow? = nil, types: Set<ImportDataType>? = nil) {
    let flow = flow ?? currentFlow ?? inlineFlow
    let guided: SystemPermission
    switch permission {
    case .fullDiskAccess: guided = .fullDiskAccess
    case .browserData, .keychain, .touchID: guided = .filesAndFolders(appName: flow?.browser?.appName ?? "your browser")
    }
    let folders = locator.safariFolders(for: types ?? flow?.selectedTypes ?? Set(ImportBrowser.safari.supportedTypes))
    var request = PermissionGuide.Request(permission: guided)
    request.openSettings = { [weak self] in self?.openSystemSettings($0) }
    request.callerShowsWait = true
    if guided == .fullDiskAccess { request.isGranted = { folders.allSatisfy(ImportFileAccess.canList) } }
    if let flow {
      request.beforeRelaunch = { [weak self, weak flow] in if let self, let flow { self.keepForRelaunch(flow) } }
      request.relaunch = { [weak self, weak flow] in if let self, let flow { self.relaunchToContinue(flow) } }
    }
    PermissionGuide.shared.present(request)
  }

  /// Checks every second (and whenever Dew comes back to the front) until Full Disk Access is on (Safari's folders
  /// `types` need can be read), then goes on. Coming back without it shows "Quit & Reopen" too: macOS can hold a new
  /// grant back until the app restarts.
  func waitForFullDiskAccess(_ flow: ImportFlow, types: Set<ImportDataType>? = nil, then: (@MainActor () -> Void)?) {
    flow.access = .waitingForFullDiskAccess
    flow.problem = nil
    flow.accessWaiter?.cancel()
    let folders = locator.safariFolders(for: types ?? flow.selectedTypes)
    flow.accessWaiter = Task { @MainActor [weak self, weak flow] in
      var wasInactive = false
      for tick in 0..<(15 * 60) {
        if Task.isCancelled { return }
        let granted = await Task.detached(priority: .utility) { folders.allSatisfy(ImportFileAccess.canList) }.value
        guard let self, let flow, flow.access == .waitingForFullDiskAccess else { return }
        guard self.isLive(flow) else {
          self.endFullDiskAccessGuide()
          flow.access = .needsFullDiskAccess
          flow.accessWaiter = nil
          self.showStopped(browser: .safari, reason: granted ? nil : "Dew doesn't have Full Disk Access yet.")
          return
        }
        if granted {
          PermissionGuide.shared.noteGranted(.fullDiskAccess)
          PendingImport.clear(in: self.defaults)
          flow.access = .ready
          flow.mayNeedRelaunch = false
          flow.accessWaiter = nil
          // The guide's check plays over System Settings, then it brings Dew back itself.
          if !PermissionGuide.shared.isActive { AppActivation.activate() }
          self.scan(flow)
          then?()
          return
        }
        if !NSApp.isActive { wasInactive = true } else if wasInactive || tick > 20 { flow.mayNeedRelaunch = true }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
      }
      guard let self, let flow, flow.access == .waitingForFullDiskAccess else { return }
      self.endFullDiskAccessGuide()
      self.blocked(flow, browser: .safari)
    }
  }

  /// The wait for Full Disk Access ended without the grant (the import UI went, the wait timed out): the guide goes, and
  /// so does the import kept for a relaunch (a later relaunch mustn't start an import the user left).
  private func endFullDiskAccessGuide() {
    PermissionGuide.shared.dismiss(.fullDiskAccess)
    PendingImport.clear(in: defaults)
  }

  private func stopWaitingForAccess(_ flow: ImportFlow) {
    if flow.access == .authorizingFolder {
      flow.folderPanelRun = nil
      cancelFolderPanel()
    }
    if flow.access == .waitingForFullDiskAccess { endFullDiskAccessGuide() }
    if flow.access == .waitingForBrowserData, let browser = flow.browser { PermissionGuide.shared.dismiss(.filesAndFolders(appName: browser.appName)) }
    flow.accessWaiter?.cancel()
    flow.accessWaiter = nil
    if let observer = flow.activationObserver {
      NotificationCenter.default.removeObserver(observer)
      flow.activationObserver = nil
    }
    if flow.access == .authorizingFolder { flow.access = flow.browser?.family == .safari ? .needsFullDiskAccess : .needsBrowserData }
    if flow.access == .waitingForFullDiskAccess { flow.access = .needsFullDiskAccess }
    if flow.access == .waitingForBrowserData { flow.access = .denied }
  }

  /// "Quit & Reopen": a Full Disk Access grant macOS holds back until restart. The import picks up after the relaunch
  /// (`resumePendingImport`).
  func relaunchToContinue(_ flow: ImportFlow) {
    guard flow.browser != nil else { return }
    keepForRelaunch(flow)
    env.relaunchApp()
  }

  /// Keeps the import waiting for a relaunch: ours, or macOS's own "Quit & Reopen" as Full Disk Access goes on (it quits
  /// Dew without asking). Dropped once the wait ends here.
  func keepForRelaunch(_ flow: ImportFlow) {
    guard let browser = flow.browser else { return }
    PendingImport(browser: browser, types: Array(flow.selectedTypes), inline: flow.inline, date: Date()).save(in: defaults)
  }

  /// An import a "Quit & Reopen" left waiting (taken once; ignored after 10 minutes).
  func takePendingImport() -> PendingImport? {
    defer { PendingImport.clear(in: defaults) }
    guard let pending = PendingImport.load(from: defaults), Date().timeIntervalSince(pending.date) < 600 else { return nil }
    return pending
  }

  /// After a relaunch: the modal import that was waiting for Full Disk Access goes on (onboarding resumes its own).
  func resumePendingImport() {
    guard let pending = PendingImport.load(from: defaults), !pending.inline, let pending = takePendingImport() else { return }
    presentImport(browser: pending.browser)
    if let flow = carriedFlow ?? flow {
      flow.selectedTypes = Set(pending.types).intersection(pending.browser.supportedTypes)
      if flow.access == .ready { startImport(flow) }
    }
  }

  // MARK: Import

  /// One click: brings up any permission still missing (in macOS's order: data folder, then Keychain inside the read),
  /// reads off the main actor with progress, applies, then shows the result. A declined prompt or a stop never ends
  /// silently: `flow.problem` says what wasn't imported and why, and offers to retry or go on without it.
  func startImport(_ flow: ImportFlow, types: Set<ImportDataType>? = nil) {
    guard let browser = flow.browser, flow.stage != .importing else { return }
    // Every profile unticked: nothing is read (not the first profile by default).
    guard !(flow.showsProfiles && flow.includedProfiles.isEmpty) else { return }
    // Kinds counted empty are left out (nothing to read, no prompt for them).
    let types = (types ?? flow.selectedTypes).filter { flow.kind(of: $0)?.count != 0 }
    guard !types.isEmpty else {
      flow.problem = ImportProblem(kind: .nothingFound, kinds: [], message: "There's nothing to import from \(browser.displayName) on this Mac.")
      return
    }
    // Safari: kinds turned on since it was picked may need a folder still private.
    if browser.family == .safari, flow.access == .ready, !canReadSafari(types) { flow.access = .needsFullDiskAccess }
    guard flow.access == .ready else {
      allowAccess(flow, types: types) { [weak self, weak flow] in
        guard let self, let flow else { return }
        self.startImport(flow, types: types)
      }
      return
    }
    if browser == .sigmaOS {
      importSigmaOS(flow, types: types)
      return
    }
    if browser == .sigmaOSAccount {
      importSigmaOSAccount(flow, types: types)
      return
    }
    flow.stage = .importing
    flow.problem = nil
    flow.cancelFlag = ImportCancelFlag()
    flow.progress = ImportProgress(total: types.count)
    let cancel = flow.cancelFlag!
    var reader = BrowserImporter(locator: locator, keyProvider: keys)
    // The extensions' own data, for the ones the import installs (not ones already in Dew), with Passwords and logins
    // ticked: staged as it's read.
    if BrowserImporter.ExtensionDataStaging.wanted(reading: Set(types), ticked: flow.selectedTypes, browser: browser),
       let root = dataDirectory, let extensions = commands.extensions {
      let engineMajor = (engine?.versionDescription).flatMap(WebStoreManifest.chromeVersion(fromEngineDescription:))
        .flatMap { Int($0.split(separator: ".").first ?? "") }
      reader.extensionData = BrowserImporter.ExtensionDataStaging(
        folder: ImportExtensionDataSeeder.stagingRoot(in: root).appendingPathComponent(UUID().uuidString, isDirectory: true),
        skip: Set(extensions.model.installed.map(\.id)), engineMajor: engineMajor,
        report: { report in importLog.info("extension data staged: \(report.line, privacy: .public)") })
    }
    let importer = reader
    let modalID: UUID? = if case .syncBrowserView = env.modals.modal { env.modals.modalID } else { nil }
    // The profiles' count hasn't landed (the import goes on the moment macOS lets Dew in, or a click came first): it
    // waits for that count (or starts one), which lists every profile and ticks them all, so the import doesn't read
    // the first alone. The count reads off the main actor: listing a folder macOS protects can bring up its prompt.
    let count = flow.profiles.isEmpty ? (flow.scanTask ?? scan(flow)) : nil
    Task { @MainActor [weak self] in
      await count?.value
      // The count found the folder still kept from Dew (`blocked` said so and went back a step): nothing to read.
      guard flow.stage == .importing else {
        flow.progress = nil
        return
      }
      // Every ticked profile (all of them by default; a browser with one, or none listed, reads its only one). The
      // browser's default profile goes into Personal (unticked: nothing does); each other into a Dew profile of its name.
      let profiles: [ImportProfile?] = flow.includedProfiles.isEmpty ? [flow.profile] : flow.includedProfiles
      let targets = profiles.map { profile in BrowserImportTarget(profileName: flow.goesToPersonal(profile) ? nil : profile?.name) }
      flow.progress?.total = types.count * profiles.count
      let payloads = await Task.detached(priority: .userInitiated) { () -> [BrowserImportPayload] in
        // One shared Keychain lookup across every profile: a "no" isn't asked again, yet later profiles whose encrypted
        // files exist (e.g. another Dia profile's tabs.db) still record the failure so Try again recovers them.
        importer.read(browser: browser, profiles: profiles, types: types, isCancelled: { cancel.isCancelled }) { event in
          DispatchQueue.main.async { MainActor.assumeIsolated { flow.handle(event) } }
        }
      }.value
      await Task.yield()
      guard let self else { return }
      flow.keychainAllowed = self.keys.hasPassword(for: browser) || flow.keychainAllowed
      await self.finish(Array(zip(targets, payloads)), flow: flow, modalID: modalID)
    }
  }

  /// Stops the import between two kinds; what was read is still imported, and the result says what was left out.
  func cancelImport(_ flow: ImportFlow) {
    guard flow.stage == .importing else {
      stopWaitingForAccess(flow)
      flow.problem = ImportProblem(kind: .cancelled, kinds: Array(flow.selectedTypes), message: "Import canceled. Nothing was imported.")
      return
    }
    flow.cancelFlag?.cancel()
    flow.progress?.cancelling = true
  }

  /// Asks again for what was declined (the Keychain, a folder) and imports just those kinds.
  func retryDeclined(_ flow: ImportFlow) {
    guard let problem = flow.problem else { return }
    let kinds = Set(problem.kinds)
    flow.problem = nil
    flow.panelFolders = []
    if problem.kind == .browserDataDenied || problem.kind == .fullDiskAccessNeeded || problem.kind == .folderNotAuthorized {
      allowAccess(flow, types: kinds) { [weak self, weak flow] in
        guard let self, let flow else { return }
        self.startImport(flow, types: kinds)
      }
      return
    }
    startImport(flow, types: kinds)
  }

  /// Instead of authorizing the folder: System Settings (Safari: Full Disk Access; Chrome, Brave, Edge, Firefox on
  /// macOS 27: the browser's switch in Files & Folders); the import of what was left out goes on once it's on.
  func allowInSettings(_ flow: ImportFlow) {
    let kinds = flow.problem.map { Set($0.kinds) } ?? flow.selectedTypes
    flow.problem = nil
    flow.panelFolders = []
    allowAccess(flow, types: kinds, viaSettings: true) { [weak self, weak flow] in
      guard let self, let flow else { return }
      self.startImport(flow, types: kinds)
    }
  }

  /// Goes on with what was imported; the declined kinds stay out.
  /// Nothing imported yet (Safari's second folder left private): the kinds that can be read are imported now.
  func finishWithoutDeclined(_ flow: ImportFlow) {
    let problem = flow.problem
    flow.problem = nil
    if let summary = flow.summary { complete(flow, summary: summary); return }
    let rest = flow.selectedTypes.subtracting(problem?.kinds ?? [])
    guard problem?.canContinueWithout == true, !rest.isEmpty else { close(flow); return }
    flow.access = .ready
    startImport(flow, types: rest)
  }

  /// Applies each profile's payload into its target (`startImport`), in order, then sums what came in.
  private func finish(_ reads: [(target: BrowserImportTarget, payload: BrowserImportPayload)], flow: ImportFlow, modalID: UUID?) async {
    guard let browser = reads.first?.payload.browser else { return }
    flow.progress?.phase = .saving
    var parts: [BrowserImportSummary] = []
    // The spaces earlier imports' workspaces came from: a space imported again joins the workspace made of it then.
    let earlierSpaces = dataDirectory.map { ImportSpacesStore(userDataDirectory: $0).load() } ?? [:]
    for (target, payload) in reads {
      var one = BrowserImportSummary(browser: payload.browser)
      one.failures = payload.failures
      if !payload.succeeded.isEmpty {
        do {
          let engine = self.engine
          let applier = BrowserImportApplier(library: library, database: database, iconStore: FaviconLoader.shared.diskCache,
                                             earlierSpaces: earlierSpaces)
          one = try await applier.apply(payload, into: target, cookieSink: { cookies, profile in
            await engine?.setCookies(cookies, profile: profile) ?? 0
          }, passwordSink: savePasswords)
          if one.workspaces > 0 { replaceEmptyStarterWorkspace() }
          if !payload.history.isEmpty || payload.bookmarks != nil { commands.prewarmLazySearch() }
        } catch {
          one.failures = Dictionary(uniqueKeysWithValues: payload.succeeded.map { ($0, BrowserImportError.unreadable(String(describing: error))) })
            .merging(payload.failures) { new, _ in new }
          one.succeeded = []
        }
      }
      parts.append(one)
    }
    var summary = BrowserImportSummary.combined(parts) ?? BrowserImportSummary(browser: browser)
    // Store extensions Dew already has aren't what came over (the result's heading and rows count what did).
    let installed = Set((commands.extensions?.model.installed ?? []).map(\.id))
    summary.extensions.removeAll { !$0.isFromFolder && installed.contains($0.id) }
    await finished(summary, flow: flow, modalID: modalID)
  }

  /// What came in is on the page (`flow.summary`), the app told (`onImportApplied`); what didn't says why
  /// (`flow.problem`), and a folder macOS turned down gets its Authorize panel; else the import is over (`complete`).
  func finished(_ summary: BrowserImportSummary, flow: ImportFlow, modalID: UUID?) async {
    let browser = summary.browser
    // Which browser and how much came over, nothing of what (docs/analytics.md).
    Analytics.capture(.importFinished(summary))
    let counts = Dictionary(flow.kinds.map { ($0.type, $0.count ?? 0) }, uniquingKeysWith: { first, _ in first })
    importLog.notice("\(ImportLogSummary(summary, counts: counts).line, privacy: .public)")
    if !summary.succeeded.isEmpty {
      // The spaces this import made workspaces of: importing one again adds to its workspace (`earlierSpaces` above).
      if let dataDirectory { ImportSpacesStore(userDataDirectory: dataDirectory).add(summary.spaceSources) }
      onImportApplied(summary)
    }
    let merged = flow.summary.map { $0.merged(with: summary) } ?? summary
    flow.summary = merged
    flow.progress = nil
    let modalClosed = modalID != nil && env.modals.modalID != modalID

    // What's still missing, a retry's left-overs too: a retry that brought the tabs leaves passwords it couldn't read
    // to try again, not a finished result.
    if let problem = ImportProblem(summary: merged) {
      flow.stage = .confirm
      flow.problem = problem
      if problem.kind == .browserDataDenied, !modalClosed {
        flow.access = .denied
        // macOS turned the read down: an Authorize panel, once per folder in this run, then the read again. On a folder
        // of the browser's it refuses now (the switch was turned off since, or one no panel covered yet): the same path
        // as before a first import. Every folder listing fine, on the folder holding the file it turned down (the read
        // says which), if that's one of the browser's folders or inside one. Else, or once each had its panel, the run
        // stops on the message until Try again (reading again with no click would only be turned down again).
        for kind in problem.kinds {
          if case .permissionDenied(let path)? = merged.failures[kind] { flow.refusedFiles[kind] = path }
        }
        let locator = locator
        let refused = await Task.detached(priority: .userInitiated) { locator.refusedFolder(for: browser) }.value
        // Only while the flow is still where it was: on screen, this browser, this stop.
        if isLive(flow), flow.browser == browser, flow.problem == problem {
          let asks = if let refused { !flow.panelFolders.contains(refused.standardizedFileURL.path) }
                     else { fileFolderToAsk(flow, browser: browser, types: Set(problem.kinds)) != nil }
          if asks {
            let kinds = Set(problem.kinds)
            allowAccess(flow) { [weak self, weak flow] in
              guard let self, let flow else { return }
              self.startImport(flow, types: kinds)
            }
            return
          }
        }
        flow.panelFolders = []
      } else if problem.kind == .browserDataDenied || problem.kind == .fullDiskAccessNeeded {
        blocked(flow, browser: browser)
      }
      // A Try again during the lookup above moved the flow on: that run reports for itself.
      guard flow.stage == .confirm, flow.problem != nil else { return }
      // Closed meanwhile (also while the refused folder was looked up): the import ends as Done would end it (what came
      // over brings its extensions), and the toast says what didn't.
      if modalID != nil && env.modals.modalID != modalID && !isShowing(flow) {
        complete(flow, summary: merged, presentOffer: false)
      } else if !flow.inline && !isShowing(flow) {
        showToast(for: merged, problem: problem)
      }
      return
    }
    complete(flow, summary: flow.summary!, presentOffer: !modalClosed)
  }

  /// The import is over: its extensions start installing quietly in the background, and the modal shows "All moved in"
  /// (Setup's summary view) until the user clicks Done. If the modal was already closed mid-import, it toasts instead.
  private func complete(_ flow: ImportFlow, summary: BrowserImportSummary, presentOffer: Bool = true) {
    startExtensions(flow, summary: summary)
    flow.panelFolders = []
    flow.refusedFiles = [:]
    flow.stage = .finished
    if flow.inline {
      close(flow)
      return
    }
    if presentOffer {
      show(flow)
      return
    }
    close(flow)
    showToast(for: summary, problem: ImportProblem(summary: summary))
  }

  /// The import's extensions: the store's start installing by themselves, ones from folders wait for the person on
  /// `dew://unpacked-extensions` (recorded for it).
  private func startExtensions(_ flow: ImportFlow, summary: BrowserImportSummary) {
    let installed = Set((commands.extensions?.model.installed ?? []).map(\.id))
    let offered = summary.extensions.filter { !installed.contains($0.id) }
    flow.extensions = offered.filter { !$0.isFromFolder }
    if !flow.extensions.isEmpty { installExtensions(flow) }
    let folders = summary.extensions.filter(\.isFromFolder)
    commands.extensions?.recordUnpacked(folders, browser: summary.browser.displayName)
    flow.folderCount = commands.extensions == nil ? 0 : offered.filter(\.isFromFolder).count
  }

  /// Puts the flow's modal up again (its view not built yet: carried into the presentation), unless it's showing.
  func show(_ flow: ImportFlow) {
    guard !flow.inline, !isShowing(flow) else { return }
    carriedFlow = flow
    env.modals.present(.syncBrowserView(importTypes: flow.presetTypes?.map(\.migrationType)), keyboardShortcut: false)
  }

  /// The flow is still on screen (its modal, or the page hosting it): a permission step that ends after the user closed
  /// the import doesn't go on by itself.
  private func isLive(_ flow: ImportFlow) -> Bool { flow.inline ? flow.isHostShowing() : isShowing(flow) }

  /// The import's panel closed (Esc, a click out, another modal): an import still waiting for a System Settings switch
  /// or on Safari's folder panel stops (the folder panel closes), and says so (an import already reading goes on and
  /// reports when done).
  func importViewDidClose(_ flow: ImportFlow) {
    Task { @MainActor [weak self, weak flow] in
      await Task.yield() // a modal swapped for the same flow's next one shows again first
      guard let self, let flow, !flow.inline, !self.isShowing(flow), let browser = flow.browser else { return }
      flow.continueRun = nil
      if flow.stage == .finished {
        self.postFinishedExtensionsToastIfNeeded(flow)
      }
      switch flow.access {
      case .waitingForBrowserData:
        self.stopWaitingForAccess(flow)
        self.showStopped(browser: browser, reason: "Dew can't read \(browser.appName)'s data until you allow it in Files & Folders.")
      case .waitingForFullDiskAccess:
        self.stopWaitingForAccess(flow)
        self.showStopped(browser: browser, reason: "Dew doesn't have Full Disk Access yet.")
      case .authorizingFolder:
        // The folder panel goes with it.
        self.stopWaitingForAccess(flow)
        self.showStopped(browser: browser, reason: "Dew needs \(browser.appName)'s folder.")
      default:
        break
      }
    }
  }

  /// The import's result toast, replacing the last one (a toast whose id is still on screen would be dropped).
  private func showResultToast(_ toast: ToastRequest) {
    if let id = toast.id { context.dismissToast(id: id) }
    context.showToast(toast)
  }

  /// The user closed the import while macOS was asking: say it stopped (never silently).
  private func showStopped(browser: ImportBrowser, reason: String?) {
    showResultToast(ToastRequest(id: "browserImport.done", title: "Import from \(browser.displayName) canceled",
                                   subtitle: [reason, "Nothing was imported."].compactMap { $0 }.joined(separator: " "),
                                   icon: "xmark.circle.fill", importance: .critical, sentiment: .negative))
  }

  func isShowingFlow(_ flow: ImportFlow) -> Bool { isShowing(flow) }

  private func isShowing(_ flow: ImportFlow) -> Bool {
    guard case .syncBrowserView = env.modals.modal else { return false }
    if carriedFlow === flow { return true } // presented, its view not built yet
    return self.flow === flow && flowModalID == env.modals.modalID
  }

  private func showToast(for summary: BrowserImportSummary, problem: ImportProblem?) {
    let incomplete = problem != nil || !summary.failedTypes.isEmpty
    showResultToast(ToastRequest(id: "browserImport.done", title: summary.toastTitle(hasProblem: problem != nil),
                                   subtitle: [summary.detailText.isEmpty ? nil : summary.detailText, problem?.toastText].compactMap { $0 }.joined(separator: "\n"),
                                   icon: incomplete ? "exclamationmark.triangle.fill" : "checkmark.circle.fill", importance: .critical,
                                   sentiment: incomplete ? .negative : .positive))
  }

  func resultSubtitle(_ summary: BrowserImportSummary) -> String? {
    var parts: [String] = []
    if !summary.detailText.isEmpty { parts.append(summary.detailText) }
    if let problem = ImportProblem(summary: summary) { parts.append(problem.message) }
    return parts.isEmpty ? nil : parts.joined(separator: "\n")
  }

  /// A fresh profile's empty "Home" gives way to the imported workspaces (Arc / Zen land one to one).
  func replaceEmptyStarterWorkspace() {
    let regular = library.regularVisibleWorkspaces
    guard let home = regular.first(where: { $0.title == "Home" && $0.icon == "🏠" && $0.tabs.isEmpty && $0.folders.isEmpty }),
          regular.count > 1, regular.filter({ $0 !== home }).allSatisfy({ !$0.tabs.isEmpty }) else { return }
    if library.currentWorkspace === home, let next = regular.first(where: { $0 !== home }) { library.currentWorkspace = next }
    context.deleteWorkspace(home.id, undoable: false)
  }

  /// Ends a flow: closes the modal, or hands back to the hosting page.
  private func close(_ flow: ImportFlow) {
    flow.continueRun = nil
    keys.forget()
    if flow.inline {
      flow.stage = .finished
      flow.onFinished?()
    } else if isShowing(flow) {
      dismiss()
    } else if self.flow === flow {
      // Its modal was closed while it ran (and another may be up now): leave the modals alone.
      self.flow = nil
      flowModalID = nil
    }
  }

  // MARK: Finish

  static func webStoreURL(_ id: String) -> URL { URL(string: "https://chromewebstore.google.com/detail/\(id)")! }

  /// "Done" on the "All moved in" summary: closes the modal and posts the result toast (plus any completed extension
  /// install summary / Web Store fallback that finished while the summary sheet was open).
  func finishImport(_ flow: ImportFlow) {
    let summary = flow.summary
    // Done on a result that stopped on a problem: what did come over brings its extensions, as Continue without does.
    if flow.stage != .finished, let summary { startExtensions(flow, summary: summary) }
    flow.stage = .finished
    close(flow)
    guard let summary else { return }
    let problem = ImportProblem(summary: summary)
    let incomplete = problem != nil || !summary.failedTypes.isEmpty
    let adding = flow.installer.map { !$0.isFinished } ?? false
    let note = adding ? "Your extensions are still being added." : nil
    let subtitle = [resultSubtitle(summary), note].compactMap { $0 }.joined(separator: "\n")
    showResultToast(ToastRequest(id: "browserImport.done", title: summary.toastTitle(hasProblem: problem != nil),
                                   subtitle: subtitle.isEmpty ? nil : subtitle,
                                   icon: incomplete ? "exclamationmark.triangle.fill" : "checkmark.circle.fill", importance: .critical,
                                   sentiment: incomplete ? .negative : .positive))
    postFinishedExtensionsToastIfNeeded(flow)
  }
}

/// A Keychain provider that keeps the passwords it was given until `forget()` (while the import UI is up), so a retry,
/// another profile or another kind of the same browser never asks twice. A "no" isn't kept: retrying asks again.
final class CachingSafeStorageKeyProvider: SafeStorageKeyProvider, @unchecked Sendable {
  let base: any SafeStorageKeyProvider
  private let lock = NSLock()
  private var passwords: [ImportBrowser: String] = [:]

  init(base: any SafeStorageKeyProvider) { self.base = base }

  func safeStoragePassword(for browser: ImportBrowser) throws(BrowserImportError) -> String {
    if let cached = lock.withLock({ passwords[browser] }) { return cached }
    let password = try base.safeStoragePassword(for: browser)
    lock.withLock { passwords[browser] = password }
    return password
  }

  func hasPassword(for browser: ImportBrowser) -> Bool { lock.withLock { passwords[browser] != nil } }

  func forget() { lock.withLock { passwords = [:] } }
}

/// Set from the main actor, read by the importer between kinds.
final class ImportCancelFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  var isCancelled: Bool { lock.withLock { cancelled } }
  func cancel() { lock.withLock { cancelled = true } }
}

/// An import "Quit & Reopen" left waiting for Full Disk Access.
struct PendingImport: Codable, Equatable {
  var browser: ImportBrowser
  var types: [ImportDataType]
  var inline: Bool
  var date: Date

  static let key = "browserImport.pending"

  func save(in defaults: UserDefaults) {
    if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
  }

  static func load(from defaults: UserDefaults) -> PendingImport? {
    defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(PendingImport.self, from: $0) }
  }

  static func clear(in defaults: UserDefaults) { defaults.removeObject(forKey: key) }
}

// MARK: - Flow state

/// State of one import (the modal, onboarding's page, or the new setup's pages). A UI reads:
/// - `browsers`: what's on this Mac, each with its summary and the permission macOS asks before it can be read;
/// - `kinds` / `selectedTypes`: the kinds of data, their counts and the permissions each needs;
/// - `access`, `upcomingPrompts`, `activePrompt`: what macOS will ask (to warn before), and what it's asking now;
/// - `progress` while it runs, then `summary` (counts) and `problem` (what was left out, and what the user can do).
@MainActor
@Observable
final class ImportFlow {
  enum Stage: Equatable { case chooseBrowser, profiles, confirm, importing, finished }

  let presetTypes: [ImportDataType]?
  /// Hosted in a page (onboarding "Magic import") instead of the modal: no alerts, errors shown inline, `onFinished`
  /// called when done.
  var inline = false
  /// An inline flow's page is on screen (setup's card, not the sign-in it gives way to on signing out): a permission
  /// step that ends while it isn't doesn't go on by itself.
  @ObservationIgnored var isHostShowing: () -> Bool = { true }
  /// Types selected when a browser is picked (default: all it supports; onboarding: logins, passwords, history).
  var initialTypes: [ImportDataType]?
  @ObservationIgnored var onFinished: (() -> Void)?
  var stage: Stage = .chooseBrowser

  /// The browsers found (`ImportSystem.refreshBrowsers`).
  var browsers: [ImportBrowserOption] = []

  var browser: ImportBrowser?
  /// The browser's profiles, the last used first, each ticked unless in `excludedProfiles` (every
  /// profile comes over by default; with one there's nothing to tick).
  var profiles: [ImportProfile] = []
  /// The first ticked profile (it goes into Personal).
  var profile: ImportProfile?
  var excludedProfiles: Set<String> = []
  /// Each profile's counts (`ImportSystem.scan`), by `ImportProfile.id`.
  var profileScans: [String: BrowserImportScan] = [:]
  /// The selected browser's kinds, in the options order, with counts once scanned.
  var kinds: [ImportKindOption] = []
  var selectedTypes: Set<ImportDataType> = []
  var scan: BrowserImportScan?
  /// SigmaOS's store as its count read it (`ImportSystem.scanSigmaOS`): the import merges this one.
  @ObservationIgnored var sigmaOS: SigmaOSImportScanner.Result?
  var scanning = false
  var access: ImportAccess = .ready
  /// The macOS prompt on screen now (or about to be): the UI says what to choose there.
  var activePrompt: ImportPermission?
  /// Full Disk Access may only reach Dew after a restart ("Quit & Reopen").
  var mayNeedRelaunch = false
  /// The Keychain already said yes for this browser while the import UI is up (no prompt next time).
  var keychainAllowed = false
  var progress: ImportProgress?
  var summary: BrowserImportSummary?
  var problem: ImportProblem?
  /// Every macOS prompt this flow brought up (or sent the user to System Settings for), in order.
  var promptLog: [ImportPermission] = []
  var extensions: [ImportedExtension] = []
  /// Their installs, once the import is over (`ImportSystem.installExtensions`).
  var installer: ImportExtensionInstaller?
  /// How many of its extensions came from folders and aren't in Dew: the list's "Review" row opens their page
  /// (`dew://unpacked-extensions`).
  var folderCount = 0
  @ObservationIgnored var cancelFlag: ImportCancelFlag?
  /// The selected browser's count running or done (`ImportSystem.scan`): an import that starts before it lands waits
  /// for it.
  @ObservationIgnored var scanTask: Task<Void, Never>?
  /// The count going on (`ImportSystem.scan`): one a newer count replaced publishes nothing.
  @ObservationIgnored var scanRun: UUID?
  /// A pre-authorized browser's folder check running off the main actor (`ImportSystem.checkBrowserDataAllowed`).
  @ObservationIgnored var accessCheck: Task<Void, Never>?
  @ObservationIgnored var accessWaiter: Task<Void, Never>?
  /// Pending "Continue" from the picker step (cleared on browser switch, back, or dismiss).
  @ObservationIgnored var continueRun: UUID?
  /// Guards against posting the finished extensions toast more than once.
  @ObservationIgnored var didToastExtensions = false
  /// The run of Safari folder panels going on (`authorizeSafariFolders`).
  @ObservationIgnored var folderPanelRun: UUID?
  /// The folders of the browser's an Authorize panel opened on in the run going on (standardized paths): each gets at
  /// most one, then the run stops on its message. Emptied when it stops or finishes, and on a pick, Try again or System
  /// Settings (`ImportSystem.authorizeBrowserFolder`).
  @ObservationIgnored var panelFolders: Set<String> = []
  /// The browser's files macOS turned down, from the count or the read (their paths), by the kind each holds, while no
  /// folder is: the import's Authorize panel goes on the folder holding one of a ticked kind (`ImportSystem.fileFolderToAsk`).
  /// A kind unticked isn't read, so its file neither asks nor keeps the others out (`ImportSystem.scan`).
  var refusedFiles: [ImportDataType: String] = [:]
  @ObservationIgnored var activationObserver: (any NSObjectProtocol)?

  /// One preset type (e.g. "Import bookmarks") imports as soon as a browser is picked.
  var singleImport: Bool { presetTypes?.count == 1 }

  init(presetTypes: [ImportDataType]?) {
    self.presetTypes = presetTypes?.isEmpty == true ? nil : presetTypes
  }

  /// What the import will need from macOS when it starts, in order (for a heads-up before it does): Full Disk Access and
  /// the browser-data switch are turned on in System Settings, the Keychain asks for the Mac's password.
  var upcomingPrompts: [ImportPermission] {
    guard let browser else { return [] }
    let toRead = selectedTypes.filter { kind(of: $0)?.count != 0 }
    var permissions = browser.permissions(for: toRead)
    // A browser macOS isn't known to keep (`dataFolderIsProtected`) whose folder the pick found turned down: the same
    // step as one it's known to keep.
    // A file of an unticked kind alone asks for nothing.
    if access == .denied, browser.family != .safari, !permissions.contains(.browserData),
       refusedFiles.isEmpty || !Set(refusedFiles.keys).isDisjoint(with: selectedTypes) {
      permissions.insert(.browserData, at: 0)
    }
    return permissions.filter { permission in
      switch permission {
      case .browserData: return access != .ready
      case .fullDiskAccess: return access != .ready
      case .keychain: return !keychainAllowed
      // Asked at every import of SigmaOS's passwords.
      case .touchID: return true
      }
    }
  }

  func kind(of type: ImportDataType) -> ImportKindOption? { kinds.first { $0.type == type } }

  /// The problem's message, as onboarding's page shows it inline.
  var errorMessage: String? { problem?.message }
  var needsFullDiskAccess: Bool { access == .needsFullDiskAccess || access == .waitingForFullDiskAccess }

  /// Two or more profiles: the pages tick them.
  var showsProfiles: Bool { profiles.count > 1 }
  /// The browser's default profile goes into Personal (or its only one, or none listed).
  func goesToPersonal(_ profile: ImportProfile?) -> Bool { profile == nil || profile!.isDefault || profiles.count <= 1 }
  /// No kind, or (profiles shown) no profile, is ticked: there's nothing to bring over.
  var nothingSelected: Bool { selectedTypes.isEmpty || (showsProfiles && includedProfiles.isEmpty) }
  /// The ticked profiles, in order.
  var includedProfiles: [ImportProfile] { profiles.filter { !excludedProfiles.contains($0.id) } }
  func isIncluded(_ profile: ImportProfile) -> Bool { !excludedProfiles.contains(profile.id) }

  /// Every profile's scan (the last used first).
  func apply(_ scans: [BrowserImportScan]) {
    guard let first = scans.first else { return }
    profiles = first.profiles
    profileScans = [:]
    for scan in scans { if let profile = scan.profile { profileScans[profile.id] = scan } }
    if profileScans.isEmpty { scan = first }
    recount()
    if profileScans.isEmpty {
      for index in kinds.indices { kinds[index].count = first.counts[kinds[index].type] ?? uncounted(kinds[index].type) }
    }
  }

  /// The kinds' counts and the scan the pages show: the ticked profiles' sum.
  func recount() {
    profile = includedProfiles.first
    let scans = includedProfiles.compactMap { profileScans[$0.id] }
    guard !profileScans.isEmpty else { return }
    var combined = BrowserImportScan(browser: browser ?? .chrome, profiles: profiles)
    combined.profile = profile
    combined.blocked = profileScans.values.contains(where: \.blocked)
    for scan in scans { combined.counts.merge(scan.counts, uniquingKeysWith: +) }
    let sidebars = scans.compactMap(\.spaces)
    if !sidebars.isEmpty {
      combined.spaces = ImportedSidebar(workspaces: sidebars.flatMap(\.workspaces), favorites: sidebars.flatMap(\.favorites))
    }
    scan = combined
    for index in kinds.indices { kinds[index].count = combined.counts[kinds[index].type] ?? uncounted(kinds[index].type) }
  }

  /// A kind with no count: 0, or unknown (`nil`) when its file was turned down, so ticked again the import still reads it.
  private func uncounted(_ type: ImportDataType) -> Int? { refusedFiles[type] == nil ? 0 : nil }

  func handle(_ event: BrowserImportEvent) {
    switch event {
    case .reading(let type): progress?.current = type; progress?.phase = .reading
    case .askingKeychain: activePrompt = .keychain; promptLog.append(.keychain); progress?.phase = .waitingForKeychain
    case .keychainAnswered(let granted): activePrompt = nil; keychainAllowed = granted; progress?.phase = .reading
    case .read(let type, let count): progress?.done.append(type); progress?.counts[type] = count
    }
  }
}

/// A browser on this Mac (`ImportFlow.browsers`).
struct ImportBrowserOption: Identifiable, Equatable {
  var browser: ImportBrowser
  var isInstalled: Bool
  var hasData: Bool
  /// The system's default browser (listed first).
  var isDefault: Bool
  /// What macOS asks before it can be read (nil: nothing).
  var permission: ImportPermission?
  /// "3 spaces · 48 pinned · 6 favorites" / "2 profiles · passwords · history"; nil until counted or while macOS
  /// keeps the data private.
  var summary: String?
  var id: ImportBrowser { browser }
}

/// A kind of data the selected browser has (`ImportFlow.kinds`).
struct ImportKindOption: Identifiable, Equatable {
  var type: ImportDataType
  var title: String
  var subtitle: String
  /// Items found (pages, sites, logins, tabs…); nil until counted, 0 when the browser has none.
  var count: Int?
  /// What macOS asks before this kind can be read, in order.
  var permissions: [ImportPermission]
  var id: ImportDataType { type }

  init(type: ImportDataType, browser: ImportBrowser) {
    self.type = type
    title = type.title(for: browser)
    subtitle = type.subtitle(for: browser)
    permissions = browser.permissions(for: type)
  }
}

/// Whether the selected browser's data can be read now.
enum ImportAccess: Equatable {
  case ready
  /// macOS 27 keeps the browser's data from other apps: the user authorizes its folder in the open panel (Files &
  /// Folders is the fallback).
  case needsBrowserData
  /// Trying the read (a prompt may be up where macOS still asks).
  case checking
  /// macOS turned it down, or the folder panel was closed: the panel again, or the switch in System Settings ›
  /// Privacy & Security › Files & Folders.
  case denied
  /// Files & Folders is open; the import goes on when Dew comes back to the front with the switch on.
  case waitingForBrowserData
  /// Safari: a folder the import needs is private (its open panel comes first, Full Disk Access is the fallback).
  case needsFullDiskAccess
  /// The open panel on one of Safari's folders, or a protected browser's data folder, is up (`ImportFolderPanel`).
  case authorizingFolder
  /// System Settings is open; the flow goes on by itself once the switch is on.
  case waitingForFullDiskAccess
}

struct ImportProgress: Equatable {
  enum Phase: Equatable { case reading, waitingForKeychain, waitingForTouchID, saving }
  var total: Int
  var current: ImportDataType?
  var done: [ImportDataType] = []
  var counts: [ImportDataType: Int] = [:]
  var phase: Phase = .reading
  var cancelling = false

  init(total: Int) { self.total = total }

  var fraction: Double { phase == .saving ? 1 : Double(done.count) / Double(max(total, 1)) }
}

/// Why an import stopped short, what it left out, and what the user can do (`retryDeclined` / `finishWithoutDeclined`
/// / `openSettings`).
struct ImportProblem: Equatable {
  enum Kind: Equatable {
    /// The Keychain prompt was declined or canceled: cookies and passwords stayed out.
    case keychainDeclined
    /// macOS 27's "access data from …" was declined.
    case browserDataDenied
    /// Safari without Full Disk Access.
    case fullDiskAccessNeeded
    /// The folder's open panel was closed without Authorize (Safari, or a browser macOS 27 protects), or its pick
    /// still didn't let Dew in.
    case folderNotAuthorized
    case cancelled
    /// The browser has nothing to import (not used on this Mac).
    case nothingFound
    case failed
  }

  var kind: Kind
  var kinds: [ImportDataType]
  var message: String
  /// Whose folder (`folderNotAuthorized`, `browserDataDenied`): Safari's fallback is Full Disk Access, the others' Files &
  /// Folders.
  var browser: ImportBrowser?

  var canRetry: Bool { kind != .nothingFound }

  /// One line for the result toast ("Passwords weren't imported: the Keychain prompt was declined.").
  var toastText: String {
    let names = ListFormatter.localizedString(byJoining: kinds.map { $0.title.lowercased() })
    let what = names.isEmpty ? "Nothing" : names.prefix(1).uppercased() + names.dropFirst()
    switch kind {
    case .keychainDeclined where browser?.family == .sigmaOS: return "\(what) weren't imported: \(ImportSystem.touchIDCancelled())."
    case .keychainDeclined: return "\(what) weren't imported: the Keychain prompt was declined."
    case .browserDataDenied: return "\(what) weren't imported: Dew needs \((browser ?? .chrome).appName)'s folder."
    case .fullDiskAccessNeeded: return "\(what) weren't imported: Dew needs Full Disk Access."
    case .folderNotAuthorized: return "\(what) weren't imported: Dew needs \((browser ?? .safari).appName)'s folder."
    case .cancelled: return message
    case .nothingFound, .failed: return message
    }
  }
  /// Some of it came in: the user can go on without the rest.
  var canContinueWithout = false
  var settingsPermission: ImportPermission? {
    switch kind {
    case .fullDiskAccessNeeded: return .fullDiskAccess
    // SigmaOS: no Files & Folders switch is known to exist for another app's container on every macOS; Try again only.
    case .folderNotAuthorized where browser == .sigmaOS, .browserDataDenied where browser == .sigmaOS: return nil
    case .folderNotAuthorized: return (browser ?? .safari).family == .safari ? .fullDiskAccess : .browserData
    case .browserDataDenied: return .browserData
    default: return nil
    }
  }

  init(kind: Kind, kinds: [ImportDataType], canContinueWithout: Bool = false, browser: ImportBrowser? = nil, message: String) {
    self.kind = kind
    self.kinds = kinds
    self.message = message
    self.canContinueWithout = canContinueWithout
    self.browser = browser
  }

  /// Callout title above `message`: avoids repeating the "Nothing came over" heading (design rule W4)
  /// and never says "Not everything came over" when nothing landed.
  func calloutTitle(hasAppliedData: Bool, showsOutcome: Bool, browser: ImportBrowser) -> String {
    if hasAppliedData { return "Not everything came over" }
    guard showsOutcome else { return "Nothing came over" }
    switch kind {
    case .keychainDeclined: return "Keychain access declined"
    case .browserDataDenied, .fullDiskAccessNeeded, .folderNotAuthorized: return "Access needed"
    case .cancelled: return "Import stopped"
    case .nothingFound: return "Nothing found"
    case .failed: return "Couldn’t read \(browser.displayName)"
    }
  }

  /// What a finished read left out (nil: everything came in, or the missing kinds just aren't there).
  init?(payload: BrowserImportPayload, summary: BrowserImportSummary) {
    self.init(failures: payload.failures, browser: payload.browser, anySucceeded: !summary.succeeded.isEmpty,
              anyApplied: summary.hasAppliedData)
  }

  init?(summary: BrowserImportSummary) {
    self.init(failures: summary.failures, browser: summary.browser, anySucceeded: !summary.succeeded.isEmpty,
              anyApplied: summary.hasAppliedData)
  }

  init?(failures: [ImportDataType: BrowserImportError], browser: ImportBrowser, anySucceeded: Bool, anyApplied: Bool? = nil) {
    let landed = anyApplied ?? anySucceeded
    let relevant = failures.filter { $0.value != .unsupported }
    func names(_ kinds: [ImportDataType]) -> String {
      ListFormatter.localizedString(byJoining: kinds.map { $0.title(for: browser).lowercased() })
    }
    func ordered(_ filter: (BrowserImportError) -> Bool) -> [ImportDataType] {
      BrowserImporter.readOrder.filter { type in relevant[type].map(filter) ?? false }
    }
    let keychain = ordered { $0 == .keychainDenied }
    let blocked = ordered { if case .permissionDenied = $0 { return true } else { return false } }
    let cancelled = ordered { $0 == .cancelled }
    let broken = ordered { if case .unreadable = $0 { return true } else { return false } }
    let missing = ordered { if case .notFound = $0 { return true } else { return false } }
    if !blocked.isEmpty {
      if browser.family == .safari {
        self.init(kind: .fullDiskAccessNeeded, kinds: blocked, canContinueWithout: landed,
                  message: "Dew still can't read Safari's data.")
      } else {
        self.init(kind: .browserDataDenied, kinds: blocked, canContinueWithout: landed, browser: browser,
                  message: ImportSystem.folderNeededMessage(browser))
      }
    } else if !keychain.isEmpty, browser.family == .sigmaOS {
      // SigmaOS's passwords: Dew's own Touch ID prompt, not the Keychain's.
      self.init(kind: .keychainDeclined, kinds: keychain, canContinueWithout: anySucceeded, browser: browser,
                message: "Your \(names(keychain)) weren't brought over: \(ImportSystem.touchIDCancelled()). Try again, or go on without them.")
    } else if !keychain.isEmpty {
      self.init(kind: .keychainDeclined, kinds: keychain, canContinueWithout: landed,
                message: landed
                  ? "Your \(names(keychain)) weren't imported: the Keychain prompt was closed without allowing access. Try again and enter your Mac password, or go on without them."
                  : "Your \(names(keychain)) weren't imported: the Keychain prompt was closed without allowing access. Try again and enter your Mac password.")
    } else if !cancelled.isEmpty {
      self.init(kind: .cancelled, kinds: cancelled, canContinueWithout: landed,
                message: landed ? "Import stopped: your \(names(cancelled)) weren't imported." : "Import canceled. Nothing was imported.")
    } else if !broken.isEmpty, browser == .sigmaOSAccount, case .unreadable(let reason)? = relevant[broken[0]], !reason.isEmpty {
      // Bringing it over failed with words of its own (`SigmaOSAccountSource.message`). Only that refusal has a reason:
      // a failed merge after it has none, and says it couldn't be read.
      self.init(kind: .failed, kinds: broken, canContinueWithout: landed, message: reason)
    } else if !broken.isEmpty {
      self.init(kind: .failed, kinds: broken, canContinueWithout: landed,
                message: landed
                  ? "Your \(names(broken)) couldn't be read from \(browser.displayName). Try again, or go on without them."
                  : "Your \(names(broken)) couldn't be read from \(browser.displayName). Try again.")
    } else if !anySucceeded, !missing.isEmpty {
      self.init(kind: .nothingFound, kinds: missing, message: "There's nothing to import from \(browser.displayName) on this Mac.")
    } else {
      return nil
    }
  }
}

extension BrowserImportSummary {
  /// This import plus a retry's (the retry's kinds replace the failures they fixed).
  func merged(with other: BrowserImportSummary) -> BrowserImportSummary {
    var result = self
    result.historyItems += other.historyItems
    result.visits += other.visits
    result.bookmarks += other.bookmarks
    result.shelves += other.shelves
    result.workspaces += other.workspaces
    result.sessionWorkspaces += other.sessionWorkspaces
    result.sessionTabs += other.sessionTabs
    result.tabs += other.tabs
    result.pinnedPages += other.pinnedPages
    result.folders += other.folders
    result.sidePages += other.sidePages
    result.favorites += other.favorites
    result.cookies += other.cookies
    result.passwords += other.passwords
    result.extensions = ImportedExtension.merging(result.extensions, other.extensions)
    result.unnamedFolders += other.unnamedFolders
    result.sources.merge(other.sources) { first, _ in first }
    result.spaceSources.merge(other.spaceSources) { first, _ in first }
    result.succeeded.formUnion(other.succeeded)
    for type in other.succeeded where !other.failedTypes.contains(type) { result.failures[type] = nil }
    for (type, error) in other.failures where other.failedTypes.contains(type) || !result.succeeded.contains(type) {
      result.failures[type] = error
    }
    return result
  }
}

extension ImportDataType {
  init?(_ type: MigrationImportType) {
    switch type {
    case .bookmarks: self = .bookmarks
    case .cookies: self = .cookies
    case .history: self = .history
    case .extensions: self = .extensions
    case .session: self = .session
    case .passwords: self = .passwords
    }
  }

  var migrationType: MigrationImportType {
    switch self {
    case .bookmarks: return .bookmarks
    case .cookies: return .cookies
    case .history: return .history
    case .extensions: return .extensions
    case .session: return .session
    case .passwords: return .passwords
    }
  }
}
