import Foundation

/// The running app's commands as data (`dew catalog`), for what describes them to agents: `dew mcp`'s tools and
/// `dew skill`'s text. The app builds it from its own command table, so a command added there shows
/// up as a tool with nothing else to change: its options come from its usage line (`options(inUsage:…)`).
public struct DewCatalog: Codable, Sendable, Equatable {
  /// Dew's version, as `dew version` says it.
  public var version: String
  public var commands: [DewCommandInfo]
  /// What an MCP client shows the model about the server as a whole (`instructions`).
  public var instructions: String
  /// What each exit status means, by its number ("6": "a wait timed out"); 0 isn't in it.
  public var exitStatuses: [String: String]

  public init(version: String, commands: [DewCommandInfo], instructions: String, exitStatuses: [String: String] = [:]) {
    self.version = version; self.commands = commands; self.instructions = instructions; self.exitStatuses = exitStatuses
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
    commands = try c.decode([DewCommandInfo].self, forKey: .commands)
    instructions = try c.decodeIfPresent(String.self, forKey: .instructions) ?? ""
    exitStatuses = try c.decodeIfPresent([String: String].self, forKey: .exitStatuses) ?? [:]
  }

  public func exitMeaning(_ code: Int32) -> String? { exitStatuses[String(code)] }

  public func command(_ name: String) -> DewCommandInfo? { commands.first { $0.name == name } }
}

public struct DewCommandInfo: Codable, Sendable, Equatable {
  public var name: String
  public var usage: String
  public var summary: String
  public var options: [DewOptionInfo]
  /// Takes words besides its options (`open <url>`, `workspaces new <title>`).
  public var takesArguments: Bool
  /// Offered to agents as an MCP tool. Not: what only a person should do (`quit`), or what describes the tools themselves.
  public var isTool: Bool
  /// First words a tool call can't start with (`settings set`): changes only a person should make.
  public var personOnly: [String]
  /// Changes nothing (`readOnlyHint`).
  public var readOnly: Bool
  /// Answers with a picture: `--json` gives its `path` (and `width`, `height`, `scale`).
  public var image: Bool
  /// Its `--max-chars` is a budget of its own (`snapshot` fits what matters most into it) and it takes no `--offset`.
  /// Every other command takes both, and the app cuts its answer (`DewOutputWindow`).
  public var ownBudget: Bool

  public init(name: String, usage: String, summary: String, options: [DewOptionInfo], takesArguments: Bool, isTool: Bool = true,
              personOnly: [String] = [], readOnly: Bool = false, image: Bool = false, ownBudget: Bool = false) {
    self.name = name; self.usage = usage; self.summary = summary; self.options = options; self.takesArguments = takesArguments
    self.isTool = isTool; self.personOnly = personOnly; self.readOnly = readOnly; self.image = image; self.ownBudget = ownBudget
  }

  /// A newer tool may talk to an older Dew (`--app`), and the other way round: what's missing takes its default.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    name = try c.decode(String.self, forKey: .name)
    usage = try c.decodeIfPresent(String.self, forKey: .usage) ?? name
    summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
    options = try c.decodeIfPresent([DewOptionInfo].self, forKey: .options) ?? []
    takesArguments = try c.decodeIfPresent(Bool.self, forKey: .takesArguments) ?? true
    isTool = try c.decodeIfPresent(Bool.self, forKey: .isTool) ?? true
    personOnly = try c.decodeIfPresent([String].self, forKey: .personOnly) ?? []
    readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
    image = try c.decodeIfPresent(Bool.self, forKey: .image) ?? false
    ownBudget = try c.decodeIfPresent(Bool.self, forKey: .ownBudget) ?? false
  }
}

public struct DewOptionInfo: Codable, Sendable, Equatable {
  public var name: String
  /// What it takes, as the usage line names it (`<page>`, `s`); nil for a switch (`--wait`).
  public var value: String?

  public init(name: String, value: String? = nil) { self.name = name; self.value = value }

  /// Seconds and counts are numbers; everything else (pages, selectors, `x,y`) is text.
  public var isNumber: Bool { value.map { ["s", "n", "seconds", "<seconds>", "<n>"].contains($0) } ?? false }
}

// MARK: Reading a usage line

extension DewCatalog {
  /// The options a usage line names, in order: `[--tab <page>]` takes a value, `[--wait]` doesn't. `valueOptions` and
  /// `switchOptions` (`DewArguments`') settle it where the line alone can't.
  public static func options(inUsage usage: String, valueOptions: Set<String> = [], switchOptions: Set<String> = []) -> [DewOptionInfo] {
    var found: [DewOptionInfo] = []
    for token in optionTokens(in: usage) where token.name != "help" && !found.contains(where: { $0.name == token.name }) {
      var value = token.value
      if valueOptions.contains(token.name) { value = value ?? "<\(token.name)>" } else if switchOptions.contains(token.name) { value = nil }
      found.append(DewOptionInfo(name: token.name, value: value))
    }
    return found
  }

  /// Whether a usage line takes words besides its options: what's left once the command's name, its options and the
  /// brackets around them are gone.
  public static func takesArguments(usage: String) -> Bool {
    var rest = usage
    for token in optionTokens(in: usage).reversed() { rest.replaceSubrange(token.range, with: " ") }
    let words = rest.split(whereSeparator: { $0 == " " || "[]|()".contains($0) })
    return words.count > 1
  }

  struct OptionToken {
    var name: String
    var value: String?
    var range: Range<String.Index>
  }

  /// `--name`, `--name <what it takes>`, `--name x,y` or `--name=<x>`.
  static func optionTokens(in usage: String) -> [OptionToken] {
    var tokens: [OptionToken] = []
    var index = usage.startIndex
    while let start = usage.range(of: "--", range: index..<usage.endIndex) {
      var cursor = start.upperBound
      while cursor < usage.endIndex, usage[cursor].isLetter || usage[cursor].isNumber || usage[cursor] == "-" { cursor = usage.index(after: cursor) }
      let name = String(usage[start.upperBound..<cursor])
      // A bare `--` (text that starts with a dash goes after one) names nothing.
      guard let first = name.first, first.isLetter else { index = cursor; continue }
      var end = cursor
      var value: String?
      if cursor < usage.endIndex, usage[cursor] == " " || usage[cursor] == "=" {
        let valueStart = usage.index(after: cursor)
        if valueStart < usage.endIndex, usage[valueStart] == "<" {
          var depth = 0
          var close = valueStart
          while close < usage.endIndex {
            if usage[close] == "<" { depth += 1 } else if usage[close] == ">" { depth -= 1; if depth == 0 { break } }
            close = usage.index(after: close)
          }
          if close < usage.endIndex {
            end = usage.index(after: close)
            value = String(usage[valueStart..<end])
          }
        } else if valueStart < usage.endIndex, !"-[]|<".contains(usage[valueStart]), usage[cursor] == " " || usage[cursor] == "=" {
          var stop = valueStart
          while stop < usage.endIndex, !" ]|".contains(usage[stop]) { stop = usage.index(after: stop) }
          end = stop
          value = String(usage[valueStart..<stop])
        }
      }
      tokens.append(OptionToken(name: name.lowercased(), value: value, range: start.lowerBound..<end))
      index = end
    }
    return tokens
  }
}
