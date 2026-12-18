import Foundation

/// Tabs a modal acts on: one tab, or the multi-select selection.
public enum ModalTarget: Equatable, Hashable, Sendable {
  case tab(UUID)
  case selection([UUID])

  public var tabIDs: [UUID] {
    switch self {
    case .tab(let id): return [id]
    case .selection(let ids): return ids
    }
  }
}

/// Modal dialog button.
public struct ModalButton: Identifiable {
  /// Button roles/colors come from the design system (`ActionButtonRole`).
  public typealias Style = ActionButtonRole

  public var id = UUID()
  public var title: String
  public var icon: IconSpec?
  /// Custom keycap hint (defaults: "return" for main, "esc" for cancel).
  public var keyboardShortcuts: [String]
  public var style: Style
  /// ⏎/⎋ trigger this button (and it is the Esc target for click-out).
  public var shortcutEnabled: Bool
  /// Off: shown dimmed, it takes no click and no key (Move links with nothing ticked).
  public var isEnabled: Bool
  public var action: @MainActor () -> Void

  public init(title: String, icon: IconSpec? = nil, keyboardShortcuts: [String] = [], style: Style, shortcutEnabled: Bool = true,
              isEnabled: Bool = true, action: @escaping @MainActor () -> Void) {
    self.title = title; self.icon = icon; self.keyboardShortcuts = keyboardShortcuts; self.style = style
    self.shortcutEnabled = shortcutEnabled; self.isEnabled = isEnabled; self.action = action
  }

  /// Runs the action, then `injected`.
  public func injecting(_ injected: @escaping @MainActor () -> Void) -> ModalButton {
    var copy = self
    let original = action
    copy.action = { original(); injected() }
    return copy
  }
}

/// Content of a `modalAlert` (equality by title).
public struct ModalContent: Equatable {
  public var title: String
  public var icon: IconSpec?
  public var text: String?
  public var horizontalFlipIcon: Bool
  public var buttons: [ModalButton]
  /// A destructive confirm: its icon in `mildDanger` (design rule K8), its main button `.mildDanger`.
  public var destructive: Bool
  public init(title: String, icon: IconSpec? = nil, text: String?, horizontalFlipIcon: Bool = false, buttons: [ModalButton] = [],
              destructive: Bool = false) {
    self.title = title; self.icon = icon; self.text = text; self.horizontalFlipIcon = horizontalFlipIcon; self.buttons = buttons
    self.destructive = destructive
  }
  public static func == (lhs: Self, rhs: Self) -> Bool { lhs.title == rhs.title }
}

/// A `sensitiveOperation` confirmation.
public struct SensitiveOperation: Equatable {
  public var title: String?
  public var message: String
  public var icon: IconSpec?
  public var buttons: [ModalButton]
  public var large: Bool
  /// A switch the answer depends on, under the message (Reset account's "Also make a new key"); nil: none, as before.
  public var option: Option?
  public init(title: String?, message: String, icon: IconSpec?, buttons: [ModalButton] = [], large: Bool = false, option: Option? = nil) {
    self.title = title; self.message = message; self.icon = icon; self.buttons = buttons; self.large = large; self.option = option
  }
  public static func == (lhs: Self, rhs: Self) -> Bool { lhs.title == rhs.title && lhs.message == rhs.message && lhs.option == rhs.option }

  /// A small switch with its label, and the lines under it that say what it changes. `locked`: shown as it is, not to be
  /// changed (the line says why). `changed` gets the new value; the caller shows the dialog again with it.
  public struct Option: Equatable {
    public var title: String
    public var isOn: Bool
    public var locked: Bool
    public var lines: [String]
    public var id: String
    public var changed: @MainActor (Bool) -> Void
    public init(title: String, isOn: Bool, locked: Bool = false, lines: [String], id: String, changed: @escaping @MainActor (Bool) -> Void) {
      self.title = title; self.isOn = isOn; self.locked = locked; self.lines = lines; self.id = id; self.changed = changed
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.title == rhs.title && lhs.isOn == rhs.isOn && lhs.locked == rhs.locked && lhs.lines == rhs.lines
    }
  }
}

