import Foundation
import Observation

/// The setup after sign-in, in the sign-in's card. Essentials come before the look and other optional choices: bring
/// your things over from another browser, pick your apps (only when the import brought none), passwords, AI (`ai`: on or
/// off, and the AI Ask Dew starts with), Dew Agent's plans (`plan`, only when Dew Agent is that AI), the agents page
/// (the Dew skill for the agents on this Mac), then the look, Dew's icon in the Dock (`appIcon`), Browse in peace
/// (`browsing`, the add-ons page), Sync (`sync`: what syncs, how, and its switch), the default browser, then the welcome
/// card. Sign-in itself is the card's first state, before these. `basics` (the old search page) keeps its raw value and
/// is never on the path, so a setup saved on it resumes where it went. Leaving Sync with AI or Sync on and
/// no account asks for one (`OnboardingSystem.asksForAccount`). `joinSync`: the short setup's wait for an encrypted
/// account's key (`OnboardingModel.waitsForKey`), never on the whole setup's path.
public enum OnboardingPage: String, CaseIterable, Sendable {
  case importData = "import", apps, passwords, ai, plan, agents, look, appIcon, basics, browsing, sync, defaultBrowser,
       joinSync, welcome
}

/// Where the import page is: picking a browser, picking its profiles (when it has two or more), what comes over,
/// bringing it over, then what landed.
public enum OnboardingImportStage: String, Sendable {
  case pick, profiles, what, importing, done
}

/// Skip Favorites when an import already populated them. Page gates apply only when moving forward.
@MainActor
@Observable
public final class OnboardingModel {
  public private(set) var page: OnboardingPage = .importData
  /// Moving onto a stage past the browsers clears `isBack` (so Continue after Back slides forwards);
  /// `back(importHasProfiles:)` sets `isBack = true` after moving to `.profiles` or `.pick`.
  public var importStage: OnboardingImportStage = .pick {
    didSet { if importStage != .pick { isBack = false } }
  }
  /// Pick your apps is on the path: the import didn't bring favorites, or there was no import ("Start fresh").
  public var showsApps = true
  /// The short setup of an account set up on another Mac with a synced library: the default browser and the welcome
  /// (its library, look and basics arrive by sync). Set before the first page moves (`takeShortPath`).
  public private(set) var isShort = false
  /// The short setup on a Mac whose account syncs encrypted and that isn't let in yet: a step after the default browser's
  /// waits for another Mac's Allow (`joinSync`). Set while the setup is still on the default browser's page (a Mac that
  /// learns later gets the page that lets it in after setup); over once the key comes or sync goes off (`keyWaitEnded`).
  public private(set) var waitsForKey = false
  /// Last move was backwards (page transition direction).
  public private(set) var isBack = false
  public private(set) var completed = false
  /// Completed by skipping onboarding (a returning account that already finished setup elsewhere).
  public private(set) var skipped = false

  /// Called once, when the last page is left.
  @ObservationIgnored public var onComplete: () -> Void = {}
  /// Continue's gate per page (true → advance). Default: always.
  @ObservationIgnored public var canLeave: (OnboardingPage) async -> Bool = { _ in true }

  public init() {}

  /// Pages this build has nothing for: the AI pages without Dew Agent, the plans unless Dew Agent is picked, Sync
  /// without Dew's server. They're never on the path. Read each time (the server is known once the backend is installed at launch).
  @ObservationIgnored public var leftOut: () -> Set<OnboardingPage> = { [] }

  /// The pages on the path taken, in order.
  public var path: [OnboardingPage] {
    if isShort { return waitsForKey ? [.defaultBrowser, .joinSync, .welcome] : [.defaultBrowser, .welcome] }
    let leftOut = leftOut()
    let never: Set<OnboardingPage> = [.basics, .joinSync]
    return OnboardingPage.allCases.filter { !never.contains($0) && ($0 != .apps || showsApps) && !leftOut.contains($0) }
  }

  /// The short setup's Mac found it waits for the account's key: its step comes after the default browser's. Only while
  /// that page is still ahead of it or showing (the dots don't change under a later page).
  public func keyWaitStarted() {
    guard isShort, !completed, !waitsForKey, page == .defaultBrowser else { return }
    waitsForKey = true
  }

