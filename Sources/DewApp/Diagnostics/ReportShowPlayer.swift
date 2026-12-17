import AppKit
import DewCore

/// A Dew team reply's Show me (`ReportShow`): opens what holds the control (Settings at its section, Lazy Search, a
/// workspace's settings; a hidden sidebar or top bar shows by itself) and plays Help's guide box on it as one step,
/// headed "Dew team"; or plays one of Help's bundled guides. It only points and opens: the person does the rest.
@MainActor
enum ReportShowPlayer {
  /// Plays `show` in `app`'s window. Nil once it plays; else why it can't, for a line under the button.
  @discardableResult
  static func play(_ show: DewReportShow, app: AppState, env: CommandEnvironment) -> String? {
    switch show.target {
    case .guide(let id):
      guard let guide = Guide.bundled().first(where: { $0.id == id }) else { return updateLine }
      // A guide that changes the workspace's profile can't finish in an incognito one (`Guide.refusal`, Dew Agent's words).
      if guide.refusal(incognito: app.currentWorkspace?.isPrivate == true) != nil {
        return "This workspace is incognito, so \"\(guide.title)\" can't finish here. Try it in another workspace."
      }
      env.modals.dismiss()
      GuidePlayer.shared.play(guide, app: app, env: env, look: .init(byline: ReportShow.byline))
      return nil
    case .anchor(let id):
      guard let target = ReportShow.target(id) else { return updateLine }
      let name = UIAnchors.name(id.replacingOccurrences(of: "{front}", with: "x")) ?? "Show me"
      let isSetting = id.hasPrefix("settings.")
      let until = isSetting ? "setting.changed(\(id.dropFirst("settings.".count)))" : "next"
      let guide = Guide(id: "dew-team-\(id)", title: name, steps: [
        Guide.Step(point: id, note: show.note ?? ReportShow.defaultNote(id), until: until),
      ])
      switch target.opener {
      case .onScreen:
        env.modals.dismiss()
      case .command(let command):
        env.modals.dismiss()
        env.run(CommandID(command))
      case .settings(let category):
        env.modals.present(.accountPreferences(category))
        scrollIntoSight(id, in: app)
      }
      GuidePlayer.shared.play(guide, app: app, env: env,
                              look: .init(byline: ReportShow.byline, missingNote: ReportShow.missingNote(id), doneOnClick: !isSetting))
      return nil
    }
  }

  /// What a button this version can't do says instead.
  static let updateLine = "Update Dew to see the full reply"

  /// Settings lays out its section on the next turns: the row is scrolled into sight once it's there (half a second at
  /// most), as Settings' search does, with the guide's box in place of the search's brackets.
  private static func scrollIntoSight(_ id: String, in app: AppState) {
    func attempt(_ left: Int) {
      guard let window = app.window else { return }
      if let view = UIAnchors.taggedView(id, in: window), !view.isHiddenOrHasHiddenAncestor, view.bounds.height > 0 {
        SettingsJump.scroll(to: view)
      } else if left > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { attempt(left - 1) }
      }
    }
    DispatchQueue.main.async { attempt(16) }
  }
}
