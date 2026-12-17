import Foundation

/// Command-bar row data, rebuilt on every query so titles can be dynamic (except fixed rows,
/// `CommandDefinition.rowIsFixed`, which the registry builds once).
public struct CommandRow: Sendable, Hashable {
  public var title: String
  public var subtitle: String?
  public var subtitleIcon: IconSpec?
  public var rightText: String?
  public var icon: IconSpec
  public var disabled: Bool
  /// Listed under "New Features" in the palette.
  public var newFeature: Bool
  /// Split-screen twin of a command: secondary (purple) keycaps; the only rows kept while ⇧ is active in the palette.
  public var shiftOption: Bool
  public var category: CommandCategory
  /// Extra search tokens (not lowercased, as before).
  public var keywords: String?
  public var priority: CommandPriority?
  /// Display-only shortcut; marks the row as not remappable.
  public var fixedShortcut: Shortcut?
  /// `icon` is the person's own for the command (`CommandEnvironment.withChosenIcon`): no surface swaps it for one of its
  /// own (Lazy Search's Dew Agent mark, a bar's plus for New page).
  public var iconChosen = false

  public init(title: String, subtitle: String? = nil, subtitleIcon: IconSpec? = nil, rightText: String? = nil, icon: IconSpec,
              disabled: Bool = false, newFeature: Bool = false, shiftOption: Bool = false, category: CommandCategory,
              keywords: String? = nil, priority: CommandPriority? = nil, fixedShortcut: Shortcut? = nil) {
    self.title = title; self.subtitle = subtitle; self.subtitleIcon = subtitleIcon; self.rightText = rightText; self.icon = icon
    self.disabled = disabled; self.newFeature = newFeature; self.shiftOption = shiftOption; self.category = category
    self.keywords = keywords; self.priority = priority; self.fixedShortcut = fixedShortcut
  }

  /// Old command-palette search target: `"{title lowercased} {keywords}"`.
  public var searchText: String { "\(title.lowercased()) \(keywords ?? "")" }
}

/// Target tab resolution, resolved at invocation time.
public enum CommandTarget: Sendable {
  /// Key mini-window's tab, else the focused area's tab.
  case activeTab
  /// Key mini-window's tab, else the main tab.
  case miniWindowAndPrimaryTab
  /// Key mini-window's tab, else the side tab.
  case miniWindowAndSecondaryTab
  case primaryTab
  case secondaryTab

  /// Resolves to the key mini-window's tab when there is one.
  public var includesMiniWindow: Bool { self == .activeTab || self == .miniWindowAndPrimaryTab || self == .miniWindowAndSecondaryTab }
}

/// A registered command.
public struct CommandDefinition: Identifiable {
  public let id: CommandID
  /// Runs even when Dew shortcuts are blocked (prefer-website / override).
  public let global: Bool
  /// Only fires if web content didn't consume the key.
  public let layerBehind: Bool
  /// Has a persisted id (remap UI lists it when it also has a row without a fixed shortcut).
  public let persistedID: Bool
  public let perform: @MainActor (CommandInvocation) -> Void
  /// `nil` → no command-bar row (shortcut-only / internal). Returning `nil` from the closure hides the row.
  public let row: (@MainActor (CommandEnvironment) -> CommandRow?)?
  /// The row reads nothing (no page, selection, workspace, setting, extension or shortcut): the same every time, so the
  /// registry builds it once and command-bar openings reuse it (`CommandRegistry.row(of:in:)`). Its keycaps are still
  /// read on each opening.
  public let rowIsFixed: Bool

  public init(_ id: CommandID, global: Bool = false, layerBehind: Bool = false, persistedID: Bool = true,
              row: (@MainActor (CommandEnvironment) -> CommandRow?)? = nil, perform: @escaping @MainActor (CommandInvocation) -> Void) {
    self.id = id; self.global = global; self.layerBehind = layerBehind; self.persistedID = persistedID; self.perform = perform; self.row = row
    self.rowIsFixed = false
  }

