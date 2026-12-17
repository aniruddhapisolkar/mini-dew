import Foundation

/// A `dew` command's arguments: positionals and `--options`. Options that take a value are known up front
/// (`valueOptions`), so `dew open example.com --side` and `dew js 'x' --tab 2` both read as meant; anything after `--`
/// is positional.
public struct DewArguments: Sendable, Equatable {
  public var positionals: [String]
  public var options: [String: String]
  public var switches: Set<String>

  /// Options that take a value (`--tab 2`, `--tab=2`), and their one-letter forms.
  public static let valueOptions: Set<String> = ["tab", "workspace", "window", "output", "timeout", "selector", "limit", "at", "into", "icon",
                                                 "max-chars", "offset", "level", "since", "body-limit", "session", "agent",
                                                 "expect", "note", "id", "for", "point", "in", "after", "folder", "svg", "name"]
  static let shortForms: [Character: String] = ["o": "output", "t": "tab", "w": "workspace", "s": "selector", "n": "limit"]
  /// Options that take none. Anything else is refused rather than dropped: `dew type --hello` or a misspelt `--sumbit` mustn't
  /// quietly do something else. Text that starts with `--` goes after a `--`.
  public static let switchOptions: Set<String> = ["help", "h", "all", "side", "background", "wait", "hard", "private", "temporary",
                                                  "right", "double", "submit", "page", "full", "keep-going", "diff", "settled",
                                                  "follow", "har", "jsonl", "failed", "bodies", "reload", "stop", "pick", "keep", "site",
                                                  "markdown", "all-text", "project", "force", "yes", "dry-run", "replace", "mcp", "no-mcp",
                                                  "go", "no-window", "reply", "close", "cursor",
                                                  "arrow", "clear", "ui", "in-place"]

  public enum ParseError: Error, Equatable, CustomStringConvertible {
    case missingValue(String)
    case unknownOption(String)
    public var description: String {
      switch self {
      case .missingValue(let option): return "--\(option) needs a value"
      case .unknownOption(let option): return "no option --\(option) (for text that starts with a dash, put -- before it)"
      }
    }
  }

  public init(positionals: [String] = [], options: [String: String] = [:], switches: Set<String> = []) {
    self.positionals = positionals; self.options = options; self.switches = switches
  }

  public init(parsing argv: [String]) throws {
    var positionals: [String] = [], options: [String: String] = [:], switches: Set<String> = []
    var index = 0
    var onlyPositionals = false
    while index < argv.count {
      let arg = argv[index]
      index += 1
      if onlyPositionals || arg == "-" || !arg.hasPrefix("-") || Double(arg) != nil {
        positionals.append(arg)
        continue
      }
      if arg == "--" { onlyPositionals = true; continue }
      if arg == "-h" { switches.insert("h"); continue }
      var name: String
      var inlineValue: String?
      if arg.hasPrefix("--") {
        let body = arg.dropFirst(2)
        if let eq = body.firstIndex(of: "=") {
          name = String(body[..<eq]); inlineValue = String(body[body.index(after: eq)...])
        } else {
          name = String(body)
        }
      } else {
        // -o file, -t 2
        guard arg.count == 2, let long = Self.shortForms[arg.last!] else { positionals.append(arg); continue }
        name = long
      }
      name = name.lowercased()
      if Self.valueOptions.contains(name) {
        if let inlineValue { options[name] = inlineValue; continue }
        guard index < argv.count else { throw ParseError.missingValue(name) }
        options[name] = argv[index]
        index += 1
      } else if inlineValue == nil, Self.switchOptions.contains(name) {
        switches.insert(name)
      } else {
        throw ParseError.unknownOption(name)
      }
    }
    self.init(positionals: positionals, options: options, switches: switches)
  }

  /// A number that's safe to use: finite and of a size that can go through `Int` and JSON. (`Double` also reads "nan" and
  /// "1e300"; the first traps in `Int(_:)` and throws an exception out of `JSONSerialization`, and either would take the
  /// whole browser down.)
  public static func number(_ text: String) -> Double? {
    guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite, abs(value) <= 1_000_000_000 else { return nil }
    return value
  }

  public enum Coordinates: Equatable, Sendable {
    /// Not two numbers: a selector, a label.
    case none
    /// Two numbers that can't be used ("nan,1", "1e300,0").
    case unusable
    case point(x: Double, y: Double)
  }

  /// `x,y`.
  public static func coordinates(_ text: String) -> Coordinates {
    let parts = text.split(separator: ",").map(String.init)
    guard parts.count == 2, parts.allSatisfy({ Double($0.trimmingCharacters(in: .whitespaces)) != nil }) else { return .none }
    guard let x = number(parts[0]), let y = number(parts[1]) else { return .unusable }
    return .point(x: x, y: y)
  }

  public func has(_ name: String) -> Bool { switches.contains(name) }
  public subscript(option name: String) -> String? { options[name] }

  /// The positionals from `index` on, as one string (`dew type hello world`).
  public func rest(from index: Int) -> String? {
    guard positionals.count > index else { return nil }
    return positionals[index...].joined(separator: " ")
  }
}