/// Parameters of a Lazy Search presentation.
public struct LazySearchRequest: Equatable, Sendable {
  public var text: String?
  public var filter: LazySearchFilter?
  public var modifiers: LazySearchModifiers?
  public var createLastTab: Bool
  /// Opened on a private page (editing its URL, e.g. ⌘L in a mini-window while the main window shows a normal
  /// workspace): no remote suggestions, no extension omnibox, no Dew Agent, as in a private workspace.
  public var isPrivate: Bool
  /// The page whose URL is edited (`CommandEnvironment.editTabURL`) and its workspace: Replace navigates that page and a
  /// page the bar opens goes into that workspace, wherever the main window is (⌘L in a mini-window: a private page's
  /// edit must never navigate the main window's normal page, nor open there). Nil: the main window's page and workspace.
  public var tabID: UUID?
  public var workspaceID: UUID?
  /// ⌥⌘N from another app: the bar floats alone over that app, and an address
  /// it opens goes into a mini-window, as a link from another app (`CommandContext.openInMiniWindow`).
  public var opensInMiniWindow: Bool
  /// The New Page whose own search this is (`CommandEnvironment.isEmbeddedNewPageSearch`): set only when a New Page's bar
  /// (`createLastTab`) is shown in its page, never for a floating bar. The search is that page's, in its pane, and goes
  /// once the page leaves it.
  public var newPageID: UUID?
  public init(text: String? = nil, filter: LazySearchFilter? = nil, modifiers: LazySearchModifiers? = nil, createLastTab: Bool = false,
              isPrivate: Bool = false, tabID: UUID? = nil, workspaceID: UUID? = nil, opensInMiniWindow: Bool = false,
              newPageID: UUID? = nil) {
    self.text = text; self.filter = filter; self.modifiers = modifiers; self.createLastTab = createLastTab; self.isPrivate = isPrivate
    self.tabID = tabID; self.workspaceID = workspaceID; self.opensInMiniWindow = opensInMiniWindow; self.newPageID = newPageID
  }

  /// Lazy Search as its own keys open it over the page you're on (`CommandEnvironment.presentLazySearch`): no filter
  /// (history, commands), not the Side Page's, not a page's address, a New Page's or another app's bar.
  public var isPlain: Bool {
    filter == nil && modifiers?.contains(.side) != true && !createLastTab && tabID == nil && !opensInMiniWindow && newPageID == nil
  }
}

public enum SpinnerReason: String, Sendable {
  case syncing, migration, resetting
  case migratingPinnedPages = "migratingLockedPages"
  public var text: String {
    switch self {
    case .syncing: return "Syncing Dew"
    case .migration: return "Importing"
    case .resetting: return "Freshening up"
    case .migratingPinnedPages: return "Organizing"
    }
  }
  public var emoji: String {
    switch self {
    case .syncing: return "☁️"
    case .migration: return "⏬"
    case .resetting: return "🫧"
    case .migratingPinnedPages: return "🔓"
    }
  }
}

public enum DeleteWorkspaceSelection: Equatable, Sendable {
  case single(workspaceID: UUID)
  case multiple(workspacesCount: Int)
}

public enum CredentialsAction: String, Sendable {
  case copy = "Copy", fillPrimary = "Fill main page", fillSecondary = "Fill secondary page"
  /// The pop-up whose list it came from (a site's sign-in window, `PasswordsSystem.credentialsFillPage`).
  case fillPopup = "Fill pop-up"
}
public enum ImportKind: Equatable, Sendable { case passwords }
public enum MigrationImportType: String, Sendable { case bookmarks, cookies, history, extensions, session, passwords }

/// Preferences modal tabs.
/// The Settings window's pages, in its left list: each family of settings in one place (syncing is part of Account).
public enum PreferencesCategory: Hashable, Sendable, CaseIterable {
  case general, dewAgent, pagesAndLinks
  /// Settings › Appearance: the theme, the app icon, motion, where the sidebar and the top bar sit, and the buttons
  /// (they were General's Look group).
  case appearance
  case websiteSettings(WebsiteSection)
  case passwordManager, profiles, shortcuts
  /// Settings › Tweaks (`TweaksPreferencesView`): shown once there's a tweak.
  case tweaks
  case account
  /// Plan & usage: the plan, AI credits, buying more and billing. Shown only while billing is
  /// on for the signed-in account.
  case planAndUsage
  case advanced
  /// Agent access: what agents may read and control (`AgentAccessView`), a page of its own under the AI tab (Advanced in
  /// a build without AI; `agentAccessHost`), as Websites › Data is under Websites.
  case agentAccess
  /// General › Site Search: Lazy Search's keywords (`SiteSearchPreferencesView`), a page of its own under General.
  case siteSearch

