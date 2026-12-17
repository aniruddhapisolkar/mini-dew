import Foundation

extension AppScopes {
  /// Chat, mail, docs, notes, projects and design places read only from the person's own pages.
  static let workScopes: [AppScope] = [
    discordScope, telegramScope, messengerScope, teamsScope, googleChatScope, meetScope, zoomScope, elementScope,
    gmailScope, outlookScope, calendarScope, protonScope, fastmailScope, superhumanScope, calendlyScope, calScope,
    googleDocsScope, googleSheetsScope, googleSlidesScope, driveScope, dropboxScope, codaScope, airtableScope, evernoteScope, craftScope,
    granolaScope, circlebackScope, otterScope, firefliesScope, fathomScope, tldvScope,
    jiraScope, asanaScope, trelloScope, clickupScope, mondayScope, todoistScope, basecampScope, attioScope, hubspotScope, intercomScope,
    figmaScope, canvaScope, framerScope, miroScope, webflowScope, pitchScope, whimsicalScope, splineScope, dribbbleScope, excalidrawScope,
  ]

  private struct WorkRoute: Sendable {
    let pattern: String
    let kind: String
    let detail: Int?
    init(_ pattern: String, _ kind: String, detail: Int? = nil) {
      self.pattern = pattern; self.kind = kind; self.detail = detail
    }
  }

  /// Compiled once each: an app's places read every history entry on it (thousands for a mail app).
  private static let workRegexes = WorkRegexCache()

  private static func workMatch(_ pattern: String, _ text: String) -> [String]? {
    guard let regex = workRegexes.regex(pattern),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
    return (0..<match.numberOfRanges).map { index in
      Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
    }
  }

  private static func workName(_ title: String, app: String) -> String? {
    let cleaned = cleanTitle(title, appName: app)
    let documentApps: Set<String> = ["Google Docs", "Google Sheets", "Google Slides", "Coda", "Craft", "Canva", "Figma",
                                     "Miro", "Spline", "Pitch", "Framer", "Webflow", "Whimsical", "Evernote",
                                     "Granola", "Circleback", "Otter.ai", "Fireflies", "Fathom", "tl;dv"]
    let name = documentApps.contains(app) ? cleaned : (titleParts(cleaned).first ?? "")
    return name.isEmpty || name.caseInsensitiveCompare(app) == .orderedSame ? nil : name
  }

  private static func workURL(_ url: URL, path: String, encoded: Bool = false) -> URL {
    var parts = URLComponents(url: canonical(url), resolvingAgainstBaseURL: false)!
    if encoded { parts.percentEncodedPath = path } else { parts.path = path }
    return parts.url!
  }

  private static func workRoutes(_ id: String, _ app: String, _ routes: [WorkRoute],
                                 search: String? = nil, actions: [AppAction] = []) -> AppScope {
    AppScope(id, kinds: routes.map(\.kind).reduce(into: []) { if !$0.contains($1) { $0.append($1) } },
             search: search, actions: actions) { url, title in
      for route in routes {
        guard let match = workMatch(route.pattern, url.path(percentEncoded: true)), let name = workName(title, app: app) else { continue }
        let detail = route.detail.flatMap { match[$0].isEmpty ? nil : (match[$0].removingPercentEncoding ?? match[$0]) }
        return (route.kind, name, detail, workURL(url, path: match[1], encoded: true))
      }
      return nil
    }
  }

  // Discord: channels and DMs at /channels/<server or @me>/<channel>; message ids are view state.
  private static let discordScope = AppScope("discord", kinds: ["Channel", "DM"]) { url, title in
    guard let m = workMatch("^(/channels/([^/]+)/[0-9]+)(?:/|$)", url.path),
          let name = workName(title, app: "Discord") else { return nil }
    let parts = titleParts(cleanTitle(title, appName: "Discord"))
    return (m[2] == "@me" ? "DM" : "Channel", name.hasPrefix("#") ? String(name.dropFirst()) : name,
            m[2] == "@me" ? nil : (parts.count > 1 ? parts.last : m[2]), workURL(url, path: m[1]))
  }

  // Telegram: chats at /a/#<peer> and /k/#<peer>; the fragment is the destination.
  private static let telegramScope = AppScope("telegram", kinds: ["Chat"]) { url, title in
    guard ["/a/", "/k/", "/a", "/k"].contains(url.path),
          let fragment = url.fragment, workMatch("^-?[0-9]+$|^@[A-Za-z0-9_]+$", fragment) != nil,
          let name = workName(title, app: "Telegram") else { return nil }
    var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    parts.query = nil
    return ("Chat", name, nil, parts.url!)
  }

