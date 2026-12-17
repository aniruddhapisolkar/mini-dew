import Foundation

public enum DewURLs {
  public static let privacyPolicy = URL(string: "https://dewbrowser.com/privacy")!
}

extension Commands {
  static var workspaces: [CommandDefinition] {
    [
      CommandDefinition(.createWorkspace, fixedRow: {
        CommandRow(title: "Create workspace", subtitle: "group your pages by project", icon: .symbol("plus.rectangle.on.folder"),
                   category: .workspaces, keywords: "new workspace group", priority: .high)
      }) { inv in
        guard let id = inv.context.createWorkspace(title: "", icon: "", isPrivate: false, switchTo: true) else { return }
        inv.context.startEditingWorkspace(id, attribute: .title)
      },

      // Q opens Quick, the one shared workspace for pages that don't have a home yet, with a New Page and its own search
      // (as ⌘T's: never a Lazy Search over the New Page); picking Quick by hand runs it too. Esc stays in Quick on its
      // last page, or closes an emptied Quick back where the window was (`BrowserActions.discardNewPage`).
      CommandDefinition(.goToQuick, fixedRow: {
        CommandRow(title: Workspace.quickTitle, subtitle: "pages that don't have a home yet", icon: .symbol("bolt.fill"),
                   category: .workspaces, keywords: "junk drawer quick inbox scratchpad new page search", priority: .medium)
      }) { inv in
        // Already up on Quick's New Page (Quick picked again from its tile): it stays, with what's typed in it (a
        // present would make a new one, `ModalCenter.present`).
        // Only the main New Page's search Q presents: not ⌥⌘N's floating one, a Side one, one prefilled or filtered, one
        // editing a page's address, or one in a mini-window.
        if case .lazySearch(let request) = inv.env.modals.modal, request.createLastTab, request.modifiers == nil,
           request.filter == nil, request.text == nil, request.tabID == nil, !request.opensInMiniWindow,
           !inv.env.modals.showingInMiniWindow, inv.context.currentWorkspace?.isQuick == true,
           let shown = inv.context.primaryTabID, inv.context.tab(shown)?.isFreshNewPage == true,
           request.newPageID.map({ $0 == shown }) ?? true { return }
        guard inv.context.openQuick() != nil else { return }
        // A New Page's bar, as ⌘T asks for: the page's own search where it can show (`CommandEnvironment.showsOwnSearch`),
        // the tour's too.
        inv.env.presentLazySearch(createLastTab: true)
      },

      // Quick's and Agents' names, icons and settings are Dew's: the person can't rename them.
      CommandDefinition(.editWorkspaceTitle, row: { env in
        CommandRow(title: "Rename workspace", subtitle: "change workspace name", icon: .symbol("paintbrush.pointed.fill"),
                   disabled: env.context.currentWorkspace.map { $0.isQuick || $0.isAgents } == true, category: .workspaces, keywords: "edit modify group", priority: .medium)
      }) { inv in
        guard let id = inv.context.currentWorkspaceID else { return }
        inv.context.startEditingWorkspace(id, attribute: .title)
      },

      CommandDefinition(.editWorkspaceIcon, row: { env in
        CommandRow(title: "Change workspace icon", subtitle: "pick an emoji, an icon, or even upload your own image", icon: .symbol("face.smiling"),
                   disabled: env.context.currentWorkspace.map { $0.isQuick || $0.isAgents } == true, category: .workspaces, keywords: "edit choose pick rename modify icon image emoji", priority: .medium)
      }) { inv in
        guard let id = inv.context.currentWorkspaceID else { return }
        inv.context.startEditingWorkspace(id, attribute: .icon)
      },

      CommandDefinition(.editWorkspaceSettings, row: { env in
        CommandRow(title: "Edit workspace settings", subtitle: "profile, incognito…", icon: .symbol("gearshape.fill"),
                   disabled: env.context.currentWorkspace.map { $0.isQuick || $0.isAgents } == true, category: .workspaces, keywords: "edit preferences cookies anonymous private shared", priority: .medium)
      }) { inv in
        guard let id = inv.context.currentWorkspaceID else { return }
        inv.context.startEditingWorkspace(id, attribute: .settings)
      },

      // The current workspace's own colors (`Workspace.theme`), on the theme picker. Not in Dew's own workspaces or an
      // incognito one, which keep the app's theme and Ink glass (`WorkspaceTheme.allows`).
      CommandDefinition(.editWorkspaceTheme, persistedID: false, row: { env in
        guard let workspace = env.context.currentWorkspace, !workspace.isBuiltIn, !workspace.isPrivate else { return nil }
        return CommandRow(title: "Edit workspace theme", subtitle: workspace.hasOwnTheme ? "its own colors" : nil, icon: .symbol("paintpalette"),
                          category: .workspaces, keywords: "colour color theme tint gradient personal personalize appearance", priority: .medium)
      }) { inv in
        guard let id = inv.context.currentWorkspaceID else { return }
        inv.context.showWorkspaceThemePicker(id)
      },

      CommandDefinition(.archiveWorkspace, row: { env in
        let workspace = env.context.currentWorkspace
        let archived = workspace?.archivedAt != nil
        return CommandRow(title: archived ? "Remove from archived workspaces" : "Archive workspace", subtitle: workspace?.title,
                          subtitleIcon: workspace.map { $0.glyph.map(IconSpec.workspaceGlyph) ?? .symbol($0.icon) }, icon: .symbol("tray.and.arrow.\(archived ? "up" : "down").fill"),
                          disabled: workspace?.isBuiltIn != false, category: .workspaces, keywords: "delete remove", priority: .medium)
      }) { inv in
        guard let workspace = inv.context.currentWorkspace else { return }
        if workspace.archivedAt != nil { inv.context.unarchiveWorkspace(workspace.id); return }
        // Its pages with unsaved changes ask first ("Leave site?"); an agent's or `dew`'s doesn't ask.
        let context = inv.context
        context.askBeforeClosingWorkspace(workspace.id) { context.archiveWorkspace(workspace.id) }
      },

      CommandDefinition(.deleteWorkspace, row: { env in
        let workspace = env.context.currentWorkspace
        let disabled = workspace?.isBuiltIn != false
        let subtitle = disabled && workspace != nil ? "⚠️ \(workspace?.title ?? "this") workspace can't be deleted, use clean up instead!" : workspace?.title
        return CommandRow(title: "Delete workspace", subtitle: subtitle,
                          subtitleIcon: workspace != nil && !disabled ? .symbol(workspace?.icon ?? "") : nil, icon: .symbol("folder.badge.minus"),
                          disabled: disabled, category: .workspaces, keywords: "all remove", priority: .medium)
      }) { inv in
        guard let id = inv.context.currentWorkspaceID else { return }
        // Its pages with unsaved changes ask first ("Leave site?"); an agent's or `dew`'s doesn't ask.
        let context = inv.context
        context.askBeforeClosingWorkspace(id) { context.deleteWorkspace(id, undoable: true) }
      },

      CommandDefinition(.deleteAllEmptyWorkspaces, row: { env in
        let workspaces = env.context.workspaces.filter { $0.tabCount == 0 && !$0.isBuiltIn }
        return CommandRow(title: "Delete all empty workspaces",
                          subtitle: workspaces.isEmpty ? "Nothing to delete" : "this will delete \(workspaces.count) \("workspace".pluralize(count: workspaces.count)) and can not be undone!",
                          icon: .symbol("folder.badge.minus"), disabled: workspaces.isEmpty, category: .workspaces, keywords: "all remove", priority: .low)
      }) { inv in
        for workspace in inv.context.workspaces where workspace.tabCount == 0 && !workspace.isBuiltIn { inv.context.deleteWorkspace(workspace.id, undoable: true) }
      },

      // A workspace viewer: every workspace with its pages, in one sheet.
      CommandDefinition(.showAllWorkspaces, fixedRow: {
        CommandRow(title: "Show all workspaces", subtitle: "every page, to jump to or move", icon: .custom(DewSymbol.clutterBox.rawValue),
                   category: .workspaces, keywords: "overview manage spaces viewer library move pages", priority: .medium)
      }) { inv in
        // Its keys and its tile close it again.
        inv.modals.toggle(.workspaceOverview) { $0 == .workspaceOverview }
      },

      CommandDefinition(.viewArchivedWorkspacesToggle, fixedRow: {
        CommandRow(title: "Show archived workspaces", icon: .symbol("tray.full.fill"), category: .workspaces, keywords: "view deleted removed", priority: .medium)
      }) { inv in
        inv.modals.present(.archivedWorkspaces)
      },

      CommandDefinition(.createPrivateWorkspace, fixedRow: {
        CommandRow(title: "New incognito workspace", subtitle: "no history saved, separated cookies", icon: .custom(DewSymbol.incognito.rawValue),
                   category: .workspaces, keywords: "private", priority: .medium)
      }) { inv in
        inv.context.createPrivateWorkspace()
        inv.context.newPage(inSide: false)
        inv.env.presentLazySearch(createLastTab: true)
      },

      CommandDefinition(.clearWorkspace, row: { env in
        let workspace = env.context.currentWorkspace
        // What Clear closes (`PinnedSection.clearTargets`): not an unpinned subpage of a pinned page, above the hairline.
        let clearable = workspace.map { env.context.clearablePageCount(inWorkspace: $0.id) > 0 } ?? false
        return CommandRow(title: "Clean up workspace", subtitle: workspace?.title, icon: .symbol("tornado"), disabled: !clearable,
                          category: .workspaces, keywords: "clear clean delete remove", priority: .medium)
      }) { inv in
        guard let workspace = inv.context.currentWorkspace else { return }
        inv.env.confirmClearWorkspace(workspace)
      },

      // Set Up with Dew: the whole browser laid out (workspaces, folders, favorites, links from other apps), checked on a
      // preview and applied once.
      CommandDefinition(.setUpWithDew, fixedRow: {
        CommandRow(title: "Set Up with Dew", subtitle: "organize your workspaces, folders and favorites", icon: .symbol("sparkles.rectangle.stack"),
                   category: .workspaces, keywords: "setup set up organise organize arrange layout workspaces folders favorites pinned pages applets dew agent tidy sort import",
                   priority: .medium)
      }) { inv in inv.context.performAIAction(.setUp, tabID: inv.context.activeTabID) },

      // The last setup's Undo, for the week its record is kept: after a relaunch or a New chat, when its Put it back is gone.
      CommandDefinition(.putBackSetup, row: { env in
        CommandRow(title: "Put Back Last Setup", subtitle: "undo Set Up with Dew", icon: .symbol("arrow.uturn.backward"),
                   disabled: !env.context.canPutBackSetup, category: .workspaces,
                   keywords: "undo setup set up dew agent restore revert workspaces", priority: .low)
      }) { inv in
        guard inv.context.canPutBackSetup else { return }
        inv.context.putBackSetup()
      },

      // Tidy, not near Clean up: people pressing a broom expect their pages to clear.
      CommandDefinition(.tidyWorkspace, row: { env in
        let workspace = env.context.currentWorkspace
        // In Quick it's Organize: proposals to review.
        return CommandRow(title: workspace?.isQuick == true ? "Organize \(Workspace.quickTitle)" : "Tidy pages", subtitle: workspace?.title,
                          icon: .symbol("wand.and.stars"),
                          category: .workspaces, keywords: "tidy organize organise sort group folders dew agent", priority: .medium)
      }) { inv in
        guard let workspace = inv.workspaceID else { return }
        inv.context.tidyWorkspace(workspace)
      },
    ]
  }
}

public extension CommandEnvironment {
  /// "sweep sweep" confirmation.
  func confirmClearWorkspace(_ workspace: WorkspaceSummary) {
    let count = context.clearablePageCount(inWorkspace: workspace.id)
    modals.present(.sensitiveOperation(SensitiveOperation(
      title: "sweep sweep",
      message: "**\(count.description + " page".pluralize(count: count))** in **\(IconText.titleWithIcon(workspace))** will be marked as done. \nDon't worry, open pages\(PinnedSection.isEnabled ? ", pinned pages and everything above the line" : " and pinned pages") will be spared.",
      icon: .symbol("🧹"),
      buttons: [
        ModalButton(title: "Clean up", icon: .symbol("tornado"), style: .mainAction) { [weak self] in self?.context.clearWorkspace(workspace.id) },
        ModalButton(title: "Cancel", style: .cancelAction) { [weak self] in self?.modals.dismiss() },
      ])))
  }
}
