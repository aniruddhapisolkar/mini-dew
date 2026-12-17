import AppKit
import DewCore

/// `dew batch`: many commands in one request, run in order, each through `handle` as if it had come
/// on its own, so every step gets what a separate call gets (the page it names or the active one at that moment, the
/// shell's folder, the checks every command goes through). The steps are read and checked first (`DewBatch`): nothing
/// runs when any step can't. Then each runs to its end before the next starts. What differs from separate calls:
///
/// - Time. The batch has one limit for all of it (`--timeout`, else a little less than the tool waits), so it always
///   answers with what it did before the tool gives up. A step still going when that runs out is stopped, as one is when
///   the tool leaves, and exit 6 says so. A step's own `--timeout` counts inside that limit: a longer one needs a longer
///   `dew batch --timeout`.
/// - What only the person can answer stops it even with `--keep-going` (`DewBatch.exitsThatStop`): later steps would
///   only ask again or be refused again.
/// - The tool leaving stops it before the next step starts, not only inside one.
/// - The switch. Turning off "Allow agents" stops a batch between steps: closing the socket alone
///   wouldn't, since its request is already in.
/// - A dialog that opens mid-batch is what it is for a separate call: the step it stopped fails and says so, the steps
///   after it on that page are refused at once, and a `dialog accept` step can answer it.
extension DewCommands {
  /// How a step ended.
  enum StepEnd {
    case done(DewResponse)
    /// The batch's time ran out first.
    case outOfTime
    /// The tool left (`DewControlServer` cancels the request).
    case cancelled
  }

  struct StepResult {
    var number: Int
    var step: DewBatch.Step
    var response: DewResponse
    var seconds: Double
    var ran: DewBatch.Ran { DewBatch.Ran(number: number, args: step.args, exitCode: response.exitCode) }
  }

  /// A step checked and ready: its words, and whether it has a `--max-chars` of its own, which the batch's then leaves
  /// alone.
  struct PreparedStep {
    var argv: [String]
    var ownMaxChars: Bool
  }

  func batch(_ request: DewRequest, _ args: DewArguments) async -> DewResponse {
    func usage(_ message: String) -> DewResponse { DewResponse(exitCode: 2, stderr: "dew batch: \(message)") }
    guard args.positionals.count == 1, let script = args.positionals.first else {
      return usage(args.positionals.isEmpty ? "no steps: give a file, or pipe them in (dew batch < steps.txt)" : "one file of steps at a time")
    }
    if args[option: DewOutputWindow.offsetOption] != nil { return usage("--offset is for one step, not the whole batch") }
    let maxChars: Int?
    let budget: TimeInterval
    let steps: [DewBatch.Step]
    var prepared: [PreparedStep] = []
    do {
      maxChars = try DewOutputWindow(args)?.maxChars
      budget = try timeout(args, default: max(1, (request.timeout ?? 120) - 5))
      steps = try DewBatch.parse(script)
      for (index, step) in steps.enumerated() {
        do {
          prepared.append(try prepare(step.args, maxChars: maxChars))
        } catch {
          let problem = (error as? Failure)?.message ?? "\(error)"
          return usage("\(DewBatch.place(of: step, index: index + 1)): \(problem); nothing was run")
        }
      }
    } catch let failure as Failure {
      return usage(failure.message)
    } catch let error as DewBatch.ParseError {
      return usage("\(error); nothing was run")
    } catch {
      return usage("\(error)")
    }

    let started = Date()
    let deadline = started.addingTimeInterval(budget)
    let keepGoing = args.has("keep-going")
    var results: [StepResult] = []
    var stop: (reason: String, code: Int32)?
    for (index, step) in prepared.enumerated() {
      // The tool left: nobody reads the answer, and nothing more may be done for it.
      if Task.isCancelled { return DewResponse(exitCode: 1, stderr: "dew batch: stopped") }
      let argv = step.argv
      if index > 0, !(delegate?.services?.preferences.allowCommandLineControl ?? false) {
        stop = ("\"\(AgentSwitchText.title)\" was turned off in Dew", 4)
        break
      }
      // A copy of the batch's request, so what it carries (the folder, --json, a session) carries over.
      var copy = request
      copy.argv = argv
      copy.timeout = deadline.timeIntervalSinceNow
      let stepRequest = copy
      let stepStarted = Date()
      let end = await run(within: deadline.timeIntervalSinceNow) { [self] in
        argv[0].lowercased() == "sleep" ? await sleep(argv, json: request.json) : await handle(stepRequest)
      }
      var response: DewResponse
      switch end {
      case .done(let done):
        response = done
        if let maxChars, !step.ownMaxChars { response = capped(response, maxChars: maxChars, json: request.json, command: argv[0]) }
      case .outOfTime:
        response = DewResponse(exitCode: 6, stderr: "dew batch: its time ran out during this step (it had \(budget.formatted()) s: dew batch --timeout s)")
      case .cancelled: return DewResponse(exitCode: 1, stderr: "dew batch: stopped")
      }
      results.append(StepResult(number: index + 1, step: steps[index], response: response, seconds: Date().timeIntervalSince(stepStarted)))
      if case .outOfTime = end {
        stop = ("its time ran out", 6)
        break
      }
      if DewBatch.stops(after: response.exitCode, keepGoing: keepGoing) { break }
    }
    return batchResponse(results, of: steps.count, stop: stop, keepGoing: keepGoing, json: request.json,
                         seconds: Date().timeIntervalSince(started))
  }

