import AppKit
import DewCore

/// A hub chat row's right-click and ⋯ menu: its row is the thread, not a
/// page or a folder, so the menu is the thread's. Rename (the row's own rename, which names the thread and its folder),
/// Show Pages or Hide Pages while it has pages, New Page in Chat and Paste Link into Chat once it has a folder for them
/// (even an empty one), Copy All Links in the card's order (the chat's own address left out), Archive or Unarchive, and
/// Delete Chat last.
@MainActor
enum AgentHubChatMenu {
  /// Nil for a page that isn't a hub thread's chat: its page menu as before.
  static func items(for tab: BrowserTab, app: AppState) -> [DewMenuItem]? {
    guard let row = AgentHub.chatRow(tab), let thread = app.library.agentThread(row.threadID), let hub = tab.workspace else { return nil }
    let folder = thread.folderID.flatMap(hub.folder(withID:))
    var items: [DewMenuItem] = [
      .button("Rename", systemImage: "character.cursor.ibeam") { app.sidebar.renamingTabID = tab.id },
    ]
    if row.pages > 0 {
      items.append(.button(row.folded ? "Show Pages" : "Hide Pages", systemImage: row.folded ? "chevron.down" : "chevron.right") {
        if let thread = app.library.agentThread(row.threadID) { app.actions.toggleHubChatPages(thread) }
      })
    }
    if let folder {
      items += [
        .divider,
        .button("New Page in Chat", systemImage: "plus") { app.actions.newPage(in: folder) },
        .button("Paste Link into Chat", systemImage: "doc.on.clipboard") { FolderLinkActions.paste(into: folder, app: app) },
      ]
    }
    let name = AgentHub.rowTitle(tab.drawnRowTitle, agentName: thread.agentName)
    items += [
      .divider,
      .button("Copy All Links", systemImage: "link") {
        guard let thread = app.library.agentThread(row.threadID) else { return }
        let links = AgentHub.card(of: thread, chat: tab, in: hub).filter { !$0.isNewPage }.compactMap(\.url)
        FolderLinkActions.copy(links, from: name, app: app)
      },
      .divider,
    ]
    if thread.archivedAt != nil {
      items.append(.button("Unarchive", systemImage: "tray.and.arrow.up") { app.actions.unarchiveAgentThreads([row.threadID]) })
    } else {
      items.append(.button("Archive", systemImage: "archivebox") {
        app.actions.archiveAgentThreads([row.threadID])
        app.refreshDisplayedTabs()
      })
    }
    items.append(.button("Delete Chat", systemImage: "trash") { app.actions.confirmDeleteAgentThread(row.threadID) })
    return items
  }
}
