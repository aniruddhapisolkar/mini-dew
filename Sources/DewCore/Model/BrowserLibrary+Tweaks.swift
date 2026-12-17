import Foundation

/// Tweaks in the library (`Tweak`). Every change goes through these, so each is logged
/// (`ModelChangeLog.touchTweak`): written with the next flush and synced. Only what the person does reaches them: an agent
/// proposes, and keeping is the person's.
extension BrowserLibrary {
  /// Whether a tweak runs now: its switch is on, "Turn off all tweaks" isn't, Dew didn't start with ⌥ held, its recipe
  /// passes this Dew's check (so its kind is one it knows), and its workspace (when it names one) is here and open.
  public func isTweakActive(_ tweak: Tweak) -> Bool {
    guard tweak.isOn, !tweaksOff, !tweaksHeldThisLaunch, !tweaksPausedHere.contains(tweak.id), passesCheck(tweak) else { return false }
    guard let id = tweak.recipe.scope.workspaceID else { return true }
    return workspaces.contains { $0.id == id }
  }

  /// Whether `tweak`'s recipe passes `TweakCheck` as it is. Only a recipe that does can run, whichever way it came: kept
  /// here (checked then), or synced in, loaded from the database, made by a newer Dew. Checked once per recipe.
  func passesCheck(_ tweak: Tweak) -> Bool {
    if let known = tweakChecks[tweak.id], known.recipe == tweak.recipe { return known.ok }
    let checked = TweakCheck.check(tweak.recipe)
    let ok = checked.problems.isEmpty && checked.recipe == tweak.recipe
    tweakChecks[tweak.id] = (tweak.recipe, ok)
    return ok
  }

  /// The tweaks that run now, in order.
  public var activeTweaks: [Tweak] { tweaks.filter(isTweakActive) }

  /// Whether no tweak runs whatever its switch: "Turn off all tweaks", or the ⌥ start.
  public var tweaksAllOff: Bool { tweaksOff || tweaksHeldThisLaunch }

  public func tweak(withID id: UUID) -> Tweak? { tweaks.first { $0.id == id } }

  /// Keeps a new tweak at the end of the list, on. Its recipe is checked first (`TweakCheck`): one with problems isn't
  /// kept, and they come back instead.
  @discardableResult
  public func addTweak(_ recipe: TweakRecipe, source: TweakSource = TweakSource(), at date: Date = Date()) -> Result<Tweak, TweakError> {
    let checked = TweakCheck.check(recipe)
    guard checked.problems.isEmpty else { return .failure(TweakError(problems: checked.problems)) }
    let tweak = Tweak(recipe: checked.recipe, source: source, createdAt: date,
                      sortKey: SortKey.between(tweaks.last?.sortKey, nil) ?? 0)
    tweaks.append(tweak)
    changeLog.touchTweak(tweak.id)
    // One of Dew's three kinds, never the recipe's own word for it (an agent wrote that).
    Analytics.capture(.tweakAdded(kind: checked.recipe.knownKind?.rawValue ?? "other"))
    return .success(tweak)
  }

  /// Changes a tweak's recipe: a new version, the current one kept among the last 10 (`Tweak.changed`). The same recipe
  /// again changes nothing.
  @discardableResult
  public func changeTweak(_ id: UUID, to recipe: TweakRecipe, by: String = "you", at date: Date = Date()) -> Result<Tweak, TweakError> {
    guard let i = tweaks.firstIndex(where: { $0.id == id }) else { return .failure(TweakError(problems: [], missing: true)) }
    let checked = TweakCheck.check(recipe)
    guard checked.problems.isEmpty else { return .failure(TweakError(problems: checked.problems)) }
    guard checked.recipe != tweaks[i].recipe else { return .success(tweaks[i]) }
    tweaks[i] = tweaks[i].changed(to: checked.recipe, by: by, at: date)
    changeLog.touchTweak(id)
    return .success(tweaks[i])
  }

