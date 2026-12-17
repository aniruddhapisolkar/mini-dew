import Foundation

/// `dew batch`: many `dew` commands in one call, run in order by the app. This reads the steps; the
/// app checks and runs them (`DewCommands+Batch.swift`).
///
/// One step per line, its words the way they'd be typed after `dew` in a shell ('single' and "double" quotes, backslashes,
/// a quote may span lines, a backslash at the end of a line carries on to the next), a leading `dew` is fine, and a `#`
/// that starts a line or stands alone (`click #go  # the button`) starts a comment; `#go` is text. A line that starts with `{` or `[` is JSON: `{"args": ["click", "#go"]}` or
/// `["click", "#go"]`. All of it may also be one JSON array of steps (`[["open", "x"], ["click", "#go"]]`), the shape
/// `dew mcp` sends. Nothing else a shell does happens here: no variables, pipes, redirects, `;` or `&&`. Those are refused
/// rather than passed on as text, so a step never quietly does something other than what its writer expected.
public enum DewBatch {
  public struct Step: Sendable, Equatable {
    public var args: [String]
    /// Where it starts in the text (from 1); nil for a step of a JSON array.
    public var line: Int?

    public init(_ args: [String], line: Int? = nil) { self.args = args; self.line = line }
  }

  /// More than this is refused: a batch is one agent's few steps, not a program.
  public static let maxSteps = 1000

  public enum ParseError: Error, Equatable, CustomStringConvertible {
    case empty
    case tooMany(Int)
    case unclosedQuote(line: Int)
    case json(at: String, String)
    case optionBeforeCommand(at: String, String)
    case shellSyntax(at: String, String)
    case variable(at: String)

    public var description: String {
      switch self {
      case .empty: return "no steps: one command per line (or JSON lines: {\"args\": [\"click\", \"#go\"]})"
      case .tooMany(let count): return "\(count) steps is more than a batch takes (\(maxSteps))"
      case .unclosedQuote(let line): return "line \(line): a quote isn't closed"
      case .json(let at, let detail): return "\(at): \(detail)"
      case .optionBeforeCommand(let at, let option):
        return "\(at): a step starts with its command, not \(option) (the tool's own options, like --json and --profile, go to dew batch itself)"
      case .shellSyntax(let at, let what):
        return "\(at): \(what) isn't run as a shell would: no pipes, redirects, `;` or `&&`, one command per line. Quote it to mean the text"
      case .variable(let at): return "\(at): a batch has no variables: write the value, or quote it with '…' to mean the text"
      }
    }
  }