  /// The wait is over (the other Mac let this one in, the key came another way, or sync went off): on from its step by
  /// itself, and the step leaves the path.
  public func keyWaitEnded() {
    guard waitsForKey else { return }
    if page == .joinSync, !completed { advance() }
    waitsForKey = false
  }

  /// The short setup, from its first page (`isShort`).
  public func takeShortPath() {
    isShort = true
    isBack = false
    if !path.contains(page) { page = .defaultBrowser }
  }

  /// The step dots: one per page on the path.
  public var stepCount: Int { path.count }
  /// The current page's dot, from 1.
  public var step: Int { (path.firstIndex(of: page) ?? 0) + 1 }

  /// The import step can still list a SigmaOS account (`ImportBrowser.sigmaOSAccount`, which Dew's own build looks for
  /// only then): setup is on, not the short one (no import step), and nothing is coming in or came in from it. Pages
  /// after the import step count: Back reaches it.
  public var listsSigmaOSAccount: Bool {
    !completed && !isShort && importStage != .importing && importStage != .done
  }

  /// The chevron goes back: from what comes over to profiles (when shown) or the browsers, from profiles to the
  /// browsers, and from a page to the one before. Not while an import runs or once it's done (what came over stays),
  /// and not before the first page (sign-in is done).
  public var canGoBack: Bool {
    if page == .importData { return importStage == .profiles || importStage == .what }
    return page != path.first && !(importStage == .done && page == path.dropFirst().first)
  }

  /// Keep the chevron off the transfer and the first page after a completed import.
  public var showsBack: Bool { canGoBack }

  /// Continue: the page's gate, then the next page (or completion on the last).
  public func next() async {
    let current = page
    guard await canLeave(current), page == current else { return }
    advance()
  }

  /// Moves on without the gate ("Not now", "Start fresh" from the import page).
  public func advance() {
    isBack = false
    guard let index = path.firstIndex(of: page) else { return }
    if index == path.count - 1 {
      complete()
      return
    }
    page = path[index + 1]
  }

  /// Straight to `page` (on the path), forwards.
  public func go(to target: OnboardingPage) {
    guard path.contains(target) else { return }
    isBack = false
    page = target
  }

  /// A move inside the page (Look's tiles to the Personal picker and back): the column slides the way it went.
  public func moveWithinPage(back: Bool) {
    isBack = back
  }

  public func back(importHasProfiles: Bool = false) {
    guard canGoBack else { return }
    if page == .importData {
      importStage = (importStage == .what && importHasProfiles) ? .profiles : .pick
      isBack = true
      return
    }
    isBack = true
    guard let index = path.firstIndex(of: page), index > 0 else { return }
    page = path[index - 1]
  }

  /// `skipped`: nothing was gone through (an account that finished setup on another Mac), so it isn't reported as done.
  public func complete(skipped: Bool = false) {
    guard !completed else { return }
    completed = true
    self.skipped = skipped
    if !skipped { Analytics.capture(.setupFinished(short: isShort)) }
    onComplete()
  }
}

/// Whether onboarding ran, persisted as `<user data>/onboarding.json`, and, until it's done, how far it got: a relaunch
/// mid-setup (a quit, the import's Quit & Reopen) opens it at the page reached.
public struct OnboardingStateStore: Sendable {
  public struct State: Codable, Equatable, Sendable {
    public var completed: Bool
    public var completedAt: Date?
    /// The page reached (`OnboardingPage.rawValue`); nil: none yet, or done.
    public var page: String?
    /// "Start fresh" was chosen: no import, Pick your apps on the path.
    public var startedFresh: Bool?
    /// An import brought something in (the preview shows the user's own library from then on).
    public var importLanded: Bool?
    /// Pick your apps was on the path. Kept, not worked out again: the apps setup itself added would count against it.
    public var showsApps: Bool?
    /// Whether the import brought pages or readable bookmarks that qualify for Set Up with Dew.
    public var importEligibleForDewAgent: Bool?
    /// Whether the import brought spaces (the `.imported` walkthrough cohort).
    public var importBroughtSpaces: Bool?
    /// Whether the import brought uBlock Origin Lite turned on (Browse in peace starts with the ad blocker on).
    public var importBroughtAdBlocker: Bool?
    /// Whether the Welcome card's "Set Up with Dew" checkbox stayed checked.
    public var setUpWithDew: Bool?
    /// The Sync step's switch, as they left it.
    public var syncOn: Bool?
    public init(completed: Bool = false, completedAt: Date? = nil, page: String? = nil, startedFresh: Bool? = nil,
                importLanded: Bool? = nil, showsApps: Bool? = nil, importEligibleForDewAgent: Bool? = nil,
                importBroughtSpaces: Bool? = nil, importBroughtAdBlocker: Bool? = nil, setUpWithDew: Bool? = nil,
                syncOn: Bool? = nil) {
      self.completed = completed
      self.completedAt = completedAt
      self.page = page
      self.startedFresh = startedFresh
      self.importLanded = importLanded
      self.showsApps = showsApps
      self.importEligibleForDewAgent = importEligibleForDewAgent
      self.importBroughtSpaces = importBroughtSpaces
      self.importBroughtAdBlocker = importBroughtAdBlocker
      self.setUpWithDew = setUpWithDew
      self.syncOn = syncOn
    }