  // Messenger: conversations at /t/<id> or /e2ee/t/<id>.
  private static let messengerScope = workRoutes("messenger", "Messenger", [
    WorkRoute("^(/(?:e2ee/)?t/[A-Za-z0-9._-]+)(?:/|$)", "Chat"),
  ])

  // Teams: channel and chat permalinks at /l/channel/<id>/<name> and /l/chat/<id>/conversations.
  private static let teamsScope = AppScope("microsoft teams", kinds: ["Channel", "Chat"], actions: [
    AppAction("New chat", "https://teams.microsoft.com/l/chat/0/0", symbol: "square.and.pencil"),
  ]) { url, title in
    guard let m = workMatch("^(/l/(channel|chat)/[^/]+/[^/]+)(?:/|$)", url.path(percentEncoded: true)),
          let name = workName(title, app: "Microsoft Teams") else { return nil }
    // groupId and tenantId are needed to resolve a channel in the correct organization.
    var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    parts.percentEncodedPath = m[1]; parts.fragment = nil
    parts.queryItems = parts.queryItems?.filter { ["groupId", "tenantId"].contains($0.name) }
    return (m[2] == "channel" ? "Channel" : "Chat", name, nil, parts.url!)
  }

  // Google Chat: spaces and DMs at /u/<account>/room/<id> and /u/<account>/dm/<id>.
  private static let googleChatScope = workRoutes("google chat", "Google Chat", [
    WorkRoute("^((?:/u/([0-9]+))?/room/[^/]+)(?:/|$)", "Space", detail: 2),
    WorkRoute("^((?:/u/([0-9]+))?/dm/[^/]+)(?:/|$)", "DM", detail: 2),
  ])

  // Meet: reusable meeting rooms at /abc-defg-hij.
  private static let meetScope = AppScope("google meet", kinds: ["Meeting"], actions: [
    AppAction("New meeting", "https://meet.google.com/new", symbol: "video.badge.plus"),
  ]) { url, title in
    guard workMatch("^/[a-z]{3}-[a-z]{4}-[a-z]{3}/?$", url.path) != nil else { return nil }
    let clean = cleanTitle(title, appName: "Google Meet")
    let name = clean.hasPrefix("Meet - ") ? String(clean.dropFirst(7)) : clean
    return ("Meeting", name.isEmpty || ["Meet", "Google Meet"].contains(name) ? String(url.path.dropFirst()) : name, nil, canonical(url))
  }

  // Zoom: meeting numbers at /j/<number> and personal rooms at /my/<name>; keep the joining password.
  private static let zoomScope = AppScope("zoom", kinds: ["Meeting", "Room"]) { url, title in
    guard let m = workMatch("^(/(j|my)/([A-Za-z0-9._-]+))/?$", url.path) else { return nil }
    var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    parts.path = m[1]; parts.fragment = nil
    parts.queryItems = parts.queryItems?.filter { $0.name == "pwd" }
    let titleName = workName(title, app: "Zoom")
    let generic: Set<String> = ["Launch Meeting", "Join Meeting", "Join our Cloud HD Video Meeting", "Zoom Meeting"]
    let name = titleName.flatMap { generic.contains($0) ? nil : $0 } ?? m[3]
    return (m[2] == "my" ? "Room" : "Meeting", name, nil, parts.url!)
  }

  // Element: rooms at /#/room/<Matrix id or alias>; retain the room fragment, discard event ids.
  private static let elementScope = AppScope("element", kinds: ["Room"]) { url, title in
    guard let fragment = url.fragment?.removingPercentEncoding,
          let m = workMatch("^(/room/([!#][^/]+))", fragment),
          let name = workName(title, app: "Element") else { return nil }
    var parts = URLComponents(url: canonical(url), resolvingAgainstBaseURL: false)!
    parts.fragment = m[1]
    return ("Room", name, m[2].split(separator: ":").last.map(String.init), parts.url!)
  }