  public enum WebsiteSection: Hashable, Sendable { case settings, manageWebsiteData }

  public static var allCases: [PreferencesCategory] {
    // The left list's order (`PreferencesView.sections`): App, You, Browsing, then Advanced on its own.
    [.general, .appearance, .dewAgent, .shortcuts, .account, .planAndUsage, .pagesAndLinks, .websiteSettings(.settings), .passwordManager,
     .profiles, .tweaks, .advanced]
  }

  /// The tab Agent access is a sub-page of, with "Let agents control Dew": AI, or Advanced in a build without AI (which
  /// has no AI tab).
  public static var agentAccessHost: PreferencesCategory { DewExtras.hasPrivateFeatures ? .dewAgent : .advanced }

  /// The tab Hindsight's group is on: AI, or Advanced in a build without AI.
  public static var hindsightHost: PreferencesCategory { DewExtras.hasPrivateFeatures ? .dewAgent : .advanced }

  public var name: String {
    switch self {
    case .agentAccess: return Self.agentAccessHost.name
    case .general, .siteSearch: return "General"
    case .appearance: return "Appearance"
    // Not in a build without AI's list (`PreferencesView.isAvailable`).
    case .dewAgent: return "AI"
    case .pagesAndLinks: return "Pages & Links"
    case .websiteSettings: return "Websites"
    case .passwordManager: return "Passwords & AutoFill"
    case .profiles: return "Profiles"
    case .shortcuts: return "Shortcuts"
    case .tweaks: return "Tweaks"
    case .account: return "Account"
    case .planAndUsage: return "Plan & usage"
    case .advanced: return "Advanced"
    }
  }

  public var icon: IconSpec {
    switch self {
    case .general, .siteSearch: return .symbol("gearshape")
    case .appearance: return .symbol("paintpalette")
    case .dewAgent: return .custom(DewSymbol.markOutline.rawValue)
    case .agentAccess: return Self.agentAccessHost.icon
    case .pagesAndLinks: return .symbol("link")
    case .websiteSettings: return .symbol("globe")
    case .passwordManager: return .symbol("key")
    case .profiles: return .symbol("person.2")
    case .shortcuts: return .symbol("keyboard")
    // Drawn in the app (`SpecialWorkspaceGlyph.tweaks`, a page and a marker), never a wand (design rule I2).
    case .tweaks: return .workspaceGlyph("settings-tweaks")
    case .account: return .symbol("person.circle")
    case .planAndUsage: return .symbol("creditcard")
    case .advanced: return .symbol("slider.horizontal.3")
    }
  }

  /// Same tab regardless of the website sub-section (old quirk: Websites › Data doesn't highlight the tab is fixed here),
  /// Agent access is its host's (`agentAccessHost`), and Site Search is General's.
  public func isSameTab(as other: PreferencesCategory) -> Bool {
    switch (self, other) {
    case (.websiteSettings, .websiteSettings): return true
    case (.agentAccess, .agentAccess): return true
    case (.agentAccess, let tab), (let tab, .agentAccess): return tab == Self.agentAccessHost
    case (.general, .siteSearch), (.siteSearch, .general): return true
    default: return self == other
    }
  }
}

/// What Help's send sheet opens with: a problem or an idea, and where it came from. From the crash note ("Report it"),
/// `crashReportPath` is that crash's report and it's ticked to go; from Help, Dew's last crash report from the past week
/// is offered, unticked.
public struct ReportRequest: Equatable, Sendable {
  public var kind: DewReportKind
  public var crashReportPath: String?
  public var fromCrashNote: Bool
  /// "Dew is slow right now": the sheet samples Dew first, and offers the samples ticked.
  public var slow: Bool

