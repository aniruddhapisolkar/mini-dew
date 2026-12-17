import Foundation

/// The favorite picker's built-in list: popular web apps by
/// category, each opening at its web app's own address. `hosts` are the hosts a visit to the app has (history entries on
/// them count as the app in "Your most visited").
public enum FavoriteCatalog {
  public struct App: Identifiable, Hashable, Sendable {
    /// Stable key (lowercased name).
    public var id: String
    public var name: String
    public var url: URL
    public var category: Category
    /// Every host the app lives on, `url`'s first (no "www.").
    public var hosts: [String]
    /// Extra search words.
    public var keywords: [String]

    init(_ name: String, _ url: String, _ category: Category, hosts extraHosts: [String] = [], keywords: [String] = []) {
      self.id = name.lowercased()
      self.name = name
      self.url = URL(string: url)!
      self.category = category
      let host = FavoriteCatalog.normalizedHost(self.url.host()) ?? ""
      self.hosts = [host] + extraHosts.filter { $0 != host }
      self.keywords = keywords
    }
  }

  public enum Category: String, CaseIterable, Hashable, Sendable {
    case chat, mail, docs, notes, projects, design, create, developer, ai, social, media, money, reading

    public var title: String {
      switch self {
      case .chat: return "Chat & calls"
      case .mail: return "Mail & calendar"
      case .docs: return "Docs & files"
      case .notes: return "Notes & meetings"
      case .projects: return "Projects & CRM"
      case .design: return "Design"
      case .create: return "Create"
      case .developer: return "Developer"
      case .ai: return "AI"
      case .social: return "Social"
      case .media: return "Music & video"
      case .money: return "Money & shopping"
      case .reading: return "Reading"
      }
    }
  }

  /// "www."-less, lowercased host.
  public static func normalizedHost(_ host: String?) -> String? {
    guard var host = host?.lowercased(), !host.isEmpty else { return nil }
    if host.hasPrefix("www.") { host.removeFirst(4) }
    return host
  }

  /// First app per host (see `app(for:)` for hosts several apps share).
  static let appByHost: [String: App] = {
    var map: [String: App] = [:]
    for app in all { for host in app.hosts where map[host] == nil { map[host] = app } }
    return map
  }()

  /// O(1) lookup by catalog app id (lowercased name).
  static let appByID: [String: App] = {
    var map: [String: App] = [:]
    map.reserveCapacity(all.count)
    for app in all where map[app.id] == nil { map[app.id] = app }
    return map
  }()

