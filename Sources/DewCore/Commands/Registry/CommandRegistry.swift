import Foundation

/// All Dew commands. `rowOrder` keeps the commands with rows in one fixed order (palette rows are grouped by category
/// but keep this order within a category); shortcut-only commands follow.
@MainActor
public final class CommandRegistry {
  public let definitions: [CommandDefinition]
  public let rowOrder: [CommandID]
  private let byID: [CommandID: CommandDefinition]

  init(rows: [CommandDefinition], shortcutOnly: [CommandDefinition]) {
    self.definitions = rows + shortcutOnly
    self.rowOrder = rows.map(\.id)
    var byID: [CommandID: CommandDefinition] = [:]
    for definition in definitions {
      precondition(byID[definition.id] == nil, "Duplicate command id \(definition.id)")
      byID[definition.id] = definition
    }
    self.byID = byID
  }

  public subscript(id: CommandID) -> CommandDefinition? { byID[id] }

  // MARK: Fixed rows

  /// `DEW_PALETTE_CACHE_OFF=1`: every opening builds every row again, as before the cache.
  public nonisolated static let fixedRowCacheOff = ProcessInfo.processInfo.environment["DEW_PALETTE_CACHE_OFF"] == "1"

  /// The fixed rows (`CommandDefinition.rowIsFixed`) of this registry's commands, each built the first time it's asked
  /// for. They depend on nothing but the registry, so nothing else empties this: a page, selection, workspace,
  /// setting, extension, own command or shortcut change leaves them as they are (titles, subtitles, eligibility,
  /// keycaps and actions that do depend on those are read on each opening).
  private var fixedRows: [CommandID: CommandRow] = [:]
  /// How many fixed rows were built (tests: the cache is filled once per registry, never again).
  public private(set) var fixedRowBuilds = 0

  /// `definition`'s row now: a fixed one of this registry's from the cache (`cached`), any other built for `env`.
  public func row(of definition: CommandDefinition, in env: CommandEnvironment, cached: Bool = !CommandRegistry.fixedRowCacheOff)
    -> CommandRow? {
    guard cached, definition.rowIsFixed, byID[definition.id] != nil else { return definition.row?(env) }
    if let row = fixedRows[definition.id] { return row }
    guard let row = definition.row?(env) else { return nil }
    fixedRows[definition.id] = row
    fixedRowBuilds += 1
    return row
  }

  public var ids: [CommandID] { definitions.map(\.id) }

  /// Commands the remap UI lists: persisted id + a row (rows with a fixed shortcut are filtered by the UI), plus the
  /// shortcut-only commands unlocked for editing (`Commands.shortcutSettingsOnly`).
  public var remappableOrder: [CommandID] {
    rowOrder.filter { byID[$0]?.persistedID == true } + Commands.shortcutSettingsOnly.map(\.id)
  }

  public static let standard: CommandRegistry = CommandRegistry(
    rows: Commands.workspaces + Commands.pages + Commands.customization + Commands.webNavigation + Commands.lazySearch
      + Commands.navigation + Commands.splitScreen + Commands.miniWindow + Commands.favorites + Commands.extensions + Commands.shelves
      + Commands.advanced + Commands.help + Commands.migration + Commands.passwords + Commands.settings + Commands.hindsight + Commands.newDocs
      + Commands.developer,
    shortcutOnly: Commands.shortcutOnly
  )
}

/// A command-bar row with its command and keycaps (palette, cheat sheet, remap UI, menus).
public struct PaletteCommand: Identifiable {
  public var id: CommandID
  public var row: CommandRow
  public var shortcutStrings: [String]
  public var immutableShortcut: Bool { row.fixedShortcut != nil }
}

public extension CommandEnvironment {
  /// Every active command row, in registry order.
  func paletteCommands() -> [PaletteCommand] {
    let own = registry.rowOrder.compactMap { id -> PaletteCommand? in
      guard let definition = registry[id], let made = registry.row(of: definition, in: self, cached: paletteCachesFixedRows) else { return nil }
      let row = withChosenIcon(id, made)
      return PaletteCommand(id: id, row: row, shortcutStrings: rowShortcutStrings(id, row: row))
    }
    // The person's own commands, under "Yours".
    let yours = userCommands().compactMap { definition -> PaletteCommand? in
      guard let made = definition.row?(self) else { return nil }
      let row = withChosenIcon(definition.id, made)
      return PaletteCommand(id: definition.id, row: row, shortcutStrings: rowShortcutStrings(definition.id, row: row))
    }
    return own + yours
  }