  public init(kind: DewReportKind, crashReportPath: String? = nil, fromCrashNote: Bool = false, slow: Bool = false) {
    self.kind = kind; self.crashReportPath = crashReportPath; self.fromCrashNote = fromCrashNote; self.slow = slow
  }
}

/// The pages the shelf picker places (`Modal.shelfPicker`): the one a second ⌘S was pressed on, or every page selected
/// in the sidebar.
public struct ShelfPickerRequest: Equatable, Sendable {
  public struct Page: Equatable, Sendable {
    public var url: URL
    public var title: String
    /// The page's own title when `title` is a name given it in the sidebar: Save page keeps that name (`keepsTitle`).
    public var ownTitle: String?
    public init(url: URL, title: String, ownTitle: String? = nil) { self.url = url; self.title = title; self.ownTitle = ownTitle }
  }
  public var pages: [Page]
  /// The mini-window's page it was asked for (`b` there): the picker shows over that page (`Modal.canShowInMiniWindow`).
  public var tabID: UUID?
  public init(pages: [Page], tabID: UUID? = nil) { self.pages = pages; self.tabID = tabID }
  public init(url: URL, title: String, tabID: UUID? = nil) { self.init(pages: [Page(url: url, title: title)], tabID: tabID) }
}

/// The single modal state. Tabs/workspaces are referenced by id.
public enum Modal: Equatable {
  /// Website settings: the sites and their settings, with `host` chosen when given (a page's "Settings for" its site),
  /// else the first site.
  case preferencesList(host: String? = nil)
  case lazySearch(LazySearchRequest)
  case workspaceMoveView(ModalTarget)
  /// Change page profile's list (Settings › Advanced › Experimental "Per-page profiles").
  case pageProfileView(ModalTarget)
  case modalAlert(ModalContent, large: Bool)
  case changePreferredColorScheme
  case changeNotificationSetting
  case autoSyncPreferences
  case syncBrowserView(importTypes: [MigrationImportType]?)
  case importView(ImportKind)
  case chooseDefaultAdBlocker(source: ActionOrigin)
  case chooseDefaultPasswordManager(source: ActionOrigin)
  case help
  case popup(tabID: UUID)
  case spinner(SpinnerReason)
  case changeSearchEngine
  case editCustomSearchEngine
  case clearTabs
  case viewCredentials(host: String, username: String?, action: CredentialsAction)
  case savePassword(host: String, username: String, password: String, editing: Bool)
  case viewCardCredentials(action: CredentialsAction)
  case addNewCreditCard
  /// "Save card?" / "Update card?" for the card a tab's page submitted (`AutofillController.pendingCardSaves`; the number
  /// stays there, not in the modal).
  case saveCardDetails(tabID: UUID)
  /// "Save address?" / "Update address?" for the address a tab's page submitted (`AutofillController.pendingSaves`).
  case saveAddress(tabID: UUID)
  case sensitiveOperation(SensitiveOperation)
  case extensionPopup(extensionID: String)
  case extensionLauncher
  case installExtensionPrompt(extensionName: String, icon: IconSpec, isTest: Bool)
  /// An extension Chrome turned off until its new permissions are accepted: Allow and turn on / Remove / Not now.
  case extensionPermissionsPrompt(extensionID: String)
  /// An extension asked for more permissions or to remove itself (Chrome's own confirmation, answered from here).
  case extensionRequestPrompt(extensionName: String, request: Int)
  case profileView
  case renameTab(tabID: UUID)
  case setSearchEngine(SearchEngine)
  case displayCapturePermissionPrompt(host: String, share: ModalButton, deny: ModalButton)
  case accountPreferences(PreferencesCategory?)
  case editPinnedUrl(tabID: UUID)
  case askForName
  case quitting
  case archivedWorkspaces
  /// The Workspaces sheet: every open workspace as a card with its pages (`WorkspaceOverview`).
  case workspaceOverview
  /// Shelves: Unsorted and the shelves as cards.
  case shelves
  /// Where a saved page goes: Unsorted, a shelf or a folder, a new shelf, or off Shelves.
  case shelfPicker(ShelfPickerRequest)
  case deleteWorkspace(DeleteWorkspaceSelection)
  /// Sign in to Dew (email link, Apple or Google).
  case signIn
  /// "Add a favorite": the user's most-visited sites and the built-in web apps (`FavoritePicker`).
  case favoritePicker
  /// The group move: the "always open in" rules of the other workspaces on this one's profile, to tick and move here
  /// (`BrowserActions.linkRuleGroups(movableTo:)`).
  case moveLinkRules(workspaceID: UUID)
  /// Organize, Tidy in Quick: Dew Agent's proposals for Quick's pages (done, a folder, a workspace, a new workspace), to tick
  /// and apply.
  case organizeQuick
  /// Help's send sheet: a problem or an idea, and what goes with it.
  case report(ReportRequest)
  /// Help › Your reports: the list, or one report and its thread.
  case reports(code: String?)

