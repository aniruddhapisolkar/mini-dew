import Foundation

/// Shelves: Save page (⌘S, page first; `b` as a single key), Save side page, Show shelves,
/// Search bookmarks, Export bookmarks.
extension Commands {
  static var shelves: [CommandDefinition] {
    [
      CommandDefinition(.savePage, row: { env in
        let pages = savablePages(env.context, .miniWindowAndPrimaryTab)
        let library = env.context.shelfLibrary
        let saved = !pages.isEmpty && pages.allSatisfy { library?.isShelved($0.url) == true }
        return CommandRow(title: saved ? "Edit bookmark" : "Bookmark this tab", subtitle: pageSubtitle(env, secondary: false),
                   icon: .symbol(saved ? "star.fill" : "star"),
                   disabled: pages.isEmpty || library == nil, category: .shelves,
                   keywords: "bookmark read later shelf star keep", priority: .high)
      }) { inv in save(inv, .miniWindowAndPrimaryTab) },

      CommandDefinition(.saveSidePage, row: { env in
        CommandRow(title: "Bookmark side tab", subtitle: pageSubtitle(env, secondary: true), icon: .symbol("tray.and.arrow.down.fill"),
                   disabled: !canSave(env, .secondaryTab), shiftOption: true, category: .shelves,
                   keywords: "bookmark read later shelf star keep", priority: .medium)
      }) { inv in save(inv, .secondaryTab) },

      CommandDefinition(.showShelves, fixedRow: {
        CommandRow(title: "Show bookmarks", icon: .symbol("books.vertical.fill"), category: .shelves,
                   keywords: "bookmarks library unsorted read later", priority: .medium)
      }) { inv in
        inv.modals.present(.shelves, keyboardShortcut: inv.keyboardShortcut)
        inv.env.hints.signal(.shelvesOpened)
      },

      // ★ in Lazy Search (also `*` there, to pick a shelf or folder).
      CommandDefinition(.searchShelves, fixedRow: {
        CommandRow(title: "Search bookmarks", icon: .symbol("star.fill"), category: .shelves,
                   keywords: "shelves find star unsorted read later", priority: .medium)
      }) { inv in
        if !inv.env.toggleNewPagesOwnSearch(.mode(.bookmarks(scopeID: nil, path: nil)), keyboardShortcut: inv.keyboardShortcut) {
          inv.modals.present(.lazySearch(LazySearchRequest(filter: .bookmarks(scopeID: nil, path: nil))), keyboardShortcut: inv.keyboardShortcut)
        }
        inv.env.hints.signal(.shelvesOpened)
      },

      // The Netscape bookmarks file other browsers import (`ShelfExport`); also the Shelves sheet's Export button.
      CommandDefinition(.exportShelves, row: { _ in
        CommandRow(title: "Export bookmarks", icon: .symbol("square.and.arrow.up"), category: .shelves,
                   keywords: "shelves save file html netscape chrome safari firefox backup download", priority: .low)
      }) { inv in exportShelves(inv.context) },
    ]
  }

  /// The page a Save command keeps, with its address and title; nil when there's none Shelves can keep (`ShelfItem.canSave`).
  @MainActor
  /// `named`: the page a run names (`CommandInvocation.target`), in place of the window's.
  static func savablePage(_ context: any CommandContext, _ target: CommandTarget, named: UUID? = nil) -> ShelfPickerRequest.Page? {
    let windowID: UUID? = switch target {
    case .activeTab: context.activeTabID
    case .miniWindowAndPrimaryTab: context.miniWindowOrPrimaryTabID
    case .miniWindowAndSecondaryTab: context.miniWindowTabID ?? context.secondaryTabID
    case .primaryTab: context.primaryTabID
    case .secondaryTab: context.secondaryTabID
    }
    guard let id = named ?? windowID, let tab = context.tab(id), let url = tab.url, ShelfItem.canSave(url) else { return nil }
    return page(tab, url)
  }

  /// A page to save: its title, or the name it was given in the sidebar with its own title beside it. Only a name given to
  /// this page (`TabSummary.pageName`): one left on the tab from a page before is no name of this one's.
  static func page(_ tab: TabSummary, _ url: URL) -> ShelfPickerRequest.Page {
    guard let name = tab.pageName, !name.isEmpty, name != tab.title else { return ShelfPickerRequest.Page(url: url, title: tab.title) }
    return ShelfPickerRequest.Page(url: url, title: name, ownTitle: tab.title)
  }

  @MainActor
  private static func canSave(_ env: CommandEnvironment, _ target: CommandTarget) -> Bool {
    env.context.shelfLibrary != nil && savablePage(env.context, target) != nil
  }