  /// Every command row for Settings › Shortcuts: all palette rows plus the shortcut-only commands unlocked for editing.
  func shortcutSettingsCommands() -> [PaletteCommand] {
    let extra = Commands.shortcutSettingsOnly.filter { showsCommand($0.id) }.map { entry in
      let row = CommandRow(title: entry.title, subtitle: entry.subtitle, icon: .symbol(entry.icon),
                           category: entry.category, keywords: entry.keywords, priority: .low)
      return PaletteCommand(id: entry.id, row: row, shortcutStrings: rowShortcutStrings(entry.id, row: row))
    }
    return paletteCommands() + extra
  }

  /// The command bar's rows: every active one but those of AI features Settings › AI has off. Shortcuts, the cheat sheet
  /// and `dew` still list them; run anyway, one says it's off. A build without AI lists none of its commands but Ask Dew,
  /// nor `privateCommands`; without Dew's server, none of `serverCommands`.
  func commandBarCommands() -> [PaletteCommand] {
    var commands = paletteCommands()
    if !DewExtras.hasPrivateFeatures {
      commands = commands.filter { command in
        (command.id == .toggleAssistant || AIFeature.features(of: command.id).isEmpty) && !Self.privateCommands.contains(command.id)
      }
    }
    guard let ai = backend?.ai else { return commands.filter { !Self.serverCommands.contains($0.id) } }
    return commands.filter { AIFeature.features(of: $0.id).allSatisfy(ai.isOn) }
  }

  /// Commands that need Dew's server: reports (its tickets) and the account (signing out, resetting it, its details,
  /// sync's own settings and recovery code).
  static let serverCommands: Set<CommandID> = [.openFeedbackForm, .suggestIdea, .reportSlow, .showReports, .logOut, .resetAccount,
                                               .showAccountInformation, .editAutoSyncPreferences, .recoveryCode]

  /// Commands of the private build's features beyond the AI ones: Send to agent (`dew picked`, an agents' command).
  static let privateCommands: Set<CommandID> = [.sendToAgent]
}

extension AIFeature {
  /// The AI features a command uses (none for most).
  public static func features(of command: CommandID) -> [AIFeature] {
    switch command {
    case .toggleAssistant, .askHowTo, .setUpWithDew: return [.chat]
    case .toggleRecordingForAssistant: return [.voice]
    case .translatePage, .rewordContent: return [.rewrite]
    case .summarizeMainPage, .summarizeSidePage: return [.summaries]
    case .tidyWorkspace: return [.tidyTabs]
    default: return []
    }
  }
}

/// Namespace for command definition lists.
@MainActor
enum Commands {
  // Shared row helpers.

  /// Why Lock is off in Quick.
  static let quickRefusal = BrowserActions.moveOutOfQuickFirst
  static let sideRefusal = BrowserActions.sidePagesCantBePinned

  static func pageSubtitle(_ env: CommandEnvironment, secondary: Bool, selectionAware: Bool = true) -> String? {
    let ctx = env.context
    if selectionAware, ctx.isSelectMode { return "\(ctx.selectedTabIDs.count) selected pages" }
    return (secondary ? ctx.secondaryTab : ctx.primaryTab)?.commandSubtitle
  }

  /// Zoom In and Zoom Out act on the active page; a popup or Peek's page isn't it, and the popup's own mapping has no zoom.
  static func noPageToZoom(_ env: CommandEnvironment) -> Bool {
    env.context.activeTabID == nil || env.context.popupModalTabID != nil
  }

  /// The page in front: a Peek's over the page, else the active page (a key mini-window's). Actual Size and Fit Page Width
  /// act on it (only a Peek's temporary fit there). Sign-in popups have their own commands.
  static func pageInFront(_ context: any CommandContext) -> UUID? {
    if let popup = context.popupModalTabID { return context.popupModalIsPeek ? popup : nil }
    return context.activeTabID
  }

  static func pageInFront(_ invocation: CommandInvocation) -> UUID? {
    if invocation.target != nil { return invocation.tabID(.activeTab) }
    return pageInFront(invocation.context)
  }

  /// The page DevTools opens for (⌥⌘I, ⌥⌘J): the page in front (`pageInFront`), a sign-in popup's included where the
  /// engine keeps its DevTools in a window of its own (`inspectsSignInPopups`), as Chrome's is for a pop-up window.
  static func pageToInspect(_ invocation: CommandInvocation) -> UUID? {
    if invocation.target == nil, invocation.context.inspectsSignInPopups, let popup = invocation.context.popupModalTabID {
      return popup
    }
    return pageInFront(invocation)
  }

  static func noTarget(_ env: CommandEnvironment, secondary: Bool, selectionAware: Bool = true) -> Bool {
    let ctx = env.context
    if selectionAware, ctx.isSelectMode { return false }
    return (secondary ? ctx.secondaryTabID : ctx.primaryTabID) == nil
  }
}