  // Gmail: threads and labels at /mail/u/<account>/#<folder>/<thread> or #label/<name>.
  private static let gmailScope = AppScope("gmail", kinds: ["Thread", "Label"],
    search: "https://mail.google.com/mail/u/0/#search/[searchTerms]", actions: [
      AppAction("New message", "https://mail.google.com/mail/u/0/?compose=new", symbol: "square.and.pencil"),
      AppAction("Drafts", "https://mail.google.com/mail/u/0/#drafts", symbol: "doc.text"),
    ]) { url, title in
      guard let account = workMatch("^/mail/u/([0-9]+)/?$", url.path)?[1], let fragment = url.fragment else { return nil }
      let path = fragment.split(separator: "/").map(String.init)
      guard !path.isEmpty else { return nil }
      let detail = titleParts(cleanTitle(title, appName: "Gmail")).dropFirst().first ?? "Account \(account)"
      if path[0] == "label", path.count == 2 {
        var parts = URLComponents(url: canonical(url), resolvingAgainstBaseURL: false)!
        parts.fragment = fragment
        return ("Label", path[1].removingPercentEncoding ?? path[1], detail, parts.url!)
      }
      guard ["inbox", "all", "sent", "starred", "important", "label"].contains(path[0]), path.count >= 2,
            let id = path.last, workMatch("^[A-Za-z0-9]{12,}$", id) != nil,
            let name = workName(title, app: "Gmail") else { return nil }
      var parts = URLComponents(url: canonical(url), resolvingAgainstBaseURL: false)!
      parts.fragment = "all/\(id)"
      return ("Thread", name, detail, parts.url!)
    }

  // Outlook: messages at /mail[/<account>]/inbox/id/<id> and custom folders at /mail/.../<folder>.
  private static let outlookScope = workRoutes("outlook", "Outlook", [
    WorkRoute("^(/mail/(?:[0-9]+/)?(?:inbox/)?id/[^/]+)(?:/|$)", "Message"),
    WorkRoute("^(/mail/(?:[0-9]+/)?folders/[^/]+)(?:/|$)", "Folder"),
  ], actions: [AppAction("New message", "https://outlook.live.com/mail/0/deeplink/compose", symbol: "square.and.pencil")])

  // Google Calendar: events at /calendar/.../event?eid=<id> or /r/eventedit/<id>.
  private static let calendarScope = AppScope("google calendar", kinds: ["Event"], actions: [
    AppAction("New event", "https://calendar.google.com/calendar/r/eventedit", symbol: "calendar.badge.plus"),
  ]) { url, title in
    guard let name = workName(title, app: "Google Calendar") else { return nil }
    if let m = workMatch("^(/calendar/(?:u/[0-9]+/)?r/eventedit/[^/]+)$", url.path) {
      return ("Event", name, nil, workURL(url, path: m[1]))
    }
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    guard url.path.hasSuffix("/event"), let eid = items.first(where: { $0.name == "eid" }), eid.value?.isEmpty == false else { return nil }
    var parts = URLComponents(url: canonical(url), resolvingAgainstBaseURL: false)!
    parts.queryItems = [eid]
    return ("Event", name, nil, parts.url!)
  }

  // Proton Mail: messages inside built-in folders and custom labels at /u/<account>/<folder>/<id>.
  private static let protonScope = workRoutes("proton mail", "Proton Mail", [
    WorkRoute("^(/(?:u/([0-9]+)/)?(?:inbox|all-mail|almost-all-mail|sent|archive|starred)/[^/]+)(?:/|$)", "Message", detail: 2),
    WorkRoute("^(/(?:u/([0-9]+)/)?label/[^/]+)(?:/|$)", "Label", detail: 2),
  ], actions: [AppAction("Drafts", "https://mail.proton.me/u/0/drafts", symbol: "doc.text")])

