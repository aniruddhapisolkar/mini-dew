import Foundation
import Observation

/// What an Undo step acts on, so another Mac's deletes take away only the steps they would break
/// (`UndoStack.drop`). Built safe by default: a step whose reach isn't certain from its closure is `unknown`, which any
/// removal drops; `none` only for a step that provably touches no page or workspace (a button, a link rule, a setting).
public struct UndoScope: Equatable, Sendable {
  /// Pages the step puts back or changes (a close, a page moved to another workspace): dropped when one goes.
  public var pages: Set<UUID>
  /// Workspaces it acts on (a page's workspace, one archived or deleted): dropped when one is deleted.
  public var workspaces: Set<UUID>
  /// Workspaces whose whole page list it puts back as it was (a move in place, Lock, a folder's steps, Tidy): dropped when
  /// any page of one goes, since restoring that list could bring a page another Mac deleted back.
  public var orderOf: Set<UUID>
  /// False: its reach isn't known, and any removal drops it.
  public var isKnown: Bool

  public init(pages: Set<UUID> = [], workspaces: Set<UUID> = [], orderOf: Set<UUID> = []) {
    self.pages = pages; self.workspaces = workspaces; self.orderOf = orderOf; self.isKnown = true
  }

  public static let unknown: UndoScope = { var s = UndoScope(); s.isKnown = false; return s }()
  public static let none = UndoScope()

  /// These pages, and the workspaces they're in.
  @MainActor public static func pages(_ pages: [BrowserTab], in workspaces: [Workspace?] = []) -> UndoScope {
    UndoScope(pages: Set(pages.map(\.id)), workspaces: Set((workspaces + pages.map(\.workspace)).compactMap { $0?.id }))
  }

  /// These workspaces' page lists, put back whole.
  @MainActor public static func orderOf(_ workspaces: [Workspace?]) -> UndoScope {
    let ids = Set(workspaces.compactMap { $0?.id })
    return UndoScope(workspaces: ids, orderOf: ids)
  }

  /// Both scopes' reach (`unknown` when either is).
  public func union(_ other: UndoScope) -> UndoScope {
    guard isKnown, other.isKnown else { return .unknown }
    return UndoScope(pages: pages.union(other.pages), workspaces: workspaces.union(other.workspaces), orderOf: orderOf.union(other.orderOf))
  }

  /// Whether another Mac's removal breaks the step: `pages` removed (in `pageWorkspaces`), `workspaces` deleted.
  public func isBroken(removedPages: Set<UUID>, pageWorkspaces: Set<UUID>, deletedWorkspaces: Set<UUID>) -> Bool {
    guard isKnown else { return !removedPages.isEmpty || !deletedWorkspaces.isEmpty }
    return !pages.isDisjoint(with: removedPages) || !workspaces.isDisjoint(with: deletedWorkspaces)
      || !orderOf.isDisjoint(with: pageWorkspaces.union(deletedWorkspaces))
  }
}

/// App-level undo stack for destructive sidebar actions (mark as done, archive/delete workspace,
/// move to workspace).
///
/// Semantics:
/// - LIFO, at most `maxLength` (100) actions; the oldest fall off.
/// - When an action becomes older than the most recent `liveLength` (5), its `cleanup` runs once
///   (e.g. to release "limbo" tabs). It stays undoable until it falls off.
/// - `stackUndo` chains undo: undoing a stacked action also undoes the one below it, so a batch pushed as
///   `[first (stackUndo: false), second (stackUndo: true), …]` is restored by a single undo.
///
/// The toast is not presented here: the caller posts the "Marked as done" toast with an Undo action and
/// dismisses it when `undo()` runs.
@MainActor
@Observable
public final class UndoStack {
  public static let maxLength = 100
  /// Number of most recent actions whose `cleanup` has not run yet.
  public static let liveLength = 5

  public struct Action: Identifiable {
    public let id: UUID
    /// Returned by `undo()` (e.g. for the toast); e.g. "Marked as done".
    public let title: String
    /// What Edit ▸ Undo names it, after "Undo" ("Mark as Done"): a verb, where `title` is the toast's past tense. Nil:
    /// plain "Undo".
    public let menuName: String?
    /// Identifying properties (e.g. `["action": "Archive workspace", "workspaceId": …]`),
    /// used with `removeAll(where:)` to drop actions that no longer apply.
    public let properties: [String: String]
    /// Undoing this action also undoes the one below it.
    public let stackUndo: Bool
    /// What it acts on (`drop`).
    public let scope: UndoScope
    public let undo: @MainActor () -> Void
    public let cleanup: @MainActor () -> Void
  }

