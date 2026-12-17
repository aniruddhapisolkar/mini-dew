import Foundation

/// What a call through `dew mcp` can't make Dew do, where Dew's own commands and keys are concerned (the commands
/// themselves are held in `DewCommands+Catalog.swift`). By rule where a name says it, so a command added
/// later can't slip through: everything under `settings.`, what deletes, clears, imports, resets or migrates, the
/// person's own commands (`tweak.`, `UserCommands`), and every Hindsight command (what Dew keeps of the person's reading
/// is theirs to forget, pause, show or export; reading it is the `memory` grant's, later).
public enum DewAgentPolicy {
  /// Ids that start with these (case aside) are the person's.
  public static let personOnlyPrefixes = ["settings.", "delete", "clear", "import", "reset", "migrate", UserCommands.prefix, "hindsight"]

  /// The rest by name: signing in and out, saved passwords and cards, settings without the prefix, sharing outside Dew,
  /// the microphone, the clipboard (pasting into a page, and Paste link as new page, which opens what's copied where
  /// `tabs` reads it), the debug state, turning tweaks on and off (only the person keeps a tweak, and only they turn them
  /// back on), Set Up with Dew and its Put Back (a setup sends their pages and most visited sites to
  /// Dew Agent, and putting one back can't itself be undone: theirs to choose), and the recovery code page (it shows the
  /// account's recovery code, kept from agents like the page itself).
  public static let personOnlyCommands: Set<CommandID> = [
    .logOut, .signIn, .openPasswordManager, .viewDewPasswords, .addNewCreditCard, .viewCardCredentials, .viewSavedAddresses,
    .changePasswordManager,
    .setDefaultBrowser, .changeAdBlocker, .autoHideTopbar, .editAutoSyncPreferences, .toggleNudges,
    .toggleRecordingForAssistant, .pasteAndMatchStyle, .pasteLinkAsNewPage, .importUnpackedExtension,
    .turnOffAllTweaks, .hideOnPage, .setUpWithDew, .putBackSetup, .recoveryCode, .toggleKeepPageLoaded,
  ]

  /// Of those, what an outside agent can't run with Full access either (`run`, `press`, through `dew mcp` or from its own
  /// shell): signing in and out, Dew's passwords, cards and addresses, the password manager, the
  /// recovery code page, and pasting the clipboard. The rest of `personOnlyCommands` is Dew Agent's and AppleScript's
  /// line; an outside agent's settings commands wait for Full access (`OutsideAgentAccess.isSettingCommand`).
  public static let refusedToOutsideAgents: Set<CommandID> = [
    .logOut, .signIn, .openPasswordManager, .viewDewPasswords, .addNewCreditCard, .viewCardCredentials, .viewSavedAddresses,
    .changePasswordManager, .recoveryCode, .pasteAndMatchStyle, .pasteLinkAsNewPage,
  ]

  /// Whether an outside agent can't run `id` (`run`, `press`), Full access or not: `refusedToOutsideAgents`, and every
  /// import (bookmarks, passwords, cookies, extensions…) and the extensions from folders page, from
  /// `dew mcp` and an agent's shell alike.
  public static func isRefusedToOutsideAgents(_ id: CommandID) -> Bool {
    refusedToOutsideAgents.contains(id) || id == .openUnpackedExtensions || id.rawValue.lowercased().hasPrefix("import")
  }

  /// One of Dew's commands an agent can't run (`run`, `press`).
  public static func isPersonOnly(_ id: CommandID) -> Bool {
    let raw = id.rawValue.lowercased()
    return personOnlyCommands.contains(id) || personOnlyPrefixes.contains { raw.hasPrefix($0.lowercased()) }
  }

  /// A key an agent can't press in a page: ⌘V (with ⇧ or ⌥ too) pastes the person's clipboard, where `text` or `js` reads
  /// it.
  public static func isPaste(_ shortcut: Shortcut) -> Bool {
    shortcut.modifiers.contains(.command) && String(shortcut.key.character).lowercased() == "v"
  }
}

/// What an outside agent (`dew mcp`, or a shell under an agent's own process) may do in Dew beyond the pages it's allowed
/// on. Whatever an agent could do anyway by going around Dew (its own files, its own shell) is open to it. Only these are
/// held, each behind Settings › AI "Full access", off by default: changing settings, answering Dew's own confirmations
/// (and a page's request to open another app), going past a certificate warning, and reading a page's cookies over `dew
/// cdp`. Never through `dew`, by anyone, Full access or not: allowing a page's camera, microphone or site permission
/// (`DewPermissionPrompts`: turned down or put to the person), answering an agent's site question, and changing "Let
/// agents control Dew" or Full access themselves; the person does these in Dew.
public enum OutsideAgentAccess {
  /// What Full access lets an agent do.
  public enum Held: String, CaseIterable, Sendable {
    case settings, permissionAnswer, certificateWarning, cookies

