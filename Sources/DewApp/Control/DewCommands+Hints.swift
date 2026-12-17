import AppKit
import DewCore

/// `dew hints`: Tips from the outside, for tests and for looking at why a hint did or didn't show. It reads the
/// engine's state, sends it events as if the person had done something (a `dew` command is otherwise never counted:
/// `HintReporter`), and moves the engine's clock, so a test waits for nothing.
extension DewCommands {
  nonisolated static let hintsUsage = "hints [state] | fire <signal | event> [<arg>…] [times=<n>] [via=<how>] [stat.<name>=<n>…] | advance <seconds> [use] | reset"

  func hints(_ args: DewArguments) throws -> Output {
    let app = try app
    guard let hints = app.hints else { throw Failure("Tips aren't running yet") }
    let verb = args.positionals.first?.lowercased() ?? "state"
    let rest = Array(args.positionals.dropFirst())
    switch verb {
    case "state":
      break
    case "fire":
      try requireTips(hints)
      try fire(rest, in: hints)
    case "advance":
      try requireTips(hints)
      guard let seconds = rest.first.flatMap(DewArguments.number), seconds > 0 else {
        throw Failure("usage: dew hints advance <seconds> [use]", code: 2)
      }
      hints.advance(by: seconds, using: rest.dropFirst().contains { $0.lowercased() == "use" })
    case "reset":
      try requireTips(hints)
      app.performBackendAction(.resetNudges)
    default:
      throw Failure("usage: dew \(Self.hintsUsage)", code: 2)
    }
    let state = hints.state()
    return Output(Self.hintsSummary(state), data: state)
  }

  private func requireTips(_ hints: HintSystem) throws {
    guard hints.isEnabled else { throw Failure("Tips are off in this run: \(hints.offReason ?? "unknown")", code: 5) }
  }

  /// `dew hints fire`: a signal by its name (`doneByPointer`, `pageOpened`…), or one of the engine's other events.
  private func fire(_ words: [String], in hints: HintSystem) throws {
    var plain: [String] = []
    var times = 1
    var via = HintVia.key
    var stats: [HintStat: Int] = [:]
    for word in words {
      guard let eq = word.firstIndex(of: "=") else { plain.append(word); continue }
      let name = String(word[..<eq]), value = String(word[word.index(after: eq)...])
      if name == "times", let n = Int(value), n >= 1, n <= 1000 {
        times = n
      } else if name == "via", let how = HintVia(rawValue: value) {
        via = how
      } else if name.hasPrefix("stat."), let stat = HintStat(rawValue: String(name.dropFirst(5))), let n = Int(value) {
        stats[stat] = n
      } else {
        throw Failure("dew hints fire: can't read \(word) (times=<n>, via=key|pointer|lazySearch|menu|other|classicKey, stat.<name>=<n>)", code: 2)
      }
    }
    guard let name = plain.first else { throw Failure("usage: dew \(Self.hintsUsage)", code: 2) }
    let arguments = Array(plain.dropFirst())
    func command() throws -> CommandID {
      guard let id = arguments.first else { throw Failure("dew hints fire \(name): which command? (dew commands lists them)", code: 2) }
      return CommandID(rawValue: id)
    }
    // Stats the app can't be put into for a test (thirty open pages): given with the event, for this event only.
    hints.statOverrides = stats
    defer { hints.statOverrides = [:] }
    for _ in 0..<times {
      if let signal = HintSignal(rawValue: name) {
        hints.send(.signal(signal))
        continue
      }
      switch name.lowercased() {
      case "activity": hints.send(.activity)
      case "wake": hints.send(.wake)
      case "context": hints.send(.contextChanged)
      case "launched": hints.send(.launched(ordinary: arguments.first != "other"))
      case "setup-finished":
        hints.send(.setupFinished(cohort: arguments.contains("imported") ? .imported : .fresh, tour: arguments.contains("tour")))
      case "tour-restart": hints.restartTour()
      case "tour-skip": hints.tourSkip()
      case "tour-finish": hints.tourFinish()
      case "show-me": hints.tourShowMe()
      case "tour-step":
        guard let step = arguments.first.flatMap(TourStep.init(rawValue:)) else {
          throw Failure("dew hints fire tour-step: lazySearch, done, split, workspaces, askDew, dewAgentSetup or finale", code: 2)
        }
        let performed = !arguments.dropFirst().contains("demo")
        hints.send(.tourStepDone(step, performed: performed))
      case "command": hints.send(.command(try command(), via: via))
      case "shortcut-chance": hints.send(.shortcutChance(try command(), classic: arguments.contains("classic")))
      case "page":
        guard let page = arguments.first.flatMap(Int.init) else { throw Failure("dew hints fire page <number>", code: 2) }
        hints.send(.pageSwitched(page: page, via: via))
      case "presented": if let card = hints.card { hints.cardPresented(token: card.token) }
      case "not-presented": if let card = hints.card { hints.cardNotPresented(token: card.token) }
      case "got-it": hints.endVisible(.gotIt)
      case "later": hints.endVisible(.later)
      case "withdrawn": hints.endVisible(.withdrawn)
      default:
        let signals = HintSignal.allCases.map(\.rawValue).joined(separator: ", ")
        throw Failure("dew hints fire: no signal or event \"\(name)\". Signals: \(signals). Events: activity, wake, context, launched, "
                        + "setup-finished, tour-restart, tour-skip, tour-finish, tour-step, show-me, command, shortcut-chance, page, presented, "
                        + "not-presented, got-it, later, withdrawn.", code: 2)
      }
    }
  }

  private static func hintsSummary(_ state: [String: Any]) -> String {
    guard state["enabled"] as? Bool == true else { return "Tips are off in this run: \(state["off"] as? String ?? "unknown")" }
    var lines: [String] = []
    lines.append("Tips: \((state["tipsOn"] as? Bool) == true ? "on" : "off")\((state["reduceHints"] as? Bool) == true ? " (fewer)" : "")")
    if let ledger = state["ledger"] as? [String: Any], let tour = ledger["tour"] as? [String: Any] {
      let step = (tour["step"] as? String).map { " (\($0))" } ?? ""
      lines.append("tour: \(tour["status"] as? String ?? "?")\(step)")
      lines.append("used: \(ledger["activeSeconds"] as? Int ?? 0) s over \(ledger["activeDays"] as? Int ?? 0) days, \(ledger["sessions"] as? Int ?? 0) sessions")
    }
    if let visible = state["visible"] as? [String: Any] {
      lines.append("showing: \(visible["hint"] as? String ?? "?") (\(visible["style"] as? String ?? "?"))\((visible["presented"] as? Bool) == true ? "" : ", not on screen yet")")
    } else {
      lines.append("showing: nothing")
    }
    if let tourCard = state["tourCard"] as? [String: Any] {
      lines.append("tour card: \(tourCard["step"] as? String ?? "?")\((tourCard["hidden"] as? Bool) == true ? " (hidden for now)" : "")")
    }
    if let waiting = state["waiting"] as? String { lines.append("waiting: \(waiting)") }
    let chances = state["openChances"] as? [String] ?? []
    lines.append("open chances: \(chances.isEmpty ? "none" : chances.joined(separator: ", "))")
    let busy = state["busy"] as? [String] ?? []
    lines.append("quiet: \(busy.isEmpty ? "yes" : "no (\(busy.joined(separator: ", ")))")")
    return lines.joined(separator: "\n")
  }
}
