import Foundation

/// `--max-chars N` and `--offset N`: a part of a command's output, so an agent reads a long page in
/// pieces instead of all of it at once. Every command takes them: `DewCommands.handle` cuts what the command printed,
/// so a new command gets them without doing anything. Characters are Swift's (what a person sees as one), so a cut
/// never splits an emoji or an accent from its letter.
public struct DewOutputWindow: Sendable, Equatable {
  public var maxChars: Int?
  public var offset: Int

  public init(maxChars: Int? = nil, offset: Int = 0) { self.maxChars = maxChars; self.offset = offset }

  public static let maxCharsOption = "max-chars"
  public static let offsetOption = "offset"

  public enum Problem: Error, Equatable, CustomStringConvertible {
    case maxChars
    case offset
    case pastEnd(offset: Int, total: Int)

    /// Bad options are usage errors (exit 2); an offset past the end is a failure (exit 1).
    public var isUsage: Bool {
      if case .pastEnd = self { return false }
      return true
    }

    public var description: String {
      switch self {
      case .maxChars: return "--max-chars needs a whole number above 0"
      case .offset: return "--offset needs a whole number, 0 or more"
      case .pastEnd(let offset, let total): return "--offset \(offset) is past the end: the output is \(total) chars"
      }
    }
  }

  /// The window `args` asks for; nil when they ask for none (the output is left as it is).
  public init?(_ args: DewArguments) throws {
    let max = args[option: Self.maxCharsOption], offset = args[option: Self.offsetOption]
    guard max != nil || offset != nil else { return nil }
    self.init(maxChars: try max.map { try Self.whole($0, from: 1, else: .maxChars) },
              offset: try offset.map { try Self.whole($0, from: 0, else: .offset) } ?? 0)
  }

  private static func whole(_ text: String, from lowest: Int, else problem: Problem) throws -> Int {
    guard let value = DewArguments.number(text), value == value.rounded(), value >= Double(lowest) else { throw problem }
    return Int(value)
  }

  /// What a window of some output holds, and where the rest is.
  public struct Cut: Sendable, Equatable {
    public var content: String
    public var offset: Int
    /// The whole output's length.
    public var total: Int
    /// What's left after this part.
    public var more: Int
    /// Where the next part starts; nil when this one reaches the end.
    public var nextOffset: Int? { more > 0 ? total - more : nil }

    /// "truncated: N more chars, use --offset N", when there is more.
    public var note: String? { nextOffset.map { "truncated: \(more) more chars, use --offset \($0)" } }
  }

  public func cut(_ text: String) throws -> Cut {
    let total = text.count
    guard offset <= total else { throw Problem.pastEnd(offset: offset, total: total) }
    let start = text.index(text.startIndex, offsetBy: offset)
    let length = min(maxChars ?? total, total - offset)
    let end = text.index(start, offsetBy: length)
    return Cut(content: String(text[start..<end]), offset: offset, total: total, more: total - offset - length)
  }
}
