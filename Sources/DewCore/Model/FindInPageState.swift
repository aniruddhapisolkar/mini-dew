import Observation

/// What a find bar reads and writes: a page's (`TabLiveState`) or a Peek's, whose page has no tab (`PeekFindState`).
@MainActor
public protocol FindInPageState: AnyObject {
  var findQuery: String { get set }
  var findResult: FindResult? { get set }
  var isFinding: Bool { get set }
  /// Find Previous opened the bar: its search's first match steps one back, to the last.
  var findOpensBackward: Bool { get set }
  /// ⌘F's count: one more puts the keys back in an open bar's field.
  var findFocusRequests: Int { get set }
}

extension TabLiveState: FindInPageState {}

/// A Peek's find in page (⌘F over a Peek; `TabRuntime.peekFind(for:)`) and its page width fit: for as long as it is a Peek.
@MainActor
@Observable
public final class PeekFindState: FindInPageState {
  public var findQuery = ""
  public var findResult: FindResult?
  public var isFinding = false
  public var findOpensBackward = false
  public var findFocusRequests = 0
  public var pageWidthFitFactor: Double?
  public init() {}
}
