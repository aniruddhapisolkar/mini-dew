import Foundation

extension Commands {
  static var pages: [CommandDefinition] {
    [
      CommandDefinition(.doneMainPage, row: { env in
        CommandRow(title: "Mark page as done", subtitle: pageSubtitle(env, secondary: false), icon: .symbol("checkmark"),
                   disabled: noTarget(env, secondary: false), category: .pages, keywords: "close tab", priority: .critical)
      }) { inv in
        inv.withSelectionTarget(.miniWindowAndPrimaryTab) { target in inv.env.markDone(target, source: inv.source) }
      },

      CommandDefinition(.toggleAssistant, fixedRow: {
        CommandRow(title: "Ask Dew", subtitle: "Q&A about the current page", icon: .custom(DewMark.symbol), newFeature: true,
                   category: .pages, keywords: "dew agent chat faq help ai gpt answer", priority: .high)
      }) { inv in
        inv.context.performAIAction(.toggleAssistant, tabID: inv.context.activeTabID)
      },

      // ⌥A: first press records, the second asks the transcript.
      CommandDefinition(.toggleRecordingForAssistant, fixedRow: {
        CommandRow(title: "Ask Dew (using voice)", subtitle: "Q&A about the current page", icon: .custom(DewMark.symbol), newFeature: true,
                   category: .pages, keywords: "dew agent chat faq help ai gpt answer voice record", priority: .high)
      }) { inv in
        inv.context.performAIAction(.toggleVoiceRecording, tabID: inv.context.activeTabID)
      },

      CommandDefinition(.translatePage, row: { env in
        CommandRow(title: "Translate page", subtitle: "to \(env.context.preferredLanguage)", icon: .symbol("character.bubble.fill"),
                   category: .pages, keywords: "language ai gpt translation", priority: .high)
      }) { inv in
        inv.context.performAIAction(.translate, tabID: inv.tabID(.activeTab))
      },

      CommandDefinition(.rewordContent, fixedRow: {
        CommandRow(title: "Reword page content", subtitle: "Change tone, translate, simplify…", icon: .custom(DewMark.symbol),
                   category: .pages, keywords: "chat faq help ai gpt", priority: .high)
      }) { inv in
        guard inv.tabID(.primaryTab) != nil else { return }
        inv.modals.present(.lazySearch(LazySearchRequest(filter: .ai)))
      },

      CommandDefinition(.summarizeMainPage, fixedRow: {
        CommandRow(title: "Summarize page", icon: .symbol("doc.plaintext.fill"), newFeature: true, category: .pages,
                   keywords: "report recap", priority: .high)
      }) { inv in
        guard let tabID = inv.tabID(.primaryTab) else { return }
        inv.context.performAIAction(.summarize, tabID: tabID)
      },

      // A Peek in front (the bar opened over it): its page's link, not the page under it.
      CommandDefinition(.copyLinkMainPage, row: { env in
        if let peek = env.context.peekInFront {
          return CommandRow(title: "Copy page link", subtitle: peek.title.isEmpty ? peek.url?.absoluteString : peek.title,
                            icon: .symbol("link"), disabled: peek.url == nil, category: .pages, keywords: "tab url", priority: .low)
        }
        return CommandRow(title: "Copy page link", subtitle: pageSubtitle(env, secondary: false), icon: .symbol("link"),
                          disabled: noTarget(env, secondary: false), category: .pages, keywords: "tab url", priority: .low)
      }) { inv in
        if inv.target == nil, inv.context.peekInFront != nil { return inv.env.copyPeekLink() }
        guard let tabID = inv.tabID(.miniWindowAndPrimaryTab) else { return }
        inv.env.copyLink(tabID)
      },

      // (No subtitle from the clipboard: building the row would read it on every bar opening, and macOS asks before an
      // app reads what was copied.)
      CommandDefinition(.pasteLinkAsNewPage, fixedRow: {
        CommandRow(title: "Paste link as new page", subtitle: "the link you copied",
                   icon: .symbol("doc.on.clipboard"), category: .pages, keywords: "paste url clipboard open tab", priority: .medium)
      }) { inv in
        guard let url = inv.env.clipboardLink() else {
          inv.context.showToast(ToastRequest(title: "No link copied", subtitle: "Copy an address first", icon: "doc.on.clipboard",
                                             importance: .critical, sentiment: .negative))
          return
        }
        inv.context.createTab(url: url, options: TabOpenOptions(switchToTab: true))
      },

      CommandDefinition(.moveMainPage, row: { env in
        CommandRow(title: "Move page", subtitle: pageSubtitle(env, secondary: false), icon: .symbol("arrow.up.arrow.down"),
                   disabled: noTarget(env, secondary: false), category: .pages, keywords: "tab", priority: .high)
      }) { inv in
        // In a mini-window: its header's workspace list (a link from another app; nothing for a popped-out page).
        if let tabID = inv.context.miniWindowTabID {
          inv.context.showMiniWindowWorkspaceList(tabID)
          return
        }
        inv.withSelectionTarget(.primaryTab) { target in inv.modals.present(.workspaceMoveView(target), keyboardShortcut: inv.keyboardShortcut) }
      },

      // Settings › Advanced › Experimental "Per-page profiles": the profiles the page (or the selection) can be put on.
      // No row while the switch is off or the page can't have one.
      CommandDefinition(.changePageProfile, row: { env in
        let target = env.context.selectedTabIDs.isEmpty ? env.context.primaryTabID.map { [$0] } ?? [] : env.context.selectedTabIDs
        guard !env.context.pageProfileChoices(target).isEmpty else { return nil }
        return CommandRow(title: "Change page profile", subtitle: pageSubtitle(env, secondary: false), icon: .symbol("person.crop.circle"),
                          disabled: noTarget(env, secondary: false), category: .pages, keywords: "tab profile cookies sign in account",
                          priority: .low)
      }) { inv in
        inv.withSelectionTarget(.primaryTab) { target in inv.modals.present(.pageProfileView(target), keyboardShortcut: inv.keyboardShortcut) }
      },

      // In a mini-window (a favorite popped out, a link's page): that window's page, not the main pane's behind it.
      CommandDefinition(.togglePipInMainPage, row: { env in
        CommandRow(title: "Toggle Picture in Picture", icon: .symbol("pip.enter"), disabled: env.context.miniWindowOrPrimaryTabID == nil,
                   category: .pages, keywords: "tab pip video picture-in-picture", priority: .medium)
      }) { inv in
        guard let tabID = inv.tabID(.miniWindowAndPrimaryTab) else { return }
        inv.context.togglePictureInPicture(tabID)
      },

      CommandDefinition(.doneSidePage, row: { env in
        CommandRow(title: "Mark side page as done", subtitle: pageSubtitle(env, secondary: true), icon: .symbol("checkmark"),
                   disabled: noTarget(env, secondary: true), shiftOption: true, category: .pages, keywords: "close tab", priority: .critical)
      }) { inv in
        inv.withSelectionTarget(.secondaryTab) { target in inv.env.markDone(target, source: inv.source, showPinWarningForSelection: true) }
      },

      CommandDefinition(.summarizeSidePage, fixedRow: {
        CommandRow(title: "Summarize side page", icon: .symbol("doc.plaintext.fill"), newFeature: true, shiftOption: true, category: .pages,
                   keywords: "report recap", priority: .high)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.context.performAIAction(.summarize, tabID: tabID)
      },

      CommandDefinition(.copyLinkSidePage, row: { env in
        // Old quirk kept: subtitle ignores multi-select, disabled only when there's no split tab.
        CommandRow(title: "Copy side page link", subtitle: pageSubtitle(env, secondary: true, selectionAware: false), icon: .symbol("link"),
                   disabled: env.context.secondaryTabID == nil, shiftOption: true, category: .pages, keywords: "tab url", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.env.copyLink(tabID)
      },

      CommandDefinition(.moveSidePage, row: { env in
        CommandRow(title: "Move side page", subtitle: pageSubtitle(env, secondary: true), icon: .symbol("arrow.up.arrow.down"),
                   disabled: noTarget(env, secondary: true), shiftOption: true, category: .pages, keywords: "tab", priority: .low)
      }) { inv in
        inv.withSelectionTarget(.secondaryTab) { target in inv.modals.present(.workspaceMoveView(target), keyboardShortcut: inv.keyboardShortcut) }
      },

      CommandDefinition(.doneMainSubPages, row: { env in
        CommandRow(title: "Close all subpages", icon: .symbol("checkmark"), disabled: env.context.primaryTab?.childIDs.isEmpty != false,
                   category: .pages, keywords: "delete sub tabs subtabs indented", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.primaryTab) else { return }
        inv.env.closeSubpages(of: tabID, source: inv.source)
      },

      CommandDefinition(.doneSideSubPages, row: { env in
        CommandRow(title: "Close all side subpages", icon: .symbol("checkmark"), disabled: env.context.secondaryTab?.childIDs.isEmpty != false,
                   category: .pages, keywords: "delete sub tabs subtabs indented", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.env.closeSubpages(of: tabID, source: inv.source)
      },

      CommandDefinition(.togglePipInSidePage, row: { env in
        CommandRow(title: "Toggle Picture in Picture in side page", icon: .symbol("pip.enter"), disabled: env.context.secondaryTabID == nil,
                   shiftOption: true, category: .pages, keywords: "tab pip video picture-in-picture split screen", priority: .medium)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.context.togglePictureInPicture(tabID)
      },

      CommandDefinition(.goBackToMainPinnedUrl, row: { env in
        CommandRow(title: "Reset page to pinned URL", subtitle: pageSubtitle(env, secondary: false, selectionAware: false), icon: .symbol("arrow.uturn.backward"),
                   disabled: env.context.primaryTab.map { !$0.canGoBackToPinnedURL } ?? true, category: .webNavigation, keywords: "go back", priority: .medium)
      }) { inv in
        inv.withSelectionTarget(.miniWindowAndPrimaryTab) { target in inv.context.goBackToPinnedURL(target.tabIDs) }
      },

      CommandDefinition(.goBackToSidePinnedUrl, row: { env in
        CommandRow(title: "Reset side page to pinned URL", subtitle: pageSubtitle(env, secondary: true, selectionAware: false), icon: .symbol("arrow.uturn.backward"),
                   disabled: env.context.secondaryTab.map { !$0.canGoBackToPinnedURL } ?? true, shiftOption: true, category: .webNavigation,
                   keywords: "go back", priority: .medium)
      }) { inv in
        inv.withSelectionTarget(.secondaryTab) { target in inv.context.goBackToPinnedURL(target.tabIDs) }
      },

      CommandDefinition(.editPinnedUrl, row: { env in
        CommandRow(title: "Edit pinned URL", subtitle: pageSubtitle(env, secondary: false, selectionAware: false), icon: .symbol("pencil"),
                   disabled: env.context.primaryTab.map { !$0.isPinned } ?? true, category: .customization, keywords: "go back", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.primaryTab) else { return }
        inv.modals.present(.editPinnedUrl(tabID: tabID))
      },

      CommandDefinition(.editSidePinnedUrl, row: { env in
        CommandRow(title: "Edit pinned side URL", subtitle: pageSubtitle(env, secondary: true, selectionAware: false), icon: .symbol("pencil"),
                   disabled: env.context.secondaryTab.map { !$0.isPinned } ?? true, shiftOption: true, category: .customization,
                   keywords: "go back", priority: .low)
      }) { inv in
        guard let tabID = inv.tabID(.secondaryTab) else { return }
        inv.modals.present(.editPinnedUrl(tabID: tabID))
      },
    ]
  }
}

public extension CommandEnvironment {
  /// Mark pages as done (with the "It's pinned!" alert). A page with unsaved changes asks first ("Leave site?"), the
  /// selection's in one question; an agent's or `dew`'s doesn't ask (`TabRuntime.askBeforeLeaving`).
  func markDone(_ target: ModalTarget, source: ActionOrigin, showPinWarningForSelection: Bool = false) {
    // Done on a page it keeps closes its mini-window at once, as its close light does: nothing is left, so nothing asks.
    if case .tab(let id) = target, keepsInMiniWindow(id) {
      context.closeMiniWindow(id)
      return
    }
    let ids: [UUID]
    switch target {
    case .selection(let selected): ids = selected
    case .tab(let id): ids = [id]
    }
    context.askBeforeClosing(ids) { [weak self] in
      self?.markingDone(target, source: source, showPinWarningForSelection: showPinWarningForSelection)
    }
  }

  private func markingDone(_ target: ModalTarget, source: ActionOrigin, showPinWarningForSelection: Bool) {
    switch target {
    case .selection(let ids):
      // One Undo for the pages it closed: the first that closes starts it (a pinned page spared first isn't that one).
      let before = context.undoChangeCount
      for id in ids {
        markDone(tabID: id, source: source, stackUndo: context.undoChangeCount > before, showPinWarning: showPinWarningForSelection)
      }
      context.selectedTabIDs = []
    case .tab(let id):
      // Kept meanwhile (pinned or made a favorite while "Leave site?" asked): as above.
      if keepsInMiniWindow(id) { return context.closeMiniWindow(id) }
      markDone(tabID: id, source: source, stackUndo: false, showPinWarning: true)
    }
  }

  /// Done on a mini-window's favorite or pinned page isn't marked as done, nor asked about: its window closes as its
  /// close light closes it (the page stays where it is, the person back where they were). Not for a selection: a
  /// pinned page in it is spared, where it is. Nor a link's preview of a page that was already open where the link went
  /// (a page put in Junk drawer by hand, perhaps): it isn't the link's to close.
  private func keepsInMiniWindow(_ id: UUID) -> Bool {
    guard let tab = context.tab(id), tab.isPoppedOut else { return false }
    return tab.isPinned || context.isFavorite(id) || context.previewsAlreadyOpenPage(id)
  }

  func markDone(tabID: UUID, source: ActionOrigin, stackUndo: Bool, showPinWarning: Bool) {
    guard let tab = context.tab(tabID) else { return }
    // A favorite isn't marked as done: the app leaves it (pinned or not), and it stays pinned.
    guard tab.isPinned, !context.isFavorite(tabID) else {
      context.closeTab(tabID, source: source, stackUndo: stackUndo, userInitiated: true, canUndo: true)
      return
    }
    guard showPinWarning else { return }
    let children = tab.childIDs.compactMap(context.tab).filter { !$0.isPendingDeletion && !$0.isPinned }
    var buttons = [ModalButton(title: "Unpin", style: .mainAction) { [weak self] in self?.context.setTabPinned([tabID], pinned: false) }]
    if !children.isEmpty {
      buttons.append(ModalButton(title: "Mark \(children.count) \("subpage".pluralize(count: children.count)) as done",
                                 keyboardShortcuts: shortcuts.keycaps(for: tab.isInSideView ? .doneSideSubPages : .doneMainSubPages),
                                 style: .secondaryAction) { [weak self] in
        guard let self else { return }
        self.modals.dismiss()
        // One Undo for them all, as `closeSubpages`, once any asking first said Leave.
        self.context.askBeforeClosing(children.map(\.id)) { [weak self] in
          guard let self else { return }
          let before = self.context.undoChangeCount
          for child in children {
            self.context.closeTab(child.id, source: source, stackUndo: self.context.undoChangeCount > before, userInitiated: true, canUndo: true)
          }
        }
      })
    }
    modals.present(.sensitiveOperation(SensitiveOperation(title: "It's pinned", message: "Unpin it to mark it done.",
                                                          icon: .symbol("dew.pin.fill"), buttons: buttons)))
  }

  /// Close every non-pinned, non-pending child page.
  func closeSubpages(of tabID: UUID, source: ActionOrigin) {
    guard let tab = context.tab(tabID) else { return }
    let children = tab.childIDs.compactMap(context.tab).filter { !$0.isPendingDeletion && !$0.isPinned }
    let close: @MainActor @Sendable () -> Void = { [weak self] in
      guard let self else { return }
      let before = self.context.undoChangeCount
      for child in children {
        self.context.closeTab(child.id, source: source, stackUndo: self.context.undoChangeCount > before, userInitiated: true, canUndo: true)
      }
    }
    context.askBeforeClosing(children.map(\.id), go: close)
  }

  /// The address on the clipboard, if it holds one (an address or "example.com", not plain words).
  func clipboardLink() -> URL? {
    guard let text = context.pasteboardString()?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
          !text.contains(" "), !text.contains("\n"), URL.isWebsite(text) else { return nil }
    return SearchNavigation.url(for: text, engine: settings.settings.preferredSearchEngine, forceSearch: false)
  }

  /// Copy a page's URL and show "Link copied".
  func copyLink(_ tabID: UUID) {
    guard let tab = context.tab(tabID), let url = tab.url else { return }
    context.copyToPasteboard(url.absoluteString)
    recordSuggestionSignal?(.addressChecked, tabID)
    // The page's own address: Paste and Go doesn't offer it back.
    if let count = context.pasteboardTextChangeCount() { copySeen = (count, now(), true) }
    showLinkCopied(url, primary: !tab.isInSideView)
  }

  /// Copy the address of the Peek in front (`CommandContext.peekInFront`) and show "Link copied". Paste and Go still
  /// offers it: that page isn't open as a page.
  func copyPeekLink() {
    guard let url = context.peekInFront?.url else { return }
    context.copyToPasteboard(url.absoluteString)
    showLinkCopied(url, primary: true)
  }

  private func showLinkCopied(_ url: URL, primary: Bool) {
    context.showToast(ToastRequest(title: "Link copied", subtitle: url.absoluteString, icon: "link.circle.fill", importance: .critical,
                                   primary: primary))
  }
}