  public static let all: [App] = [
    // Chat & calls
    App("Slack", "https://app.slack.com/client", .chat, hosts: ["slack.com"], keywords: ["chat", "team"]),
    App("Discord", "https://discord.com/app", .chat, keywords: ["chat", "voice", "community"]),
    App("WhatsApp", "https://web.whatsapp.com", .chat, keywords: ["chat", "messages"]),
    App("Telegram", "https://web.telegram.org", .chat, keywords: ["chat", "messages"]),
    App("Messenger", "https://www.messenger.com", .chat, keywords: ["facebook", "chat", "messages"]),
    App("Microsoft Teams", "https://teams.microsoft.com", .chat, hosts: ["teams.live.com"], keywords: ["chat", "meetings", "calls"]),
    App("Google Chat", "https://chat.google.com", .chat, keywords: ["chat", "hangouts"]),
    App("Google Meet", "https://meet.google.com", .chat, keywords: ["video", "calls", "meetings"]),
    App("Zoom", "https://app.zoom.us", .chat, hosts: ["zoom.us"], keywords: ["video", "calls", "meetings"]),
    App("Element", "https://app.element.io", .chat, keywords: ["matrix", "chat"]),
    App("Snapchat", "https://www.snapchat.com/web", .chat, keywords: ["chat", "messages", "snaps"]),

    // Mail & calendar
    App("Gmail", "https://mail.google.com", .mail, keywords: ["email", "google mail", "inbox"]),
    App("Outlook", "https://outlook.live.com/mail/", .mail, hosts: ["outlook.office.com", "outlook.office365.com"], keywords: ["email", "hotmail", "calendar"]),
    App("Google Calendar", "https://calendar.google.com", .mail, keywords: ["calendar", "events", "schedule"]),
    App("Proton Mail", "https://mail.proton.me", .mail, keywords: ["email", "protonmail"]),
    App("Superhuman", "https://mail.superhuman.com", .mail, keywords: ["email", "inbox"]),
    App("Fastmail", "https://app.fastmail.com", .mail, keywords: ["email"]),
    App("iCloud Mail", "https://www.icloud.com/mail", .mail, hosts: ["icloud.com"], keywords: ["email", "apple"]),
    App("Notion Calendar", "https://calendar.notion.so", .mail, keywords: ["calendar", "cron"]),
    App("Calendly", "https://calendly.com/app", .mail, keywords: ["calendar", "scheduling", "meetings"]),
    App("Cal.com", "https://app.cal.com", .mail, keywords: ["calendar", "scheduling", "meetings"]),
    App("HEY", "https://app.hey.com", .mail, hosts: ["hey.com"], keywords: ["email", "basecamp"]),

    // Docs & files
    App("Notion", "https://www.notion.so", .docs, hosts: ["notion.com"], keywords: ["docs", "notes", "wiki"]),
    App("Google Docs", "https://docs.google.com/document/", .docs, hosts: ["docs.google.com"], keywords: ["documents", "writing"]),
    App("Google Sheets", "https://docs.google.com/spreadsheets/", .docs, keywords: ["spreadsheets", "excel"]),
    App("Google Slides", "https://docs.google.com/presentation/", .docs, keywords: ["presentations", "deck", "keynote"]),
    App("Google Drive", "https://drive.google.com", .docs, keywords: ["files", "storage"]),
    App("Dropbox", "https://www.dropbox.com/home", .docs, keywords: ["files", "storage"]),
    App("Coda", "https://coda.io", .docs, keywords: ["docs", "tables"]),
    App("Airtable", "https://airtable.com", .docs, keywords: ["database", "spreadsheets", "tables"]),
    App("Microsoft 365", "https://www.office.com", .docs, hosts: ["m365.cloud.microsoft"], keywords: ["word", "excel", "powerpoint", "office"]),
    App("Gamma", "https://gamma.app", .docs, keywords: ["slides", "decks", "presentations", "ai"]),
    App("QuillBot", "https://quillbot.com/paraphrasing-tool", .docs, keywords: ["paraphrase", "rewrite", "grammar"]),
    App("1Password", "https://my.1password.com", .docs, hosts: ["1password.com"], keywords: ["passwords", "vault", "logins"]),
    App("Bitwarden", "https://vault.bitwarden.com", .docs, hosts: ["vault.bitwarden.eu"], keywords: ["passwords", "vault", "logins"]),
    App("Grammarly", "https://app.grammarly.com", .docs, keywords: ["grammar", "writing", "spelling"]),
    App("OneDrive", "https://onedrive.live.com", .docs, hosts: ["onedrive.com"], keywords: ["files", "storage", "microsoft"]),
    App("DeepL", "https://www.deepl.com/translator", .docs, keywords: ["translate", "translation"]),
    App("Typeform", "https://admin.typeform.com", .docs, keywords: ["forms", "surveys"]),

    // Notes & meetings
    App("Granola", "https://notes.granola.ai", .notes, hosts: ["granola.ai"], keywords: ["meeting notes", "meetings", "notes", "ai"]),
    App("Circleback", "https://circleback.ai", .notes, hosts: ["app.circleback.ai"], keywords: ["meeting notes", "meetings", "notes", "ai"]),
    App("Otter", "https://otter.ai/home", .notes, keywords: ["meeting notes", "transcripts", "meetings"]),
    App("Fireflies", "https://app.fireflies.ai", .notes, hosts: ["fireflies.ai"], keywords: ["meeting notes", "transcripts", "meetings"]),
    App("Fathom", "https://fathom.video/home", .notes, keywords: ["meeting notes", "recordings", "meetings"]),
    App("tl;dv", "https://tldv.io/app/meetings", .notes, keywords: ["tldv", "meeting notes", "recordings", "meetings"]),
    App("Read AI", "https://app.read.ai", .notes, hosts: ["read.ai"], keywords: ["meeting notes", "meetings", "ai"]),
    App("Tactiq", "https://app.tactiq.io", .notes, hosts: ["tactiq.io"], keywords: ["meeting notes", "transcripts", "meetings"]),
    App("Krisp", "https://app.krisp.ai", .notes, hosts: ["krisp.ai"], keywords: ["meeting notes", "noise", "meetings"]),
    App("Evernote", "https://www.evernote.com/client/web", .notes, keywords: ["notes"]),
    App("Craft", "https://docs.craft.do", .notes, keywords: ["docs", "notes"]),
    App("Apple Notes", "https://www.icloud.com/notes", .notes, keywords: ["notes", "icloud", "apple"]),
    App("Google Keep", "https://keep.google.com", .notes, keywords: ["notes", "lists", "google"]),
    App("OneNote", "https://onenote.cloud.microsoft", .notes, hosts: ["onenote.com"], keywords: ["notes", "notebooks", "microsoft"]),
    App("Bear", "https://web.bear.app", .notes, keywords: ["notes", "markdown"]),
    App("Mem", "https://mem.ai", .notes, keywords: ["notes", "ai"]),
    App("Reflect", "https://reflect.app", .notes, keywords: ["notes", "journal"]),
    App("Heptabase", "https://app.heptabase.com", .notes, keywords: ["notes", "whiteboard", "research"]),
    App("Capacities", "https://app.capacities.io", .notes, keywords: ["notes", "knowledge"]),
    App("Tana", "https://app.tana.inc", .notes, keywords: ["notes", "outliner"]),

    // Projects & CRM
    App("Linear", "https://linear.app", .projects, keywords: ["issues", "tickets", "tasks"]),
    App("Jira", "https://home.atlassian.com", .projects, hosts: ["atlassian.com", "atlassian.net"], keywords: ["issues", "tickets", "atlassian", "confluence"]),
    App("Asana", "https://app.asana.com", .projects, keywords: ["tasks", "projects"]),
    App("Trello", "https://trello.com", .projects, keywords: ["boards", "kanban", "tasks"]),
    App("ClickUp", "https://app.clickup.com", .projects, keywords: ["tasks", "projects"]),
    App("monday.com", "https://monday.com", .projects, keywords: ["boards", "projects", "monday"]),
    App("Todoist", "https://app.todoist.com", .projects, keywords: ["tasks", "todo", "to-do"]),
    App("Basecamp", "https://launchpad.37signals.com", .projects, hosts: ["basecamp.com", "3.basecamp.com"], keywords: ["projects"]),
    App("Attio", "https://app.attio.com", .projects, keywords: ["crm", "sales"]),
    App("HubSpot", "https://app.hubspot.com", .projects, keywords: ["crm", "sales", "marketing"]),
    App("Intercom", "https://app.intercom.com", .projects, keywords: ["support", "inbox", "customers"]),
    App("Zapier", "https://zapier.com/app/home", .projects, keywords: ["automation", "zaps", "workflows"]),
    App("n8n", "https://app.n8n.cloud", .projects, hosts: ["n8n.cloud"], keywords: ["automation", "workflows"]),
    App("Salesforce", "https://login.salesforce.com", .projects, hosts: ["salesforce.com", "force.com"], keywords: ["crm", "sales"]),
    App("Zendesk", "https://www.zendesk.com/login/", .projects, hosts: ["zendesk.com"], keywords: ["support", "tickets", "customers"]),
    App("Google Analytics", "https://analytics.google.com", .projects, keywords: ["analytics", "traffic", "ga4"]),

    // Design
    App("Figma", "https://www.figma.com/files", .design, keywords: ["design", "figjam", "prototype"]),
    App("Canva", "https://www.canva.com", .design, keywords: ["design", "graphics"]),
    App("Framer", "https://framer.com/projects", .design, keywords: ["website", "design"]),
    App("Miro", "https://miro.com/app/dashboard/", .design, keywords: ["whiteboard", "boards"]),
    App("Webflow", "https://webflow.com/dashboard", .design, keywords: ["website", "cms"]),
    App("Pitch", "https://app.pitch.com", .design, keywords: ["presentations", "deck"]),
    App("Whimsical", "https://whimsical.com", .design, keywords: ["flowcharts", "wireframes", "whiteboard"]),
    App("Excalidraw", "https://excalidraw.com", .design, keywords: ["whiteboard", "sketch", "drawing"]),
    App("Spline", "https://app.spline.design", .design, keywords: ["3d", "design"]),
    App("Dribbble", "https://dribbble.com", .design, keywords: ["inspiration", "design"]),
    App("Paper", "https://app.paper.design", .design, hosts: ["paper.design"], keywords: ["design", "canvas", "code"]),
    App("Ploy", "https://ploy.ai", .design, keywords: ["landing pages", "website", "ai"]),
    App("Relume", "https://www.relume.ai/app", .design, hosts: ["relume.io"], keywords: ["sitemap", "wireframes", "website"]),

    // Create: images, video, music and voice
    App("Midjourney", "https://www.midjourney.com/imagine", .create, keywords: ["images", "art", "ai"]),
    App("Suno", "https://suno.com/create", .create, keywords: ["music", "songs", "ai"]),
    App("ElevenLabs", "https://elevenlabs.io/app", .create, keywords: ["voice", "speech", "tts", "ai"]),
    App("CapCut", "https://www.capcut.com/my-edit", .create, keywords: ["video", "editor"]),
    App("Higgsfield", "https://higgsfield.ai", .create, keywords: ["video", "images", "ai"]),
    App("Kling", "https://kling.ai/app", .create, hosts: ["klingai.com", "app.klingai.com"], keywords: ["video", "ai"]),
    App("Magnific", "https://www.magnific.com", .create, hosts: ["magnific.ai"], keywords: ["upscale", "images", "ai"]),
    App("Picsart", "https://picsart.com/create", .create, keywords: ["photo editor", "images"]),
    App("Photoroom", "https://www.photoroom.com", .create, hosts: ["app.photoroom.com"], keywords: ["product photos", "background"]),
    App("remove.bg", "https://www.remove.bg/upload", .create, keywords: ["background", "cutout", "remove bg"]),

    // Developer
    App("GitHub", "https://github.com", .developer, keywords: ["git", "code", "pull requests"]),
    App("GitLab", "https://gitlab.com", .developer, keywords: ["git", "code"]),
    App("Vercel", "https://vercel.com/dashboard", .developer, keywords: ["deploy", "hosting"]),
    App("Netlify", "https://app.netlify.com", .developer, keywords: ["deploy", "hosting"]),
    App("Cloudflare", "https://dash.cloudflare.com", .developer, keywords: ["dns", "hosting", "workers"]),
    App("Supabase", "https://supabase.com/dashboard", .developer, keywords: ["database", "postgres", "backend"]),
    App("Sentry", "https://sentry.io", .developer, keywords: ["errors", "monitoring"]),
    App("Postman", "https://web.postman.co", .developer, hosts: ["postman.co"], keywords: ["api", "http"]),
    App("Replit", "https://replit.com", .developer, keywords: ["code", "ide"]),
    App("Stack Overflow", "https://stackoverflow.com", .developer, keywords: ["questions", "code"]),
    App("AWS Console", "https://console.aws.amazon.com", .developer, keywords: ["amazon web services", "cloud"]),
    App("Cursor", "https://cursor.com/agents", .developer, keywords: ["code", "agents", "ide"]),
    App("Hugging Face", "https://huggingface.co", .developer, hosts: ["hf.co"], keywords: ["models", "datasets", "spaces"]),
    App("OpenRouter", "https://openrouter.ai", .developer, keywords: ["models", "api", "llm"]),
    App("Google AI Studio", "https://aistudio.google.com", .developer, keywords: ["gemini api", "prompts", "google"]),
    App("Base44", "https://app.base44.com", .developer, hosts: ["base44.com"], keywords: ["app builder", "ai"]),
    App("Tailscale", "https://console.tailscale.com/admin", .developer, hosts: ["login.tailscale.com"], keywords: ["vpn", "network", "machines"]),
    App("Devin", "https://app.devin.ai", .developer, hosts: ["devin.ai"], keywords: ["coding agent", "cognition", "agents"]),
    App("PostHog", "https://us.posthog.com", .developer, hosts: ["eu.posthog.com", "app.posthog.com", "posthog.com"], keywords: ["analytics", "feature flags", "replay"]),
    App("Datadog", "https://app.datadoghq.com", .developer, hosts: ["datadoghq.com", "datadoghq.eu"], keywords: ["monitoring", "logs", "dashboards"]),
    App("Heroku", "https://dashboard.heroku.com", .developer, hosts: ["heroku.com"], keywords: ["hosting", "deploy"]),
    App("Twilio", "https://console.twilio.com", .developer, keywords: ["sms", "voice api", "phone numbers"]),
    App("Bitbucket", "https://bitbucket.org", .developer, keywords: ["git", "code", "atlassian", "pull requests"]),
    App("PlanetScale", "https://app.planetscale.com", .developer, keywords: ["database", "mysql", "postgres"]),
    App("DigitalOcean", "https://cloud.digitalocean.com", .developer, keywords: ["droplets", "cloud", "hosting"]),
    App("Fly.io", "https://fly.io/dashboard", .developer, keywords: ["fly", "hosting", "deploy"]),
    App("Kaggle", "https://www.kaggle.com", .developer, keywords: ["datasets", "competitions", "machine learning"]),
    App("Bolt", "https://bolt.new", .developer, keywords: ["app builder", "stackblitz", "ai"]),

    // AI
    App("ChatGPT", "https://chatgpt.com", .ai, hosts: ["chat.openai.com"], keywords: ["openai", "gpt", "chat", "ai"]),
    App("Claude", "https://claude.ai", .ai, keywords: ["anthropic", "chat", "ai"]),
    App("Gemini", "https://gemini.google.com", .ai, keywords: ["google", "bard", "chat", "ai"]),
    App("Perplexity", "https://www.perplexity.ai", .ai, keywords: ["search", "ai"]),
    App("Grok", "https://grok.com", .ai, keywords: ["xai", "chat", "ai"]),
    App("Microsoft Copilot", "https://copilot.microsoft.com", .ai, hosts: ["copilot.com"], keywords: ["bing", "chat", "ai"]),
    App("Le Chat", "https://chat.mistral.ai", .ai, keywords: ["mistral", "chat", "ai"]),
    App("v0", "https://v0.app", .ai, hosts: ["v0.dev"], keywords: ["vercel", "ui", "code", "ai"]),
    App("Lovable", "https://lovable.dev", .ai, keywords: ["app builder", "code", "ai"]),
    App("DeepSeek", "https://chat.deepseek.com", .ai, keywords: ["chat", "ai"]),
    App("Meta AI", "https://www.meta.ai", .ai, keywords: ["llama", "chat", "ai"]),
    App("Kimi", "https://www.kimi.com", .ai, keywords: ["moonshot", "chat", "ai"]),
    App("Qwen", "https://chat.qwen.ai", .ai, keywords: ["alibaba", "chat", "ai"]),
    App("Z.ai", "https://chat.z.ai", .ai, keywords: ["glm", "chat", "ai"]),
    App("Character.ai", "https://character.ai", .ai, keywords: ["characters", "chat", "ai"]),
    App("Duck.ai", "https://duck.ai", .ai, keywords: ["duckduckgo", "private", "chat", "ai"]),
    App("Venice", "https://venice.ai/chat", .ai, keywords: ["private", "chat", "ai"]),
    App("NotebookLM", "https://notebook.google.com", .ai, hosts: ["notebooklm.google.com"], keywords: ["notebooks", "sources", "google", "ai"]),
    App("Manus", "https://manus.im/app", .ai, keywords: ["agent", "tasks", "ai"]),
    App("Genspark", "https://www.genspark.ai", .ai, keywords: ["agent", "search", "ai"]),
    App("LMArena", "https://arena.ai", .ai, hosts: ["lmarena.ai"], keywords: ["arena", "compare models", "leaderboard", "ai"]),
    App("OpenEvidence", "https://www.openevidence.com", .ai, keywords: ["medical", "doctors", "ai"]),
    App("TurboScribe", "https://turboscribe.ai/dashboard", .ai, keywords: ["transcribe", "transcripts", "ai"]),

    // Social
    App("X", "https://x.com", .social, hosts: ["twitter.com"], keywords: ["twitter", "tweets"]),
    App("Instagram", "https://www.instagram.com", .social, keywords: ["photos", "reels"]),
    App("Threads", "https://www.threads.com", .social, hosts: ["threads.net"], keywords: ["meta"]),
    App("LinkedIn", "https://www.linkedin.com", .social, keywords: ["jobs", "network"]),
    App("Reddit", "https://www.reddit.com", .social, keywords: ["forum", "communities"]),
    App("Facebook", "https://www.facebook.com", .social, keywords: ["meta"]),
    App("Bluesky", "https://bsky.app", .social, keywords: ["posts"]),
    App("Pinterest", "https://www.pinterest.com", .social, keywords: ["inspiration", "pins"]),
    App("TikTok", "https://www.tiktok.com", .social, keywords: ["videos"]),
    App("Hacker News", "https://news.ycombinator.com", .social, keywords: ["hn", "y combinator", "news"]),
    App("Product Hunt", "https://www.producthunt.com", .social, keywords: ["launches", "products"]),
    App("Bookface", "https://bookface.ycombinator.com", .social, keywords: ["yc", "y combinator", "founders"]),
    App("Mastodon", "https://mastodon.social", .social, keywords: ["fediverse", "toots", "posts"]),
    App("Strava", "https://www.strava.com/dashboard", .social, keywords: ["running", "cycling", "activities"]),
    App("Tumblr", "https://www.tumblr.com", .social, keywords: ["blogs", "posts"]),
    App("Letterboxd", "https://letterboxd.com", .social, keywords: ["films", "movies", "reviews"]),
    App("Quora", "https://www.quora.com", .social, keywords: ["questions", "answers"]),

    // Music & video
    App("YouTube", "https://www.youtube.com", .media, hosts: ["m.youtube.com"], keywords: ["videos"]),
    App("Spotify", "https://open.spotify.com", .media, hosts: ["spotify.com"], keywords: ["music", "podcasts"]),
    App("Apple Music", "https://music.apple.com", .media, keywords: ["music"]),
    App("YouTube Music", "https://music.youtube.com", .media, keywords: ["music"]),
    App("Netflix", "https://www.netflix.com", .media, keywords: ["movies", "shows", "tv"]),
    App("SoundCloud", "https://soundcloud.com", .media, keywords: ["music"]),
    App("Twitch", "https://www.twitch.tv", .media, keywords: ["streams", "gaming"]),
    App("Prime Video", "https://www.primevideo.com", .media, keywords: ["amazon", "movies", "shows"]),
    App("Disney+", "https://www.disneyplus.com", .media, keywords: ["disney plus", "movies", "shows"]),
    App("Loom", "https://www.loom.com/looms", .media, keywords: ["video", "recording", "screen"]),
    App("Plex", "https://app.plex.tv", .media, keywords: ["media server", "movies", "shows"]),
    App("Vimeo", "https://vimeo.com", .media, keywords: ["video", "videos"]),
    App("Bandcamp", "https://bandcamp.com", .media, keywords: ["music", "artists", "albums"]),
    App("Google Photos", "https://photos.google.com", .media, keywords: ["photos", "albums", "google"]),

    // Money & shopping
    App("Stripe", "https://dashboard.stripe.com", .money, keywords: ["payments", "billing"]),
    App("Mercury", "https://app.mercury.com", .money, keywords: ["bank", "banking"]),
    App("Ramp", "https://app.ramp.com", .money, keywords: ["cards", "expenses"]),
    App("PayPal", "https://www.paypal.com/myaccount/summary", .money, keywords: ["payments"]),
    App("Shopify", "https://admin.shopify.com", .money, keywords: ["store", "ecommerce"]),
    App("QuickBooks", "https://qbo.intuit.com", .money, keywords: ["accounting", "intuit"]),
    App("Coinbase", "https://www.coinbase.com", .money, keywords: ["crypto", "bitcoin"]),
    App("Amazon", "https://www.amazon.com", .money, keywords: ["shopping", "orders"]),
    App("Robinhood", "https://robinhood.com", .money, keywords: ["stocks", "trading", "investing"]),
    App("Revolut", "https://app.revolut.com", .money, keywords: ["bank", "banking", "cards"]),
    App("TradingView", "https://www.tradingview.com/chart/", .money, keywords: ["charts", "stocks", "trading"]),
    App("Polymarket", "https://polymarket.com", .money, keywords: ["prediction markets", "bets", "odds"]),

    // Reading
    App("Medium", "https://medium.com", .reading, keywords: ["articles", "blogs"]),
    App("Substack", "https://substack.com/home", .reading, keywords: ["newsletters"]),
    App("Feedly", "https://feedly.com", .reading, keywords: ["rss", "news"]),
    App("Readwise Reader", "https://read.readwise.io", .reading, keywords: ["read later", "highlights"]),
    App("Google News", "https://news.google.com", .reading, keywords: ["news"]),
    App("Goodreads", "https://www.goodreads.com", .reading, keywords: ["books", "reading"]),
    App("Zotero", "https://www.zotero.org/mylibrary", .reading, keywords: ["citations", "papers", "references"]),
  ]
}
