import Foundation

/// "Share usage stats" in a few lines, for people (Setup's "What Dew shares"): what Dew sends, grouped
/// from `AnalyticsEvent.catalog`, and what it never sends. docs/analytics.md is the whole list. Every event of the
/// catalog is in exactly one group (`AnalyticsClientTests`), so a new event can't go unsaid here.
public enum AnalyticsDisclosure {
  public struct Group: Identifiable, Sendable {
    public var id: String { title }
    /// An SF Symbol, or the Dew mark (`DewMark.symbol`) for Dew Agent's.
    public let symbol: String
    public let title: String
    /// What it is, in five words at most, beside the title (Setup's list).
    public let detail: String
    /// What it is, as a sentence (Settings' sheet, which has the room).
    public let sentence: String
    /// The catalog's event names the group covers (none for who sends them).
    public let events: [String]
  }

  /// What's sent, in the order shown.
  public static let sent: [Group] = [
    Group(symbol: "hand.tap", title: "Features you use", detail: "what you use, not how",
          sentence: "Which parts of Dew you use, like Side Pages, Peek or folders. Never how you use them or what's on your pages.", events: [
      "command_used", "lazy_search_used", "page_created", "page_closed", "page_pinned", "page_unpinned", "page_moved_to_workspace",
      "split_view_opened", "mini_window_opened", "peek_opened", "favorite_added", "favorite_removed", "favorite_opened", "folder_created",
      "folder_marked_done", "workspace_cleaned_up", "focus_mode_changed", "picture_in_picture_used", "download_started",
      "workspace_created", "workspace_deleted", "workspace_archived", "extension_installed", "extension_removed", "password_saved",
      "password_filled", "card_filled", "suggestion_answered", "tweak_added", "report_sent",
    ]),
    // Dew Agent's own icon, the Dew mark. The detail fits beside the longest title in Setup's column. Dew Agent's events
    // are the private side's (`DewExtras`).
    Group(symbol: DewMark.symbol, title: "Dew Agent and agents", detail: "usage, not chats",
          sentence: "How often you use Dew Agent and agents, and if a question finished. Never what you send them.",
          events: (DewExtras.core?.analyticsCatalog.map(\.name) ?? []) + ["agent_active_day"]),
    Group(symbol: "list.bullet", title: "Setup and sign-in", detail: "steps you finished",
          sentence: "Which setup steps you finished, how you signed in, and how many things an import brought over.", events: [
      "setup_page_shown", "setup_finished", "default_browser_set", "import_finished", "signed_in", "signed_out",
    ]),
    Group(symbol: "arrow.clockwise", title: "Launches and updates", detail: "which version",
          sentence: "When Dew starts or updates, with Dew's version and the Mac's.", events: [
      "app_launched", "app_updated", "update_no_way_up",
    ]),
    Group(symbol: "slider.horizontal.3", title: "Settings", detail: "on or off",
          sentence: "Which switches are on, and how many pages, folders and workspaces you have.", events: [
      "active_day", "setting_changed", "analytics_turned_off", "encryption_turned_on", "encryption_finished", "sync_key_joined",
    ]),
    Group(symbol: "person.crop.circle", title: "Your Dew account", detail: "an id, not your email",
          sentence: "When you're signed in, events are linked to your account by an id, never its email or name.", events: []),
  ]

  /// Settings' sheet's line under its title.
  public static let sheetSubtitle = "Turn off Share usage stats and nothing is sent."

  /// What's never sent, as one line.
  public static let neverSent = "Never sent: sites, page text, what you type or ask, or the names you give things."
}
