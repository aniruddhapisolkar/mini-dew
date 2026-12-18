import Foundation

extension Commands {
  static var extensions: [CommandDefinition] {
    [
      CommandDefinition(.favoriteExtensionsLauncher, fixedRow: {
        CommandRow(title: "Launch pinned extensions", icon: .symbol("puzzlepiece.extension.fill"), category: .extensions, keywords: "chrome plug-in", priority: .high)
      }) { inv in
        let active = inv.env.activeExtensions
        switch active.count {
        case 0: inv.env.run(.toggleExtensionsManager, keyboardShortcut: inv.keyboardShortcut)
        case 1: inv.env.toggleExtensionPopup(active[0].id)
        default:
          // Old guard checked `.lazySearch` (bug: pressing E again didn't close the launcher); fixed to toggle.
          if inv.modals.modal == .extensionLauncher { inv.modals.dismissCancelled() } else { inv.modals.present(.extensionLauncher, keyboardShortcut: inv.keyboardShortcut) }
        }
      },

      CommandDefinition(.toggleExtensionsManager, fixedRow: {
        CommandRow(title: "Manage extensions", icon: .symbol("puzzlepiece.extension.fill"), category: .extensions, keywords: "chrome plug-in", priority: .medium)
      }) { inv in
        inv.context.toggleSideView(.extensions)
        if !inv.keyboardShortcut, inv.context.chrome.rightPanelShowing { inv.env.shortcutNudge(for: .toggleExtensionsManager) }
      },

      CommandDefinition(.importUnpackedExtension, fixedRow: {
        CommandRow(title: "Install unpacked extensions", icon: .symbol("puzzlepiece.extension.fill"), category: .extensions,
                   keywords: "chrome plug-in custom unpackaged", priority: .high)
      }) { inv in inv.env.importUnpackedExtension() },

      // The other browsers' extensions from folders (`dew://unpacked-extensions`): listed only once an import found some.
      CommandDefinition(.openUnpackedExtensions, persistedID: false, row: { env in
        guard let extensions = env.extensions, extensions.unpackedExtensionsFound > 0 else { return nil }
        let toAdd = extensions.unpackedExtensionsToAdd
        return CommandRow(title: "Extensions from folders", subtitle: toAdd > 0 ? "\(toAdd) to add" : nil, icon: .symbol("folder.fill"),
                          category: .extensions, keywords: "unpacked developer mode load chrome plug-in import", priority: .medium)
      }) { inv in inv.env.extensions?.openUnpackedExtensionsPage() },
    ]
  }