  /// A command whose row is the same every time (`rowIsFixed`): `fixedRow` may read only constants and what the
  /// definition captured when the registry was built, never the environment.
  public init(_ id: CommandID, global: Bool = false, layerBehind: Bool = false, persistedID: Bool = true,
              fixedRow: @escaping @MainActor () -> CommandRow, perform: @escaping @MainActor (CommandInvocation) -> Void) {
    self.id = id; self.global = global; self.layerBehind = layerBehind; self.persistedID = persistedID; self.perform = perform
    self.row = { _ in fixedRow() }
    self.rowIsFixed = true
  }

  public var hasRow: Bool { row != nil }
}

/// What a command acts on when it's named, not taken from the window: a page (`dew run <id> --tab`, Dew Agent's `run`), or a
/// workspace (`--workspace`).
public enum CommandInvocationTarget: Sendable, Equatable {
  case page(UUID)
  case workspace(UUID)
}

/// Invocation context handed to a command.
@MainActor
public struct CommandInvocation {
  public let env: CommandEnvironment
  /// Triggered by a keyboard shortcut (vs. command bar / menu / button).
  public let keyboardShortcut: Bool
  /// `NSEvent.characters` of the triggering key event, if any.
  public let eventCharacters: String?
  /// The triggering key event is a held key's auto-repeat.
  public let isRepeat: Bool
  /// A named page or workspace: in place of the window's main, side, mini-window or selected pages (`tabID`,
  /// `withSelectionTarget`), or its current workspace (`workspaceID`). Only the commands that read their target through
  /// these take one (`DewAgentAppTiers`, a test runs each).
  public let target: CommandInvocationTarget?
  /// Triggered by automation (`dew run`, AppleScript, Dew Agent) rather than the person directly.
  public let isAutomated: Bool

  public var context: any CommandContext { env.context }
  public var modals: ModalCenter { env.modals }

  public init(env: CommandEnvironment, keyboardShortcut: Bool, eventCharacters: String? = nil, isRepeat: Bool = false,
              target: CommandInvocationTarget? = nil, isAutomated: Bool = false) {
    self.env = env; self.keyboardShortcut = keyboardShortcut; self.eventCharacters = eventCharacters; self.isRepeat = isRepeat
    self.target = target; self.isAutomated = isAutomated
  }

  public var source: ActionOrigin { keyboardShortcut ? .keyboardShortcut : .app }

  /// The workspace a workspace command acts on: the named one, the named page's, else the current one.
  public var workspaceID: UUID? {
    switch target {
    case .workspace(let id)?: return id
    case .page(let id)?: return context.tab(id)?.workspaceID
    case nil: return context.currentWorkspaceID
    }
  }

  public func tabID(_ target: CommandTarget) -> UUID? {
    if case .page(let id)? = self.target { return id }
    switch target {
    case .activeTab: return context.activeTabID
    case .miniWindowAndPrimaryTab: return context.miniWindowOrPrimaryTabID
    case .miniWindowAndSecondaryTab: return context.miniWindowTabID ?? context.secondaryTabID
    case .primaryTab: return context.primaryTabID
    case .secondaryTab: return context.secondaryTabID
    }
  }

  /// In multi-select mode pass the selection (and clear it afterwards, except for the `.primaryTab` variant which
  /// relies on the command to clear), otherwise the target tab. For the targets that include it, the key
  /// mini-window's page wins over the main window's selection, which stays (D / ⌘W in a mini-window act on its page,
  /// not on the sidebar's selected pages).
  public func withSelectionTarget(_ target: CommandTarget, _ body: (ModalTarget) -> Void) {
    if case .page(let id)? = self.target {
      body(.tab(id))
    } else if let miniWindowTabID = context.miniWindowTabID, target.includesMiniWindow {
      body(.tab(miniWindowTabID))
    } else if context.isSelectMode {
      body(.selection(context.selectedTabIDs))
      if case .primaryTab = target {} else { context.selectedTabIDs = [] }
    } else if let tabID = tabID(target) {
      body(.tab(tabID))
    }
  }
}
