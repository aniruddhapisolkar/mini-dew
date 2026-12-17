import Foundation

/// The catalog's third batch of web apps (from what people talk about on Hacker News, Reddit and X): the places of the
/// developer, social, media, money and reading ones (`moreScopes` holds every app of
/// those categories). Each reads only the addresses it keeps for a place; settings, sign-in, search and marketing pages
/// are not places.
extension AppScopes {
  static let batch3Scopes: [AppScope] = [
    tailscale, devin, postHog, datadog, heroku, twilio, bitbucket, planetScale, digitalOcean, flyIO, kaggle, bolt,
    mastodon, strava, tumblr, letterboxd, quora,
    plex, vimeo, bandcamp, googlePhotos,
    robinhood, revolut, tradingView, polymarket,
    goodreads, zotero,
  ]

  // MARK: Developer

  /// Tailscale: machines (`console.tailscale.com/admin/machines/<tailnet IP>`; `login.tailscale.com` before July 2026),
  /// named by their address in the tailnet.
  private static let tailscale = AppScope("tailscale", kinds: ["Machine"],
                                          actions: [AppAction("Machines", "https://console.tailscale.com/admin/machines", symbol: "desktopcomputer")]) { url, title in
    let path = segments(url)
    let host = site(url)
    guard ["console.tailscale.com", "login.tailscale.com"].contains(host), path.count >= 3, path[0] == "admin", path[1] == "machines",
          path[2].split(separator: ".").count == 4 || path[2].contains(":") else { return nil }
    return found("Machine", named(title, "Tailscale", "Machines") ?? path[2], path[2], address(host, ["admin", "machines", path[2]]))
  }