  /// A step's arguments, checked as `handle` would before anything runs: a command (not `batch`), options it knows, a
  /// usable window. A step with `--offset` and no `--max-chars` of its own (the one an agent writes after "truncated: …
  /// use --offset N") gets the batch's, so it reads the next part rather than all the rest; so does every `text` and
  /// `html` step without one.
  private func prepare(_ argv: [String], maxChars: Int?) throws -> PreparedStep {
    let name = argv[0].lowercased()
    if name == "sleep" {
      guard argv.count == 2, let seconds = DewArguments.number(argv[1]), seconds >= 0 else { throw Failure("sleep takes a number of seconds") }
      return PreparedStep(argv: argv, ownMaxChars: false)
    }
    if name == "batch" { throw Failure("a batch can't run another batch: put its steps in this one") }
    guard Self.commands.contains(where: { $0.name == name }) || Self.aliases[name] != nil else {
      throw Failure("no command \"\(argv[0])\" (dew help lists them)")
    }
    let args = try DewArguments(parsing: Array(argv.dropFirst()))
    let command = Self.aliases[name] ?? name
    if try ownBudget(command, args) {
      // Its own budget, given the batch's when it has none (at least what it takes).
      guard args[option: DewOutputWindow.maxCharsOption] == nil, let maxChars else { return PreparedStep(argv: argv, ownMaxChars: true) }
      var withCap = argv
      withCap.insert(contentsOf: ["--\(DewOutputWindow.maxCharsOption)", String(max(maxChars, Self.snapshotMinChars))], at: 1)
      return PreparedStep(argv: withCap, ownMaxChars: true)
    }
    let window = try DewOutputWindow(args)
    // `text` and `html` cut their own text, so they get the cap as an option: their output can't be cut afterwards
    // without cutting its header off.
    let cutsItsOwn = Self.commandsThatCutTheirOwnText.contains(command)
    guard window != nil || (cutsItsOwn && maxChars != nil) else { return PreparedStep(argv: argv, ownMaxChars: false) }
    guard window?.maxChars == nil, let maxChars else { return PreparedStep(argv: argv, ownMaxChars: true) }
    var withCap = argv
    withCap.insert(contentsOf: ["--\(DewOutputWindow.maxCharsOption)", String(maxChars)], at: 1)
    return PreparedStep(argv: withCap, ownMaxChars: true)
  }

