import Foundation
import Observation

/// The pages extensions open by themselves (an install's welcome or "finish setup" page: `runtime.onInstalled` →
/// `tabs.create` / `windows.create`) and Dew's own "From folders on your Mac" wait for the tour after Set Up: from Set
/// Up's start until that tour is over (finished, skipped, given up by the two-launch rule, or silenced by Tips being
/// off: what the sidebar's nudges wait for). Then they come at once: the extensions' pages behind, in the order they
/// came, and "From folders on your Mac" in front (the first extension page when it has no page to open). With no tour
/// after Set Up (a returning account, Tips off) they come as Set Up ends. The person activating an extension that has
/// pages waiting (its button, a key for it) brings them instead of its pop-up, the first in front (`personOpened`); one
/// of its clicks in its own pages (a tagged click) brings them behind. Either way, what it opens by itself comes from
/// then on, for the rest of the hold. A pop-up window never waits
/// (an unlock or passkey confirmation, a sign-in: the person is in the middle of something).
///
/// Only the tour right after Set Up holds anything: Help's Restart walkthrough doesn't arm it, nor a profile past Set
/// Up. A quit while they wait keeps it armed (`armedKey`) and the waiting pages' addresses and profiles (`savedKey`):
/// they come back as plain pages, where they'd have gone, once the tour is over on a later launch. From the quit's (or
/// an account switch's) start the list is left as it is (`stopSaving`): the engine closing the held pages as it shuts
/// down isn't them going.
///
/// What each page becomes (shown, held or closed) is `ChromeMadePageRules`; the hold itself is
/// `TabRuntime.fateOfChromeMadeTab`. The app wires the rest: Tips (`tourHolds`), the folder page, the import's installs.
@MainActor
public final class ExtensionPagesAfterTour {
  /// Set Up began on this account's data: holding until the tour after it is over.
  public static let armedKey = "extensionPagesWaitForTour"
  /// The pages still waiting, kept across a quit (`SavedPage`s, JSON).
  public static let savedKey = "extensionPagesWaitingForTour"

  /// A waiting page as kept across a quit.
  public struct SavedPage: Codable, Equatable, Sendable {
    public var url: URL
    /// The separate-cookies profile it was made in; nil: the shared one.
    public var isolatedProfileID: String?
    /// The extension that opened it, when known (`ExtensionOpener`): opening that extension brings it back.
    public var extensionID: String?

    public init(url: URL, profile: ProfileKind, extensionID: String? = nil) {
      self.url = url
      if case .isolated(let id) = profile { isolatedProfileID = id } else { isolatedProfileID = nil }
      self.extensionID = extensionID
    }

    public var profile: ProfileKind { isolatedProfileID.map { .isolated(id: $0) } ?? .shared }
  }

  private weak var runtime: TabRuntime?
  private let defaults: UserDefaults
  /// Set Up is done on this data (a profile mid-Set Up after a quit keeps holding).
  private var setupDone: Bool
  /// Set Up just ended with a tour to come: between the card going and the tour starting.
  private var tourStarting = false
  /// When Set Up ended this launch.
  private var setupEndedAt: Date?
  /// When the person last opened each extension in Dew (its icon, its pop-up's key, its side panel).
  private var openedByPerson: [String: Date] = [:]
  /// Waiting pages from an earlier run (their browsers went with the quit).
  private var carried: [SavedPage]
  /// A quit or an account switch began: the saved list stays as it is.
  private var savingStopped = false
  private var watchGeneration = 0

  /// Whether the tour after Set Up holds pages now (`HintSystem.holdsSidebarNudges`); nil while Tips haven't started,
  /// so where the tour is isn't known yet.
  public var tourHolds: @MainActor () -> Bool? = { false }
  /// A walkthrough from an earlier run still to start (`OnboardingSystem.hasPendingWalkthrough`).
  public var walkthroughPending: @MainActor () -> Bool = { false }
  /// The import's extension installs this launch (`ExtensionsSystem.importedInstalls`).
  public var imports: @MainActor () -> [String: ChromeMadePageRules.ImportedInstall] = { [:] }
  /// "From folders on your Mac" still opens once by itself after Set Up.
  public var folderPageWaits: @MainActor () -> Bool = { false }
  /// Opens it, in front (once).
  public var openFolderPage: @MainActor () -> Void = {}
  public var now: @MainActor () -> Date = Date.init

  public init(runtime: TabRuntime, defaults: UserDefaults, setupDone: Bool) {
    self.runtime = runtime
    self.defaults = defaults
    self.setupDone = setupDone
    carried = defaults.data(forKey: Self.savedKey).flatMap { try? JSONDecoder().decode([SavedPage].self, from: $0) } ?? []
    runtime.fateOfChromeMadeTab = { [weak self] browser, disposition in self?.fate(of: browser, disposition) ?? .show }
    runtime.heldChromeMadeTabsChanged = { [weak self] in self?.save() }
  }

  public var isArmed: Bool { defaults.bool(forKey: Self.armedKey) }

  /// Whether pages wait now.
  public var holds: Bool {
    guard isArmed else { return false }
    if !setupDone || tourStarting || walkthroughPending() { return true }
    return tourHolds() ?? true
  }