    var doing: String {
      switch self {
      case .settings: "change Dew's settings"
      case .permissionAnswer: "answer Dew's own confirmations"
      case .certificateWarning: "go past a certificate warning"
      case .cookies: "read a page's cookies"
      }
    }
  }

  /// The switches' names, as Settings › AI shows them.
  public static let fullAccessTitle = "Full access"
  public static let agentsSwitchTitle = "Let agents control Dew"

  /// Where the two switches are: Settings › AI, or Settings › Advanced in a build without AI
  /// (`PreferencesCategory.agentAccessHost`), as `AgentAccessText.place` names it.
  public static var switchesPlace: String { "Settings › \(PreferencesCategory.agentAccessHost.name)" }
  /// Full access is on the same page as the connections.
  public static var fullAccessPlace: String { "\(switchesPlace) › Outside agents" }

  /// Whether a Settings tab is where the switches and what Hindsight skipped show (the tab shown, or the one a sheet over
  /// it belongs to): AI, or its hosts in a build without AI (`agentAccessHost`, `hindsightHost`, Advanced there).
  public static func showsSwitches(_ tab: PreferencesCategory, agentAccessHost: PreferencesCategory = .agentAccessHost,
                                   hindsightHost: PreferencesCategory = .hindsightHost) -> Bool {
    [.dewAgent, agentAccessHost, hindsightHost].contains(tab)
  }

  /// Why an agent can't do `held` now, nil when it may: a call from an agent while Full access is off.
  public static func refusal(_ held: Held, fromAgent: Bool, fullAccess: Bool) -> String? {
    guard fromAgent, !fullAccess else { return nil }
    return "an agent can't \(held.doing) while \(fullAccessTitle) is off (\(fullAccessPlace)): tell the person, who can do it in Dew "
      + "or turn \(fullAccessTitle) on there"
  }

  /// The settings no `dew` changes, the person's own terminal included: "Let agents control Dew" (`command-line`) and Full
  /// access (`full-access`, which `dew settings` doesn't list).
  public static let neverFromDew: Set<String> = ["command-line", "full-access"]

  /// Why an outside agent can't run `id`, however its input reaches it (`dew run`, the command bar, a shortcut): the
  /// person's account, passwords, clipboard and imports whatever Full access says (`DewAgentPolicy
  /// .isRefusedToOutsideAgents`), a setting's command while Full access is off. Nil: it may.
  public static func commandRefusal(_ id: CommandID, fullAccess: Bool) -> String? {
    if DewAgentPolicy.isRefusedToOutsideAgents(id) { return "only the person can run \(id.rawValue): ask them to, in Dew" }
    guard isSettingCommand(id) else { return nil }
    return refusal(.settings, fromAgent: true, fullAccess: fullAccess)
  }

  /// Files on this Mac (`file://` pages, `AgentSite.site` "files"): never read or acted on through `dew` by an outside
  /// agent, whatever it was allowed before. An agent reaches the person's files with its own access;
  /// Dew Agent's files answer is for Dew Agent alone. Nil for any other site.
  public static func filesRefusal(_ site: String?) -> String? {
    guard site == "files" else { return nil }
    return "an agent can't read or act on files on this Mac through dew: open them with your own access instead"
  }