    /// Where setup picks up: a page past the import's (the import page itself starts over, its flow isn't kept).
    public var resumePage: OnboardingPage? {
      guard !completed, let page = page.flatMap(OnboardingPage.init(rawValue:)), page != .importData else { return nil }
      return page
    }
  }

  public let url: URL

  public init(userDataDirectory: URL) {
    url = userDataDirectory.appendingPathComponent("onboarding.json")
  }

  public func load() -> State {
    guard let data = try? Data(contentsOf: url), let state = try? JSONDecoder().decode(State.self, from: data) else {
      return State()
    }
    return state
  }

  /// Setup is on `page` (not done yet): kept for a relaunch.
  public func saveProgress(page: OnboardingPage, startedFresh: Bool, importLanded: Bool, showsApps: Bool? = nil,
                           importEligibleForDewAgent: Bool? = nil, importBroughtSpaces: Bool? = nil,
                           importBroughtAdBlocker: Bool? = nil, setUpWithDew: Bool? = nil, syncOn: Bool? = nil) {
    guard !load().completed else { return }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let state = State(page: page.rawValue, startedFresh: startedFresh, importLanded: importLanded, showsApps: showsApps,
                      importEligibleForDewAgent: importEligibleForDewAgent, importBroughtSpaces: importBroughtSpaces,
                      importBroughtAdBlocker: importBroughtAdBlocker, setUpWithDew: setUpWithDew, syncOn: syncOn)
    try? JSONEncoder().encode(state).write(to: url, options: .atomic)
  }

  public func markCompleted(at date: Date = Date()) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONEncoder().encode(State(completed: true, completedAt: date)).write(to: url, options: .atomic)
  }

  /// Show onboarding on a profile that never completed it — never under automation (`--e2e`, `--skip-onboarding`).
  public func shouldPresent(arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
    guard !TestLaunch.has("e2e", in: arguments), !DevLaunch.skipsOnboarding(arguments) else { return false }
    return !load().completed
  }
}

/// Whether Set Up with Dew is offered on the welcome card and starts automatically when onboarding finishes and the
/// user lands in the browser: an import brought pages or readable bookmarks, AI is enabled, Dew Agent is available, and
/// onboarding wasn't skipped for a returning account.
public enum OnboardingAutoSetup {
  /// Pages an import must bring for automatic Set Up with Dew: any, one page is enough.
  public static let minimumPages = 1

  public static func shouldStart(hasDewAgent: Bool, aiEnabled: Bool,
                                 skippedForReturningAccount: Bool = false,
                                 importedTabs: Int?, importedBookmarks: Int?,
                                 importLanded: Bool, importEligible: Bool? = nil,
                                 libraryCounts: () -> (pages: Int, bookmarks: Int)) -> Bool {
    guard hasDewAgent, aiEnabled, !skippedForReturningAccount else { return false }
    if let importedTabs {
      if importedTabs >= minimumPages { return true }
      return (importedBookmarks ?? 0) > 0 && libraryCounts().bookmarks > 0
    }
    if let importEligible { return importEligible }
    guard importLanded else { return false }
    let counts = libraryCounts()
    return counts.pages >= minimumPages || counts.bookmarks > 0
  }
}