  /// The pages kept for a quit, as saved now.
  public var savedPages: [SavedPage] {
    defaults.data(forKey: Self.savedKey).flatMap { try? JSONDecoder().decode([SavedPage].self, from: $0) } ?? []
  }

  /// What a page Chrome made by itself becomes (`TabRuntime.fateOfChromeMadeTab`, `ChromeMadePageRules`).
  public func fate(of browser: any BrowserHandle, _ disposition: OpenDisposition) -> TabRuntime.ChromeMadeTabFate {
    let state = ChromeMadePageRules.State(holds: holds, inSetup: isArmed && !setupDone, setupEndedAt: setupEndedAt,
                                          imports: imports(), openedByPerson: openedByPerson)
    let decision = ChromeMadePageRules.decide(browser.extensionOpener, popup: disposition == .newPopup, state, now: now())
    // The person is using it: what it opened by itself meanwhile comes too, behind.
    if let id = decision.releases { release(extensionID: id) }
    return decision.fate
  }

  /// The person activated an extension in Dew (its button, a key for it): its waiting pages come now, the first in
  /// front, the rest behind it, and what it opens by itself comes for the rest of the hold (`ChromeMadePageRules`); a
  /// page nothing says is whose, in the next moments, is their click's (on an engine without Chromium's tag). True when
  /// pages came: the activation was for them, so its pop-up doesn't open (the next one opens it).
  @discardableResult
  public func personOpened(_ id: String) -> Bool {
    openedByPerson[id] = now()
    return holds && release(extensionID: id, front: true) > 0
  }

  /// Set Up is showing to the person: what extensions open by themselves waits from here.
  public func setupStarted() {
    setupDone = false
    defaults.set(true, forKey: Self.armedKey)
  }

  /// Set Up ended: with no tour to come, everything comes now; with one, it waits for it.
  public func setupEnded(tourComes: Bool) {
    setupDone = true
    setupEndedAt = now()
    // Not held (a Set Up this launch didn't show to the person): the folder page opens now, as it always did.
    guard isArmed else {
      if folderPageWaits() { openFolderPage() }
      return
    }
    tourStarting = tourComes
    check()
  }

  /// The tour was asked to start, whether or not it runs.
  public func tourStartAnswered() {
    tourStarting = false
    check()
  }

  /// A quit or an account switch began: from here the engine closes the held pages, which isn't them going, so the
  /// list kept for the next launch stays as it is now.
  public func stopSaving() {
    guard !savingStopped else { return }
    save()
    savingStopped = true
  }

  /// Comes now when nothing holds any more; else follows what holds it.
  public func check() {
    guard isArmed, !savingStopped else { return }
    if holds { watch() } else { release() }
  }

  private func release() {
    guard let runtime else { return }
    defaults.removeObject(forKey: Self.armedKey)
    let folderPage = folderPageWaits()
    // An earlier run's pages first, then this run's, behind; the folder page last, in front (or the first page, with
    // no folder page to open).
    var front = !folderPage
    let earlier = carried
    carried = []
    for page in earlier {
      runtime.openChromeMadePage(page.url, profile: page.profile, front: front)
      front = false
    }
    runtime.releaseHeldChromeMadeTabs(front: front)
    save()
    if folderPage { openFolderPage() }
  }

  /// `id`'s waiting pages, now, an earlier run's first, then this run's: behind, or the first in front with `front`.
  /// Returns how many came. An earlier run's page with nowhere to open (no workspace) stays kept, and isn't counted.
  @discardableResult
  private func release(extensionID id: String, front: Bool = false) -> Int {
    guard let runtime else { return 0 }
    var came = 0
    carried.removeAll { page in
      guard page.extensionID == id,
            runtime.openChromeMadePage(page.url, profile: page.profile, front: front && came == 0) != nil else { return false }
      came += 1
      return true
    }
    let live = runtime.releaseHeldChromeMadeTabs(front: front && came == 0) { $0.extensionOpener?.extensionID == id }
    if came > 0 { save() }
    return came + live
  }

  private func save() {
    guard !savingStopped, let runtime else { return }
    // A page held before its first load commits has only the address it's on its way to: that's the one kept.
    let live = runtime.heldChromeMadeTabs.compactMap { held in
      (held.browser.state.url ?? held.browser.state.pendingNavigationURL).map {
        SavedPage(url: $0, profile: held.browser.profile, extensionID: held.browser.extensionOpener?.extensionID)
      }
    }
    let all = carried + live
    if all.isEmpty {
      defaults.removeObject(forKey: Self.savedKey)
    } else if let data = try? JSONEncoder().encode(all) {
      defaults.set(data, forKey: Self.savedKey)
    }
  }

  /// Follows the tour (and Tips starting): what holds can change without a call here. Made again at each check, since
  /// what `holds` reads changes with Set Up's steps (only the newest one acts).
  private func watch() {
    watchGeneration += 1
    let generation = watchGeneration
    withObservationTracking {
      _ = holds
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.watchGeneration == generation else { return }
        self.check()
      }
    }
  }
}
