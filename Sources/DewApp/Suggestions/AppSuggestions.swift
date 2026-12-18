import DewCore
import Foundation

/// Suggestions in the app: what each one changes when it's taken, with a toast and
/// Undo, and the signals the app records (`record`): never an agent's, never from an incognito page.
extension AppServices {
  /// The makers, best first; the site's zoom last, in case it's dropped.
  func installSuggestionMakers() {
    suggestions.add(AddressSuggestions(showsAddress: { [preferences] in preferences.showURLInTitleBar }) { [weak self] in
      guard let self, let app = windows.active else { return }
      app.setBoolPreference(.showUrlInTitleBar, true)
      // A preference only.
      windows.registerUndo(title: "Website name in the top bar", menuName: "Show Website Name", stack: false, scope: .none, undo: { [weak app] in
        app?.setBoolPreference(.showUrlInTitleBar, false)
      }, cleanup: nil)
      windows.present(toast: ActionToast(title: "The top bar shows the website name", subtitle: "Hover it to see the full address.",
                                         icon: "link", sentiment: .positive, showsUndo: true))
    })
    suggestions.add(LinkRuleSuggestions(library: library) { [weak self] host, workspaceID in
      guard let self, let ws = library.workspaces.first(where: { $0.id == workspaceID }) else { return }
      let rule = library.saveLinkRule(LinkRule(text: host, workspaceID: workspaceID))
      // A rule saved, as from Settings or a link's mini-window: Tips' "Send it home" has nothing left to say.
      actions.hints.signal(.linkRuleSaved)
      // Only takes the rule it made away (whatever became of its workspace).
      windows.registerUndo(title: "Always open in \(ws.displayTitle)", menuName: "Link Rule", stack: false, scope: .none, undo: { [weak library] in
        // Only while it's still the rule taken: one edited since is the person's.
        guard let library, library.linkRules.first(where: { $0.id == rule.id }) == rule else { return }
        library.removeLinkRule(id: rule.id)
      }, cleanup: nil)
      windows.present(toast: ActionToast(title: "\(host) links open in \(ws.titleWithIcon())",
                                         subtitle: "From other apps. It's in Settings › Pages & Links.", icon: "arrow.triangle.branch",
                                         sentiment: .positive, showsUndo: true))
    })
    suggestions.add(ZoomSuggestions(pageZoom: { [weak self] host in self?.frontPageZoom(host) },
                                    siteZoom: { [weak self] host in self?.siteZoomEditor(host)?.zoomPercent ?? 100 },
                                    defaultZoom: { [weak self] in self?.windows.active?.commandSystem?.sitePreferenceEditor(host: nil, privateProfile: nil)?.zoomPercent ?? 100 },
                                    hasAnotherMac: { [weak self] in self?.suggestions.hasAnotherMac == true },
                                    keys: { [weak self] in self?.windows.active?.glyphs($0) }) { [weak self] host, percent in
      guard let self, let editor = siteZoomEditor(host) else { return }
      // What Undo puts back: the host's own zoom as it was (none, usually), not a pinned 100%.
      let before = editor.zoomFactorSetting
      editor.setZoomPercent(percent)
      // A site's setting only.
      windows.registerUndo(title: "Zoom for \(host)", menuName: "Zoom", stack: false, scope: .none,
                           undo: { [weak self] in self?.siteZoomEditor(host)?.setZoomFactor(before) },
                           cleanup: nil)
      windows.present(toast: ActionToast(title: "\(host) at \(percent)% on all your Macs", subtitle: "It's in the site's settings.",
                                         icon: "plus.magnifyingglass", sentiment: .positive, showsUndo: true))
    })
    // A link from another app the person moves to another workspace (a rule's move isn't theirs), by its exact host.
    actions.didMoveTab = { [weak self] tab, workspace in
      guard let self, tab.liveState.cameFromOtherApp, !workspace.isPrivate, !workspace.isBuiltIn,
            let signal = SuggestionSignal.linkMoved(url: tab.url, to: workspace.id) else { return }
      record(signal, page: tab)
    }
  }

  /// Something the person did on `page`: not an agent's (`AgentInput`), not on an incognito page.
  func record(_ signal: SuggestionSignal, page: BrowserTab?) {
    guard !AgentInput.isActive else { return }
    if let page {
      guard preferences.savesBrowsingHistory, page.workspace?.isPrivate != true,
            windows.active?.privateProfile(of: page) == nil else { return }
    }
    suggestions.record(signal)
  }

  /// The zoom of `host`'s page in front in the active window, percent.
  private func frontPageZoom(_ host: String) -> Int? {
    guard let app = windows.active, let tab = app.focusedTab, PagePreference.normalizedHost(tab.url?.host()) == host,
          let browser = runtime.browser(for: tab) else { return nil }
    return Int((pow(1.2, browser.state.zoomLevel) * 100).rounded())
  }

  /// `host`'s settings (its synced zoom), by its exact host as site settings match (`pagePreference(for:)`).
  private func siteZoomEditor(_ host: String) -> SitePreferenceEditor? {
    windows.active?.commandSystem?.sitePreferenceEditor(host: host, privateProfile: nil)
  }
}
