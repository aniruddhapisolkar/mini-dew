import Foundation

/// Web apps added to the catalog after the first set (Paper, Gamma, Ploy; the most visited AI web products, a16z's
/// list by monthly visits, August 2026; Bookface): the places of the AI, developer and social ones (`moreScopes` holds
/// every app of those categories). Their chats and projects are read from the address they keep; a title alone names
/// nothing ("DeepSeek - Into the Unknown"), so a page needs both.
extension AppScopes {
  static let newScopes: [AppScope] = [
    deepSeek, metaAI, kimi, qwen, zAI, characterAI, duckAI, venice, notebookLM, manus, genspark, lmArena, openEvidence,
    turboScribe, cursor, huggingFace, openRouter, aiStudio, base44, bookface,
  ]

  /// A chat app whose chats live at `host/<marker>/<id>` (one of `markers`), titled "Name - App".
  private static func chats(_ appID: String, host: String, markers: Set<String>, appNames: [String], search: String? = nil,
                            newChat: String) -> AppScope {
    AppScope(appID, kinds: ["Chat"], search: search, actions: [AppAction("New chat", newChat, symbol: "square.and.pencil")]) { url, title in
      let path = segments(url)
      let name = appNames.reduce(plain(title)) { cleanTitle($0, appName: $1) }
      guard site(url) == FavoriteCatalog.normalizedHost(host), let marker = path.firstIndex(where: markers.contains), path.count > marker + 1,
            !name.isEmpty, !appNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
      return found("Chat", name, nil, address(host, Array(path.prefix(marker + 2))))
    }
  }

  // MARK: AI