  /// Takes a tweak back to an earlier version, as a new version (so going back can be undone the same way).
  @discardableResult
  public func restoreTweak(_ id: UUID, version: Int, at date: Date = Date()) -> Tweak? {
    guard let i = tweaks.firstIndex(where: { $0.id == id }), let restored = tweaks[i].restored(version: version, at: date) else { return nil }
    tweaks[i] = restored
    changeLog.touchTweak(id)
    return restored
  }

  /// Its switch. Turning one on also ends a pause on this Mac (after a crash, `tweaksPausedHere`); that alone writes
  /// nothing synced when it was on already.
  public func setTweak(_ id: UUID, on: Bool) {
    if on, tweaksPausedHere.contains(id) { tweaksPausedHere.remove(id) }
    guard let i = tweaks.firstIndex(where: { $0.id == id }), tweaks[i].isOn != on else { return }
    tweaks[i].isOn = on
    changeLog.touchTweak(id)
  }

  public func removeTweak(id: UUID) {
    guard let i = tweaks.firstIndex(where: { $0.id == id }) else { return }
    tweaks.remove(at: i)
    changeLog.touchTweak(id)
    for call in tweakRemoved { call(id) }
  }

  /// "Turn off all tweaks", or back on: the ⌥ start ends with it, so turning them on turns them on.
  public func setAllTweaksOff(_ off: Bool) {
    tweaksOff = off
    if !off { tweaksHeldThisLaunch = false }
  }

  // MARK: Restore and sync

  /// The tweaks as saved, without recording changes (session restore). Repeated ids keep the first.
  public func restoreTweaks(_ restored: [Tweak], off: Bool) {
    var seen = Set<UUID>()
    tweaks = restored.filter { seen.insert($0.id).inserted }.sorted { ($0.sortKey, $0.id.uuidString) < ($1.sortKey, $1.id.uuidString) }
    changeLog.withoutRecording { tweaksOff = off }
  }

  /// A tweak as another Mac has it (live sync): made, or replaced whole. Not checked again: a Mac checks what it keeps,
  /// and a kind or step a newer Dew added must survive here unchanged (it just doesn't run).
  func takeSyncedTweak(_ tweak: Tweak) {
    if let i = tweaks.firstIndex(where: { $0.id == tweak.id }) {
      guard tweaks[i] != tweak else { return }
      tweaks[i] = tweak
    } else {
      tweaks.append(tweak)
    }
    tweaks.sort { ($0.sortKey, $0.id.uuidString) < ($1.sortKey, $1.id.uuidString) }
    changeLog.touchTweak(tweak.id)
  }
}

extension BrowserLibrary {
  /// Whether a tweak's switch shows on here: on, and not paused on this Mac (a paused one shows off, so turning it on
  /// ends the pause).
  public func tweakShowsOn(_ tweak: Tweak) -> Bool { tweak.isOn && !tweaksPausedHere.contains(tweak.id) }

  /// The page tweaks for `host` (its site or a subdomain of it), on or off, in order.
  public func pageTweaks(forHost host: String?) -> [Tweak] {
    tweaks.filter { PageTweakPlan.applies($0, toHost: host) }
  }
}

/// What went wrong with a page tweak on this Mac (`BrowserLibrary.tweakTrouble`).
public enum TweakTrouble: Equatable, Sendable {
  /// Its steps found nothing to act on, on the page of its site it last worked on or several pages in a row (the site
  /// changed).
  case stoppedMatching
  /// Finding what it acts on took too long on a page here, so Dew stopped watching that page for it.
  case tooSlow
}

/// Why a tweak wasn't kept or changed.
public struct TweakError: Error, Equatable, Sendable, CustomStringConvertible {
  public var problems: [TweakCheck.Problem]
  /// The tweak isn't there (removed meanwhile, or on another Mac).
  public var missing = false

  public var description: String {
    missing ? "That tweak isn't there any more." : problems.map(\.description).joined(separator: " ")
  }
}
