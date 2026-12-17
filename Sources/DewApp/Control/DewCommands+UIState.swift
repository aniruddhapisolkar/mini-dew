import AppKit
import DewCore

/// `dew ui state` (`DewUIState`): Dew's own UI from its model, so an agent can drive `dew ui type/key/click` without a
/// screenshot. The command bar's rows and highlight come from its `LazySearchModel`, Settings' tab from `ModalCenter`,
/// menus from AppKit's tracking notifications (`openMenus`), the focused field from the active window's first
/// responder: the window `dew ui type` types into.
extension DewCommands {
  func uiState() throws -> Output {
    let state = try currentUIState()
    let data = (try? JSONSerialization.jsonObject(with: Data(state.json.utf8))) ?? [String: Any]()
    return Output(state.text, data: data)
  }

  func currentUIState() throws -> DewUIState {
    let app = try app
    let active = try screenshotWindow(DewArguments())
    let chrome = app.chrome
    var windows: [DewUIState.Window] = []
    var listed = Set<ObjectIdentifier>()
    func add(_ window: NSWindow, kind: String, title: String? = nil, workspace: String? = nil) {
      guard listed.insert(ObjectIdentifier(window)).inserted else { return }
      windows.append(DewUIState.Window(number: windows.count + 1, kind: kind, title: title, workspace: workspace,
                                       width: window.frame.width, height: window.frame.height, active: window === active,
                                       key: window.isKeyWindow, visible: window.isVisible))
    }
    let hides: (TabSummary) -> Bool = { Self.holdsPrivatePages && Self.isPrivatePage($0, app: app) }
    for state in app.allWindows {
      guard let window = delegate?.services?.windows.controller(of: state)?.window else { continue }
      add(window, kind: "main", workspace: Self.shownWorkspaceName(state.currentWorkspace))
    }
    for tab in app.effects.miniWindowTabs {
      guard let window = app.effects.miniWindows.window(for: tab.id) else { continue }
      // A private page's title is the person's alone (`refusePrivatePage`).
      add(window, kind: "mini-window", title: app.tab(tab.id).map { hides($0) ? Self.privatePageName : $0.overriddenTitle ?? $0.title })
    }
    // Popovers, panels and sheets: what else of Dew's is on screen.
    for window in NSApp.windows where window.isVisible && window.alphaValue > 0.01 && window.frame.width > 2 && window.frame.height > 2 {
      guard let kind = Self.windowKind(window) else { continue }
      add(window, kind: kind, title: window.title.isEmpty ? nil : window.title)
    }

    let env = try env
    var modal: DewUIState.Modal?
    if let current = env.modals.modal {
      var tab: String?
      if case .accountPreferences(let category) = current { tab = (env.modals.shownPreferencesCategory ?? category ?? .general).name }
      modal = DewUIState.Modal(name: Self.modalKind(current), tab: tab, inMiniWindow: env.modals.showingInMiniWindow)
      if current == .workspaceOverview, let sheet = WorkspaceOverviewState.shown { modal?.workspaces = Self.workspaceSheet(sheet) }
    }
    // A private page is counted, never named: no id, title or address.
    let shown: (TabSummary) -> DewUIState.Page = { hides($0) ? DewUIState.Page(id: "", title: Self.privatePageName, url: nil) : Self.uiPage($0) }
    let page = (app.activeTabID ?? app.primaryTabID).flatMap(app.tab).map(shown)
    let side = app.secondaryTabID.flatMap(app.tab).map(shown)
    return DewUIState(
      appActive: NSApp.isActive, windows: windows, scale: active.backingScaleFactor, workspace: Self.shownWorkspaceName(app.currentWorkspace),
      page: page, sidePage: side, sidebar: DewUIState.sidebar(showing: chrome.leftPanelShowing, floating: chrome.leftPanelFloating),
      topBar: chrome.topBarShowing, focusMode: chrome.focusMode,
      rightPanel: chrome.rightPanelShowing ? chrome.sideView.map(Self.panelName) ?? "showing" : nil,
      commandBar: app.commandSystem?.currentLazySearchModel.map { Self.commandBar($0) },
      modal: modal, questions: questionPresenters(app).flatMap(\.all).map(Self.questionName),
      toasts: app.toasts.visibleToasts.map(\.title), menus: openMenus.map(Self.uiMenu),
      focus: focus(in: active, app: app), layout: layout(app.activeApp, modals: env.modals))
  }