  /// Devin: sessions (`app.devin.ai/sessions/<id>`), titled by the session.
  private static let devin = AppScope("devin", kinds: ["Session"],
                                      actions: [AppAction("New session", "https://app.devin.ai/", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard site(url) == "app.devin.ai", path.count >= 2, path[0] == "sessions", let name = named(title, "Devin") else { return nil }
    return found("Session", name, nil, address("app.devin.ai", ["sessions", path[1]]))
  }

  /// PostHog: insights, dashboards and feature flags of a project (`us.posthog.com/project/<id>/insights/<short id>`,
  /// `/dashboard/<id>`, `/feature_flags/<id>`; eu. and app. too), titled "Name • Kind • PostHog".
  private static let postHog = AppScope("posthog", kinds: ["Insight", "Dashboard", "Feature flag"],
                                        actions: [AppAction("Home", "https://us.posthog.com/", symbol: "house")]) { url, title in
    let path = segments(url)
    let host = site(url)
    guard ["us.posthog.com", "eu.posthog.com", "app.posthog.com"].contains(host), path.count >= 4, path[0] == "project",
          let kind = ["insights": "Insight", "dashboard": "Dashboard", "feature_flags": "Feature flag"][path[2]],
          path[3] != "new", let name = named(before(plain(title), " • "), "PostHog") else { return nil }
    return found(kind, name, nil, address(host, Array(path.prefix(4))))
  }

  /// Datadog: dashboards (`app.datadoghq.com/dashboard/<abc-def-ghi>/<name>`), monitors (`/monitors/<id>`) and notebooks
  /// (`/notebook/<id>/<name>`), titled "Name | Datadog".
  private static let datadog = AppScope("datadog", kinds: ["Dashboard", "Monitor", "Notebook"],
                                        actions: [AppAction("Dashboards", "https://app.datadoghq.com/dashboard/lists", symbol: "rectangle.3.group"),
                                                  AppAction("Logs", "https://app.datadoghq.com/logs", symbol: "list.bullet.rectangle")]) { url, title in
    let path = segments(url)
    let host = site(url)
    guard host.hasSuffix("datadoghq.com") || host.hasSuffix("datadoghq.eu"), path.count >= 2,
          let name = named(title, "Datadog") else { return nil }
    switch path[0] {
    case "dashboard" where path[1].split(separator: "-").count == 3: return found("Dashboard", name, nil, address(host, ["dashboard", path[1]]))
    case "monitors" where path[1].allSatisfy(\.isNumber): return found("Monitor", name, nil, address(host, ["monitors", path[1]]))
    case "notebook" where path[1].allSatisfy(\.isNumber): return found("Notebook", name, nil, address(host, ["notebook", path[1]]))
    default: return nil
    }
  }

  /// Heroku: apps (`dashboard.heroku.com/apps/<name>`, with its resources, deploys and settings under it), named by the
  /// address.
  private static let heroku = AppScope("heroku", kinds: ["App"],
                                       actions: [AppAction("New app", "https://dashboard.heroku.com/new-app", symbol: "plus.square")]) { url, _ in
    let path = segments(url)
    guard site(url) == "dashboard.heroku.com", path.count >= 2, path[0] == "apps", isHandle(path[1], max: 60, extra: "-") else { return nil }
    return found("App", path[1], nil, address("dashboard.heroku.com", ["apps", path[1]]))
  }

  /// Twilio: phone numbers (`console.twilio.com/<region>/develop/phone-numbers/manage/incoming/<PN id>/…`), titled by
  /// the number.
  private static let twilio = AppScope("twilio", kinds: ["Phone number"],
                                       actions: [AppAction("Phone numbers", "https://console.twilio.com/us1/develop/phone-numbers/manage/incoming",
                                                           symbol: "phone")]) { url, title in
    let path = segments(url)
    guard site(url) == "console.twilio.com", let at = path.firstIndex(of: "incoming"), path.count > at + 1, path[at + 1].hasPrefix("PN"),
          let name = named(title, "Twilio", "Twilio Console") else { return nil }
    return found("Phone number", name, nil, address("console.twilio.com", Array(path.prefix(at + 2))))
  }

  /// Bitbucket's own pages: not a workspace.
  private static let bitbucketReserved: Set<String> = [
    "account", "dashboard", "product", "blog", "site", "support", "repo", "workspace", "socialauth", "-", "!api", "api",
    "login", "signup", "logout", "search", "snippets", "pricing", "features", "get-started", "integrations", "auth",
  ]

  /// Bitbucket: repositories (`bitbucket.org/<workspace>/<repo>`) and their pull requests (`/pull-requests/<n>`).
  private static let bitbucket = AppScope("bitbucket", kinds: ["Repository", "Pull request"],
                                          actions: [AppAction("New repository", "https://bitbucket.org/repo/create", symbol: "plus.square")]) { url, title in
    let path = segments(url)
    guard site(url) == "bitbucket.org", path.count >= 2, !bitbucketReserved.contains(path[0].lowercased()),
          isHandle(path[0], max: 60, extra: "-_."), isHandle(path[1], max: 100, extra: "-_.") else { return nil }
    if path.count >= 4, path[2] == "pull-requests", path[3].allSatisfy(\.isNumber) {
      let name = named(title, "Bitbucket").map { before($0, " — ") } ?? "#\(path[3])"
      return found("Pull request", name, "\(path[0])/\(path[1])", address("bitbucket.org", Array(path.prefix(4))))
    }
    return found("Repository", path[1], path[0], address("bitbucket.org", [path[0], path[1]]))
  }

  /// PlanetScale: databases (`app.planetscale.com/<org>/<database>`, branches and settings under it), named by the
  /// address.
  private static let planetScale = AppScope("planetscale", kinds: ["Database"],
                                            actions: [AppAction("Databases", "https://app.planetscale.com/", symbol: "cylinder.split.1x2")]) { url, _ in
    let path = segments(url)
    guard site(url) == "app.planetscale.com", path.count >= 2, !["~", "new", "settings", "sign-in", "sign-up", "invitations"].contains(path[0]),
          isHandle(path[0], max: 60, extra: "-_"), isHandle(path[1], max: 60, extra: "-_"),
          !["settings", "billing", "members", "usage", "audit-log", "new"].contains(path[1]) else { return nil }
    return found("Database", path[1], path[0], address("app.planetscale.com", [path[0], path[1]]))
  }

  /// DigitalOcean: Droplets (`cloud.digitalocean.com/droplets/<id>`), apps (`/apps/<id>`) and projects
  /// (`/projects/<id>`), titled by them.
  private static let digitalOcean = AppScope("digitalocean", kinds: ["Droplet", "App", "Project"],
                                             actions: [AppAction("New Droplet", "https://cloud.digitalocean.com/droplets/new", symbol: "plus.square")]) { url, title in
    let path = segments(url)
    guard site(url) == "cloud.digitalocean.com", path.count >= 2, path[1] != "new",
          let kind = ["droplets": "Droplet", "apps": "App", "projects": "Project"][path[0]],
          path[1].allSatisfy({ $0.isNumber || $0.isHexDigit || $0 == "-" }),
          let name = named(before(plain(title), " | "), "DigitalOcean") else { return nil }
    return found(kind, name, nil, address("cloud.digitalocean.com", [path[0], path[1]]))
  }

  /// Fly.io: apps (`fly.io/apps/<name>`, its machines and monitoring under it), named by the address.
  private static let flyIO = AppScope("fly.io", kinds: ["App"],
                                      actions: [AppAction("Dashboard", "https://fly.io/dashboard", symbol: "square.grid.2x2")]) { url, _ in
    let path = segments(url)
    guard site(url) == "fly.io", path.count >= 2, path[0] == "apps", path[1] != "new", isHandle(path[1], max: 63, extra: "-") else { return nil }
    return found("App", path[1], nil, address("fly.io", ["apps", path[1]]))
  }

  /// Kaggle: competitions (`kaggle.com/competitions/<name>`), datasets (`/datasets/<owner>/<name>`), notebooks
  /// (`/code/<owner>/<name>`) and models (`/models/<owner>/<name>`), titled "Name | Kaggle".
  private static let kaggle = AppScope("kaggle", kinds: ["Competition", "Dataset", "Notebook", "Model"],
                                       search: "https://www.kaggle.com/search?q=[searchTerms]",
                                       actions: [AppAction("Datasets", "https://www.kaggle.com/datasets", symbol: "tablecells")]) { url, title in
    let path = segments(url)
    let host = "www.kaggle.com"
    guard site(url) == "kaggle.com", path.count >= 2 else { return nil }
    let name = named(title, "Kaggle")
    if path[0] == "competitions", !["new"].contains(path[1]) {
      return found("Competition", name ?? words(path[1]), nil, address(host, ["competitions", path[1]]))
    }
    guard path.count >= 3, let kind = ["datasets": "Dataset", "code": "Notebook", "models": "Model"][path[0]], path[2] != "new" else { return nil }
    return found(kind, name ?? words(path[2]), path[1], address(host, Array(path.prefix(3))))
  }

  /// Bolt: projects (`bolt.new/~/<id>`), titled by the project.
  private static let bolt = AppScope("bolt", kinds: ["Project"],
                                     actions: [AppAction("New project", "https://bolt.new/", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard site(url) == "bolt.new", path.count >= 2, path[0] == "~", let name = named(title, "Bolt", "bolt.new", "Bolt.new") else { return nil }
    return found("Project", name, nil, address("bolt.new", ["~", path[1]]))
  }

  // MARK: Social

  /// Mastodon (mastodon.social): people (`/@name`) and posts (`/@name/<id>`).
  private static let mastodon = AppScope("mastodon", kinds: ["Person", "Post"],
                                         actions: [AppAction("Home", "https://mastodon.social/home", symbol: "house"),
                                                   AppAction("New post", "https://mastodon.social/publish", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard site(url) == "mastodon.social", let first = path.first, first.hasPrefix("@"), first.count > 1 else { return nil }
    let handle = String(first.dropFirst())
    guard isHandle(handle, max: 60, extra: "_.@-") else { return nil }
    if path.count >= 2, path[1].allSatisfy(\.isNumber) {
      return found("Post", named(title, "Mastodon") ?? "@\(handle)", "@\(handle)", address("mastodon.social", [first, path[1]]))
    }
    guard path.count == 1 else { return nil }
    return found("Person", named(title, "Mastodon").map { before($0, " (@") } ?? "@\(handle)", "@\(handle)", address("mastodon.social", [first]))
  }

  /// Strava: activities and routes (`strava.com/activities/<id>`, `/routes/<id>`), athletes
  /// (`/athletes/<id>`) and clubs (`/clubs/<name>`), titled "Name | Kind | Strava".
  private static let strava = AppScope("strava", kinds: ["Activity", "Route", "Athlete", "Club"],
                                       actions: [AppAction("Dashboard", "https://www.strava.com/dashboard", symbol: "figure.run"),
                                                 AppAction("New route", "https://www.strava.com/maps/create", symbol: "map")]) { url, title in
    let path = segments(url)
    guard site(url) == "strava.com", path.count >= 2, path[1] != "new",
          let kind = ["activities": "Activity", "routes": "Route", "athletes": "Athlete", "clubs": "Club"][path[0]],
          path[0] == "clubs" || path[1].allSatisfy(\.isNumber),
          let name = named(titleParts(plain(title)).first ?? "", "Strava") else { return nil }
    return found(kind, name, nil, address("www.strava.com", [path[0], path[1]]))
  }

  /// Tumblr's own pages: not a blog.
  private static let tumblrReserved: Set<String> = [
    "dashboard", "explore", "search", "tagged", "settings", "likes", "following", "inbox", "messaging", "new", "login", "register",
    "logout", "blog", "about", "help", "policy", "privacy", "docs", "apps", "communities", "activity", "premium", "tumblrmart",
    "shop", "reblog", "edit", "post", "customize", "change-palette", "lookup", "account", "onboarding", "oauth", "notifications",
  ]

  /// Tumblr: blogs (`tumblr.com/<blog>`, `<blog>.tumblr.com`) and posts (`tumblr.com/<blog>/<id>/…`,
  /// `<blog>.tumblr.com/post/<id>/…`). Its search searches Tumblr.
  private static let tumblr = AppScope("tumblr", kinds: ["Blog", "Post"], search: "https://www.tumblr.com/search/[searchTerms]",
                                       actions: [AppAction("Dashboard", "https://www.tumblr.com/dashboard", symbol: "house"),
                                                 AppAction("New post", "https://www.tumblr.com/new", symbol: "square.and.pencil")]) { url, title in
    var path = segments(url)
    let host = site(url)
    let blog: String
    if host == "tumblr.com" {
      guard let first = path.first, !tumblrReserved.contains(first.lowercased()) else { return nil }
      blog = first; path.removeFirst()
    } else if host.hasSuffix(".tumblr.com"), let sub = host.split(separator: ".").first, host.split(separator: ".").count == 3 {
      blog = String(sub)
      if path.first == "post" { path.removeFirst() } else if !path.isEmpty { return nil }
    } else { return nil }
    guard isHandle(blog, max: 32, extra: "-") else { return nil }
    let name = named(title, "Tumblr")
    if let id = path.first {
      guard id.allSatisfy(\.isNumber) else { return nil }
      return found("Post", name ?? blog, blog, address("www.tumblr.com", [blog, id]))
    }
    return found("Blog", name ?? blog, blog, address("www.tumblr.com", [blog]))
  }

  /// Letterboxd's own pages: not a member.
  private static let letterboxdReserved: Set<String> = [
    "film", "films", "lists", "members", "journal", "search", "settings", "sign-in", "create-account", "pro", "about", "welcome",
    "activity", "showdown", "tag", "director", "actor", "studio", "year", "decade", "genre", "list", "legal", "contact", "apps",
    "api", "patron", "upgrade", "s", "crew", "writer", "producer", "people",
  ]

  /// Letterboxd: films (`letterboxd.com/film/<name>/`), titled "Name (Year) directed by …", and lists
  /// (`/<member>/list/<name>/`). Its search finds films and people.
  private static let letterboxd = AppScope("letterboxd", kinds: ["Film", "List"], search: "https://letterboxd.com/search/[searchTerms]/",
                                           actions: [AppAction("Films", "https://letterboxd.com/films/", symbol: "film")]) { url, title in
    let path = segments(url)
    guard site(url) == "letterboxd.com", path.count >= 2 else { return nil }
    let name = named(title, "Letterboxd")
    if path[0] == "film" {
      return found("Film", name.map { before($0, " directed by ") } ?? words(path[1]), nil, address("letterboxd.com", ["film", path[1], ""]))
    }
    guard path.count >= 3, path[1] == "list", !letterboxdReserved.contains(path[0].lowercased()), isHandle(path[0], max: 40, extra: "_") else { return nil }
    return found("List", name.map { before($0, ", a list of films by ") } ?? words(path[2]), path[0], address("letterboxd.com", [path[0], "list", path[2], ""]))
  }

  /// Quora's own pages: not a question.
  private static let quoraReserved: Set<String> = [
    "search", "settings", "notifications", "answer", "spaces", "following", "about", "careers", "contact", "press", "q", "topic",
    "profile", "messages", "stats", "bookmarks", "content", "partners", "advertise", "login", "signup", "privacy", "terms",
  ]

  /// Quora: questions (`quora.com/<Question-in-words>`), titled by the question, and people (`/profile/<Name>`).
  private static let quora = AppScope("quora", kinds: ["Question", "Person"], search: "https://www.quora.com/search?q=[searchTerms]",
                                      actions: [AppAction("Answer", "https://www.quora.com/answer", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard site(url) == "quora.com", let first = path.first else { return nil }
    let name = named(title, "Quora")
    if first == "profile", path.count >= 2 {
      return found("Person", name ?? words(path[1]), nil, address("www.quora.com", ["profile", path[1]]))
    }
    guard path.count == 1 || (path.count >= 3 && path[1] == "answer"), !quoraReserved.contains(first.lowercased()),
          first.split(separator: "-").count >= 3 else { return nil }
    return found("Question", name ?? words(first), nil, address("www.quora.com", [first]))
  }

  // MARK: Music & video

  /// Plex: films, shows and albums on your servers (`app.plex.tv/desktop/#!/server/<id>/details?key=/library/metadata/<n>`),
  /// titled by them.
  private static let plex = AppScope("plex", kinds: ["Title"],
                                     actions: [AppAction("Home", "https://app.plex.tv/desktop/", symbol: "play.rectangle")]) { url, title in
    guard site(url) == "app.plex.tv", let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment,
          fragment.hasPrefix("!/server/"), let detailsRange = fragment.range(of: "/details?"),
          let key = URLComponents(string: "x?" + fragment[detailsRange.upperBound...])?.queryItems?.first(where: { $0.name == "key" })?.value,
          key.hasPrefix("/library/metadata/"), let name = named(title, "Plex") else { return nil }
    let server = fragment.dropFirst("!/server/".count).prefix { $0 != "/" }
    return found("Title", dropping(name, prefix: "▶ "), nil,
                 address("app.plex.tv", ["desktop", ""], fragment: "!/server/\(server)/details?key=\(key)"))
  }

  /// Vimeo: videos (`vimeo.com/<id>`) and showcases (`/showcase/<id>`), titled "Name on Vimeo". Its search searches
  /// Vimeo.
  private static let vimeo = AppScope("vimeo", kinds: ["Video", "Showcase"], search: "https://vimeo.com/search?q=[searchTerms]",
                                      actions: [AppAction("Upload", "https://vimeo.com/upload", symbol: "square.and.arrow.up")]) { url, title in
    let path = segments(url)
    guard site(url) == "vimeo.com", let first = path.first, let name = named(dropping(plain(title), suffix: " on Vimeo"), "Vimeo") else { return nil }
    if first.allSatisfy(\.isNumber) {
      // An unlisted video's address carries its privacy hash (`vimeo.com/<id>/<hash>`): without it, it doesn't open.
      let hash = path.count >= 2 && path[1].count >= 6 && path[1].allSatisfy(\.isHexDigit) ? [path[1]] : []
      return found("Video", name, nil, address("vimeo.com", [first] + hash))
    }
    if first == "showcase", path.count >= 2, path[1].allSatisfy(\.isNumber) { return found("Showcase", name, nil, address("vimeo.com", ["showcase", path[1]])) }
    return nil
  }

  /// Bandcamp: artists (`<artist>.bandcamp.com`), albums (`/album/<name>`) and tracks (`/track/<name>`), titled
  /// "Name | Artist". Its search searches Bandcamp.
  private static let bandcamp = AppScope("bandcamp", kinds: ["Artist", "Album", "Track"], search: "https://bandcamp.com/search?q=[searchTerms]") { url, title in
    let path = segments(url)
    let host = site(url)
    let parts = host.split(separator: ".")
    guard parts.count == 3, host.hasSuffix(".bandcamp.com"), !["www", "daily", "blog", "get"].contains(parts[0]) else { return nil }
    let artist = String(parts[0])
    let titled = plain(title)
    if path.count >= 2, let kind = ["album": "Album", "track": "Track"][path[0]] {
      let name = titleParts(titled).first ?? words(path[1])
      return found(kind, name, titleParts(titled).dropFirst().first, address(host, [path[0], path[1]]))
    }
    guard path.isEmpty || path == ["music"] else { return nil }
    // Its front page is titled "Music | Artist".
    return found("Artist", titleParts(titled).last ?? artist, nil, address(host, []))
  }

  /// Google Photos: albums (`photos.google.com/album/<id>`, `/u/<n>/album/<id>`) and shared albums (`/share/<id>`),
  /// titled "Name - Google Photos". Its search searches your photos.
  private static let googlePhotos = AppScope("google photos", kinds: ["Album"], search: "https://photos.google.com/search/[searchTerms]",
                                             actions: [AppAction("Albums", "https://photos.google.com/albums", symbol: "rectangle.stack")]) { url, title in
    var path = segments(url)
    guard site(url) == "photos.google.com" else { return nil }
    // The signed-in account it belongs to (`/u/1/`) stays: another account can't open a private album.
    var account: [String] = []
    if path.count >= 2, path[0] == "u", path[1].allSatisfy(\.isNumber) { account = Array(path.prefix(2)); path.removeFirst(2) }
    guard path.count >= 2, ["album", "share"].contains(path[0]), let name = named(title, "Google Photos", "Photos") else { return nil }
    let key = queryValue(url, "key")
    let user = queryValue(url, "authuser")
    let query = (key.map { [("key", $0)] } ?? []) + (user.map { [("authuser", $0)] } ?? [])
    return found("Album", name, nil, address("photos.google.com", account + [path[0], path[1]], query: query))
  }

  // MARK: Money

  /// Robinhood: stocks and coins (`robinhood.com/stocks/<symbol>`, `/crypto/<symbol>`, and the public
  /// `/us/en/stocks/<symbol>/`), named by their symbol.
  private static let robinhood = AppScope("robinhood", kinds: ["Stock", "Crypto"],
                                          actions: [AppAction("Portfolio", "https://robinhood.com/", symbol: "chart.line.uptrend.xyaxis")]) { url, _ in
    var path = segments(url)
    guard site(url) == "robinhood.com" else { return nil }
    if path.count >= 2, path[0] == "us", path[1].count == 2 { path.removeFirst(2) }
    guard path.count >= 2, let kind = ["stocks": "Stock", "crypto": "Crypto"][path[0]],
          isHandle(path[1], max: 12, extra: ".-"), path[1] == path[1].uppercased() else { return nil }
    return found(kind, path[1], nil, address("robinhood.com", [path[0], path[1]]))
  }

  /// Revolut keeps its accounts and cards behind its app's own screens, not in addresses: no places.
  private static let revolut = AppScope("revolut", kinds: ["Account"],
                                        actions: [AppAction("Home", "https://app.revolut.com/", symbol: "house")]) { _, _ in nil }

  /// TradingView: symbols (`tradingview.com/symbols/<EXCHANGE>-<SYMBOL>/`) and saved chart layouts (`/chart/<id>/`).
  /// Its search opens a symbol's chart.
  private static let tradingView = AppScope("tradingview", kinds: ["Symbol", "Chart"], search: "https://www.tradingview.com/chart/?symbol=[searchTerms]",
                                            actions: [AppAction("Chart", "https://www.tradingview.com/chart/", symbol: "chart.xyaxis.line")]) { url, title in
    let path = segments(url)
    guard site(url) == "tradingview.com", path.count >= 2 else { return nil }
    if path[0] == "symbols", isHandle(path[1], max: 40, extra: "-_.!") {
      return found("Symbol", path[1].replacingOccurrences(of: "-", with: ":"), nil, address("www.tradingview.com", ["symbols", path[1], ""]))
    }
    guard path[0] == "chart", path.count == 2, isHandle(path[1], max: 12), let name = named(title, "TradingView") else { return nil }
    return found("Chart", name, nil, address("www.tradingview.com", ["chart", path[1], ""]))
  }

  /// Polymarket: events (`polymarket.com/event/<name>`, a market of it at `/event/<name>/<market>`), titled by the
  /// question.
  private static let polymarket = AppScope("polymarket", kinds: ["Market"],
                                           actions: [AppAction("Markets", "https://polymarket.com/", symbol: "chart.bar")]) { url, title in
    let path = segments(url)
    guard site(url) == "polymarket.com", path.count >= 2, path[0] == "event" else { return nil }
    return found("Market", named(before(plain(title), " Odds & Predictions"), "Polymarket") ?? words(path[1]), nil,
                 address("polymarket.com", ["event", path[1]]))
  }

  // MARK: Reading

  /// Goodreads: books (`goodreads.com/book/show/<id>-<name>`) and authors (`/author/show/<id>.<Name>`), titled
  /// "Name by Author | Goodreads". Its search finds books.
  private static let goodreads = AppScope("goodreads", kinds: ["Book", "Author"], search: "https://www.goodreads.com/search?q=[searchTerms]",
                                          actions: [AppAction("Home", "https://www.goodreads.com/", symbol: "books.vertical")]) { url, title in
    let path = segments(url)
    guard site(url) == "goodreads.com", path.count >= 3, path[1] == "show", let id = path[2].split(whereSeparator: { $0 == "-" || $0 == "." }).first,
          id.allSatisfy(\.isNumber) else { return nil }
    let name = named(title, "Goodreads")
    switch path[0] {
    case "book":
      let book = name.map { before($0, " by ") }
      let slug = String(path[2].dropFirst(id.count + 1))
      return found("Book", book ?? (slug.isEmpty ? path[2] : words(slug)), name.flatMap { after($0, " by ") },
                   address("www.goodreads.com", ["book", "show", path[2]]))
    case "author":
      let slug = String(path[2].dropFirst(id.count + 1)).replacingOccurrences(of: "_", with: " ")
      return found("Author", name.map { before($0, " (Author of") } ?? (slug.isEmpty ? path[2] : slug), nil,
                   address("www.goodreads.com", ["author", "show", path[2]]))
    default: return nil
    }
  }

  /// Zotero's own pages: not a user.
  private static let zoteroReserved: Set<String> = [
    "mylibrary", "groups", "user", "settings", "support", "forums", "download", "storage", "blog", "start", "about", "search",
    "getinvolved", "styles", "people", "oauth", "privacy", "terms",
  ]

  /// Zotero on the web: collections of your library (`zotero.org/<user>/collections/<key>`) and group libraries
  /// (`/groups/<id>/<name>`), titled by them.
  private static let zotero = AppScope("zotero", kinds: ["Collection", "Group"],
                                       actions: [AppAction("My library", "https://www.zotero.org/mylibrary", symbol: "books.vertical")]) { url, title in
    let path = segments(url)
    guard site(url) == "zotero.org", path.count >= 3 else { return nil }
    if path[0] == "groups" {
      guard path[1].allSatisfy(\.isNumber) else { return nil }
      return found("Group", words(path[2]), nil, address("www.zotero.org", ["groups", path[1], path[2]]))
    }
    guard !zoteroReserved.contains(path[0].lowercased()), path[1] == "collections", isHandle(path[2], max: 8),
          let name = named(title, "Zotero", "Zotero Web Library") else { return nil }
    return found("Collection", name, nil, address("www.zotero.org", [path[0], "collections", path[2]]))
  }
}