  // Fastmail: messages and folders at /mail/<folder>/<thread.message>; u selects the signed-in account.
  private static let fastmailScope = AppScope("fastmail", kinds: ["Thread", "Folder"]) { url, title in
    guard let m = workMatch("^(/mail/([^/]+)(?:/(T[A-Za-z0-9]+(?:[.]M[A-Za-z0-9]+)?))?)/?$", url.path),
          !["Inbox", "Sent", "Drafts", "Spam", "Trash", "Archive", "Search"].contains(m[2]) || !m[3].isEmpty,
          let name = workName(title, app: "Fastmail") else { return nil }
    var parts = URLComponents(url: canonical(url), resolvingAgainstBaseURL: false)!
    parts.path = m[1]
    parts.queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "u" }
    return (m[3].isEmpty ? "Folder" : "Thread", name, parts.queryItems?.first?.value, parts.url!)
  }

  // Superhuman: threads at /<account>/thread/<id> and custom labels at /<account>/label/<name>.
  private static let superhumanScope = AppScope("superhuman", kinds: ["Thread", "Label"]) { url, title in
    guard let m = workMatch("^(/([^/]+)/(thread|label)/([^/]+))/?$", url.path),
          m[2].contains("@"), !(m[3] == "label" && ["inbox", "sent", "draft", "drafts", "trash", "spam", "all"].contains(m[4])) else { return nil }
    let name = cleanTitle(title, appName: "Superhuman").components(separatedBy: " • ").first ?? ""
    guard !name.isEmpty, name != "Superhuman" else { return nil }
    return (m[3] == "thread" ? "Thread" : "Label", name, m[2], workURL(url, path: m[1]))
  }

  // Calendly: booking pages at /<person>/<event>, excluding application and marketing routes.
  private static let calendlyScope = bookingScope("calendly", "Calendly")
  // Cal.com: event types at /event-types/<id> on the signed-in app.
  private static let calScope = workRoutes("cal.com", "Cal.com", [WorkRoute("^(/event-types/[0-9]+)(?:/|$)", "Event type")])

  private static func bookingScope(_ id: String, _ app: String) -> AppScope {
    AppScope(id, kinds: ["Event type"]) { url, title in
      let reserved: Set<String> = ["app", "event_types", "account", "integrations", "availability", "bookings", "settings", "help", "blog", "features", "teams", "routing", "login", "signup", "pricing", "d"]
      guard url.host != "app.cal.com", let m = workMatch("^(/([^/]+)/([^/]+))/?$", url.path), !reserved.contains(m[2]) else { return nil }
      let fallback = m[3].replacingOccurrences(of: "-", with: " ")
      return ("Event type", workName(title, app: app) ?? fallback, m[2], workURL(url, path: m[1]))
    }
  }

  // Google Docs: documents at /document/d/<id>; edit modes share one document.
  private static let googleDocsScope = googleEditor("google docs", "Google Docs", "document", "Document")
  // Google Sheets: spreadsheets at /spreadsheets/d/<id>; sheet tabs share one place.
  private static let googleSheetsScope = googleEditor("google sheets", "Google Sheets", "spreadsheets", "Spreadsheet")
  // Google Slides: decks at /presentation/d/<id>; individual slides share one place.
  private static let googleSlidesScope = googleEditor("google slides", "Google Slides", "presentation", "Presentation")

  private static func googleEditor(_ id: String, _ app: String, _ path: String, _ kind: String) -> AppScope {
    workRoutes(id, app, [
      WorkRoute("^(/\(path)/(?:u/[0-9]+/)?d/e/[A-Za-z0-9_-]+/(?:pub|pubhtml))(?:/|$)", kind),
      WorkRoute("^(/\(path)/(?:u/[0-9]+/)?d/(?!e(?:/|$))[A-Za-z0-9_-]+)(?:/|$)", kind),
    ],
      actions: [AppAction("New \(kind.lowercased())", "https://docs.google.com/\(path)/create", symbol: "doc.badge.plus")])
  }

  // Drive: files at /file/d/<id> and folders at /drive[/u/<account>]/folders/<id>.
  private static let driveScope = workRoutes("google drive", "Google Drive", [
    WorkRoute("^(/file/d/[^/]+)(?:/|$)", "File"),
    WorkRoute("^(/drive/(?:u/[0-9]+/)?folders/[^/]+)(?:/|$)", "Folder"),
  ], search: "https://drive.google.com/drive/u/0/search?q=[searchTerms]")

  // Dropbox: folders at /home/<path> and shared files at /scl/fi/<id>/<name>; rlkey grants access.
  private static let dropboxScope = AppScope("dropbox", kinds: ["Folder", "File"]) { url, title in
    guard let name = workName(title, app: "Dropbox") else { return nil }
    if url.path.hasPrefix("/home/"), url.path.count > 6 { return ("Folder", name, nil, canonical(url)) }
    guard let m = workMatch("^(/(?:scl/(fi|fo)|s)/[^/]+/[^/]+)", url.path) else { return nil }
    var parts = URLComponents(url: canonical(url), resolvingAgainstBaseURL: false)!
    parts.path = m[1]
    parts.queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "rlkey" }
    return (m[2] == "fo" ? "Folder" : "File", name, nil, parts.url!)
  }

  // Coda: documents at /d/<slug>_d<id>, with page suffixes beneath the document.
  private static let codaScope = workRoutes("coda", "Coda", [
    WorkRoute("^(/d/[^/]+_d[A-Za-z0-9_-]+)(?:/|$)", "Document"),
  ])

  // Airtable: bases at /app<id> and tables at /app<id>/tbl<id>; view ids are omitted.
  private static let airtableScope = workRoutes("airtable", "Airtable", [
    WorkRoute("^(/(app[A-Za-z0-9]+)/tbl[A-Za-z0-9]+)(?:/|$)", "Table", detail: 2),
    WorkRoute("^(/app[A-Za-z0-9]+)/?$", "Base"),
  ])

  // Evernote: notes at /shard/<shard>/nl/<user>/<guid> and /client/web?note=<guid>.
  private static let evernoteScope = AppScope("evernote", kinds: ["Note"]) { url, title in
    guard let name = workName(title, app: "Evernote") else { return nil }
    if let m = workMatch("^(/shard/[^/]+/nl/[0-9]+/[A-Fa-f0-9-]+)", url.path) {
      return ("Note", name, nil, workURL(url, path: m[1]))
    }
    guard url.path == "/client/web", let note = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "note" }),
          let value = note.value, UUID(uuidString: value) != nil else { return nil }
    var parts = URLComponents(url: canonical(url), resolvingAgainstBaseURL: false)!
    parts.queryItems = [note]
    return ("Note", name, nil, parts.url!)
  }

  // Craft: documents at /editor/d/<space>/<document> and shared documents at /s/<id>.
  private static let craftScope = workRoutes("craft", "Craft", [
    WorkRoute("^(/editor/d/([^/]+)/[^/]+)(?:/|$)", "Document", detail: 2),
    WorkRoute("^(/s/[A-Za-z0-9_-]+)(?:/|$)", "Document"),
  ])

  // Granola: notes at notes.granola.ai/d/<id> and folders at /f/<id> (its web pages; most people use the Mac app).
  private static let granolaScope = workRoutes("granola", "Granola", [
    WorkRoute("^(/d/[A-Za-z0-9-]+)(?:/|$)", "Note"), WorkRoute("^(/f/[A-Za-z0-9-]+)(?:/|$)", "Folder"),
  ])

  // Circleback: meetings at circleback.ai/meetings/<id>; the sharing link's meetingName/senderName are dropped.
  private static let circlebackScope = workRoutes("circleback", "Circleback", [
    WorkRoute("^(/meetings/[A-Za-z0-9_-]+)(?:/|$)", "Meeting"),
  ])

  // Otter: conversations at otter.ai/u/<id>.
  private static let otterScope = workRoutes("otter", "Otter.ai", [
    WorkRoute("^(/u/[A-Za-z0-9_-]+)(?:/|$)", "Conversation"),
  ])

  // Fireflies: meetings at app.fireflies.ai/view/<Name>::<id>.
  private static let firefliesScope = workRoutes("fireflies", "Fireflies", [
    WorkRoute("^(/view/[^/]+::[A-Za-z0-9]+)(?:/|$)", "Meeting"),
  ])

  // Fathom: calls at fathom.video/calls/<id> and shared calls at /share/<id>.
  private static let fathomScope = workRoutes("fathom", "Fathom", [
    WorkRoute("^(/calls/[A-Za-z0-9_-]+)(?:/|$)", "Call"), WorkRoute("^(/share/[A-Za-z0-9_-]+)(?:/|$)", "Call"),
  ])

  // tl;dv: meetings at tldv.io/app/meetings/<id>.
  private static let tldvScope = workRoutes("tl;dv", "tl;dv", [
    WorkRoute("^(/app/meetings/[A-Za-z0-9]+)(?:/|$)", "Meeting"),
  ])

  // Jira: issues at /browse/<key> and project boards at /jira/software/projects/<key>/boards/<id>.
  private static let jiraScope = workRoutes("jira", "Jira", [
    WorkRoute("^(/browse/([A-Z][A-Z0-9]+)-[0-9]+)(?:/|$)", "Issue", detail: 2),
    WorkRoute("^(/jira/software/projects/([^/]+)/boards/[0-9]+)(?:/|$)", "Board", detail: 2),
  ])

  // Asana: projects and tasks in the current /1/<workspace>/ routes and older /0/<project>/ routes.
  private static let asanaScope = workRoutes("asana", "Asana", [
    WorkRoute("^(/1/([0-9]+)/(?:project/[0-9]+/)?task/[0-9]+)(?:/|$)", "Task", detail: 2),
    WorkRoute("^(/1/([0-9]+)/project/[0-9]+)(?:/|$)", "Project", detail: 2),
    WorkRoute("^(/0/([0-9]+)/[0-9]+)(?:/|$)", "Task", detail: 2),
    WorkRoute("^(/0/[0-9]+)/(?:list|board|timeline|calendar)$", "Project"),
  ])

  // Trello: cards at /c/<short id> and boards at /b/<short id>.
  private static let trelloScope = workRoutes("trello", "Trello", [
    WorkRoute("^(/c/[A-Za-z0-9]+)(?:/|$)", "Card"), WorkRoute("^(/b/[A-Za-z0-9]+)(?:/|$)", "Board"),
  ], search: "https://trello.com/search?q=[searchTerms]")

  // ClickUp: tasks at /t/[workspace/]<id> and lists at /<workspace>/v/li/<id>.
  private static let clickupScope = workRoutes("clickup", "ClickUp", [
    WorkRoute("^(/t/(?:[0-9]+/)?[A-Za-z0-9_-]+)(?:/|$)", "Task"),
    WorkRoute("^(/([0-9]+)/v/li/[0-9]+)(?:/|$)", "List", detail: 2),
  ])

  // monday.com: boards at /boards/<id> and items at /boards/<id>/pulses/<id>.
  private static let mondayScope = workRoutes("monday.com", "monday.com", [
    WorkRoute("^(/boards/([0-9]+)/pulses/[0-9]+)(?:/|$)", "Item", detail: 2),
    WorkRoute("^(/boards/[0-9]+)(?:/|$)", "Board"),
  ])

  // Todoist: tasks and projects at /app/task/<slug-id> and /app/project/<slug-id>.
  private static let todoistScope = workRoutes("todoist", "Todoist", [
    WorkRoute("^(/app/task/[^/]+)(?:/|$)", "Task"), WorkRoute("^(/app/project/[^/]+)(?:/|$)", "Project"),
  ], actions: [AppAction("Inbox", "https://app.todoist.com/app/inbox", symbol: "tray")])

  // Basecamp: projects at /<account>/projects/<id> and to-dos at /<account>/buckets/<project>/todos/<id>.
  private static let basecampScope = workRoutes("basecamp", "Basecamp", [
    WorkRoute("^(/([0-9]+)/buckets/[0-9]+/todos/[0-9]+)(?:/|$)", "To-do", detail: 2),
    WorkRoute("^(/([0-9]+)/projects/[0-9]+)(?:/|$)", "Project", detail: 2),
  ])

  // Attio: records at /<workspace>/<object>/record/<id> and lists at /<workspace>/lists/<id>.
  private static let attioScope = workRoutes("attio", "Attio", [
    WorkRoute("^(/([^/]+)/[^/]+/record/[A-Za-z0-9-]+)(?:/|$)", "Record", detail: 2),
    WorkRoute("^(/([^/]+)/lists/[A-Za-z0-9-]+)(?:/|$)", "List", detail: 2),
  ])

  // HubSpot: contacts, companies and deals at /contacts/<portal>/record/<object>/<id>.
  private static let hubspotScope = workRoutes("hubspot", "HubSpot", [
    WorkRoute("^(/contacts/([0-9]+)/record/0-1/[0-9]+)(?:/|$)", "Contact", detail: 2),
    WorkRoute("^(/contacts/([0-9]+)/record/0-2/[0-9]+)(?:/|$)", "Company", detail: 2),
    WorkRoute("^(/contacts/([0-9]+)/record/0-3/[0-9]+)(?:/|$)", "Deal", detail: 2),
  ])

  // Intercom: conversations at /a/inbox/<workspace>/.../conversation/<id> and contacts at /a/apps/<workspace>/users/<id>.
  private static let intercomScope = workRoutes("intercom", "Intercom", [
    WorkRoute("^(/a/inbox/([^/]+)/[^?]*/conversation/[0-9]+)(?:/|$)", "Conversation", detail: 2),
    WorkRoute("^(/a/apps/([^/]+)/users/[^/]+)(?:/|$)", "Contact", detail: 2),
  ])

  // Figma: design files, FigJam boards and slide decks at /<type>/<key>; editor selection is view state.
  private static let figmaScope = workRoutes("figma", "Figma", [
    WorkRoute("^(/(?:design|file)/[A-Za-z0-9]+)(?:/|$)", "Design"),
    WorkRoute("^(/board/[A-Za-z0-9]+)(?:/|$)", "Board"),
    WorkRoute("^(/slides/[A-Za-z0-9]+)(?:/|$)", "Presentation"),
  ])

  // Canva: editable designs at /design/<id>/<token>/edit; retain the access token.
  private static let canvaScope = workRoutes("canva", "Canva", [
    WorkRoute("^(/design/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+/(?:edit|view))(?:/|$)", "Design"),
  ])

  // Framer: projects at /projects/<name>--<id>.
  private static let framerScope = workRoutes("framer", "Framer", [WorkRoute("^(/projects/[^/]+--[A-Za-z0-9]+)(?:/|$)", "Project")])

  // Miro: boards at /app/board/<id>.
  private static let miroScope = workRoutes("miro", "Miro", [WorkRoute("^(/app/board/[^/]+)(?:/|$)", "Board")])

  // Webflow: site designers at /design/<site>.
  private static let webflowScope = workRoutes("webflow", "Webflow", [WorkRoute("^(/design/[A-Za-z0-9_-]+)(?:/|$)", "Site")])

  // Pitch: presentations at /app/presentation/<id> and workspace folders beneath /app/folder/<id>.
  private static let pitchScope = workRoutes("pitch", "Pitch", [
    WorkRoute("^(/app/presentation/[A-Za-z0-9-]+)(?:/|$)", "Presentation"),
    WorkRoute("^(/app/folder/[A-Za-z0-9-]+)(?:/|$)", "Folder"),
  ])

  // Whimsical: boards and docs share /<slug>-<long id>.
  private static let whimsicalScope = workRoutes("whimsical", "Whimsical", [WorkRoute("^(/[^/]+-[A-Za-z0-9]{15,})(?:/|$)", "File")])

  // Spline: scenes at /file/<uuid>, including community files.
  private static let splineScope = workRoutes("spline", "Spline", [WorkRoute("^(/(?:community/)?file/[A-Fa-f0-9-]{36})(?:/|$)", "Scene")])

  // Excalidraw: collaborative rooms and shared drawings carry the id and decryption key in the fragment.
  private static let excalidrawScope = AppScope("excalidraw", kinds: ["Room", "Drawing"]) { url, title in
    guard let fragment = url.fragment, let m = workMatch("^(room|json)=([A-Za-z0-9_-]+),([A-Za-z0-9_-]+)$", fragment) else { return nil }
    let kind = m[1] == "room" ? "Room" : "Drawing"
    var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    parts.query = nil
    return (kind, workName(title, app: "Excalidraw") ?? "\(kind) \(m[2])", nil, parts.url!)
  }

  // Dribbble: shots at /shots/<number>-<slug> and designers at /<username>.
  private static let dribbbleScope = AppScope("dribbble", kinds: ["Shot", "Designer"], search: "https://dribbble.com/search/[searchTerms]") { url, title in
    if let m = workMatch("^(/shots/[0-9]+-[^/]+)(?:/|$)", url.path), let name = workName(title, app: "Dribbble") {
      let parts = name.components(separatedBy: " by ")
      return ("Shot", parts[0], parts.count > 1 ? parts.last : nil, workURL(url, path: m[1]))
    }
    let reserved: Set<String> = ["shots", "search", "designers", "following", "popular", "recent", "jobs", "pro", "signup", "session", "login", "about", "tags", "learn", "stories", "for-designers", "hiring", "advertise", "overtime", "settings", "account", "notifications", "messages", "privacy", "terms", "pricing", "resources", "guidelines", "contact", "cookies", "careers"]
    guard let m = workMatch("^(/([A-Za-z0-9_-]+))/?$", url.path), !reserved.contains(m[2]),
          let name = workName(title, app: "Dribbble") else { return nil }
    return ("Designer", name, nil, workURL(url, path: m[1]))
  }
}

/// `NSRegularExpression`s by pattern, made once (thread-safe).
private final class WorkRegexCache: @unchecked Sendable {
  private var regexes: [String: NSRegularExpression] = [:]
  private let lock = NSLock()

  func regex(_ pattern: String) -> NSRegularExpression? {
    lock.lock()
    defer { lock.unlock() }
    if let regex = regexes[pattern] { return regex }
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
    regexes[pattern] = regex
    return regex
  }
}