  /// The active main window's frames, from the input its `RootView` lays out with, at its content view's size; the
  /// command modal's card when it shows there (`CommandModalLayer`). None over the sign-in or setup card.
  func layout(_ app: AppState, modals: ModalCenter) -> DewUIState.Layout? {
    guard !app.showsWelcomeCard, let view = delegate?.services?.windows.controller(of: app)?.window?.contentView else { return nil }
    let geo = ShellGeometry(.shell(of: app, windowSize: view.bounds.size))
    var card: DewUIState.ModalCard?
    if !app.requiresSignIn, app.isActiveWindow, let modal = modals.modal, CommandModalLayer.showsContent(modals) {
      card = DewUIState.Layout.modalCard(for: modal, windowSize: geo.input.windowSize, topBarBottom: geo.topBar.maxY)
    }
    return DewUIState.Layout(geo, modalCard: card)
  }

  /// The Workspaces sheet's strip and laid-out cards in window points from the top left (`DewUIState.WorkspaceSheet`).
  static func workspaceSheet(_ state: WorkspaceOverviewState) -> DewUIState.WorkspaceSheet? {
    guard let host = state.app.commandSystem?.modalHostingView, let window = host.window else { return nil }
    func topLeft(_ rect: CGRect) -> CGRect {
      let base = host.convert(rect, to: nil)
      return CGRect(x: base.minX, y: window.frame.height - base.maxY, width: base.width, height: base.height)
    }
    let strip = topLeft(state.stripFrame)
    let frames = state.cardFrames
    let cards = WorkspaceOverview.workspaces(in: state.app.library).compactMap { workspace -> DewUIState.WorkspaceSheet.Card? in
      guard let frame = frames[workspace.id] else { return nil }
      let rect = topLeft(frame)
      return DewUIState.WorkspaceSheet.Card(name: shownWorkspaceName(workspace) ?? "", x: rect.minX, y: rect.minY, width: rect.width,
                                            height: rect.height, current: workspace.id == state.current?.id,
                                            pages: state.rowsShown.contains(workspace.id))
    }
    return DewUIState.WorkspaceSheet(x: strip.minX, y: strip.minY, width: strip.width, height: strip.height, cards: cards)
  }

  /// Where pages' questions show: `app`'s window first (the one `dew` acts on by default), then every other open window
  /// (an agent session's own), then the mini-windows, each followed by its pages' own cards, then hidden pages', then
  /// the questions held for the person in needs-you cards (a running job's unseen pages', `NeedsYou.held`: listed and
  /// safely dismissed only).
  func questionPresenters(_ app: AppState) -> [ModalPresenter] {
    let windows = [app] + app.allWindows.filter { $0 !== app }
    let all = ModalCards.allPresenters(app, windows: windows)
    // The key browser window's first (a window ordered forward without taking focus isn't the front one), then the
    // windows' order on screen (a key mini-window's before the active main window's), then any window not on screen.
    var ordered: [ModalPresenter] = []
    // Each window's own list is followed by its pages' (the shown pages', or the mini-window's page's).
    for window in [NSApp?.keyWindow].compactMap({ $0 }) + (NSApp?.orderedWindows ?? []) {
      let lists: [ModalPresenter]
      if let tabID = app.effects.miniWindows.tabID(for: window) {
        lists = [app.effects.miniWindows.modals(for: tabID), PageCards.existingPresenter(for: tabID)].compactMap { $0 }
      } else if let shown = windows.first(where: { $0.window === window }) {
        lists = [shown.cards.windowPresenter] + shown.cards.shownPageLists
      } else {
        continue
      }
      for list in lists where !ordered.contains(where: { $0 === list }) { ordered.append(list) }
    }
    for presenter in all where !ordered.contains(where: { $0 === presenter }) { ordered.append(presenter) }
    return ordered + [app.services.needsYou.held]
  }