  /// The batch's `--max-chars` on a step without a window of its own: only output longer than that is cut (as
  /// `--max-chars` would cut it), so a short answer, `open`'s page id say, stays as the step gave it.
  private func capped(_ response: DewResponse, maxChars: Int, json: Bool, command: String) -> DewResponse {
    guard response.exitCode == 0 else { return response }
    let output: Output
    if json {
      guard let data = try? JSONSerialization.jsonObject(with: Data(response.stdout.utf8), options: [.fragmentsAllowed]) else { return response }
      guard ((data as? String) ?? Self.compactJSON(data)).count > maxChars else { return response }
      output = Output("", data: data)
    } else {
      guard response.stdout.count > maxChars else { return response }
      output = Output(response.stdout)
    }
    guard var cut = try? windowed(output, DewOutputWindow(maxChars: maxChars), json: json, command: command) else { return response }
    cut.stderr = [response.stderr, cut.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    return cut
  }

  /// `sleep N`: the one step that isn't a command.
  private func sleep(_ argv: [String], json: Bool) async -> DewResponse {
    let seconds = DewArguments.number(argv[1]) ?? 0
    try? await Task.sleep(for: .seconds(seconds))
    return DewResponse(stdout: json ? Self.json(["slept": seconds]) : "slept \(seconds.formatted()) s")
  }

  /// Runs `body` until it ends, the time runs out, or the tool leaves; in the last two it's canceled and left to stop.
  private func run(within seconds: TimeInterval, _ body: @escaping @MainActor () async -> DewResponse) async -> StepEnd {
    // Already canceled, the cancel's answer would come after `body` had started: it would run anyway.
    guard !Task.isCancelled else { return .cancelled }
    guard seconds > 0 else { return .outOfTime }
    let race = Race<StepEnd>()
    var work: Task<Void, Never>?, clock: Task<Void, Never>?
    defer {
      work?.cancel()
      clock?.cancel()
    }
    return await withTaskCancellationHandler {
      (try? await withCheckedThrowingContinuation { continuation in
        race.continuation = continuation
        work = Task { @MainActor in race.finish(.success(.done(await body()))) }
        clock = Task { @MainActor in
          try? await Task.sleep(for: .seconds(seconds))
          if !Task.isCancelled { race.finish(.success(.outOfTime)) }
        }
      }) ?? .cancelled
    } onCancel: {
      Task { @MainActor in race.finish(.success(.cancelled)) }
    }
  }

  /// Text: each step as typed and what it printed, then how it went. JSON: a line per step, then `{"summary": …}`.
  private func batchResponse(_ results: [StepResult], of total: Int, stop: (reason: String, code: Int32)?, keepGoing: Bool,
                             json: Bool, seconds: Double) -> DewResponse {
    let ran = results.map(\.ran)
    let failed = ran.filter { $0.exitCode != 0 }
    let exitCode = DewBatch.exitCode(ran, stop: stop)
    let notRun = total - results.count
    let problem = DewBatch.problem(ran, of: total, stop: stop, keepGoing: keepGoing)
    if json {
      var lines = results.map { result -> String in
        var line: [String: Any] = ["step": result.number, "command": result.step.args[0], "exitCode": result.response.exitCode,
                                   "seconds": (result.seconds * 1000).rounded() / 1000, "stderr": result.response.stderr]
        let stdout = result.response.stdout
        line["data"] = stdout.isEmpty ? NSNull()
          : (try? JSONSerialization.jsonObject(with: Data(stdout.utf8), options: [.fragmentsAllowed])) ?? stdout
        if let number = result.step.line { line["line"] = number }
        return Self.compactJSON(line)
      }
      lines.append(Self.compactJSON(["summary": [
        "steps": total, "ran": results.count, "notRun": notRun, "ok": problem == nil, "failed": failed.map(\.number),
        "exitCode": exitCode, "seconds": (seconds * 1000).rounded() / 1000, "stopped": orNull(stop?.reason),
      ] as [String: Any]]))
      return DewResponse(exitCode: exitCode, stdout: lines.joined(separator: "\n"), stderr: problem.map { "dew batch: \($0)" } ?? "")
    }

    var transcript: [String] = []
    for result in results {
      transcript.append("[\(result.number)/\(total)] \(Self.clip(DewBatch.display(result.step.args), 100))")
      for part in [result.response.stdout, result.response.stderr] where !part.isEmpty {
        transcript.append(part.hasSuffix("\n") ? String(part.dropLast()) : part)
      }
    }
    if problem == nil { transcript.append("done: \(total) step\(total == 1 ? "" : "s") in \(String(format: "%.2f", seconds)) s") }
    return DewResponse(exitCode: exitCode, stdout: transcript.joined(separator: "\n"), stderr: problem.map { "dew batch: \($0)" } ?? "")
  }
}