  /// DeepSeek: chats (`chat.deepseek.com/a/chat/s/<id>`), titled "Name - DeepSeek".
  private static let deepSeek = chats("deepseek", host: "chat.deepseek.com", markers: ["s"], appNames: ["DeepSeek"],
                                      newChat: "https://chat.deepseek.com/")
  /// Meta AI: chats (`meta.ai/prompt/<id>`, `/c/<id>`).
  private static let metaAI = chats("meta ai", host: "www.meta.ai", markers: ["prompt", "c"], appNames: ["Meta AI"],
                                    newChat: "https://www.meta.ai/")
  /// Kimi: chats (`kimi.com/chat/<id>`).
  private static let kimi = chats("kimi", host: "www.kimi.com", markers: ["chat"], appNames: ["Kimi", "Kimi AI"], newChat: "https://www.kimi.com/")
  /// Qwen: chats (`chat.qwen.ai/c/<id>`).
  private static let qwen = chats("qwen", host: "chat.qwen.ai", markers: ["c"], appNames: ["Qwen", "Qwen Chat"], newChat: "https://chat.qwen.ai/")
  /// Z.ai: chats (`chat.z.ai/c/<id>`).
  private static let zAI = chats("z.ai", host: "chat.z.ai", markers: ["c"], appNames: ["Z.ai", "Z.ai Chat"], newChat: "https://chat.z.ai/")
  /// Venice: chats (`venice.ai/chat/<id>`).
  private static let venice = chats("venice", host: "venice.ai", markers: ["chat"], appNames: ["Venice", "Venice AI", "Venice.ai"],
                                    newChat: "https://venice.ai/chat")
  /// LMArena (arena.ai, lmarena.ai before): chats (`/c/<id>`).
  private static let lmArena = AppScope("lmarena", kinds: ["Chat"], actions: [AppAction("New chat", "https://arena.ai/", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard ["arena.ai", "lmarena.ai"].contains(site(url)), path.count >= 2, path[0] == "c",
          let name = named(title, "LMArena", "Arena") else { return nil }
    return found("Chat", name, nil, address(site(url), ["c", path[1]]))
  }

  /// Character.ai: characters you've chatted with (`character.ai/chat/<id>`), titled by the character.
  private static let characterAI = AppScope("character.ai", kinds: ["Character"],
                                            actions: [AppAction("Discover", "https://character.ai/", symbol: "sparkles")]) { url, title in
    let path = segments(url)
    guard path.count >= 2, path[0] == "chat", let name = named(title, "character.ai", "Character.AI", "Character AI") else { return nil }
    return found("Character", name, nil, address("character.ai", ["chat", path[1]]))
  }

  /// Duck.ai keeps its chats on this Mac, not in addresses: no places, only its search (a question asked there).
  private static let duckAI = AppScope("duck.ai", kinds: ["Chat"], search: "https://duckduckgo.com/?q=[searchTerms]&ia=chat",
                                       actions: [AppAction("New chat", "https://duck.ai/", symbol: "square.and.pencil")]) { _, _ in nil }

  /// NotebookLM: notebooks (`notebook.google.com/notebook/<id>`, notebooklm.google.com before), titled by the notebook.
  private static let notebookLM = AppScope("notebooklm", kinds: ["Notebook"],
                                           actions: [AppAction("Notebooks", "https://notebook.google.com/", symbol: "books.vertical")]) { url, title in
    let path = segments(url)
    guard ["notebook.google.com", "notebooklm.google.com"].contains(site(url)), path.count >= 2, path[0] == "notebook",
          let name = named(title, "NotebookLM", "Google NotebookLM") else { return nil }
    return found("Notebook", name, nil, address(site(url), ["notebook", path[1]]))
  }

  /// Manus: tasks (`manus.im/app/<id>`), titled by the task.
  private static let manus = AppScope("manus", kinds: ["Task"], actions: [AppAction("New task", "https://manus.im/app", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard path.count >= 2, path[0] == "app", let name = named(title, "Manus") else { return nil }
    return found("Task", name, nil, address("manus.im", ["app", path[1]]))
  }

  /// Genspark: chats with its agents (`genspark.ai/agents?id=<id>`).
  private static let genspark = AppScope("genspark", kinds: ["Chat"], actions: [AppAction("New chat", "https://www.genspark.ai/", symbol: "square.and.pencil")]) { url, title in
    guard segments(url).first == "agents", let id = queryValue(url, "id"), let name = named(title, "Genspark") else { return nil }
    return found("Chat", name, nil, address("www.genspark.ai", ["agents"], query: [("id", id)]))
  }

  /// OpenEvidence: questions asked (`openevidence.com/ask/<id>`).
  private static let openEvidence = AppScope("openevidence", kinds: ["Question"],
                                             actions: [AppAction("New question", "https://www.openevidence.com/", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard path.count >= 2, path[0] == "ask", let name = named(title, "OpenEvidence") else { return nil }
    return found("Question", name, nil, address("www.openevidence.com", ["ask", path[1]]))
  }

  /// TurboScribe: transcripts (`turboscribe.ai/transcript/<id>`), titled by the file.
  private static let turboScribe = AppScope("turboscribe", kinds: ["Transcript"],
                                            actions: [AppAction("Transcribe a file", "https://turboscribe.ai/dashboard", symbol: "waveform")]) { url, title in
    let path = segments(url)
    guard path.count >= 2, path[0] == "transcript", let name = named(title, "TurboScribe") else { return nil }
    return found("Transcript", name, nil, address("turboscribe.ai", ["transcript", path[1]]))
  }

  // MARK: Developer

  /// Cursor on the web: its background agents (`cursor.com/agents?selectedBcId=<id>`, or `/agents/<id>`).
  private static let cursor = AppScope("cursor", kinds: ["Agent"], actions: [AppAction("Agents", "https://cursor.com/agents", symbol: "cursorarrow.rays")]) { url, title in
    let path = segments(url)
    guard path.first == "agents", let name = named(title, "Cursor", "Cursor Agents") else { return nil }
    if let id = queryValue(url, "selectedBcId") { return found("Agent", name, nil, address("cursor.com", ["agents"], query: [("selectedBcId", id)])) }
    return path.count >= 2 ? found("Agent", name, nil, address("cursor.com", ["agents", path[1]])) : nil
  }

  /// Hugging Face's own pages: not an owner.
  private static let huggingFaceReserved: Set<String> = [
    "models", "datasets", "spaces", "docs", "blog", "settings", "login", "join", "pricing", "papers", "collections",
    "organizations", "search", "learn", "chat", "tasks", "posts", "new", "new-space", "new-dataset", "inference", "enterprise",
    "notifications", "welcome", "huggingchat", "api", "terms-of-service", "privacy", "changelog",
  ]

  /// Hugging Face: models (`huggingface.co/<owner>/<name>`), datasets (`/datasets/<owner>/<name>`), Spaces
  /// (`/spaces/<owner>/<name>`) and papers (`/papers/<id>`). Its search finds models.
  private static let huggingFace = AppScope(
    "hugging face", kinds: ["Model", "Dataset", "Space", "Paper"], search: "https://huggingface.co/models?search=[searchTerms]",
    actions: [AppAction("New model", "https://huggingface.co/new", symbol: "plus"),
              AppAction("New Space", "https://huggingface.co/new-space", symbol: "plus.square")]
  ) { url, title in
    let path = segments(url)
    let host = "huggingface.co"
    guard ["huggingface.co", "hf.co"].contains(site(url)), let first = path.first else { return nil }
    switch first {
    case "datasets", "spaces":
      guard path.count >= 3 else { return nil }
      return found(first == "datasets" ? "Dataset" : "Space", "\(path[1])/\(path[2])", nil, address(host, Array(path.prefix(3))))
    case "papers":
      guard path.count >= 2, let name = named(title, "Hugging Face") else { return nil }
      return found("Paper", dropping(name, prefix: "Paper page - "), nil, address(host, ["papers", path[1]]))
    default:
      guard path.count >= 2, !huggingFaceReserved.contains(first) else { return nil }
      return found("Model", "\(first)/\(path[1])", nil, address(host, [first, path[1]]))
    }
  }

  /// OpenRouter's own pages: not a model's maker.
  private static let openRouterReserved: Set<String> = [
    "models", "chat", "settings", "docs", "api", "activity", "keys", "credits", "rankings", "apps", "announcements", "privacy",
    "terms", "enterprise", "providers", "sign-in", "sign-up", "about", "careers", "pricing", "workspaces", "logs", "status",
  ]

  /// OpenRouter: models (`openrouter.ai/<maker>/<model>`). Its search finds models.
  private static let openRouter = AppScope("openrouter", kinds: ["Model"], search: "https://openrouter.ai/models?q=[searchTerms]",
                                           actions: [AppAction("Chat", "https://openrouter.ai/chat", symbol: "bubble.left"),
                                                     AppAction("Keys", "https://openrouter.ai/settings/keys", symbol: "key")]) { url, _ in
    let path = segments(url)
    guard site(url) == "openrouter.ai", path.count >= 2, !openRouterReserved.contains(path[0]) else { return nil }
    return found("Model", "\(path[0])/\(path[1])", nil, address("openrouter.ai", [path[0], path[1]]))
  }

  /// Google AI Studio: prompts (`aistudio.google.com/prompts/<id>`) and apps (`/apps/<kind>/<id>`), titled by them.
  private static let aiStudio = AppScope("google ai studio", kinds: ["Prompt", "App"],
                                         actions: [AppAction("New prompt", "https://aistudio.google.com/prompts/new_chat", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard site(url) == "aistudio.google.com", path.count >= 2, let name = named(title, "Google AI Studio", "AI Studio") else { return nil }
    switch path[0] {
    case "prompts" where path[1] != "new_chat": return found("Prompt", name, nil, address("aistudio.google.com", ["prompts", path[1]]))
    case "apps" where path.count >= 3: return found("App", name, nil, address("aistudio.google.com", Array(path.prefix(3))))
    default: return nil
    }
  }

  /// Base44: apps (`app.base44.com/apps/<id>/…`), titled by the app.
  private static let base44 = AppScope("base44", kinds: ["App"], actions: [AppAction("New app", "https://app.base44.com/", symbol: "plus.square")]) { url, title in
    let path = segments(url)
    guard path.count >= 2, path[0] == "apps", let name = named(title, "Base44") else { return nil }
    return found("App", name, nil, address("app.base44.com", ["apps", path[1]]))
  }

  // MARK: Social

  /// Bookface: posts (`bookface.ycombinator.com/posts/<id>`), companies (`/company/<id>`) and people (`/user/<id>`),
  /// titled "Name | Bookface". Its search searches Bookface.
  private static let bookface = AppScope("bookface", kinds: ["Post", "Company", "Person"],
                                         search: "https://bookface.ycombinator.com/search?query=[searchTerms]",
                                         actions: [AppAction("Posts", "https://bookface.ycombinator.com/posts", symbol: "text.bubble")]) { url, title in
    let path = segments(url)
    guard site(url) == "bookface.ycombinator.com", path.count >= 2, let name = named(title, "Bookface") else { return nil }
    let kind = ["posts": "Post", "company": "Company", "user": "Person"][path[0]]
    return kind.flatMap { found($0, name, nil, address("bookface.ycombinator.com", [path[0], path[1]])) }
  }
}