  static func uiPage(_ t: TabSummary) -> DewUIState.Page {
    DewUIState.Page(id: t.id.uuidString, title: t.isFreshNewPage ? "New Page" : t.overriddenTitle ?? t.title,
                    url: t.isFreshNewPage ? nil : t.url?.absoluteString)
  }

  static func panelName(_ kind: SideViewKind) -> String {
    switch kind {
    case .assistant: return "Dew Agent"
    case .downloadManager: return "downloads"
    case .cheatSheet: return "shortcuts"
    case .extensions: return "extensions"
    }
  }

  /// The modal's kind without what it carries (a password being saved stays out).
  static func modalKind(_ modal: Modal) -> String {
    switch modal {
    case .lazySearch: return "command bar"
    case .accountPreferences: return "Settings"
    default: return Mirror(reflecting: modal).children.first?.label ?? "\(modal)"
    }
  }

  /// The bar as `dew ui state` gives it. What Hindsight kept (`LazySearchOption.fromHindsight`) is left out for
  /// anyone, a count in its place.
  static func commandBar(_ model: LazySearchModel) -> DewUIState.CommandBar {
    let options = model.flatOptions
    let selected = options.isEmpty ? nil : min(max(model.highlightedIndex, 0), options.count - 1)
    var unlisted = 0
    let rows: [DewUIState.Row] = options.prefix(DewUIState.maxRows).enumerated().compactMap { i, option in
      if option.fromHindsight {
        unlisted += 1
        return nil
      }
      return DewUIState.Row(index: i + 1, section: model.sectionTitle(ofOptionAt: i), title: option.title,
                            subtitle: option.stateSubtitle,
                            url: option.url?.absoluteString, shortcut: option.keycaps.flatMap(Self.keys),
                            disabled: option.disabled, selected: i == selected)
    }
    let why = "what Hindsight kept of pages the person read"
    let completion = model.ghostText.completion
    var filter: String?
    switch model.filter {
    case nil: filter = nil
    case .history: filter = "history"
    case .command: filter = "commands"
    case .ai: filter = "Dew Agent"
    case .newDocs: filter = "new document"
    case .commandCategory(let category): filter = "\(category)"
    case .omnibox(_, let name): filter = name
    case .bookmarks(_, let path): filter = path.map { "bookmarks: \($0)" } ?? "bookmarks"
    case .dataStore(_, let name): filter = name
    case .agents: filter = "agents"
    case .askDew: filter = "Ask Dew"
    case .agent(_, let name), .app(_, let name): filter = name
    }
    if let site = model.siteSearch { filter = site.name }
    return DewUIState.CommandBar(text: model.text, placeholder: model.placeholder, filter: filter,
                                 completion: completion.isEmpty ? nil : model.ghostText.typed + completion, private: model.isPrivate,
                                 selected: selected.map { $0 + 1 }, rowCount: options.count, rows: rows,
                                 unlisted: unlisted > 0 ? unlisted : nil, unlistedWhy: unlisted > 0 ? why : nil)
  }

  /// A row's keycap tokens ("command", "arrow.up") as `dew press` takes them ("cmd+up").
  static func keys(_ keycaps: [String]) -> String? {
    guard !keycaps.isEmpty else { return nil }
    var modifiers: ShortcutModifiers = []
    var key: ShortcutKey?
    for cap in keycaps {
      switch cap {
      case "command": modifiers.insert(.command)
      case "shift": modifiers.insert(.shift)
      case "option": modifiers.insert(.option)
      case "control": modifiers.insert(.control)
      default: key = ShortcutKey(string: cap)
      }
    }
    guard let key else { return keycaps.joined(separator: " ") }
    return Shortcut(key, modifiers).dewDescription
  }