  /// The steps in `text`, or what's wrong with it (nothing runs then).
  public static func parse(_ text: String) throws -> [Step] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var steps: [Step]
    if trimmed.hasPrefix("["), let value = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [Any],
       !value.allSatisfy({ $0 is String }) {
      steps = try value.enumerated().map { index, item in Step(try jsonStep(item, at: "step \(index + 1)")) }
    } else {
      steps = try lines(text)
    }
    steps = try steps.enumerated().compactMap { index, step in
      var args = step.args
      if args.first == "dew" { args.removeFirst() }
      guard let first = args.first else { return nil }
      if first.hasPrefix("-") { throw ParseError.optionBeforeCommand(at: place(of: step, index: index + 1), first) }
      return Step(args, line: step.line)
    }
    guard !steps.isEmpty else { throw ParseError.empty }
    guard steps.count <= maxSteps else { throw ParseError.tooMany(steps.count) }
    return steps
  }

  /// "line 3", or "step 3" for a JSON array's.
  public static func place(of step: Step, index: Int? = nil) -> String {
    step.line.map { "line \($0)" } ?? index.map { "step \($0)" } ?? "a step"
  }

  /// One JSON step: `["click", "#go"]` or `{"args": ["click", "#go"]}`.
  static func jsonStep(_ value: Any, at place: String) throws -> [String] {
    guard let object = value as? [String: Any] else { return try strings(value, at: place) }
    if let unknown = object.keys.sorted().first(where: { $0 != "args" }) {
      throw ParseError.json(at: place, "a step has only \"args\", not \"\(unknown)\"")
    }
    guard let args = object["args"] else { throw ParseError.json(at: place, "a step needs \"args\": [\"command\", …]") }
    return try strings(args, at: place)
  }

  private static func strings(_ value: Any, at place: String) throws -> [String] {
    guard let words = value as? [String] else { throw ParseError.json(at: place, "a step is a list of words: [\"click\", \"#go\"]") }
    return words
  }

  private static func isNewline(_ c: Character) -> Bool { c == "\n" || c == "\r\n" || c == "\r" }

  /// Characters a shell would act on outside quotes, where a batch doesn't.
  private static let shellOperators: Set<Character> = [";", "|", "&", "<", ">", "`"]

  /// After `$`, what a shell would expand.
  private static func expands(_ next: Character?) -> Bool {
    guard let next else { return false }
    return next.isLetter || next.isNumber || "_{(?@*#!$-".contains(next)
  }

  /// The line-by-line form: shell-like words, a step per line.
  static func lines(_ text: String) throws -> [Step] {
    let chars = Array(text)
    var steps: [Step] = []
    var words: [String] = []
    var word = ""
    var inWord = false
    var line = 1
    var stepLine = 1
    var i = 0

    func startWord() {
      if !inWord && words.isEmpty { stepLine = line }
      inWord = true
    }
    func endWord() {
      if inWord { words.append(word) }
      word = ""
      inWord = false
    }
    func endStep() {
      endWord()
      if !words.isEmpty { steps.append(Step(words, line: stepLine)) }
      words = []
    }
    func atLine() -> String { "line \(line)" }

    while i < chars.count {
      let c = chars[i]
      // A JSON line, or a comment: only where a step starts.
      if words.isEmpty, !inWord, c == "{" || c == "[" || c == "#" {
        var end = i
        while end < chars.count, !isNewline(chars[end]) { end += 1 }
        if c != "#" {
          let body = String(chars[i..<end])
          guard let value = try? JSONSerialization.jsonObject(with: Data(body.utf8)) else {
            throw ParseError.json(at: atLine(), "isn't JSON (a line that starts with { or [ is a JSON step)")
          }
          steps.append(Step(try jsonStep(value, at: atLine()), line: line))
        }
        i = end
        continue
      }
      if isNewline(c) {
        endStep()
        line += 1
        i += 1
        continue
      }
      // A `#` on its own (`click #go  # the button`) starts a comment, as in a shell; `#go` stays text.
      if c == "#", !inWord, i + 1 == chars.count || chars[i + 1] == " " || chars[i + 1] == "\t" || isNewline(chars[i + 1]) {
        while i < chars.count, !isNewline(chars[i]) { i += 1 }
        continue
      }
      switch c {
      case " ", "\t":
        endWord()
        i += 1
      case "\\":
        if i + 1 < chars.count, isNewline(chars[i + 1]) {
          line += 1
          i += 2
          continue
        }
        startWord()
        if i + 1 < chars.count { word.append(chars[i + 1]); i += 2 } else { word.append(c); i += 1 }
      case "'":
        startWord()
        let opened = line
        i += 1
        while i < chars.count, chars[i] != "'" {
          if isNewline(chars[i]) { line += 1 }
          word.append(chars[i])
          i += 1
        }
        guard i < chars.count else { throw ParseError.unclosedQuote(line: opened) }
        i += 1
      case "\"":
        startWord()
        let opened = line
        i += 1
        while i < chars.count, chars[i] != "\"" {
          let d = chars[i]
          if d == "\\", i + 1 < chars.count {
            let next = chars[i + 1]
            if isNewline(next) { line += 1; i += 2; continue }
            if "\"\\$`".contains(next) { word.append(next); i += 2; continue }
          }
          if d == "$", expands(i + 1 < chars.count ? chars[i + 1] : nil) { throw ParseError.variable(at: atLine()) }
          if d == "`" { throw ParseError.shellSyntax(at: atLine(), "`") }
          if isNewline(d) { line += 1 }
          word.append(d)
          i += 1
        }
        guard i < chars.count else { throw ParseError.unclosedQuote(line: opened) }
        i += 1
      default:
        if shellOperators.contains(c) { throw ParseError.shellSyntax(at: atLine(), "\(c)") }
        if c == "$", expands(i + 1 < chars.count ? chars[i + 1] : nil) { throw ParseError.variable(at: atLine()) }
        startWord()
        word.append(c)
        i += 1
      }
    }
    endStep()
    return steps
  }

  // MARK: Running

  /// Exit codes that stop a batch even with `--keep-going`: what only the person can answer, where later steps would only
  /// ask again or be refused again. 4 the switch went off, 5 signed out or in setup, 7 the person didn't allow it, 8 a
  /// question for the person is waiting, 10 the person stopped this agent in Dew, 12 a question to the person is open
  /// (`dew ask-human`), 14 the person ended picking with nothing sent (`dew picked --wait`), 15 only the person can allow
  /// a page's permission (`dew dialog accept` on one), 18 a popover or Quick Search wasn't opened with Dew behind (only the
  /// person brings Dew forward; a later `ui type` would aim at what never opened). (6, the batch's own time
  /// running out, stops it too: see `DewCommands.batch`.)
  public static let exitsThatStop: Set<Int32> = [4, 5, 7, 8, 10, 12, 14, 15, 18]

  /// Whether a step that ended with `exitCode` ends the batch.
  public static func stops(after exitCode: Int32, keepGoing: Bool) -> Bool {
    exitCode != 0 && (!keepGoing || exitsThatStop.contains(exitCode))
  }

  /// A step that ran: its number (from 1), its words, its exit status.
  public struct Ran: Sendable, Equatable {
    public var number: Int
    public var args: [String]
    public var exitCode: Int32
    public init(number: Int, args: [String], exitCode: Int32) { self.number = number; self.args = args; self.exitCode = exitCode }
  }

  /// The batch's exit status: the first failing step's own (6 is still a timeout, 7 still the person), else why it
  /// stopped early, else 0. Not the step's number, which would collide with those and run out at 255.
  public static func exitCode(_ ran: [Ran], stop: (reason: String, code: Int32)?) -> Int32 {
    ran.first { $0.exitCode != 0 }?.exitCode ?? stop?.code ?? 0
  }

  /// What went wrong, for stderr, or nil when every step ran and did.
  public static func problem(_ ran: [Ran], of total: Int, stop: (reason: String, code: Int32)?, keepGoing: Bool) -> String? {
    let failed = ran.filter { $0.exitCode != 0 }
    var parts: [String] = []
    if let first = failed.first {
      parts.append(failed.count == 1
        ? "step \(first.number) of \(total) failed (exit \(first.exitCode)): \(clip(display(first.args), 80))"
        : "steps \(failed.map { String($0.number) }.joined(separator: ", ")) of \(total) failed (the first with exit \(first.exitCode))")
    }
    let notRun = total - ran.count
    if notRun > 0 {
      let needsThePerson = failed.last.map { exitsThatStop.contains($0.exitCode) } ?? false
      let why = stop?.reason ?? (needsThePerson ? "that needs the person" : nil)
      parts.append("\(notRun) of \(total) not run" + (why.map { " (\($0), so the batch stopped)" } ?? (keepGoing ? "" : " (--keep-going runs the rest)")))
    }
    return parts.isEmpty ? nil : parts.joined(separator: "; ")
  }

  static func clip(_ text: String, _ limit: Int) -> String {
    let flat = text.replacingOccurrences(of: "\n", with: " ")
    return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
  }

  /// A step's words as they'd be typed, for the transcript: quoted only where needed.
  public static func display(_ args: [String]) -> String {
    args.map { word in
      // A `#` on its own would read back as a comment.
      let plain = !word.isEmpty && word != "#" && word.allSatisfy { $0.isLetter || $0.isNumber || "-_./:=@#,+%~".contains($0) }
      return plain ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }.joined(separator: " ")
  }
}