  public static func == (lhs: Modal, rhs: Modal) -> Bool {
    switch (lhs, rhs) {
    case (.preferencesList, .preferencesList), (.changePreferredColorScheme, .changePreferredColorScheme),
         (.changeNotificationSetting, .changeNotificationSetting), (.autoSyncPreferences, .autoSyncPreferences), (.help, .help),
         (.changeSearchEngine, .changeSearchEngine), (.editCustomSearchEngine, .editCustomSearchEngine),
         (.clearTabs, .clearTabs), (.addNewCreditCard, .addNewCreditCard), (.extensionLauncher, .extensionLauncher), (.profileView, .profileView),
         (.askForName, .askForName), (.quitting, .quitting), (.archivedWorkspaces, .archivedWorkspaces), (.shelves, .shelves),
         (.workspaceOverview, .workspaceOverview), (.signIn, .signIn), (.favoritePicker, .favoritePicker), (.organizeQuick, .organizeQuick):
      return true
    case let (.lazySearch(a), .lazySearch(b)): return a == b
    case let (.workspaceMoveView(a), .workspaceMoveView(b)), let (.pageProfileView(a), .pageProfileView(b)): return a == b
    case let (.moveLinkRules(a), .moveLinkRules(b)): return a == b
    case let (.report(a), .report(b)): return a == b
    case let (.shelfPicker(a), .shelfPicker(b)): return a == b
    case let (.reports(a), .reports(b)): return a == b
    case let (.modalAlert(a, al), .modalAlert(b, bl)): return a == b && al == bl
    case let (.syncBrowserView(a), .syncBrowserView(b)): return a == b
    case let (.importView(a), .importView(b)): return a == b
    case let (.chooseDefaultAdBlocker(a), .chooseDefaultAdBlocker(b)), let (.chooseDefaultPasswordManager(a), .chooseDefaultPasswordManager(b)): return a == b
    case let (.popup(a), .popup(b)): return a == b
    case let (.spinner(a), .spinner(b)): return a == b
    case let (.viewCredentials(a1, a2, a3), .viewCredentials(b1, b2, b3)): return a1 == b1 && a2 == b2 && a3 == b3
    case let (.savePassword(a1, a2, _, a4), .savePassword(b1, b2, _, b4)): return a1 == b1 && a2 == b2 && a4 == b4
    case let (.viewCardCredentials(a), .viewCardCredentials(b)): return a == b
    case let (.saveCardDetails(a), .saveCardDetails(b)): return a == b
    case let (.saveAddress(a), .saveAddress(b)): return a == b
    case let (.sensitiveOperation(a), .sensitiveOperation(b)): return a == b
    case let (.extensionPopup(a), .extensionPopup(b)): return a == b
    case let (.installExtensionPrompt(a, _, _), .installExtensionPrompt(b, _, _)): return a == b
    case let (.extensionPermissionsPrompt(a), .extensionPermissionsPrompt(b)): return a == b
    case let (.extensionRequestPrompt(a1, a2), .extensionRequestPrompt(b1, b2)): return a1 == b1 && a2 == b2
    case let (.renameTab(a), .renameTab(b)): return a == b
    case let (.setSearchEngine(a), .setSearchEngine(b)): return a == b
    case let (.displayCapturePermissionPrompt(a, _, _), .displayCapturePermissionPrompt(b, _, _)): return a == b
    case let (.accountPreferences(a), .accountPreferences(b)): return a == b
    case let (.editPinnedUrl(a), .editPinnedUrl(b)): return a == b
    case let (.deleteWorkspace(a), .deleteWorkspace(b)): return a == b
    default: return false
    }
  }