  /// Save page's pages: every page selected in the sidebar that Shelves can keep (as Tag page took them), else the one
  /// `savablePage` names. A mini-window's page comes first, as for every page command (`withSelectionTarget`).
  @MainActor
  static func savablePages(_ context: any CommandContext, _ target: CommandTarget) -> [ShelfPickerRequest.Page] {
    guard takesSelection(context, target) else { return savablePage(context, target).map { [$0] } ?? [] }
    var seen = Set<String>()
    return context.selectedTabIDs.compactMap { id in
      guard let tab = context.tab(id), let url = tab.url, ShelfItem.canSave(url), seen.insert(ShelfItem.addressKey(url)).inserted else { return nil }
      return page(tab, url)
    }
  }

  /// Save page takes the sidebar's selection: not Save side page, and not a mini-window's page (it comes first).
  @MainActor
  static func takesSelection(_ context: any CommandContext, _ target: CommandTarget) -> Bool {
    target != .secondaryTab && context.isSelectMode && !(target.includesMiniWindow && context.miniWindowTabID != nil)
  }

  /// Export bookmarks: the save panel, then the file and a toast (`CommandContext.exportShelves`). With no page on
  /// Shelves there's nothing to write: a toast says so and no panel opens.
  @MainActor
  static func exportShelves(_ context: any CommandContext) {
    guard let library = context.shelfLibrary else { return }
    guard library.hasShelvedPages else {
      context.showToast(ShelfExport.nothingToast)
      return
    }
    context.exportShelves()
  }

  /// The first press keeps the pages at the top of Unsorted (the first selected on top); when every one is on Shelves
  /// already it opens the shelf picker for them.
  @MainActor
  private static func save(_ inv: CommandInvocation, _ target: CommandTarget) {
    guard let library = inv.context.shelfLibrary else { return }
    // A run that names a page (`dew run --tab`, Dew Agent) saves that page alone and leaves the selection as it is.
    let named: UUID? = if case .page(let id)? = inv.target { id } else { nil }
    let one = target == .secondaryTab || named != nil
    let pages = one ? savablePage(inv.context, target, named: named).map { [$0] } ?? []
      : savablePages(inv.context, target)
    guard !pages.isEmpty else { return }
    // The selection ends only when it was what was saved (not when a mini-window's page was).
    if !one && takesSelection(inv.context, target) { inv.context.selectedTabIDs = [] }
    let fresh = pages.filter { !library.isShelved($0.url) }
    defer {
      // A page renamed in the sidebar keeps that name on Shelves, given back on visits as a name given on Shelves is.
      for page in pages where page.ownTitle != nil { library.renameShelfPage(url: page.url, to: page.title, ownTitle: page.ownTitle) }
    }
    if fresh.isEmpty {
      // Over a mini-window's page when it was that page (`b` there): the picker shows in the mini-window.
      let miniWindowTab = target.includesMiniWindow ? inv.context.miniWindowTabID : nil
      inv.modals.present(.shelfPicker(ShelfPickerRequest(pages: pages, tabID: miniWindowTab)), keyboardShortcut: inv.keyboardShortcut)
      return
    }
    for page in fresh.reversed() { library.saveToUnsorted(url: page.url, title: page.title) }
    inv.env.hints.signal(.pageSavedToShelves)
    let command: CommandID = if case .secondaryTab = target { .saveSidePage } else { .savePage }
    let again = inv.env.shortcuts.commandKeyShortcut(for: command).map(inv.env.shortcuts.keycap)
    let title = fresh.count == 1 ? "Bookmark added" : "Saved \(fresh.count) pages to Unsorted"
    inv.context.showToast(ToastRequest(id: "shelves.saved", title: title, icon: "star.fill",
                                       shortcut: fresh.count == 1 ? again : nil, shortcutText: fresh.count == 1 && again != nil ? "Choose folder" : nil))
  }
}

extension ShortcutStore {
  /// The keys Shelves names for saving: a ⌘ one when the command has one (⌘S works with single keys off, and on any
  /// page that doesn't keep ⌘S), else its hint.
  public func commandKeyShortcut(for command: CommandID) -> Shortcut? {
    shortcuts(for: command).first { $0.modifiers.contains(.command) && !isDisabled($0) } ?? hintShortcut(for: command)
  }

  /// Save page's keys as sentences name them ("⌘S"), on the active layout; nil when it has none.
  public var saveGlyphs: String? { commandKeyShortcut(for: .savePage).map(glyphs(for:)) }
}

extension ShelfItem {
  /// Pages Shelves keeps: web pages (not Dew's own, not a blank page).
  public static func canSave(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased() else { return false }
    return (scheme == "https" || scheme == "http") && url.host?.isEmpty == false
  }
}