  /// Oldest first; `last` is undone next.
  public private(set) var actions: [Action] = []
  /// Goes up with every push and every undo, and never down (it keeps counting when the oldest actions fall off). A
  /// batch stacks a step only when the count moved since the batch began: its first step that registers anything starts
  /// it, whichever page of the batch that is. By position ("not the first page") a batch whose first page did nothing (a
  /// locked page spared, a subpage that moves with its parent) stacked onto the action before it, and one Undo undid
  /// that too. An undo counts as well, so "nothing happened since my last step" (Lazy Search's ✕) isn't true after one.
  @ObservationIgnored public private(set) var changeCount = 0

  public init() {}

  public var canUndo: Bool {
    !actions.isEmpty
  }

  /// Edit ▸ Undo's title for the step `undo()` takes back: "Undo Mark as Done", or "Undo" when it has no name; nil when
  /// there is nothing to undo.
  public var menuTitle: String? {
    guard let top = actions.last else { return nil }
    return top.menuName.map { "Undo \($0)" } ?? "Undo"
  }

  /// Pushes an undoable action.
  public func push(
    title: String,
    menuName: String? = nil,
    properties: [String: String] = [:],
    stackUndo: Bool = false,
    scope: UndoScope = .unknown,
    undo: @escaping @MainActor () -> Void,
    cleanup: @escaping @MainActor () -> Void = {}
  ) {
    let action = Action(id: UUID(), title: title, menuName: menuName, properties: properties, stackUndo: stackUndo, scope: scope,
                        undo: undo, cleanup: cleanup)
    actions.append(action)
    changeCount += 1

    // `undoStack.dropLast(UNDO_STACK_PURE_MAX_LENGTH).last?.cleanup()`: the action that just left the
    // live window gets its cleanup.
    if actions.count > Self.liveLength {
      actions[actions.count - 1 - Self.liveLength].cleanup()
    }
    if actions.count > Self.maxLength {
      actions.removeFirst(actions.count - Self.maxLength)
    }
  }

  /// Undoes the most recent action, following `stackUndo` chains. Returns the undone (top) action's
  /// title, or `nil` if the stack is empty.
  @discardableResult
  public func undo() -> String? {
    guard var action = actions.popLast() else { return nil }
    changeCount += 1
    let title = action.title
    action.undo()
    while action.stackUndo, let next = actions.popLast() {
      next.undo()
      action = next
    }
    return title
  }

  /// Undoes the most recent action `matches` picks, wherever it is in the stack, and the steps stacked under it (its
  /// batch: a selection marked as done comes back whole). The actions pushed since stay, to be undone as before.
  /// Returns its title, `nil` when none matches.
  @discardableResult
  public func undoLast(where matches: (Action) -> Bool) -> String? {
    guard var index = actions.lastIndex(where: matches) else { return nil }
    changeCount += 1
    var action = actions.remove(at: index)
    let title = action.title
    action.undo()
    while action.stackUndo, index > 0 {
      index -= 1
      action = actions.remove(at: index)
      action.undo()
    }
    return title
  }

  /// Takes the most recent step off (the top action and those stacked under it, as `undo` would run) without running
  /// their undo or cleanup (a move that put everything back where its step started: `BrowserActions.keyboardMove`,
  /// `undoableDrop`, `sendPagesAcross`). Counts as a change.
  public func removeLast() {
    guard var action = actions.popLast() else { return }
    while action.stackUndo, let next = actions.popLast() { action = next }
    changeCount += 1
  }

  /// Another Mac's changes removed pages (`removedPages`, of `pageWorkspaces`) or deleted workspaces here: the steps they
  /// break (`UndoScope.isBroken`) go, each with the whole batch it's in (one Undo never half undoes a batch), running
  /// neither their undo nor their cleanup. Returns what went, oldest first; a change when anything did.
  @discardableResult
  public func drop(removedPages: Set<UUID>, pageWorkspaces: Set<UUID>, deletedWorkspaces: Set<UUID>) -> [Action] {
    // Batches, oldest first: an action that doesn't stack starts one, and those stacked above it join it.
    var batches: [[Action]] = []
    for action in actions {
      if action.stackUndo, !batches.isEmpty { batches[batches.count - 1].append(action) } else { batches.append([action]) }
    }
    var kept: [Action] = [], dropped: [Action] = []
    for batch in batches {
      if batch.contains(where: { $0.scope.isBroken(removedPages: removedPages, pageWorkspaces: pageWorkspaces,
                                                     deletedWorkspaces: deletedWorkspaces) }) {
        dropped += batch
      } else {
        kept += batch
      }
    }
    guard !dropped.isEmpty else { return [] }
    actions = kept
    changeCount += 1
    return dropped
  }

  /// Drops matching actions without running their undo or cleanup,
  /// e.g. an "Archive workspace" action after the workspace was unarchived manually.
  public func removeAll(where shouldRemove: (Action) -> Bool) {
    actions.removeAll(where: shouldRemove)
  }
}