  /// Screen name used by analytics / debugging.
  public var screenName: String {
    switch self {
    case .preferencesList: return "Preferences List"
    case .lazySearch: return "Lazy search"
    case .workspaceMoveView: return "Workspace move"
    case .pageProfileView: return "Page profile"
    case .moveLinkRules: return "Move link rules"
    case .organizeQuick: return "Organize \(Workspace.quickTitle)"
    case .modalAlert: return "Modal alert"
    case .changePreferredColorScheme: return "Change preferred color scheme"
    case .changeNotificationSetting: return "Notification settings"
    case .autoSyncPreferences: return "Auto-sync preferences"
    case .syncBrowserView: return "Sync browser"
    case .importView: return "Import"
    case .chooseDefaultAdBlocker: return "Choose default ad blocker"
    case .chooseDefaultPasswordManager: return "Choose default password manager"
    case .help: return "Help"
    case .popup: return "Popup"
    case .spinner: return "Spinner"
    case .changeSearchEngine: return "Search engine"
    case .editCustomSearchEngine: return "Edit custom search engine"
    case .clearTabs: return "Clear tabs"
    case .viewCredentials: return "View credentials"
    case .savePassword: return "Save password to keychain"
    case .viewCardCredentials: return "View cards"
    case .addNewCreditCard: return "Add a card"
    case .saveCardDetails: return "Save card"
    case .saveAddress: return "Save address"
    case .sensitiveOperation: return "Sensitive operation"
    case .extensionPopup: return "Extension popup"
    case .extensionLauncher: return "Extension launcher"
    case .installExtensionPrompt: return "Install extension prompt"
    case .extensionPermissionsPrompt: return "Extension permissions prompt"
    case .extensionRequestPrompt: return "Extension request prompt"
    case .profileView: return "View profile"
    case .renameTab: return "Rename tab"
    case .setSearchEngine: return "Set search engine"
    case .displayCapturePermissionPrompt: return "Request display capture permission"
    case .accountPreferences: return "Account preferences"
    case .editPinnedUrl: return "Edit pinned URL"
    case .askForName: return "Ask for name"
    case .quitting: return "Quitting"
    case .archivedWorkspaces: return "Archived workspaces"
    case .workspaceOverview: return "Workspaces"
    case .shelves: return "Bookmarks"
    case .shelfPicker: return "Choose a folder"
    case .deleteWorkspace: return "Delete workspace"
    case .signIn: return "Sign in"
    case .favoritePicker: return "Add a favorite"
    case .report(let request): return request.kind == .idea ? "Suggest an idea" : "Report a problem"
    case .reports: return "Your reports"
    }
  }

  /// Cases that may render inside a pop-out mini-window (minus the per-target checks the caller performs
  /// with `miniWindowTabID`).
  public func canShowInMiniWindow(miniWindowTabID: UUID?) -> Bool {
    guard let tabID = miniWindowTabID else { return false }
    switch self {
    case .modalAlert(let content, _):
      return content.icon == .symbol("pip.exit") || content.icon == .symbol("mappin.and.ellipse")
    // Editing the mini-window's own page (its title pill, ⌥Space / ⌘L there): the bar shows over that page.
    case .lazySearch(let request): return request.tabID == tabID
    // The shelf picker for the mini-window's page (`b` pressed again there), as Tag page's picker showed.
    case .shelfPicker(let request): return request.tabID == tabID
    case .popup, .viewCredentials, .savePassword, .saveCardDetails, .saveAddress, .sensitiveOperation, .extensionPopup,
         .extensionLauncher, .displayCapturePermissionPrompt, .quitting, .installExtensionPrompt, .extensionPermissionsPrompt,
         .extensionRequestPrompt, .spinner:
      return true
    default: return false
    }
  }

  public var isLazySearch: Bool { if case .lazySearch = self { return true }; return false }
  /// ⌥⌘N's bar (`LazySearchRequest.opensInMiniWindow`): shown in its own floating panel, never in a window.
  public var isQuickSearch: Bool { if case .lazySearch(let request) = self { return request.opensInMiniWindow }; return false }
  public var isPopup: Bool { if case .popup = self { return true }; return false }
}
