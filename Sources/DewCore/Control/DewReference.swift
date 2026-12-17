import Foundation

/// What a page or workspace named on the command line means. One rule for both, because a wrong match here closes the
/// wrong page or deletes the wrong workspace, so what isn't clear is refused rather than guessed:
/// - Nothing (an empty `"$WS"` in a script) names nothing, though every id starts with it.
/// - A number is a place in the list, an exact title or a whole short id. `7` of 3 isn't the first id that starts with a 7.
/// - Otherwise an exact title, then the first characters of an id, and the title's words where the caller allows it.
/// - More than one match is an answer of its own: nothing is picked from them.
public enum DewReference {
  public struct Candidate: Sendable {
    public var id: UUID
    public var title: String?
    public init(id: UUID, title: String? = nil) { self.id = id; self.title = title }
  }

  public enum Match: Equatable, Sendable {
    case found(UUID)
    case empty
    case none
    case ambiguous(Int)
  }

  /// `dew tabs` and `dew workspaces` show this many characters of an id.
  static let shortIDLength = 8
  /// Fewer than this match by luck: one in sixteen ids starts with any given character.
  static let shortestIDPrefix = 4

  /// - Parameters:
  ///   - numbered: what the list numbers count, from 1.
  ///   - all: what titles and ids are looked for in, which can be more (archived workspaces, other workspaces' pages).
  ///   - partialTitles: part of a title will do, when it's the only match. Not for what changes or removes something.
  public static func find(_ reference: String, numbered: [UUID], among all: [Candidate], partialTitles: Bool = false) -> Match {
    let text = reference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !text.isEmpty else { return .empty }
    let exactTitle = all.filter { $0.title?.lowercased() == text }.map(\.id)
    func ids(startingWith prefix: String) -> [UUID] {
      all.filter { $0.id.uuidString.lowercased().hasPrefix(prefix) }.map(\.id)
    }
    if let number = Int(text) {
      var matches = exactTitle
      if number >= 1, number <= numbered.count { matches.append(numbered[number - 1]) }
      if text.count == shortIDLength { matches += ids(startingWith: text) }
      return answer(matches)
    }
    if !exactTitle.isEmpty { return answer(exactTitle) }
    var matches = text.count >= shortestIDPrefix ? ids(startingWith: text) : []
    if partialTitles { matches += all.filter { $0.title?.lowercased().contains(text) == true }.map(\.id) }
    return answer(matches)
  }

  private static func answer(_ matches: [UUID]) -> Match {
    let distinct = Set(matches)
    switch distinct.count {
    case 0: return .none
    case 1: return .found(distinct.first!)
    default: return .ambiguous(distinct.count)
    }
  }
}