  static var advanced: [CommandDefinition] {
    [
      CommandDefinition(.forceReloadPage, row: { env in
        CommandRow(title: "Force reload page", icon: .symbol("arrow.clockwise"), disabled: env.context.primaryTabID == nil, category: .advanced,
                   keywords: "tab refresh", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.activeTab) else { return }
        inv.context.reload(tabID, ignoringCache: true)
      },

      CommandDefinition(.showInspectorMain, row: { env in
        CommandRow(title: "Show inspector", icon: .symbol("eyeglasses"), disabled: env.context.primaryTabID == nil, category: .advanced,
                   keywords: "developer tools", priority: .low)
      }) { inv in
        guard let tabID = Commands.pageToInspect(inv) else { return }
        inv.context.showDevTools(tabID)
      },

      // Chrome's ⌥⌘J: DevTools with its Console panel in front.
      CommandDefinition(.showConsoleMain, row: { env in
        CommandRow(title: "Show console", icon: .symbol("terminal"), disabled: env.context.primaryTabID == nil, category: .advanced,
                   keywords: "developer tools devtools javascript log errors inspector", priority: .low)
      }) { inv in
        guard let tabID = Commands.pageToInspect(inv) else { return }
        inv.context.showDevToolsConsole(tabID)
      },

      // Picking mode over the page: what the person points at goes to their agent (`dew picked`). No
      // default shortcut: ⇧⌘C is popular web apps' (Figma, Slack, Gmail, Docs), and Chrome's
      // inspect-element key on the Mac, ⌥⌘C, would read as DevTools'. One can be set in Settings › Shortcuts.
      CommandDefinition(.sendToAgent, row: { env in
        CommandRow(title: "Send to agent", subtitle: "Point at something on the page for your agent", icon: .symbol("scope"),
                   disabled: env.context.primaryTabID == nil, category: .advanced,
                   keywords: "pick element select area inspect ai claude codex cursor dew picked", priority: .medium)
      }) { inv in
        guard let tabID = inv.tabID(.activeTab) else { return }
        inv.context.startAgentPick(tabID)
      },

      // Pointing, then the thing is hidden on the site for good (a page tweak).
      CommandDefinition(.hideOnPage, row: { env in
        CommandRow(title: "Hide something on this page", subtitle: "Point at it to hide it on this site", icon: .symbol("eye.slash"),
                   disabled: env.context.primaryTabID == nil, category: .advanced,
                   keywords: "tweak hide remove block zap element annoying banner", priority: .medium)
      }) { inv in
        guard let tabID = inv.tabID(.activeTab) else { return }
        inv.context.startHidePick(tabID)
      },

      CommandDefinition(.toggleFocus, row: { env in
        let chrome = env.context.chrome
        let icon = chrome.rightPanelShowing && chrome.sideView == nil ? "rectangle.lefthalf.inset.fill" : "rectangle.inset.fill"
        return CommandRow(title: "Toggle focus", icon: .symbol(icon), category: .advanced, priority: .low)
      }) { inv in inv.env.toggleFocus() },

      CommandDefinition(.clearTabs, fixedRow: {
        CommandRow(title: "Free active pages", icon: .symbol("bolt.fill"), category: .advanced, keywords: "clear RAM", priority: .low)
      }) { inv in inv.modals.present(.clearTabs, keyboardShortcut: inv.keyboardShortcut) },

      // Each page's, extension's and Dew's own memory and CPU, in a window of its own (Chrome's Task Manager).
      CommandDefinition(.showTaskManager, fixedRow: {
        CommandRow(title: "Task Manager", icon: .symbol("memorychip"), category: .advanced,
                   keywords: "memory cpu ram processes activity monitor resources slow unload end process kill", priority: .medium)
      }) { inv in inv.context.showTaskManager() },

      CommandDefinition(.clearHistory, fixedRow: {
        CommandRow(title: "Clear history", icon: .symbol("trash.circle.fill"), category: .advanced, keywords: "reset", priority: .low)
      }) { inv in
        inv.modals.present(.sensitiveOperation(SensitiveOperation(
          title: "Clear all history?", message: "This action cannot be reversed.", icon: nil,
          buttons: [
            ModalButton(title: "Yes, clear history", style: .mainAction) { [context = inv.context] in context.clearHistory() },
            ModalButton(title: "Cancel", style: .cancelAction) { [modals = inv.modals] in modals.dismiss() },
          ])), keyboardShortcut: inv.keyboardShortcut)
      },

      CommandDefinition(.toggleDownloadsManager, row: { env in
        CommandRow(title: env.context.chrome.sideView == .downloadManager ? "Hide downloads" : "Show downloads", icon: .symbol("arrow.down.circle.fill"),
                   category: .advanced, priority: .low)
      }) { inv in inv.context.toggleSideView(.downloadManager) },

      CommandDefinition(.clearAllCookies, fixedRow: {
        CommandRow(title: "Clear all cookies", icon: .symbol("trash.circle.fill"), category: .advanced, keywords: "reset", priority: .low)
      }) { inv in
        inv.modals.present(.sensitiveOperation(SensitiveOperation(
          title: "Goodbye cookies!", message: "This clears cookies from Personal and every other profile. It can sign you out of websites. If you sync cookies, the clear reaches your other Macs too.", icon: .symbol("trash.circle.fill"),
          buttons: [ModalButton(title: "Clear all cookies", style: .mainAction) { [context = inv.context, modals = inv.modals] in
            modals.dismiss()
            context.clearAllCookies()
          }])),
          keyboardShortcut: inv.keyboardShortcut)
      },

      CommandDefinition(.checkForUpdates, fixedRow: {
        // Keywords: without them "update Dew" and "is there a new version?" find Nightly updates, the channel, not this.
        CommandRow(title: "Check for updates", icon: .symbol("icloud.and.arrow.down"), category: .advanced,
                   keywords: "update now new version latest upgrade", priority: .low)
      }) { inv in inv.context.performBackendAction(.checkForUpdates) },

      CommandDefinition(.mutePages, fixedRow: {
        CommandRow(title: "Mute all pages currently playing audio", icon: .symbol("speaker.slash.fill"), category: .advanced,
                   keywords: "tab mute sound", priority: .low)
      }) { inv in
        for tab in inv.context.tabs where tab.isPlayingAudio && !tab.isAudioMuted { inv.context.setAudioMuted(tab.id, muted: true) }
      },
    ]
  }

  static var help: [CommandDefinition] {
    [
      CommandDefinition(.openFeedbackForm, fixedRow: {
        CommandRow(title: "Report a problem", subtitle: "tell the Dew team what went wrong", icon: .symbol("exclamationmark.bubble.fill"),
                   category: .help, keywords: "feedback send bug broken crash issue fix support customer", priority: .low)
      }) { inv in inv.modals.present(.report(ReportRequest(kind: .problem)), keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.askHowTo, fixedRow: {
        CommandRow(title: "How do I…", subtitle: "ask Dew Agent how to do anything in Dew", icon: .symbol("questionmark.bubble.fill"),
                   category: .help, keywords: "help how to where find setting shortcut ask dew agent question support", priority: .low)
      }) { inv in inv.context.performAIAction(.askHelp, tabID: inv.context.activeTabID) },

      CommandDefinition(.suggestIdea, fixedRow: {
        CommandRow(title: "Suggest an idea", subtitle: "tell the Dew team what you'd like", icon: .symbol("lightbulb.fill"),
                   category: .help, keywords: "feedback feature request wish idea", priority: .low)
      }) { inv in inv.modals.present(.report(ReportRequest(kind: .idea)), keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.reportSlow, fixedRow: {
        CommandRow(title: "Dew is slow right now", subtitle: "catch what Dew is doing, and send it with a report", icon: .symbol("tortoise.fill"),
                   category: .help, keywords: "slow lag laggy hang hung freeze frozen beachball spinning sluggish report problem", priority: .low)
      }) { inv in inv.modals.present(.report(ReportRequest(kind: .problem, slow: true)), keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.showReports, fixedRow: {
        CommandRow(title: "Your reports", subtitle: "what you've sent and the Dew team's answers", icon: .symbol("tray.full.fill"),
                   category: .help, keywords: "feedback problems ideas status answers tickets", priority: .low)
      }) { inv in inv.modals.present(.reports(code: nil), keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.toggleCheatSheet, fixedRow: {
        CommandRow(title: "Shortcuts cheat sheet", icon: .symbol("keyboard"), category: .help, keywords: "keyboard", priority: .low)
      }) { inv in inv.context.toggleSideView(.cheatSheet) },

      CommandDefinition(.restartWalkthrough, fixedRow: {
        CommandRow(title: "Restart walkthrough", icon: .symbol("checklist"), category: .help,
                   keywords: "tutorial help getting started tour onboarding intro", priority: .low)
      }) { inv in inv.context.startWalkthrough() },

      CommandDefinition(.endWalkthrough, fixedRow: {
        CommandRow(title: "End walkthrough", icon: .symbol("checklist"), category: .help, keywords: "tutorial help skip tour", priority: .low)
      }) { inv in inv.context.endWalkthrough() },

      // The keyboard's way to a hint's "Got it!" (a hint never takes the keyboard, so it has no key of its own).
      CommandDefinition(.hideTip, row: { env in
        CommandRow(title: "Hide tip", icon: .symbol("lightbulb.slash"), disabled: !env.context.isShowingTip, category: .help,
                   keywords: "hint nudge got it dismiss close", priority: .low)
      }) { inv in inv.context.hideTip() },

      CommandDefinition(.showHelp, fixedRow: {
        CommandRow(title: "Show help", icon: .symbol("questionmark"), category: .help, keywords: "problem how can’t", priority: .low)
      }) { inv in
        inv.modals.present(.help, keyboardShortcut: inv.keyboardShortcut)
        inv.env.hints.signal(.helpOpened)
      },

      // Only in a build with notes to show, as the app menu's What's New is.
      CommandDefinition(.showWhatsNew, row: { env in
        guard env.context.hasWhatsNew else { return nil }
        return CommandRow(title: "What's New", subtitle: "the notes of recent updates", icon: .symbol("sparkles"), category: .help,
                          keywords: "whats release notes changes changelog updates features latest version", priority: .low)
      }) { inv in inv.context.showWhatsNew() },
    ]
  }

  static let migrationBrowsers = "Safari Chrome Brave Arc Firefox Opera Sidekick Vivaldi Edge Ardia"

  static var migration: [CommandDefinition] {
    func importCommand(_ id: CommandID, _ title: String, icon: String, keywords: String, modal: Modal, subtitle: String? = nil) -> CommandDefinition {
      CommandDefinition(id, fixedRow: {
        CommandRow(title: title, subtitle: subtitle, icon: .symbol(icon), category: .migration, keywords: keywords, priority: .low)
      }) { inv in inv.modals.present(modal, keyboardShortcut: inv.keyboardShortcut) }
    }
    return [
      importCommand(.migrateBrowser, "Import from another browser", icon: "arrow.triangle.2.circlepath.circle.fill", keywords: migrationBrowsers,
                    modal: .syncBrowserView(importTypes: nil), subtitle: "to bring over everything from your old browser"),
      importCommand(.importBookmarks, "Import bookmarks", icon: "bookmark", keywords: "\(migrationBrowsers) migrate shelves", modal: .syncBrowserView(importTypes: [.bookmarks])),
      importCommand(.importCookies, "Import cookies", icon: "line.3.crossed.swirl.circle.fill", keywords: "\(migrationBrowsers) migrate", modal: .syncBrowserView(importTypes: [.cookies])),
      importCommand(.importPasswords, "Import passwords", icon: "key.fill", keywords: "\(migrationBrowsers) migrate", modal: .importView(.passwords)),
      importCommand(.importHistory, "Import history", icon: "clock.arrow.circlepath", keywords: "\(migrationBrowsers) migrate", modal: .syncBrowserView(importTypes: [.history])),
      importCommand(.importExtensions, "Import extensions", icon: "puzzlepiece.extension.fill", keywords: "\(migrationBrowsers) migrate", modal: .syncBrowserView(importTypes: [.extensions])),
      importCommand(.importPages, "Import pages", icon: "macwindow", keywords: "\(migrationBrowsers) migrate tabs", modal: .syncBrowserView(importTypes: [.session])),
      CommandDefinition(.resetAccount, persistedID: false, fixedRow: {
        CommandRow(title: "Reset account", icon: .symbol("sun.and.horizon.fill"), category: .migration, keywords: "clear restart delete fresh", priority: .low)
      }) { inv in
        // Reset account's own dialog (`AlertCatalog.resetAccount`), as Settings shows it: the app knows the key.
        inv.context.performBackendAction(.resetAccount)
      },
    ]
  }

  static var passwords: [CommandDefinition] {
    [
      CommandDefinition(.openPasswordManager, fixedRow: {
        CommandRow(title: "Show password manager", icon: .symbol("key.fill"), category: .passwordsCredentials, keywords: "autofill", priority: .medium)
      }) { inv in
        if let id = inv.env.extensions?.defaultPasswordManagerExtensionID {
          inv.env.toggleExtensionPopup(id)
        } else {
          inv.env.autofillSection = .passwords
          inv.modals.present(.accountPreferences(.passwordManager), keyboardShortcut: inv.keyboardShortcut)
        }
      },

      CommandDefinition(.viewDewPasswords, fixedRow: {
        CommandRow(title: "View Dew Keychain passwords", subtitle: "(Dew)", icon: .symbol("key.icloud.fill"), category: .passwordsCredentials,
                   keywords: "password manager autofill", priority: .medium)
      }) { inv in
        inv.env.autofillSection = .passwords
        inv.modals.present(.accountPreferences(.passwordManager), keyboardShortcut: inv.keyboardShortcut)
      },

      CommandDefinition(.viewSavedAddresses, fixedRow: {
        CommandRow(title: "Show saved addresses", icon: .symbol("house.fill"), category: .passwordsCredentials,
                   keywords: "autofill address contact shipping billing phone email", priority: .low)
      }) { inv in
        inv.env.autofillSection = .addresses
        inv.modals.present(.accountPreferences(.passwordManager), keyboardShortcut: inv.keyboardShortcut)
      },

      CommandDefinition(.addNewCreditCard, fixedRow: {
        CommandRow(title: "Add new card details", icon: .symbol("creditcard.fill"), category: .passwordsCredentials,
                   keywords: "credit debit payment autofill", priority: .low)
      }) { inv in inv.modals.present(.addNewCreditCard, keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.viewCardCredentials, fixedRow: {
        CommandRow(title: "View card details", icon: .symbol("creditcard.and.123"), category: .passwordsCredentials,
                   keywords: "credit debit payment modify autofill", priority: .low)
      }) { inv in inv.modals.present(.viewCardCredentials(action: .copy), keyboardShortcut: inv.keyboardShortcut) },
    ]
  }

  static var settings: [CommandDefinition] {
    [
      CommandDefinition(.accountPreferences, fixedRow: {
        CommandRow(title: "Settings", icon: .symbol("gearshape.fill"), category: .settingsPrivacy,
                   keywords: "settings preferences customize shortcuts credits account", priority: .low)
      }) { inv in
        if case .accountPreferences = inv.modals.modal { inv.modals.dismissCancelled() } else { inv.modals.present(.accountPreferences(nil), keyboardShortcut: inv.keyboardShortcut) }
      },

      CommandDefinition(.setDefaultBrowser, fixedRow: {
        CommandRow(title: "Set Dew as default browser", icon: .symbol("star.fill"), category: .settingsPrivacy, keywords: "settings preferences", priority: .low)
      }) { inv in
        let context = inv.context
        Task { @MainActor in _ = await context.makeDefaultBrowser() }
      },

      CommandDefinition(.showWebsiteSettings, fixedRow: {
        CommandRow(title: "Website settings", icon: .symbol("doc.badge.gearshape.fill"), category: .settingsPrivacy, keywords: "settings preferences", priority: .low)
      }) { inv in inv.modals.present(.preferencesList(), keyboardShortcut: inv.keyboardShortcut) },

      // No priority, so the commands it's named like keep leading: the cheat sheet for "shortcuts", Dew Settings for
      // "settings".
      CommandDefinition(.showShortcutsSettings, fixedRow: {
        CommandRow(title: "Shortcuts settings", subtitle: "change the keys of any command", icon: .symbol("keyboard"), category: .settingsPrivacy,
                   keywords: "preferences keyboard keys hotkeys remap change customize bindings")
      }) { inv in inv.modals.present(.accountPreferences(.shortcuts), keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.showSiteSearchSettings, fixedRow: {
        CommandRow(title: "Site Search settings", subtitle: "keywords that search one site", icon: .symbol("text.magnifyingglass"),
                   category: .settingsPrivacy, keywords: "preferences keyword keywords shortcuts engines custom tab", priority: .low)
      }) { inv in inv.modals.present(.accountPreferences(.siteSearch), keyboardShortcut: inv.keyboardShortcut) },

      // Both shown once there's a tweak.
      CommandDefinition(.showTweaks, row: { env in
        guard let library = env.context.tweakLibrary, !library.tweaks.isEmpty else { return nil }
        return CommandRow(title: "Tweaks", subtitle: "\(library.tweaks.count) \("tweak".pluralize(count: library.tweaks.count))",
                          icon: PreferencesCategory.tweaks.icon, category: .settingsPrivacy, keywords: "settings tweaks customize personalize", priority: .low)
      }) { inv in inv.modals.present(.accountPreferences(.tweaks), keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.turnOffAllTweaks, row: { env in
        guard let library = env.context.tweakLibrary, !library.tweaks.isEmpty else { return nil }
        return CommandRow(title: library.tweaksAllOff ? "Turn tweaks back on" : "Turn off all tweaks", icon: .symbol("wand.and.stars.inverse"),
                          category: .settingsPrivacy, keywords: "settings tweaks disable pause stop", priority: .low)
      }) { inv in
        guard let library = inv.context.tweakLibrary, !library.tweaks.isEmpty else { return }
        library.setAllTweaksOff(!library.tweaksAllOff)
      },

      CommandDefinition(.changePasswordManager, fixedRow: {
        CommandRow(title: "Change password manager", icon: .symbol("key.fill"), category: .passwordsCredentials,
                   keywords: "set default icloud autofill", priority: .low)
      }) { inv in inv.modals.present(.chooseDefaultPasswordManager(source: .commandLine), keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.changeAdBlocker, fixedRow: {
        CommandRow(title: "Change ad blocker", icon: .symbol("shield.checkerboard"), category: .settingsPrivacy, keywords: "set default adblock ublock", priority: .low)
      }) { inv in inv.modals.present(.chooseDefaultAdBlocker(source: .commandLine), keyboardShortcut: inv.keyboardShortcut) },

      // Not with the sidebar at the top, where the top bar goes with the sidebar (`SidebarPlacement.topBarHidesWithSidebar`).
      CommandDefinition(.autoHideTopbar, row: { env in
        env.context.sidebarPlacement.topBarHidesWithSidebar || env.context.sidebarAddressSelected ? nil : CommandRow(title: "Always show top bar", subtitle: env.context.boolPreference(.enableAutoHideTopbar) ? "Off" : "On",
                   icon: .symbol("menubar.arrow.up.rectangle"), category: .settingsPrivacy,
                   keywords: "settings preferences topbar top bar hide remove auto hide", priority: .low)
      }) { inv in inv.context.setBoolPreference(.enableAutoHideTopbar, !inv.context.boolPreference(.enableAutoHideTopbar)) },

      preferenceToggle(.toggleAutomaticPageSuspension, "Automatic Page Suspension", icon: "moon.zzz", pref: .enableAutomaticPageSuspension,
                       newFeature: true, keywords: "free active preferences ram speed tab suspend sleep hibernate"),

      CommandDefinition(.editAutoSyncPreferences, row: { env in
        let autoSync = env.backend?.sync?.autoSync ?? []
        return CommandRow(title: "Auto-sync preferences", subtitle: autoSync.isEmpty ? "off" : autoSync.asStringsArray.joined(separator: ", "),
                          rightText: "Pro feature ⚡️", icon: .symbol("arrow.clockwise.icloud.fill"),
                          category: .settingsPrivacy, keywords: "settings preferences", priority: .low)
      }) { inv in inv.modals.present(.autoSyncPreferences, keyboardShortcut: inv.keyboardShortcut) },

      // Only once the account's history is sealed: the page that makes the code, or takes it on a Mac that waits for it.
      CommandDefinition(.recoveryCode, row: { env in
        guard let live = env.backend?.sync?.live, live.accountKeyID != nil else { return nil }
        let subtitle = live.needsHistoryKey ? "enter yours to read your synced data here"
          : live.recoveryMade == nil ? "not made yet" : "made"
        return CommandRow(title: "Recovery code", subtitle: subtitle, icon: .symbol("key.fill"), category: .settingsPrivacy,
                          keywords: "sync history encrypted encryption key lost new mac recover", priority: .low)
      }) { inv in inv.context.openRecoveryCodePage() },

      CommandDefinition(.showAccountInformation, fixedRow: {
        CommandRow(title: "Account information", icon: .symbol("person.crop.square.filled.and.at.rectangle.fill"), category: .settingsPrivacy,
                   keywords: "settings preferences profile membership manage subscription plan payment card", priority: .low)
      }) { inv in inv.modals.present(.profileView, keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.notificationSettings, persistedID: false, row: { env in
        CommandRow(title: "Notification settings", subtitle: env.context.notificationSetting.title.lowercased(), icon: .symbol("bell.circle.fill"),
                   category: .settingsPrivacy, keywords: "settings preferences alerts", priority: .low)
      }) { inv in inv.modals.present(.changeNotificationSetting, keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.changeColorScheme, persistedID: false, row: { env in
        CommandRow(title: "Change color scheme", subtitle: env.context.colorScheme.rawValue.lowercased(), icon: .symbol("sparkles"),
                   category: .settingsPrivacy, keywords: "settings preferences light dark system magic custom personal mode edit", priority: .low)
      }) { inv in
        // In incognito the picker says why the theme can't change there.
        if inv.context.themeLockedByIncognito { inv.context.showThemePicker(); return }
        inv.modals.present(.changePreferredColorScheme, keyboardShortcut: inv.keyboardShortcut)
      },

      // The theme picker, on Magic's HSLuv rails; switches to the Custom theme.
      CommandDefinition(.editTheme, persistedID: false, row: { env in
        CommandRow(title: "Edit theme", subtitle: env.context.colorScheme == .custom ? "your colors" : nil, icon: .symbol("paintpalette.fill"),
                   category: .settingsPrivacy, keywords: "settings preferences theme colour color custom gradient picker personalize appearance",
                   priority: .low)
      }) { inv in inv.context.showThemePicker() },

      CommandDefinition(.changeSearchEngine, persistedID: false, row: { env in
        CommandRow(title: "Change search engine", subtitle: env.settings.settings.preferredSearchEngine.name, icon: .symbol("magnifyingglass.circle.fill"),
                   category: .settingsPrivacy, keywords: "settings preferences", priority: .low)
      }) { inv in inv.modals.present(.changeSearchEngine, keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.manageWebsiteData, persistedID: false, fixedRow: {
        CommandRow(title: "Manage website data", icon: .symbol("magnifyingglass.circle.fill"), category: .settingsPrivacy,
                   keywords: "settings preferences cache cookies database clear storage", priority: .low)
      }) { inv in inv.modals.present(.accountPreferences(.websiteSettings(.manageWebsiteData)), keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.toggleThirdPartyCookies, persistedID: false, row: { env in
        let allowing = env.context.boolPreference(.allowThirdPartyCookies)
        return CommandRow(title: "\(allowing ? "Block" : "Allow") third-party cookies", subtitle: "currently \(allowing ? "allowing" : "blocking")",
                          icon: .symbol("line.3.crossed.swirl.circle.fill"), category: .settingsPrivacy, keywords: "settings preferences", priority: .low)
      }) { inv in
        // Applies at once (Chrome's cookie_controls_mode is live): no restart to ask for.
        inv.context.setBoolPreference(.allowThirdPartyCookies, !inv.context.boolPreference(.allowThirdPartyCookies))
      },

      CommandDefinition(.toggleQuitProtection, persistedID: false, row: { env in
        CommandRow(title: "Turn \(env.settings.settings.blockAccidentalQuitProtection ? "on" : "off") accidental quit protection (⌘Q)",
                   icon: .symbol("hand.wave.fill"), category: .advanced, keywords: "cmd preferences", priority: .low)
      }) { inv in inv.env.settings.settings.blockAccidentalQuitProtection.toggle() },

      preferenceToggle(.toggleShowLinksOnHover, "Preview URL when hovering Links", icon: "link", pref: .showLinksOnHover, category: .advanced,
                       keywords: "cmd preferences"),

      CommandDefinition(.openPrivacyPolicy, fixedRow: {
        CommandRow(title: "Privacy policy", icon: .symbol("newspaper"), category: .settingsPrivacy, keywords: "settings", priority: .low)
      }) { inv in inv.context.createTab(url: DewURLs.privacyPolicy, options: TabOpenOptions()) },

      // Dew's Acknowledgements page (`dew://acknowledgements`): the licenses of what ships with Dew, and the currency
      // rates' sources. Also in the Dew menu, under About Dew.
      CommandDefinition(.openAcknowledgements, fixedRow: {
        CommandRow(title: "Acknowledgements", icon: .symbol("text.page"), category: .settingsPrivacy,
                   keywords: "licences licenses open source credits third party legal notices copyright currency rates sources",
                   priority: .low)
      }) { inv in inv.context.openDewPage(.acknowledgements) },

      CommandDefinition(.logOut, fixedRow: {
        CommandRow(title: "Log out", icon: .symbol("lock.circle.fill"), category: .settingsPrivacy, keywords: "settings preferences logout", priority: .low)
      }) { inv in inv.context.performBackendAction(.logOut) },

      // Only while signed out (the backend's account is observable, so the row updates).
      CommandDefinition(.signIn, row: { env in
        guard let backend = env.backend, !backend.account.isSignedIn else { return nil }
        return CommandRow(title: "Sign in to Dew", subtitle: "sync your session, use Dew Agent", icon: .symbol("person.crop.circle.badge.plus"),
                          category: .settingsPrivacy, keywords: "log in login account sync dew agent cloud", priority: .low)
      }) { inv in
        inv.env.backend?.signInAsk = nil  // a plain sign-in: no feature's reason from before
        inv.modals.present(.signIn, keyboardShortcut: inv.keyboardShortcut)
      },

      CommandDefinition(.toggleNudges, row: { env in
        CommandRow(title: "\(env.context.boolPreference(.enableNudges) ? "Disable" : "Enable") tips", icon: .symbol("note.text"), category: .settingsPrivacy,
                   keywords: "settings preferences nudges notifications hints tips", priority: .low)
      }) { inv in inv.context.setBoolPreference(.enableNudges, !inv.context.boolPreference(.enableNudges)) },

      CommandDefinition(.resetNudges, fixedRow: {
        CommandRow(title: "Reset tips", icon: .symbol("note.text"), category: .settingsPrivacy,
                   keywords: "settings preferences nudges notifications hints tips", priority: .low)
      }) { inv in inv.context.performBackendAction(.resetNudges) },
    ]
  }

  static func preferenceToggle(_ id: CommandID, _ title: String, icon: String, pref: AppPreference, category: CommandCategory = .advanced,
                               newFeature: Bool = false, keywords: String) -> CommandDefinition {
    CommandDefinition(id, persistedID: false, row: { env in
      CommandRow(title: title, subtitle: env.context.boolPreference(pref) ? "on" : "off", icon: .symbol(icon), newFeature: newFeature,
                 category: category, keywords: keywords, priority: .low)
    }) { inv in inv.context.setBoolPreference(pref, !inv.context.boolPreference(pref)) }
  }

  static var newDocs: [CommandDefinition] {
    var list: [CommandDefinition] = [
      CommandDefinition(.newDocsCreateWorkspace, row: { env in
        CommandRow(title: "New workspace", icon: .symbol("plus.rectangle.on.folder"), category: .webAppActions, keywords: "new create document dew",
                   fixedShortcut: env.shortcuts.hintShortcut(for: .createWorkspace))
      }) { inv in inv.env.run(.createWorkspace, keyboardShortcut: inv.keyboardShortcut) },

      CommandDefinition(.newDocsCreateEmptyPage, fixedRow: {
        CommandRow(title: "New empty page", icon: .symbol("doc"), category: .webAppActions, keywords: "new create document dew tab")
      }) { inv in inv.context.createTab(url: URL(string: "about:blank")!, options: TabOpenOptions()) },
    ]
    for inSide in [false, true] {
      for command in QuickCreateCommand.allCases {
        list.append(CommandDefinition(.quickCreate(command, inSide: inSide), persistedID: false, fixedRow: {
          CommandRow(title: command.commandTitle, subtitle: inSide ? "in a Side Page" : nil, icon: command.icon,
                     newFeature: inSide ? false : command.newFeature, shiftOption: inSide, category: .webAppActions,
                     keywords: (["new create document", command.category.rawValue] + [command.extraKeywords].compactMap { $0 })
                       .joined(separator: " "))
        }) { inv in inv.context.createTab(url: command.url, options: TabOpenOptions(inSide: inSide)) })
      }
    }
    list.append(CommandDefinition(.lazySearchNewDocs, fixedRow: {
      CommandRow(title: "Show quick actions", icon: .symbol("magnifyingglass"), category: .advanced, priority: .high)
    }) { inv in
      if inv.env.toggleNewPagesOwnSearch(.mode(.newDocs), keyboardShortcut: inv.keyboardShortcut) { return }
      if inv.env.floatingLazySearchShown {
        inv.modals.dismissCancelled()
      } else {
        inv.modals.present(.lazySearch(LazySearchRequest(filter: .newDocs)), keyboardShortcut: inv.keyboardShortcut)
      }
    })
    return list
  }

  /// Shortcut-only commands that still appear in Settings › Shortcuts so every key can be edited and reset without
  /// cluttering the command bar.
  struct ShortcutSettingsEntry: Sendable {
    let id: CommandID
    let title: String
    let subtitle: String?
    let icon: String
    let category: CommandCategory
    let keywords: String
  }

  static let shortcutSettingsOnly: [ShortcutSettingsEntry] = {
    var entries: [ShortcutSettingsEntry] = []
    for index in 0..<9 {
      entries.append(ShortcutSettingsEntry(id: .goToWorkspace(index), title: "Go to workspace \(index + 1)", subtitle: nil,
                                           icon: "square.grid.2x2", category: .workspaces, keywords: "workspace switch number \(index + 1)"))
    }
    entries.append(ShortcutSettingsEntry(id: .moveWorkspaceUp, title: "Move workspace up", subtitle: nil,
                                         icon: "arrow.up.to.line.alt", category: .workspaces, keywords: "reorder workspace up"))
    entries.append(ShortcutSettingsEntry(id: .moveWorkspaceDown, title: "Move workspace down", subtitle: nil,
                                         icon: "arrow.down.to.line.alt", category: .workspaces, keywords: "reorder workspace down"))
    entries.append(ShortcutSettingsEntry(id: .newPageInSide, title: "New side page", subtitle: "open a new page in split screen",
                                         icon: "magnifyingglass", category: .lazySearch, keywords: "new tab split screen side page"))
    entries.append(ShortcutSettingsEntry(id: .editActivePageLink, title: "Edit active page link", subtitle: "search or type a URL in the active pane",
                                         icon: "magnifyingglass", category: .lazySearch, keywords: "address bar url edit link active"))
    entries.append(ShortcutSettingsEntry(id: .doneActivePage, title: "Mark active page as done", subtitle: "close the page in the active pane",
                                         icon: "checkmark.circle", category: .pages, keywords: "close tab done active page"))
    entries.append(ShortcutSettingsEntry(id: .togglePinPage, title: "Pin or unpin page", subtitle: "toggle pin on the active page",
                                         icon: "dew.pin.fill", category: .customization, keywords: "pin pinned unpin tab lock unlock locked toggle"))
    for index in 0..<9 {
      entries.append(ShortcutSettingsEntry(id: .goToPage(index), title: "Go to page \(index + 1)",
                                           subtitle: index == 8 ? "last page in the workspace" : nil,
                                           icon: "doc", category: .navigation, keywords: "tab page switch number \(index + 1)"))
    }
    entries.append(ShortcutSettingsEntry(id: .nextPageInActive, title: "Next page (active pane)", subtitle: nil,
                                         icon: "arrow.down", category: .navigation, keywords: "next tab switch active pane"))
    entries.append(ShortcutSettingsEntry(id: .previousPageInActive, title: "Previous page (active pane)", subtitle: nil,
                                         icon: "arrow.up", category: .navigation, keywords: "previous tab switch active pane"))
    entries.append(ShortcutSettingsEntry(id: .goBackInActive, title: "Go back (active page)", subtitle: nil,
                                         icon: "chevron.left", category: .webNavigation, keywords: "back history navigate active"))
    entries.append(ShortcutSettingsEntry(id: .goForwardInActive, title: "Go forward (active page)", subtitle: nil,
                                         icon: "chevron.right", category: .webNavigation, keywords: "forward history navigate active"))
    entries.append(ShortcutSettingsEntry(id: .windowFullscreen, title: "Full screen", subtitle: nil,
                                         icon: "arrow.up.left.and.arrow.down.right", category: .navigation, keywords: "fullscreen enter exit window"))
    entries.append(ShortcutSettingsEntry(id: .zoomTextIn, title: "Zoom text in", subtitle: nil,
                                         icon: "plus.magnifyingglass", category: .webNavigation, keywords: "text font size bigger larger"))
    entries.append(ShortcutSettingsEntry(id: .zoomTextOut, title: "Zoom text out", subtitle: nil,
                                         icon: "minus.magnifyingglass", category: .webNavigation, keywords: "text font size smaller"))
    for index in 0..<BrowserLibrary.favoriteCeiling {
      entries.append(ShortcutSettingsEntry(id: .goToFavorite(index), title: "Go to favorite \(index + 1)", subtitle: nil,
                                           icon: "star", category: .pages, keywords: "favorite favourite star applet app dock \(index + 1)"))
    }
    entries.append(ShortcutSettingsEntry(id: .closePeek, title: "Close Peek or pop-up", subtitle: "while previewing a link or sign-in pop-up",
                                         icon: "xmark", category: .pages, keywords: "peek popup close"))
    entries.append(ShortcutSettingsEntry(id: .keepPopupAsPage, title: "Keep Peek as page", subtitle: "open the peeked link as a page",
                                         icon: "arrow.up.right.square", category: .pages, keywords: "peek popup open tab keep"))
    return entries
  }()

  /// What Preferences › Shortcuts calls a command without a row when its keys clash: the page you're on's
  /// (`DefaultShortcuts.activePageTwins`) go by their main-page twin's title (`rowTitles`), the rest by a short name.
  static func shortcutOnlyName(_ id: CommandID, rowTitles: [CommandID: String]) -> String? {
    if let twin = DefaultShortcuts.activePageTwins.first(where: { $0.value == id })?.key, let title = rowTitles[twin] { return title }
    if let entry = shortcutSettingsOnly.first(where: { $0.id == id }) { return entry.title }
    switch id {
    case .goToFirstPage: return "Go to first page"
    case .goToLastPage: return "Go to last page"
    case .showEmojiPicker: return "Emoji & Symbols"
    case .pasteAndMatchStyle: return "Paste and match style"
    default: return nil
    }
  }

  /// Commands without a command-bar row.
  static var shortcutOnly: [CommandDefinition] {
    var list: [CommandDefinition] = []
    for index in 0..<9 {
      list.append(CommandDefinition(.goToWorkspace(index)) { inv in
        let numbered = inv.context.numberedWorkspaceIDs
        guard index < numbered.count else { return }
        // Quick's number is Q: picking Quick opens Lazy Search, as its keyboard shortcut does.
        if numbered[index] == Workspace.quickWorkspaceId {
          inv.env.run(.goToQuick)
          return
        }
        inv.context.goToWorkspace(numbered[index], opensNewPage: !inv.isAutomated)
      })
    }
    for index in 0..<9 {
      list.append(CommandDefinition(.goToPage(index)) { inv in
        guard let ws = inv.context.currentWorkspaceID else { return }
        let inSide = inv.context.focusedArea == .secondary && inv.context.chrome.rightPanelShowing && inv.context.secondaryTabID != nil
        let pages = inv.context.visiblePageIDs(inWorkspace: ws, side: inSide)
        guard !pages.isEmpty else { return }
        let target = index == 8 ? pages.last : (index < pages.count ? pages[index] : nil)
        if let target { inv.context.goToTab(target) }
      })
    }
    list += goToFavorites
    list += [
      CommandDefinition(.newPageInSide) { inv in inv.env.newPageCommand(inSide: true) },
      CommandDefinition(.togglePinPage) { inv in
        inv.withSelectionTarget(.activeTab) { target in
          switch target {
          case .selection(let ids):
            let allPinned = ids.allSatisfy { inv.context.tab($0)?.isPinned == true }
            if !allPinned && inv.context.currentWorkspace?.isQuick == true { return }
            inv.context.setTabPinned(ids, pinned: !allPinned)
          case .tab(let id):
            guard let tab = inv.context.tab(id) else { return }
            if !tab.isPinned && (inv.context.currentWorkspace?.isQuick == true || !tab.canPin) { return }
            inv.context.setTabPinned([id], pinned: !tab.isPinned)
          }
        }
      },
      CommandDefinition(.moveWorkspaceUp) { inv in
        guard let id = inv.context.currentWorkspaceID else { return }
        inv.context.moveWorkspaceUp(id)
      },
      CommandDefinition(.moveWorkspaceDown) { inv in
        guard let id = inv.context.currentWorkspaceID else { return }
        inv.context.moveWorkspaceDown(id)
      },
      CommandDefinition(.zoomTextIn) { inv in if let id = inv.tabID(.activeTab) { inv.context.zoom(id, .textIn) } },
      CommandDefinition(.zoomTextOut) { inv in if let id = inv.tabID(.activeTab) { inv.context.zoom(id, .textOut) } },
      CommandDefinition(.windowFullscreen) { inv in inv.context.toggleFullScreen() },
      CommandDefinition(.goForwardInActive) { inv in if let id = inv.tabID(.activeTab) { inv.context.goForward(id) } },
      CommandDefinition(.goBackInActive) { inv in if let id = inv.tabID(.activeTab) { inv.context.goBack(id) } },
      CommandDefinition(.nextPageInActive) { inv in
        guard let id = inv.tabID(.activeTab) else { return }
        inv.context.goToNextTab(primary: inv.context.tab(id)?.isInSideView != true)
      },
      CommandDefinition(.previousPageInActive) { inv in
        guard let id = inv.tabID(.activeTab) else { return }
        inv.context.goToPreviousTab(primary: inv.context.tab(id)?.isInSideView != true)
      },
      CommandDefinition(.doneActivePage) { inv in
        var marked = false
        inv.withSelectionTarget(.activeTab) { target in marked = true; inv.env.markDone(target, source: inv.source) }
        // ⌘W with nothing to mark done, on a workspace with no pages, closes its window while another browser window
        // stays open. Not a held ⌘W's repeats: they'd go on to the other window's pages.
        guard !marked, inv.keyboardShortcut, !inv.isRepeat, inv.target == nil, inv.modals.modal == nil,
              inv.context.hasOtherBrowserWindow, let workspace = inv.context.currentWorkspaceID,
              inv.context.tabFlags(inWorkspace: workspace).isEmpty else { return }
        inv.context.closeWindow()
      },
      CommandDefinition(.editActivePageLink) { inv in if let id = inv.tabID(.activeTab) { inv.env.editTabURL(id, keyboardShortcut: inv.keyboardShortcut) } },
      CommandDefinition(.goToFirstPage) { inv in
        guard let ws = inv.context.currentWorkspaceID, let first = inv.context.tabs(inWorkspace: ws).first(where: { !$0.isInSideView }) else { return }
        inv.context.goToTab(first.id)
      },
      CommandDefinition(.goToLastPage) { inv in
        guard let ws = inv.context.currentWorkspaceID, let last = inv.context.tabs(inWorkspace: ws).last(where: { !$0.isInSideView }) else { return }
        inv.context.goToTab(last.id)
      },
      CommandDefinition(.showEmojiPicker, global: true) { _ in
        guard let responder = NSAppKeyWindowResponder.current else { return }
        NSAppKeyWindowResponder.orderFrontCharacterPalette(responder)
      },
      CommandDefinition(.pasteAndMatchStyle, global: true) { _ in NSAppKeyWindowResponder.pasteAndMatchStyle() },
      CommandDefinition(.closePopup) { inv in
        if case .sensitiveOperation(let operation) = inv.modals.modal, operation.title == "Close pop-up?" {
          operation.buttons.last?.action()
        }
        guard let popupID = inv.env.presentedPopupID else { return }
        if inv.modals.modal?.isPopup == true { inv.modals.dismiss() }
        inv.context.handlePopup(popupID, action: .close)
      },
      CommandDefinition(.sendPopupToSideView) { inv in
        guard let popupID = inv.env.presentedPopupID else { return }
        if inv.modals.modal?.isPopup == true { inv.modals.dismiss() }
        inv.context.handlePopup(popupID, action: .sendToSplitScreen)
      },
      CommandDefinition(.sendPopupToMiniWindow) { inv in
        guard let popupID = inv.env.presentedPopupID else { return }
        if inv.modals.modal?.isPopup == true { inv.modals.dismiss() }
        inv.context.handlePopup(popupID, action: .sendToMiniWindow)
      },
      CommandDefinition(.keepPopupAsPage) { inv in
        guard inv.context.popupModalIsPeek, let popupID = inv.context.popupModalTabID else { return }
        inv.context.handlePopup(popupID, action: .keepAsPage)
      },
      CommandDefinition(.closePeek) { inv in
        guard let popupID = inv.env.presentedPopupID else { return }
        if inv.context.popupModalIsPeek {
          inv.context.handlePopup(popupID, action: .close)
        } else if inv.env.shortcuts.mappingMode == .classic {
          inv.env.run(.closePopup, keyboardShortcut: inv.keyboardShortcut)
        }
      },
      // The page has the key first, as Find in page: one with a find of its own (a doc, a sheet) keeps it.
      CommandDefinition(.findInPeek, layerBehind: true) { inv in
        guard inv.context.popupModalIsPeek else { return }
        inv.context.startFindInPeek()
      },
      CommandDefinition(.zoomResetInPeek, layerBehind: true) { inv in
        guard inv.context.popupModalIsPeek, let id = inv.context.popupModalTabID else { return }
        inv.context.zoom(id, .reset)
      },
      // Copy page link's key over a Peek: the Peek's page, not the one under it. A sign-in pop-up's address isn't copied.
      CommandDefinition(.copyLinkInPeek) { inv in
        guard inv.context.popupModalIsPeek else { return }
        inv.env.copyPeekLink()
      },
    ]
    return list
  }
}

public extension CommandEnvironment {
  /// The popup shown in the popup modal.
  var presentedPopupID: UUID? {
    if case .popup(let id) = modals.modal { return id }
    return context.popupModalTabID
  }

  /// ⌘; cycles keyboard focus main ↔ split.
  func toggleFocus() {
    let ctx = context
    let target = ctx.focusedArea.nextFocus(includePrimary: ctx.primaryTabID != nil,
                                           includeSecondary: ctx.chrome.rightPanelShowing && ctx.secondaryTabID != nil)
    guard target != ctx.focusedArea else { return }
    ctx.setKeyboardFocus(target)
  }
}