  /// Extension management (`dew://extensions`, the engine's `chrome://extensions`, their subpages) and the extensions from
  /// folders page (`dew://unpacked-extensions`): the person's alone, like Settings. An outside agent
  /// doesn't open, read, act on or click in them.
  public static func isExtensionsPage(_ url: URL?) -> Bool {
    guard let url, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return false }
    let dews = scheme == BrowserTab.internalScheme
    return (dews || scheme == "chrome") && host == "extensions" || dews && host == "unpacked-extensions"
  }

  /// Accepting an extension's install (the Web Store's Add to Dew prompt, by click or Return): the person's alone, Full
  /// access or not. An agent may visit and read the store under the usual site rules.
  public static let extensionInstallRefusal = "only the person adds an extension: an agent can't accept its install, "
    + "Full access or not. Ask the person, who answers Dew's prompt"
  /// Accepting an installed extension's new permissions (an update's "Allow and turn on"): the same trust step as an
  /// install, so the person's alone too.
  public static let extensionPermissionsRefusal = "only the person gives an extension more access: an agent can't accept "
    + "its new permissions, Full access or not. Ask the person, who answers Dew's prompt"

  /// Why an outside agent's `dew ui key` can't press `shortcuts` in Dew's own windows, nil when it may: a paste (⌘V and
  /// its variants) reads the person's clipboard into a field `dew ui state` then reads back, so it's refused from the
  /// shell and `dew mcp` alike (Edit › Paste is a menu item, not one of Dew's commands).
  public static func uiKeysRefusal(_ shortcuts: [Shortcut], outsideAgent: Bool) -> String? {
    guard outsideAgent, shortcuts.contains(where: DewAgentPolicy.isPaste) else { return nil }
    return "an agent can't paste the person's clipboard into Dew: type the text instead (dew ui type)"
  }

  /// The trust steps an extension takes that only the person accepts.
  public enum ExtensionTrust: Sendable { case install, newPermissions }

  /// Why `step` isn't accepted, nil to go ahead: refused while an outside agent's input is handled
  /// (`AgentInput.outsideAgentActive`), whatever Full access says.
  public static func extensionTrustRefusal(_ step: ExtensionTrust, outsideAgent: Bool) -> String? {
    guard outsideAgent else { return nil }
    switch step {
    case .install: return extensionInstallRefusal
    case .newPermissions: return extensionPermissionsRefusal
    }
  }

  public static let extensionsPagesRefusal = "Dew's extension management page (dew://extensions) and Extensions from folders "
    + "are the person's: an agent can't open, read or act on them, or click in them. Ask the person"

  /// Why an outside agent can't read or act on a page of `site` (`AgentSite.site`), nil when it may be asked about:
  /// files on the Mac, extension management and Extensions from folders. An extension's own pages (`chrome-extension://`)
  /// are a site like any other: asked about, and allowed where the person said so.
  public static func pageRefusal(_ site: String?) -> String? {
    if let refusal = filesRefusal(site) { return refusal }
    return site.flatMap(URL.init(string:)).map(isExtensionsPage) == true ? extensionsPagesRefusal : nil
  }

  /// Whether Dew shows `url` itself, rather than handing it to another Mac app: the web, `about:`, `data:`, `blob:`,
  /// `view-source:`, and Dew's and the engine's own pages (the engine's show Dew's blocked-page card), DevTools and
  /// extension pages included. Not `file:` (`filesRefusal`), nor `mailto:`, `vscode://`, `ssh://` and other apps' links.
  public static func opensInDew(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased() else { return false }
    return ["http", "https", "about", "data", "blob", "view-source", "dew", "chrome", "chrome-extension", "devtools"].contains(scheme)
  }

  /// Why `dew mcp` doesn't open `url` (`opensInDew`), nil when it does: a link that opens another app, or a file. An
  /// agent's shell can `open` such a link itself, so `dew` in one is unchanged.
  public static func otherAppRefusal(_ url: URL) -> String? {
    guard !opensInDew(url) else { return nil }
    if url.scheme?.lowercased() == "file" { return filesRefusal("files") }
    return "through dew mcp an agent opens only web pages, not \(url.scheme ?? "this") links, which open another app"
  }

  /// Why `dew settings set <key>` is refused for anyone, nil when it isn't one of `neverFromDew`.
  public static func settingRefusal(_ key: String) -> String? {
    guard neverFromDew.contains(key.lowercased()) else { return nil }
    let title = key.lowercased() == "command-line" ? agentsSwitchTitle : fullAccessTitle
    let place = key.lowercased() == "command-line" ? switchesPlace : fullAccessPlace
    return "\(title) is changed only in Dew, in \(place): no dew command changes it"
  }

  /// One of Dew's commands that changes a setting (`run`, `press`): everything under `settings.`, and those without the
  /// prefix.
  public static func isSettingCommand(_ id: CommandID) -> Bool {
    id.rawValue.lowercased().hasPrefix("settings.") || settingCommands.contains(id)
  }

  static let settingCommands: Set<CommandID> = [
    .setDefaultBrowser, .changeAdBlocker, .autoHideTopbar, .editAutoSyncPreferences, .toggleNudges,
    .toggleRecordingForAssistant, .turnOffAllTweaks,
  ]
}

/// A page's request to open another Mac app (`mailto:`, `vscode://`…) while a call through `dew mcp` runs, or just after
/// one ended (a click's request can come a beat later): never opened at once, even for an app the person always lets
/// open; Dew asks the person (`TabRuntime.externalProtocol`), and `dew mcp` can't answer that. The
/// person's own click meanwhile asks them too.
@MainActor
public enum OtherAppLinks {
  static var running = 0
  static var lastEnded: Date?
  /// How long after a call ends its page's request still asks.
  public static let grace: TimeInterval = 2

  public static func begin() { running += 1 }
  public static func end(now: Date = Date()) {
    running = max(0, running - 1)
    lastEnded = now
  }
  public static func held(now: Date = Date()) -> Bool {
    running > 0 || lastEnded.map { now.timeIntervalSince($0) < grace } == true
  }
}