  static func uiMenu(_ menu: NSMenu) -> DewUIState.Menu {
    let items = menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }.prefix(80).map { item in
      DewUIState.MenuItem(title: item.title, enabled: item.isEnabled, checked: item.state == .on, highlighted: item === menu.highlightedItem,
                          submenu: item.hasSubmenu)
    }
    return DewUIState.Menu(title: menu.title, items: Array(items))
  }

  /// Popovers, panels and sheets; nil for what isn't one of those (menus are listed apart, tooltips aren't listed).
  static func windowKind(_ window: NSWindow) -> String? {
    let name = String(describing: Swift.type(of: window))
    // A popover's shadow window (`DewBubbleShadowWindow`, with our glass) is part of its popover.
    if ["Menu", "Tooltip", "StatusBar", "ToolTip", "Shadow"].contains(where: name.contains) { return nil }
    // Dew's list on a card only the person answers (Dew Agent's site card's Allow once): not agents' to see.
    if window.identifier == DewMenuList.hiddenWindow { return nil }
    if name.contains("Popover") { return "popover" }
    if window is NSOpenPanel { return "open panel" }
    if window is NSSavePanel { return "save panel" }
    if window.sheetParent != nil { return "sheet" }
    if window is NSPanel { return "panel" }
    return "window"
  }

  /// What has the keyboard in `window`: a page, the command bar, another of Dew's fields. A secure field's text never,
  /// nor any field's while the recovery code page shows (its fields hold the code as it's typed: a credential).
  func focus(in window: NSWindow, app: AppState) -> DewUIState.Focus {
    let area = app.focusedArea.rawValue
    guard let responder = window.firstResponder else { return DewUIState.Focus(kind: "none", area: area) }
    // The window asked about: the page may be in another window than the first.
    if Self.showsRecoveryCode(windowState(of: window) ?? app) {
      return DewUIState.Focus(kind: "field", area: area, label: "the recovery code page", value: nil, secure: true, view: "RecoveryCodePageView")
    }
    // In one of Dew's agents pages: that it's there, nothing of what's in it (`HiddenFromAgents`).
    if let view = responder as? NSView, HiddenFromAgents.covers(view) {
      return DewUIState.Focus(kind: "hidden", area: area, label: HiddenFromAgents.placeholder)
    }
    let editor = responder as? NSTextView
    // A field being edited answers through its field editor, whose delegate is the field.
    let field = editor.flatMap { $0.isFieldEditor ? $0.delegate as? NSTextField : nil } ?? responder as? NSTextField
    if let field {
      let secure = field is NSSecureTextField
      let label = field.placeholderString ?? field.accessibilityLabel() ?? field.identifier?.rawValue
      let value = secure ? nil : Self.clip(editor?.string ?? field.stringValue, 500)
      return DewUIState.Focus(kind: field is NavigableNSTextField ? "command bar" : "field", area: area, label: label, value: value,
                              secure: secure, view: String(describing: Swift.type(of: field)))
    }
    if let editor {
      // A field editor for something that isn't a text field could be anything, a secure field among them: its text
      // isn't shown. A text view of its own (a note) is.
      let unknown = editor.isFieldEditor
      return DewUIState.Focus(kind: "field", area: area, label: editor.accessibilityLabel(), value: unknown ? nil : Self.clip(editor.string, 500),
                              secure: unknown, view: editor.delegate.map { String(describing: Swift.type(of: $0)) } ?? String(describing: Swift.type(of: editor)))
    }
    if let view = responder as? NSView {
      for tab in app.windowVisibleTabs {
        guard let browser = app.runtime.browser(for: tab), view === browser.view || view.isDescendant(of: browser.view) else { continue }
        return DewUIState.Focus(kind: "page", area: tab.id == app.secondaryTabID ? "secondary" : "primary",
                                editable: browser.state.isEditableFocused)
      }
    }
    let kind = responder === window ? "none" : "other"
    return DewUIState.Focus(kind: kind, area: area, view: String(describing: Swift.type(of: responder)))
  }
}
