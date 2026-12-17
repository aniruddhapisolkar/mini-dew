import DewCore
import Foundation

/// `dew setup` (Set up with Dew): what setup sees, a plan checked or applied the way Dew Agent's would
/// be, and the last setup undone. For tests, the eval, the person and their agents.
extension DewCommands {
  func setup(_ args: DewArguments) throws -> Output {
    let app = try app
    try requireBrowser()
    let verb = args.positionals.first?.lowercased() ?? "digest"
    let sources = (delegate?.options.dataDirectory).map { ImportSourcesStore(userDataDirectory: $0).load() } ?? [:]
    let scope = SetupScope(library: app.library, sources: sources)
    let store = (delegate?.options.dataDirectory).map { SetupRecordStore(userDataDirectory: $0) }
    switch verb {
    case "digest":
      let digest = args[option: "budget"].flatMap(Int.init).map { SetupDigest.make(scope, budget: $0) } ?? SetupDigest.make(scope)
      return Output(digest.text, data: ["digest": digest.text, "collapsed": digest.collapsed, "workspaces": scope.workspaces.count,
                                        "pages": scope.pages.count, "groups": scope.groups.count])
    case "pages":
      let ids = Array(args.positionals.dropFirst())
      guard !ids.isEmpty else { throw Failure("usage: dew setup pages <group>…") }
      return Output(SetupDigest.pages(of: ids, in: scope))
    case "check", "apply":
      guard let text = args.rest(from: 1), let plan = SetupPlan.parse(text) else { throw Failure("usage: dew setup \(verb) '<plan JSON>'") }
      switch SetupPlanCheck.check(plan, scope: scope, library: app.library) {
      case .failure(let failure):
        throw Failure("the plan was refused:\n" + failure.description)
      case .success(let change):
        let counts: [String: Any] = ["newWorkspaces": change.newWorkspaces, "movedPages": change.movedPages, "folders": change.folders,
                                     "applets": change.addedFavorites, "rules": change.rules.count, "archived": change.archive.count,
                                     "notes": change.notes]
        let summary = change.headline
        guard verb == "apply" else { return Output("ok: " + summary, data: counts) }
        let record = app.actions.applySetup(change, scope: scope)
        store?.save(record)
        app.actions.registerSetupUndo(record, isDue: { store.map { $0.load()?.id == record.id } ?? true }, didUndo: { store?.clear() })
        return Output("applied: " + summary, data: counts.merging(["record": record.id.uuidString]) { a, _ in a })
      }
    case "undo":
      guard let record = store?.load() else { throw Failure("no setup to undo (a setup is kept a week)") }
      app.actions.undoSetup(record)
      store?.clear()
      return Output("undone")
    default:
      throw Failure("usage: dew setup [digest [--budget n] | pages <group>… | check <plan> | apply <plan> | undo]")
    }
  }
}
