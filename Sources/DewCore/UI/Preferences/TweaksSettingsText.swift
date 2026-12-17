import Foundation

/// Settings › Tweaks' words and choices (`TweaksPreferencesView` forwards to these).
@MainActor
public enum TweaksSettingsText {
  /// The gray line above the list: what to do, and why nothing runs when that's so.
  public static func intro(off: Bool, held: Bool) -> String {
    if held && !off { return "Dew opened with ⌥ held, so tweaks are off until you turn them back on." }
    if off { return "All tweaks are off." }
    return "Ask Dew for a tweak. Switch one off, or pick some to remove."
  }

  /// A row's subtitle: its kind, where it applies, and what keeps it from running when it's on.
  public static func subtitle(_ tweak: Tweak, workspaceTitle: String?, trouble: String? = nil, problems: [TweakCheck.Problem] = []) -> String {
    var parts: [String] = [tweak.recipe.isAICommand ? "AI command" : tweak.recipe.knownKind?.title ?? "Needs a newer Dew"]
    if let blocked = blockedReason(problems) { parts.append(blocked) }
    if let site = tweak.recipe.scope.site { parts.append(site) }
    if tweak.recipe.scope.workspaceID != nil { parts.append(workspaceTitle.map { "Only in \($0)" } ?? "Its workspace is gone") }
    if tweak.version > 1 { parts.append("Version \(tweak.version)") }
    if let trouble { parts.append(trouble) }
    return parts.joined(separator: " · ")
  }

  /// Why a tweak that came by sync doesn't run here, when its kind alone doesn't say: a step this Dew doesn't know
  /// (likely a newer Dew's), else anything else its check refuses.
  public static func blockedReason(_ problems: [TweakCheck.Problem]) -> String? {
    guard !problems.isEmpty, !problems.contains(where: { if case .unknownKind = $0 { true } else { false } }) else { return nil }
    let stepProblem = problems.contains { problem in
      switch problem {
      case .badStep, .pageStep, .commandStep, .noSteps, .tooManySteps: true
      default: false
      }
    }
    return stepProblem ? "Needs a newer Dew" : "Can't run here"
  }

  /// What's wrong with a page tweak that's on, on this Mac: paused after a crash, stopped finding what it acts on, or
  /// too slow on a page. Nil when nothing is.
  public static func troubleNote(_ library: BrowserLibrary, _ tweak: Tweak) -> String? {
    guard tweak.isOn else { return nil }
    if library.tweaksPausedHere.contains(tweak.id) { return "Paused on this Mac" }
    switch library.tweakTrouble[tweak.id] {
    case .stoppedMatching: return "Stopped working"
    case .tooSlow: return "Too slow on a page"
    case nil: return nil
    }
  }

  /// The button at the bottom: what's picked, else all tweaks off or back on (search aside, as Data's clears all).
  public static func actionTitle(picked: Int, allOff: Bool) -> String {
    if picked > 0 { return "Remove \(picked) \("tweak".pluralize(count: picked))" }
    return allOff ? "Turn tweaks back on" : "Turn off all tweaks"
  }

  /// The kinds the menu offers: those that have a tweak, in `Kind`'s order, then any a newer Dew made.
  public static func kinds(_ tweaks: [Tweak]) -> [String] {
    let present = Set(tweaks.map(\.recipe.kind))
    let known = TweakRecipe.Kind.allCases.map(\.rawValue).filter(present.contains)
    return known + present.subtracting(known).sorted()
  }

  public static func kindTitle(_ raw: String?) -> String {
    guard let raw else { return "All tweaks" }
    return TweakRecipe.Kind(rawValue: raw).map { "\($0.title)s" } ?? "From a newer Dew"
  }

  /// The rows shown: of the chosen kind, whose name or site matches the search.
  public static func shown(_ tweaks: [Tweak], kind: String?, search: String) -> [Tweak] {
    let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return tweaks.filter { t in
      (kind == nil || t.recipe.kind == kind)
        && (query.isEmpty || t.recipe.name.lowercased().contains(query) || (t.recipe.scope.site?.contains(query) ?? false))
    }
  }

  /// How a version reads in its menu: "Version 2 · 4 Nov · Dew Agent".
  public static func versionTitle(_ version: Int, savedAt: Date, by: String?, current: Bool) -> String {
    let when = current ? "now" : savedAt.formatted(.dateTime.day().month(.abbreviated))
    return (["Version \(version)", when] + [by].compactMap { $0 }).joined(separator: " · ")
  }

  /// A row's subtitle as the page shows it: its workspace's name, its trouble on this Mac and what its check refuses
  /// (none when it passes).
  public static func rowSubtitle(_ library: BrowserLibrary, _ tweak: Tweak) -> String {
    subtitle(tweak, workspaceTitle: tweak.recipe.scope.workspaceID.flatMap(library.workspace(withID:))?.displayTitle, trouble: troubleNote(library, tweak),
             problems: library.passesCheck(tweak) ? [] : TweakCheck.check(tweak.recipe).problems)
  }
}
