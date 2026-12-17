import Foundation

extension AppScopes {
  /// Developer, AI, social, media, money and reading apps of the favorite catalog: each one's places, search and actions (`AppScope`).
  static let moreScopes: [AppScope] = [
    gitlab, vercel, netlify, cloudflare, supabase, sentry, postman, replit, stackOverflow, aws,
    chatGPT, claude, gemini, perplexity, grok, copilot, leChat, v0, lovable,
    x, instagram, threads, linkedIn, reddit, facebook, bluesky, pinterest, tikTok, hackerNews, productHunt,
    youTube, spotify, appleMusic, youTubeMusic, netflix, soundCloud, twitch, primeVideo, disneyPlus, loom,
    stripe, mercury, ramp, payPal, shopify, quickBooks, coinbase, amazon,
    medium, substack, feedly, readwiseReader, googleNews,
  ] + newScopes + batch3Scopes

  // MARK: Reading an address and a title

  typealias Found = (kind: String, name: String, detail: String?, url: URL)

  /// A place, or nil when it has no name or no address.
  static func found(_ kind: String, _ name: String, _ detail: String?, _ url: URL?) -> Found? {
    guard let url, !name.isEmpty else { return nil }
    return (kind, name, detail, url)
  }

  /// The address's host, lowercased, without "www.".
  static func site(_ url: URL) -> String { FavoriteCatalog.normalizedHost(url.host()) ?? "" }

  /// The path's parts, decoded ("/r/swift/" → ["r", "swift"]).
  static func segments(_ url: URL) -> [String] {
    let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
    return path.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
  }

  static func queryValue(_ url: URL, _ name: String) -> String? {
    let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    return value?.isEmpty == false ? value : nil
  }

  /// An address on `host` from path parts (encoded again) and query items: a place's own address, without its views.
  static func address(_ host: String, _ path: [String], query: [(String, String)] = [], fragment: String? = nil) -> URL? {
    guard !host.isEmpty else { return nil }
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = host
    parts.path = path.isEmpty ? "" : "/" + path.joined(separator: "/")
    if !query.isEmpty { parts.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
    parts.fragment = fragment
    return parts.url
  }

  /// Marks some apps put in a title that nobody sees (Apple Music and Gemini start theirs with a left-to-right mark).
  private static let unseenMarks = CharacterSet(charactersIn: "\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{FEFF}")

  /// A title on one line, without unseen marks or a count of unread things in front.
  static func plain(_ title: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in title.unicodeScalars where !unseenMarks.contains(scalar) {
      scalars.append(scalar == "\n" || scalar == "\t" || scalar == "\r" ? " " : scalar)
    }
    return cleanTitle(String(scalars), appName: nil)
  }

  /// A title without the app's names around it; nil when nothing else is left ("ChatGPT", "(2) Facebook").
  static func named(_ title: String, _ appNames: String...) -> String? {
    var t = plain(title)
    for name in appNames { t = cleanTitle(t, appName: name) }
    let lower = t.lowercased()
    return t.isEmpty || appNames.contains { $0.lowercased() == lower } ? nil : t
  }

  /// The text before `mark` (all of it without one).
  static func before(_ text: String, _ mark: String) -> String {
    guard let range = text.range(of: mark) else { return text }
    return String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
  }

  /// The text after `mark`, nil without one.
  static func after(_ text: String, _ mark: String) -> String? {
    guard let range = text.range(of: mark) else { return nil }
    return String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
  }

  static func dropping(_ text: String, prefix: String = "", suffix: String = "") -> String {
    var t = text
    if !prefix.isEmpty, t.lowercased().hasPrefix(prefix.lowercased()) { t = String(t.dropFirst(prefix.count)) }
    if !suffix.isEmpty, t.lowercased().hasSuffix(suffix.lowercased()) { t = String(t.dropLast(suffix.count)) }
    return t.trimmingCharacters(in: .whitespaces)
  }

  /// An address's name as words: "official-news" → "Official news".
  static func words(_ slug: String) -> String {
    let t = slug.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
    return t.prefix(1).uppercased() + t.dropFirst()
  }

  /// The words of a name that ends in an id ("dew-launch-plan-b3Xy" → "Dew launch plan"); nil when the id is all of it.
  static func wordsBeforeID(_ slug: String) -> String? {
    let tokens = slug.split(separator: "-")
    return tokens.count >= 2 ? words(tokens.dropLast().joined(separator: " ")) : nil
  }

  /// One line of at most `limit` characters (a post's text as a name).
  static func short(_ text: String, _ limit: Int = 90) -> String {
    let t = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return t.count > limit ? t.prefix(limit).trimmingCharacters(in: .whitespaces) + "…" : t
  }

  /// A username: plain letters, digits and `extra`, at most `max` long.
  static func isHandle(_ text: String, max: Int, extra: String = "_") -> Bool {
    !text.isEmpty && text.count <= max && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
  }

  /// "Name (@handle) …" → "Name"; nil when the title isn't one.
  static func nameBeforeHandle(_ title: String) -> String? {
    let name = before(plain(title), " (@")
    return name.isEmpty || name == plain(title) ? nil : name
  }

  /// `Name on X: "the words"` → the words and who wrote them; nil when the title isn't one.
  static func quoted(_ title: String, on app: String) -> (text: String, by: String)? {
    let t = plain(title)
    guard let range = t.range(of: " on \(app): ") else { return nil }
    let quotes: Set<Character> = ["\"", "“", "”"]
    var text = String(t[range.upperBound...])
    if let first = text.first, quotes.contains(first) { text.removeFirst() }
    if let end = text.lastIndex(where: quotes.contains) { text = String(text[..<end]) }
    text = short(text)
    return text.isEmpty ? nil : (text, String(t[..<range.lowerBound]))
  }

  /// An app whose places are its own sections, named by the first part of the address ("/bill-pay/…" → "Bill pay").
  static func sections(_ appID: String, host: String, skip: Set<String>, names: [String: String] = [:]) -> AppScope {
    AppScope(appID, kinds: ["Section"]) { url, _ in
      guard site(url) == host, let first = segments(url).first?.lowercased(), !skip.contains(first),
            first.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "_" }) else { return nil }
      return found("Section", names[first] ?? words(first), nil, address(host, [first]))
    }
  }

  // MARK: Developer

  private static let gitlabReserved: Set<String> = [
    "dashboard", "explore", "users", "help", "search", "admin", "-", "profile", "groups", "projects", "snippets", "api", "oauth",
    "import", "public", "assets", "uploads", "jwt", "invites", "org", "organizations", "s", "v2", "files", "login", "unsubscribes",
  ]
  /// A project's pages in addresses from before "/-/".
  private static let gitlabPages: Set<String> = [
    "merge_requests", "issues", "tree", "blob", "commits", "commit", "pipelines", "jobs", "wikis", "blame", "raw", "tags", "branches",
    "releases", "compare", "network", "graphs", "activity", "milestones", "labels", "boards", "environments", "settings", "edit",
  ]

  /// GitLab: projects (`gitlab.com/<group>/…/<project>`), merge requests (`/-/merge_requests/<n>`) and issues
  /// (`/-/issues/<n>`). Titles read "Fix it (!12) · Merge requests · Group / Project · GitLab".
  private static let gitlab = AppScope(
    "gitlab", kinds: ["Project", "Merge request", "Issue"], search: "https://gitlab.com/search?search=[searchTerms]",
    actions: [AppAction("New project", "https://gitlab.com/projects/new", symbol: "plus.square"),
              AppAction("Merge requests", "https://gitlab.com/dashboard/merge_requests", symbol: "arrow.triangle.merge"),
              AppAction("To-Do List", "https://gitlab.com/dashboard/todos", symbol: "checklist")]
  ) { url, title in
    let path = segments(url)
    guard site(url) == "gitlab.com", let first = path.first, !gitlabReserved.contains(first) else { return nil }
    // The project's own path ends at "/-/" (in old addresses, at the page's name).
    let dash = path.firstIndex(of: "-")
    let cut = dash ?? path.firstIndex(where: gitlabPages.contains) ?? path.count
    let project = Array(path[..<cut])
    let rest = Array(path[min(path.count, dash == nil ? cut : cut + 1)...])
    guard project.count >= 2 else { return nil }
    let full = project.joined(separator: "/")
    if rest.count >= 2, Int(rest[1]) != nil, ["merge_requests", "issues", "work_items"].contains(rest[0]) {
      let isMerge = rest[0] == "merge_requests"
      let number = (isMerge ? "!" : "#") + rest[1]
      let name = dropping(before(named(title, "GitLab") ?? "", " · "), suffix: " (\(number))")
      return found(isMerge ? "Merge request" : "Issue", name.isEmpty ? number : name, "\(full) \(number)",
                   address("gitlab.com", project + ["-", rest[0], rest[1]]))
    }
    return found("Project", full, nil, address("gitlab.com", project))
  }

  /// vercel.com's own pages (the site, the docs, the account): not a team.
  private static let vercelReserved: Set<String> = [
    "docs", "blog", "templates", "pricing", "login", "signup", "new", "dashboard", "account", "teams", "enterprise", "guides",
    "changelog", "customers", "solutions", "products", "features", "integrations", "marketplace", "legal", "contact", "about",
    "careers", "partners", "security", "support", "help", "api", "design", "geist", "font", "frameworks", "kb", "academy",
    "resources", "events", "press", "oss", "ai", "ai-gateway", "home", "store", "ship", "try", "go", "lp", "startups", "sso",
    "oauth", "agent", "fluid", "workflow", "sandbox", "toolbar", "analytics", "speed-insights", "storage", "edge-network",
    "observability", "platforms", "abuse", "trust", "git", "import", "invites", "notifications", "onboarding", "confirm", "verify",
    "email", "user", "open-source-program", "roadmap", "community", "tutorials", "landing", "conf", "tree", "v0", "virtual-event",
  ]

  /// Vercel: projects (`vercel.com/<team>/<project>`, with its deployments, logs and settings under it), named by the address.
  private static let vercel = AppScope("vercel", kinds: ["Project"],
                                       actions: [AppAction("New project", "https://vercel.com/new", symbol: "plus.square")]) { url, _ in
    let path = segments(url)
    guard site(url) == "vercel.com", path.count >= 2, !vercelReserved.contains(path[0].lowercased()),
          !["~", "settings", "integrations", "usage", "activity", "domains", "stores"].contains(path[1]),
          isHandle(path[0], max: 60, extra: "-_"), isHandle(path[1], max: 110, extra: "-_.") else { return nil }
    return found("Project", path[1], path[0], address("vercel.com", [path[0], path[1]]))
  }

  /// Netlify: projects (`app.netlify.com/projects/<name>/…`, "sites" before 2025) and teams (`/teams/<name>/…`), named by
  /// the address.
  private static let netlify = AppScope("netlify", kinds: ["Project", "Team"],
                                        actions: [AppAction("Import a project", "https://app.netlify.com/start", symbol: "plus.square")]) { url, _ in
    let path = segments(url)
    guard site(url) == "app.netlify.com", path.count >= 2 else { return nil }
    switch path[0] {
    case "sites", "projects": return found("Project", path[1], nil, address("app.netlify.com", [path[0], path[1]]))
    case "teams": return found("Team", path[1], nil, address("app.netlify.com", ["teams", path[1]]))
    default: return nil
    }
  }

  /// Cloudflare: domains (`dash.cloudflare.com/<account>/<domain>/…`), Workers (`/<account>/workers/services/view/<name>`),
  /// Pages projects (`/<account>/pages/view/<name>`) and R2 buckets (`/<account>/r2/…/buckets/<name>`), named by the address.
  private static let cloudflare = AppScope(
    "cloudflare", kinds: ["Domain", "Worker", "Pages project", "Bucket"],
    actions: [AppAction("Add a domain", "https://dash.cloudflare.com/?to=/:account/add-site", symbol: "plus.square"),
              AppAction("Workers & Pages", "https://dash.cloudflare.com/?to=/:account/workers-and-pages", symbol: "bolt")]
  ) { url, _ in
    let path = segments(url)
    let host = "dash.cloudflare.com"
    guard site(url) == host, path.count >= 2, path[0].count == 32, path[0].allSatisfy(\.isHexDigit) else { return nil }
    if path[1].contains("."), !path[1].hasPrefix(".") { return found("Domain", path[1].lowercased(), nil, address(host, [path[0], path[1]])) }
    if path.count >= 5, path[1] == "workers", path[2] == "services", path[3] == "view" {
      return found("Worker", path[4], nil, address(host, Array(path.prefix(6))))
    }
    if path.count >= 4, path[1] == "pages", path[2] == "view" { return found("Pages project", path[3], nil, address(host, Array(path.prefix(4)))) }
    if path[1] == "r2", let buckets = path.firstIndex(of: "buckets"), path.count > buckets + 1 {
      return found("Bucket", path[buckets + 1], nil, address(host, Array(path.prefix(buckets + 2))))
    }
    return nil
  }

  /// Supabase: projects (`supabase.com/dashboard/project/<ref>/…`). Titles end "… | Project | Organization | Supabase".
  private static let supabase = AppScope(
    "supabase", kinds: ["Project"],
    actions: [AppAction("New project", "https://supabase.com/dashboard/new", symbol: "plus.square"),
              AppAction("SQL Editor", "https://supabase.com/dashboard/project/_/sql/new", symbol: "terminal")]
  ) { url, title in
    let path = segments(url)
    guard site(url) == "supabase.com", path.count >= 3, path[0] == "dashboard", path[1] == "project", path[2] != "_" else { return nil }
    let parts = (named(title, "Supabase") ?? "").components(separatedBy: " | ")
    guard parts.count >= 2 else { return nil }
    return found("Project", parts[parts.count - 2], parts[parts.count - 1], address("supabase.com", ["dashboard", "project", path[2]]))
  }

  /// Sentry: issues (`<org>.sentry.io/issues/<id>/`), projects (`/projects/<name>/`) and dashboards (`/dashboard/<id>/`);
  /// `sentry.io/organizations/<org>/…` before. Titles read "TypeError: … — org — Sentry".
  private static let sentry = AppScope(
    "sentry", kinds: ["Issue", "Project", "Dashboard"],
    actions: [AppAction("Issues", "https://sentry.io/orgredirect/organizations/:orgslug/issues/", symbol: "exclamationmark.triangle"),
              AppAction("New project", "https://sentry.io/orgredirect/organizations/:orgslug/projects/new/", symbol: "plus.square")]
  ) { url, title in
    var path = segments(url)
    let host = site(url)
    var org = host.hasSuffix(".sentry.io") ? String(host.dropLast(".sentry.io".count)) : ""
    var base: [String] = []
    if path.count >= 2, path[0] == "organizations" {
      org = path[1]
      base = [path[0], path[1]]
      path.removeFirst(2)
    }
    guard !org.isEmpty, !org.contains("."), !["docs", "blog", "help", "status", "us", "de"].contains(org), path.count >= 2 else { return nil }
    if path[0] == "insights" { path.removeFirst() }
    guard path.count >= 2 else { return nil }
    let name = before(named(title, "Sentry") ?? "", " — ")
    let place = address(host, base + [path[0], path[1]])
    switch path[0] {
    case "issues": return Int(path[1]) == nil || name == "Issues" ? nil : found("Issue", name, org, place)
    case "projects": return path[1] == "new" ? nil : found("Project", path[1], org, place)
    case "dashboard": return ["Dashboards", "Dashboard"].contains(name) ? nil : found("Dashboard", name, org, place)
    default: return nil
    }
  }

  /// Postman: workspaces (`<team>.postman.co/workspace/<Name>~<id>/…`), named by the address.
  private static let postman = AppScope("postman", kinds: ["Workspace"],
                                        actions: [AppAction("Workspaces", "https://web.postman.co/workspaces", symbol: "square.grid.2x2")]) { url, _ in
    let path = segments(url)
    guard let host = url.host()?.lowercased(), host.hasSuffix("postman.co"), path.count >= 2, path[0] == "workspace",
          path[1].contains("~") else { return nil }
    return found("Workspace", words(before(path[1], "~")), nil, address(host, ["workspace", path[1]]))
  }

  /// Replit: apps (`replit.com/@<user>/<App-Name>`, a team's at `/t/<team>/repls/<App-Name>`), titled "App Name - Replit".
  private static let replit = AppScope("replit", kinds: ["App"],
                                       actions: [AppAction("Create app", "https://replit.com/new", symbol: "plus.square")]) { url, title in
    let path = segments(url)
    guard site(url) == "replit.com" else { return nil }
    if path.count >= 2, path[0].hasPrefix("@") {
      return found("App", named(title, "Replit") ?? words(path[1]), path[0], address("replit.com", [path[0], path[1]]))
    }
    if path.count >= 4, path[0] == "t", path[2] == "repls" {
      return found("App", named(title, "Replit") ?? words(path[3]), path[1], address("replit.com", Array(path.prefix(4))))
    }
    return nil
  }

  /// Stack Overflow: questions (`stackoverflow.com/questions/<id>/<words>`, titled "swift - How do I … - Stack Overflow")
  /// and tags (`/questions/tagged/<tag>`).
  private static let stackOverflow = AppScope(
    "stack overflow", kinds: ["Question", "Tag"], search: "https://stackoverflow.com/search?q=[searchTerms]",
    actions: [AppAction("Ask a question", "https://stackoverflow.com/questions/ask", symbol: "square.and.pencil")]
  ) { url, title in
    let path = segments(url)
    let host = "stackoverflow.com"
    guard site(url) == host, path.count >= 2 else { return nil }
    if path[0] == "questions", path[1] == "tagged", path.count >= 3 {
      return found("Tag", path[2], nil, address(host, ["questions", "tagged", path[2]]))
    }
    guard ["questions", "q", "a"].contains(path[0]), Int(path[1]) != nil else { return nil }
    var name = named(title, "Stack Overflow") ?? (path.count >= 3 ? words(path[2]) : "")
    var tag: String?
    // The question's first tag leads its title: "swift - How do I …".
    if let rest = after(name, " - "), !before(name, " - ").contains(" "), !rest.isEmpty {
      tag = before(name, " - ")
      name = rest
    }
    return found("Question", name, tag, path[0] == "questions" ? address(host, Array(path.prefix(3))) : canonical(url))
  }

  /// The console's services by the first part of their address.
  private static let awsServices: [String: String] = [
    "s3": "S3", "ec2": "EC2", "lambda": "Lambda", "iam": "IAM", "iamv2": "IAM", "cloudwatch": "CloudWatch", "rds": "RDS",
    "dynamodb": "DynamoDB", "dynamodbv2": "DynamoDB", "vpc": "VPC", "vpcconsole": "VPC", "ecs": "ECS", "eks": "EKS", "ecr": "ECR",
    "route53": "Route 53", "cloudformation": "CloudFormation", "cloudfront": "CloudFront", "sqs": "SQS", "sns": "SNS", "ses": "SES",
    "secretsmanager": "Secrets Manager", "systems-manager": "Systems Manager", "apigateway": "API Gateway", "billing": "Billing",
    "costmanagement": "Cost Management", "cost-management": "Cost Management", "bedrock": "Bedrock", "amplify": "Amplify",
    "athena": "Athena", "states": "Step Functions", "kms": "KMS", "acm": "Certificate Manager", "cognito": "Cognito",
    "elasticbeanstalk": "Elastic Beanstalk", "cloudtrail": "CloudTrail", "cloudtrailv2": "CloudTrail", "kinesis": "Kinesis",
    "sagemaker": "SageMaker", "glue": "Glue", "elasticache": "ElastiCache", "singlesignon": "IAM Identity Center",
    "support": "Support", "codesuite": "Developer Tools", "events": "EventBridge", "apprunner": "App Runner", "lightsail": "Lightsail",
    "wafv2": "WAF", "organizations": "Organizations", "opensearch": "OpenSearch", "aos": "OpenSearch", "redshiftv2": "Redshift",
  ]

  /// AWS Console: services (`<region>.console.aws.amazon.com/<service>/…`), S3 buckets (`/s3/buckets/<name>`) and Lambda
  /// functions (`/lambda/home#/functions/<name>`), named by the address, with their region.
  private static let aws = AppScope("aws console", kinds: ["Service", "Bucket", "Function"],
                                    actions: [AppAction("Billing", "https://console.aws.amazon.com/billing/home", symbol: "creditcard")]) { url, _ in
    let path = segments(url)
    guard let host = url.host()?.lowercased(), host.hasSuffix("console.aws.amazon.com"), let service = path.first?.lowercased(),
          service != "console", isHandle(service, max: 40, extra: "-") else { return nil }
    let lead = String(host.split(separator: ".").first ?? "")
    let region = queryValue(url, "region") ?? (lead.contains("-") && lead.last?.isNumber == true ? lead : nil)
    let query = region.map { [("region", $0)] } ?? []
    if service == "s3", path.count >= 3, path[1] == "buckets" {
      return found("Bucket", path[2], region, address(host, ["s3", "buckets", path[2]], query: query))
    }
    let anchor = (url.fragment ?? "").split(separator: "/").map(String.init)
    if service == "lambda", let functions = anchor.firstIndex(of: "functions"), anchor.count > functions + 1 {
      let name = before(anchor[functions + 1], "?")
      return found("Function", name, region, address(host, ["lambda", "home"], query: query, fragment: "/functions/\(name)"))
    }
    // The service's own front page: "/ecs/v2/home" where it has one, else "/<service>/home".
    let versioned = path.count >= 3 && path[2] == "home" && path[1].hasPrefix("v") && Int(path[1].dropFirst()) != nil
    let name = awsServices[service] ?? (service.count <= 4 ? service.uppercased() : words(service))
    return found("Service", name, region, address(host, versioned ? [service, path[1], "home"] : [service, "home"], query: query))
  }

  // MARK: AI

  /// A GPT's or a project's name from its address: "g-p-<id>-dew-launch" → "Dew launch".
  private static func gptName(_ slug: String) -> String? {
    var tokens = slug.split(separator: "-").dropFirst()
    if tokens.first == "p" { tokens = tokens.dropFirst() }
    tokens = tokens.dropFirst()
    return tokens.isEmpty ? nil : words(tokens.joined(separator: " "))
  }

  /// ChatGPT: chats (`chatgpt.com/c/<id>`, titled by the chat), projects (`/g/g-p-<id>-<name>/project`) and GPTs
  /// (`/g/g-<id>-<name>`, titled "ChatGPT - Name"). Its search asks it what's typed.
  private static let chatGPT = AppScope(
    "chatgpt", kinds: ["Chat", "Project", "GPT"], search: "https://chatgpt.com/?q=[searchTerms]",
    actions: [AppAction("New chat", "https://chatgpt.com/", symbol: "square.and.pencil"),
              AppAction("Temporary chat", "https://chatgpt.com/?temporary-chat=true", symbol: "eye.slash"),
              AppAction("GPTs", "https://chatgpt.com/gpts", symbol: "square.grid.2x2")]
  ) { url, title in
    let path = segments(url)
    let host = "chatgpt.com"
    let name = named(title, "ChatGPT")
    let inside = path.count >= 2 && path[0] == "g" ? path[1] : nil
    if let chat = path.firstIndex(of: "c"), chat == (inside == nil ? 0 : 2), path.count > chat + 1 {
      return found("Chat", name ?? "", inside.flatMap(gptName), address(host, Array(path.prefix(chat + 2))))
    }
    guard let inside, inside.hasPrefix("g-") else { return nil }
    if inside.hasPrefix("g-p-") { return found("Project", gptName(inside) ?? name ?? "", nil, address(host, ["g", inside, "project"])) }
    return path.count == 2 ? found("GPT", name ?? gptName(inside) ?? "", nil, address(host, ["g", inside])) : nil
  }

  /// Claude: chats (`claude.ai/chat/<id>`) and projects (`/project/<id>`), titled "Name - Claude". Its search asks it
  /// what's typed.
  private static let claude = AppScope(
    "claude", kinds: ["Chat", "Project"], search: "https://claude.ai/new?q=[searchTerms]",
    actions: [AppAction("New chat", "https://claude.ai/new", symbol: "square.and.pencil"),
              AppAction("Chats", "https://claude.ai/recents", symbol: "bubble.left.and.bubble.right"),
              AppAction("Projects", "https://claude.ai/projects", symbol: "folder")]
  ) { url, title in
    let path = segments(url)
    guard site(url) == "claude.ai", path.count >= 2, let name = named(title, "Claude") else { return nil }
    switch path[0] {
    case "chat": return found("Chat", name, nil, address("claude.ai", ["chat", path[1]]))
    case "project": return found("Project", name, nil, address("claude.ai", ["project", path[1]]))
    default: return nil
    }
  }

  /// Gemini: chats (`gemini.google.com/app/<id>`) and Gems (`/gem/<id>`), when the page's title names them.
  private static let gemini = AppScope("gemini", kinds: ["Chat", "Gem"],
                                       actions: [AppAction("New chat", "https://gemini.google.com/app", symbol: "square.and.pencil")]) { url, title in
    var path = segments(url)
    // An account's number in front: "/u/1/app/<id>".
    if path.count >= 2, path[0] == "u", Int(path[1]) != nil { path.removeFirst(2) }
    guard path.count >= 2, let titled = named(title, "Google Gemini", "Gemini") else { return nil }
    let name = dropping(titled, prefix: "Gemini - ")
    guard !name.lowercased().contains("google ai"), !name.lowercased().contains("supercharge") else { return nil }
    switch path[0] {
    case "app": return found("Chat", name, nil, canonical(url))
    case "gem": return found(path.count >= 3 ? "Chat" : "Gem", name, nil, canonical(url))
    default: return nil
    }
  }

  /// Perplexity: threads (`perplexity.ai/search/<words>-<id>`, titled by the question), Spaces (`/spaces/<name>-<id>`,
  /// `/collections/` before) and pages (`/page/<name>-<id>`).
  private static let perplexity = AppScope(
    "perplexity", kinds: ["Thread", "Space", "Page"], search: "https://www.perplexity.ai/search/new?q=[searchTerms]",
    actions: [AppAction("New thread", "https://www.perplexity.ai/", symbol: "square.and.pencil"),
              AppAction("Library", "https://www.perplexity.ai/library", symbol: "books.vertical"),
              AppAction("Spaces", "https://www.perplexity.ai/spaces", symbol: "square.grid.2x2")]
  ) { url, title in
    let path = segments(url)
    let host = "www.perplexity.ai"
    guard path.count >= 2, path[1] != "new" else { return nil }
    let name = named(title, "Perplexity") ?? wordsBeforeID(path[1]) ?? ""
    switch path[0] {
    case "search": return found("Thread", name, nil, address(host, ["search", path[1]]))
    case "spaces", "collections": return found("Space", name, nil, address(host, [path[0], path[1]]))
    case "page": return found("Page", name, nil, address(host, ["page", path[1]]))
    default: return nil
    }
  }

  /// Grok: chats (`grok.com/c/<id>`, `/chat/<id>` before) and projects (`/project/<id>`), titled "Name - Grok". Its search
  /// asks it what's typed.
  private static let grok = AppScope("grok", kinds: ["Chat", "Project"], search: "https://grok.com/?q=[searchTerms]",
                                     actions: [AppAction("New chat", "https://grok.com/", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard site(url) == "grok.com", path.count >= 2, let name = named(title, "Grok") else { return nil }
    switch path[0] {
    case "c", "chat": return found("Chat", name, nil, address("grok.com", [path[0], path[1]]))
    case "project": return found("Project", name, nil, address("grok.com", ["project", path[1]]))
    default: return nil
    }
  }

  /// Microsoft Copilot: chats (`copilot.microsoft.com/chats/<id>`), when the page's title names them. Its search asks it
  /// what's typed.
  private static let copilot = AppScope("microsoft copilot", kinds: ["Chat"], search: "https://copilot.microsoft.com/?q=[searchTerms]",
                                        actions: [AppAction("New chat", "https://copilot.microsoft.com/", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard path.count >= 2, path[0] == "chats", let name = named(title, "Microsoft Copilot", "Copilot"),
          !name.lowercased().contains("ai companion") else { return nil }
    return found("Chat", name, nil, address("copilot.microsoft.com", ["chats", path[1]]))
  }

  /// Le Chat: chats (`chat.mistral.ai/chat/<id>`), when the page's title names them. Its search asks it what's typed.
  private static let leChat = AppScope("le chat", kinds: ["Chat"], search: "https://chat.mistral.ai/chat?q=[searchTerms]",
                                       actions: [AppAction("New chat", "https://chat.mistral.ai/chat", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard path.count >= 2, path[0] == "chat", let name = named(title, "Mistral AI", "Le Chat", "Mistral") else { return nil }
    return found("Chat", name, nil, address("chat.mistral.ai", ["chat", path[1]]))
  }

  /// v0: chats (`v0.app/chat/<words>-<id>`) and projects (`/chat/projects/<id>`). Its search asks it what's typed.
  private static let v0 = AppScope("v0", kinds: ["Chat", "Project"], search: "https://v0.app/chat?q=[searchTerms]",
                                   actions: [AppAction("New chat", "https://v0.app/chat", symbol: "square.and.pencil")]) { url, title in
    let path = segments(url)
    guard path.count >= 2, path[0] == "chat" else { return nil }
    let name = named(title, "v0 by Vercel", "v0 App", "v0").map { before($0, " - v0") }
    if path[1] == "projects" {
      return path.count >= 3 ? found("Project", name ?? "", nil, address("v0.app", ["chat", "projects", path[2]])) : nil
    }
    return found("Chat", name ?? wordsBeforeID(path[1]) ?? "", nil, address("v0.app", ["chat", path[1]]))
  }

  /// Lovable: projects (`lovable.dev/projects/<id>`), titled by the project.
  private static let lovable = AppScope("lovable", kinds: ["Project"],
                                        actions: [AppAction("New project", "https://lovable.dev/", symbol: "plus.square")]) { url, title in
    let path = segments(url)
    guard site(url) == "lovable.dev", path.count >= 2, path[0] == "projects", let name = named(title, "Lovable") else { return nil }
    return found("Project", name, nil, address("lovable.dev", ["projects", path[1]]))
  }

  // MARK: Social

  /// x.com's own pages: not a handle.
  private static let xReserved: Set<String> = [
    "home", "explore", "notifications", "messages", "i", "settings", "search", "compose", "login", "logout", "signup", "tos",
    "privacy", "hashtag", "intent", "share", "jobs", "account", "about", "download", "who_to_follow", "connect_people",
    "bookmarks", "lists", "communities", "premium", "verified", "following", "followers", "topics", "moments", "help", "ads",
    "analytics", "oauth", "rules", "personalization", "flow", "trending", "live", "spaces", "en",
  ]

  /// X: profiles (`x.com/<handle>`, titled "Name (@handle) / X"), lists (`/i/lists/<id>`), communities
  /// (`/i/communities/<id>`) and posts (`/<handle>/status/<id>`, titled `Name on X: "…" / X`).
  private static let x = AppScope(
    "x", kinds: ["Profile", "List", "Community", "Post"], search: "https://x.com/search?q=[searchTerms]",
    actions: [AppAction("New post", "https://x.com/compose/post", symbol: "square.and.pencil"),
              AppAction("Notifications", "https://x.com/notifications", symbol: "bell"),
              AppAction("Messages", "https://x.com/messages", symbol: "envelope")]
  ) { url, title in
    let path = segments(url)
    let clean = dropping(dropping(plain(title), suffix: " / X"), suffix: " / Twitter")
    if path.count >= 3, path[0] == "i", ["lists", "communities"].contains(path[1]) {
      guard !clean.isEmpty, !["X", "Twitter", "List", "Lists", "Community", "Communities"].contains(clean) else { return nil }
      let place = address("x.com", ["i", path[1], path[2]])
      if path[1] == "communities" { return found("Community", clean, nil, place) }
      // "@owner/Name".
      let owned = clean.hasPrefix("@") ? after(clean, "/") : nil
      return found("List", owned ?? clean, owned == nil ? nil : before(clean, "/"), place)
    }
    guard let handle = path.first, isHandle(handle, max: 15), !xReserved.contains(handle.lowercased()) else { return nil }
    if path.count >= 3, path[1] == "status", path[2].allSatisfy(\.isNumber) {
      guard let post = quoted(clean, on: "X") ?? quoted(clean, on: "Twitter") else { return nil }
      return found("Post", post.text, "@\(handle)", address("x.com", [handle, "status", path[2]]))
    }
    guard path.count <= 2 else { return nil }
    let name = nameBeforeHandle(clean)
    return found("Profile", name ?? "@\(handle)", name == nil ? nil : "@\(handle)", address("x.com", [handle]))
  }

  /// instagram.com's own pages: not a username.
  private static let instagramReserved: Set<String> = [
    "explore", "direct", "accounts", "reels", "reel", "p", "stories", "tv", "about", "legal", "developer", "developers", "challenge",
    "emails", "web", "your_activity", "oauth", "graphql", "api", "static", "session", "privacy", "terms", "directory", "lite",
    "topics", "locations", "nametag", "qr", "press", "blog", "notifications",
  ]

  /// Instagram: profiles (`instagram.com/<username>/`, titled "Name (@username) • Instagram photos and videos") and posts
  /// (`/p/<id>/`, `/reel/<id>/`, titled `Name on Instagram: "…"`).
  private static let instagram = AppScope(
    "instagram", kinds: ["Profile", "Post"], search: "https://www.instagram.com/explore/search/keyword/?q=[searchTerms]",
    actions: [AppAction("Messages", "https://www.instagram.com/direct/inbox/", symbol: "paperplane"),
              AppAction("Explore", "https://www.instagram.com/explore/", symbol: "safari")]
  ) { url, title in
    let path = segments(url)
    let host = "www.instagram.com"
    // A post, with or without its author in front: "/p/<id>/", "/<username>/reel/<id>/".
    if let kind = path.firstIndex(where: { ["p", "reel"].contains($0) }), kind <= 1, path.count > kind + 1 {
      guard let post = quoted(title, on: "Instagram") else { return nil }
      return found("Post", post.text, post.by, address(host, [path[kind], path[kind + 1]]))
    }
    guard let user = path.first, isHandle(user, max: 30, extra: "._"), !instagramReserved.contains(user.lowercased()),
          path.count == 1 || (path.count == 2 && ["reels", "tagged", "saved", "followers", "following", "feed", "channel"].contains(path[1]))
    else { return nil }
    let name = nameBeforeHandle(title)
    return found("Profile", name ?? "@\(user)", name == nil ? nil : "@\(user)", address(host, [user]))
  }

  /// Threads: profiles (`threads.com/@<username>`, titled "Name (@username) • Threads, Say more").
  private static let threads = AppScope("threads", kinds: ["Profile"], search: "https://www.threads.com/search?q=[searchTerms]",
                                        actions: [AppAction("Activity", "https://www.threads.com/activity", symbol: "heart")]) { url, title in
    let path = segments(url)
    guard let user = path.first, user.hasPrefix("@"), user.count > 1,
          path.count == 1 || (path.count == 2 && ["replies", "reposts", "media", "tagged"].contains(path[1])) else { return nil }
    let name = nameBeforeHandle(title)
    return found("Profile", name ?? user, name == nil ? nil : user, address("www.threads.com", [user]))
  }

  /// LinkedIn: profiles (`linkedin.com/in/<name>/`, titled "Name | LinkedIn"), companies (`/company/<name>/`, titled
  /// "Northwind Labs: Overview | LinkedIn") and jobs (`/jobs/view/<id>/`, titled "Title | Company | LinkedIn").
  private static let linkedIn = AppScope(
    "linkedin", kinds: ["Profile", "Company", "Job"], search: "https://www.linkedin.com/search/results/all/?keywords=[searchTerms]",
    actions: [AppAction("Messaging", "https://www.linkedin.com/messaging/", symbol: "bubble.left.and.bubble.right"),
              AppAction("Notifications", "https://www.linkedin.com/notifications/", symbol: "bell"),
              AppAction("Jobs", "https://www.linkedin.com/jobs/", symbol: "briefcase")]
  ) { url, title in
    let path = segments(url)
    let host = "www.linkedin.com"
    guard path.count >= 2 else { return nil }
    let parts = (named(title, "LinkedIn") ?? "").components(separatedBy: " | ")
    switch path[0] {
    case "in":
      // (Signed out, the headline follows the name: "Name - Chair, … | LinkedIn".)
      return path.count == 2 ? found("Profile", before(parts[0], " - "), nil, address(host, ["in", path[1]])) : nil
    case "company", "school", "showcase":
      let name = before(parts[0], ": ")
      return found("Company", name.isEmpty ? words(path[1]) : name, nil, address(host, [path[0], path[1]]))
    case "jobs":
      guard path.count >= 3, path[1] == "view", parts[0] != "Jobs" else { return nil }
      return found("Job", parts[0], parts.count >= 2 ? parts[1] : nil, address(host, ["jobs", "view", path[2]]))
    default: return nil
    }
  }

  /// Reddit: subreddits (`reddit.com/r/<name>/`), posts (`/r/<name>/comments/<id>/<words>/`, titled "Title : r/name") and
  /// users (`/user/<name>/`).
  private static let reddit = AppScope(
    "reddit", kinds: ["Subreddit", "Post", "User"], search: "https://www.reddit.com/search/?q=[searchTerms]",
    actions: [AppAction("Create post", "https://www.reddit.com/submit", symbol: "square.and.pencil"),
              AppAction("Notifications", "https://www.reddit.com/notifications", symbol: "bell")]
  ) { url, title in
    let path = segments(url)
    // (old.reddit.com stays old.reddit.com.)
    guard let host = url.host()?.lowercased(), ["www.reddit.com", "reddit.com", "old.reddit.com", "new.reddit.com", "sh.reddit.com"].contains(host),
          path.count >= 2 else { return nil }
    if ["user", "u"].contains(path[0]) { return path[1] == "me" ? nil : found("User", "u/\(path[1])", nil, address(host, ["user", path[1]])) }
    guard path[0] == "r", !["all", "popular"].contains(path[1].lowercased()) else { return nil }
    let sub = path[1]
    if path.count >= 4, path[2] == "comments" {
      var name = named(title, "Reddit") ?? ""
      for suffix in [" : r/\(sub)", " : \(sub)"] { name = dropping(name, suffix: suffix) }
      if name.isEmpty, path.count >= 5 { name = words(path[4]) }
      return found("Post", name, "r/\(sub)", address(host, Array(path.prefix(5))))
    }
    guard path.count == 2 || ["new", "top", "hot", "rising", "best", "controversial", "wiki", "about"].contains(path[2]) else { return nil }
    return found("Subreddit", "r/\(sub)", nil, address(host, ["r", sub]))
  }

  /// facebook.com's own pages: not a profile.
  private static let facebookReserved: Set<String> = [
    "groups", "events", "marketplace", "watch", "gaming", "messages", "notifications", "friends", "bookmarks", "saved", "settings",
    "help", "login", "reel", "reels", "stories", "photo", "photos", "permalink.php", "story.php", "profile.php", "pages", "ads",
    "business", "privacy", "policies", "hashtag", "search", "memories", "fundraisers", "me", "login.php", "recover", "checkpoint",
    "share", "sharer", "dialog", "plugins", "l.php", "video", "videos", "home.php", "latest", "feed", "games", "live", "jobs",
    "offers", "weather", "votinginformationcenter", "coronavirus_info", "legal", "terms", "about", "careers", "developers",
    "people", "public", "places", "directory", "lite", "signup", "reg", "r.php", "logout.php", "composer", "posts", "notes",
    "media", "meta", "ad_center", "professional_dashboard", "creatorstudio", "adsmanager", "tr",
  ]

  /// Facebook: groups (`facebook.com/groups/<name>/`), profiles and pages (`/<name>`, `/profile.php?id=<id>`) and events
  /// (`/events/<id>/`), each named by its title ("Name | Facebook").
  private static let facebook = AppScope(
    "facebook", kinds: ["Group", "Profile", "Event"], search: "https://www.facebook.com/search/top/?q=[searchTerms]",
    actions: [AppAction("Messages", "https://www.facebook.com/messages/", symbol: "bubble.left.and.bubble.right"),
              AppAction("Notifications", "https://www.facebook.com/notifications/", symbol: "bell"),
              AppAction("Marketplace", "https://www.facebook.com/marketplace/", symbol: "bag")]
  ) { url, title in
    let path = segments(url)
    let host = "www.facebook.com"
    guard ["facebook.com", "m.facebook.com", "web.facebook.com"].contains(site(url)), let first = path.first?.lowercased() else { return nil }
    let name = before(named(title, "Facebook") ?? "", " | ")
    switch first {
    case "groups":
      guard path.count >= 2, !["feed", "discover", "joins", "create", "search", "you"].contains(path[1]) else { return nil }
      return found("Group", name.isEmpty && !path[1].allSatisfy(\.isNumber) ? words(path[1]) : name, nil, address(host, ["groups", path[1]]))
    case "events":
      return path.count >= 2 && path[1].allSatisfy(\.isNumber) ? found("Event", name, nil, address(host, ["events", path[1]])) : nil
    case "profile.php":
      return queryValue(url, "id").flatMap { found("Profile", name, nil, address(host, ["profile.php"], query: [("id", $0)])) }
    default:
      guard !facebookReserved.contains(first), path.count <= 2, isHandle(first, max: 60, extra: ".-") else { return nil }
      return found("Profile", name, nil, address(host, [path[0]]))
    }
  }

  /// Bluesky: profiles (`bsky.app/profile/<handle>`, titled "Name (@handle) — Bluesky"), feeds
  /// (`/profile/<handle>/feed/<id>`) and lists (`/profile/<handle>/lists/<id>`), titled by their names.
  private static let bluesky = AppScope(
    "bluesky", kinds: ["Profile", "Feed", "List"], search: "https://bsky.app/search?q=[searchTerms]",
    actions: [AppAction("New post", "https://bsky.app/intent/compose", symbol: "square.and.pencil"),
              AppAction("Notifications", "https://bsky.app/notifications", symbol: "bell"),
              AppAction("Chat", "https://bsky.app/messages", symbol: "bubble.left.and.bubble.right")]
  ) { url, title in
    let path = segments(url)
    guard path.count >= 2, path[0] == "profile" else { return nil }
    let handle = path[1]
    let titled = named(title, "Bluesky") ?? ""
    if path.count >= 4, ["feed", "lists"].contains(path[2]) {
      // (Before the page has its name, the title is the profile's: "@handle on Bluesky".)
      guard !titled.hasPrefix("@"), !titled.contains("(@") else { return nil }
      return found(path[2] == "feed" ? "Feed" : "List", titled, "@\(handle)", address("bsky.app", Array(path.prefix(4))))
    }
    guard path.count == 2 || ["follows", "followers", "known-followers"].contains(path[2]) else { return nil }
    let place = address("bsky.app", ["profile", handle])
    if let name = nameBeforeHandle(titled) { return found("Profile", name, "@\(handle)", place) }
    // An account without a name (or one read by its DID, when the title has its handle).
    let shown = titled.hasPrefix("@") ? before(titled, " ") : "@\(handle)"
    return shown.hasPrefix("@did:") ? nil : found("Profile", shown, nil, place)
  }

  /// pinterest.com's own pages: not a username.
  private static let pinterestReserved: Set<String> = [
    "pin", "search", "ideas", "today", "settings", "business", "_auth", "_tools", "login", "signup", "about", "explore", "videos",
    "topics", "categories", "news_hub", "homefeed", "password", "oauth", "resource", "discover", "shopping", "watch", "creators",
    "idea-pins", "pin-builder", "pin-creation-tool", "notifications", "inbox", "following", "logout", "_", "offsite", "careers",
  ]

  /// Pinterest: boards (`pinterest.com/<user>/<board>/`, named by the address) and profiles (`/<user>/`, titled
  /// "Name (user) - Profile | Pinterest").
  private static let pinterest = AppScope(
    "pinterest", kinds: ["Board", "Profile"], search: "https://www.pinterest.com/search/pins/?q=[searchTerms]",
    actions: [AppAction("Create Pin", "https://www.pinterest.com/pin-creation-tool/", symbol: "plus.square")]
  ) { url, title in
    let path = segments(url)
    let host = "www.pinterest.com"
    guard let user = path.first, isHandle(user, max: 40), !pinterestReserved.contains(user.lowercased()) else { return nil }
    if path.count == 1 || path[1].hasPrefix("_") || ["pins", "boards", "followers", "following"].contains(path[1]) {
      let titled = before(named(title, "Pinterest") ?? "", " (")
      return found("Profile", titled.isEmpty ? user : titled, nil, address(host, [user]))
    }
    return found("Board", words(path[1]), user, address(host, [user, path[1]]))
  }

  /// TikTok: profiles (`tiktok.com/@<username>`, titled "Name (@username) | TikTok").
  private static let tikTok = AppScope(
    "tiktok", kinds: ["Profile"], search: "https://www.tiktok.com/search?q=[searchTerms]",
    actions: [AppAction("Upload", "https://www.tiktok.com/upload", symbol: "square.and.arrow.up"),
              AppAction("Messages", "https://www.tiktok.com/messages", symbol: "paperplane")]
  ) { url, title in
    let path = segments(url)
    guard path.count == 1, path[0].hasPrefix("@"), path[0].count > 1 else { return nil }
    let name = nameBeforeHandle(title)
    return found("Profile", name ?? path[0], name == nil ? nil : path[0], address("www.tiktok.com", [path[0]]))
  }

  /// Hacker News: posts (`news.ycombinator.com/item?id=<n>`, titled "Title | Hacker News") and users (`/user?id=<name>`).
  private static let hackerNews = AppScope(
    "hacker news", kinds: ["Post", "User"], search: "https://hn.algolia.com/?q=[searchTerms]",
    actions: [AppAction("Submit", "https://news.ycombinator.com/submit", symbol: "square.and.pencil")]
  ) { url, title in
    let path = segments(url)
    let host = "news.ycombinator.com"
    guard path.count == 1, let id = queryValue(url, "id") else { return nil }
    switch path[0] {
    case "item": return found("Post", named(title, "Hacker News") ?? "", nil, address(host, ["item"], query: [("id", id)]))
    case "user": return found("User", id, nil, address(host, ["user"], query: [("id", id)]))
    default: return nil
    }
  }

  /// Product Hunt: products (`producthunt.com/products/<name>`, `/posts/<name>` before, titled "Name: what it is | Product
  /// Hunt") and people (`/@<username>`).
  private static let productHunt = AppScope(
    "product hunt", kinds: ["Product", "Profile"], search: "https://www.producthunt.com/search?q=[searchTerms]",
    actions: [AppAction("Submit a product", "https://www.producthunt.com/posts/new", symbol: "plus.square"),
              AppAction("Notifications", "https://www.producthunt.com/notifications", symbol: "bell")]
  ) { url, title in
    let path = segments(url)
    let host = "www.producthunt.com"
    let titled = before(named(title, "Product Hunt") ?? "", " | ")
    if path.count == 1, path[0].hasPrefix("@"), path[0].count > 1 {
      let name = [before(titled, "'s profile"), before(titled, "’s profile")].first { $0 != titled }
      return found("Profile", name ?? path[0], name == nil ? nil : path[0], address(host, [path[0]]))
    }
    guard path.count >= 2, ["products", "posts"].contains(path[0]), path[1] != "new" else { return nil }
    let name = before(before(titled, ": "), " - ")
    return found("Product", name.isEmpty ? words(path[1]) : name, nil, address(host, [path[0], path[1]]))
  }

  // MARK: Music & video

  /// YouTube: channels (`youtube.com/@<handle>`, `/channel/<id>`), playlists (`/playlist?list=<id>`) and videos
  /// (`/watch?v=<id>`, `/shorts/<id>`), titled "Name - YouTube".
  private static let youTube = AppScope(
    "youtube", kinds: ["Channel", "Playlist", "Video"], search: "https://www.youtube.com/results?search_query=[searchTerms]",
    actions: [AppAction("Subscriptions", "https://www.youtube.com/feed/subscriptions", symbol: "play.rectangle"),
              AppAction("Watch later", "https://www.youtube.com/playlist?list=WL", symbol: "clock"),
              AppAction("History", "https://www.youtube.com/feed/history", symbol: "clock.arrow.circlepath")]
  ) { url, title in
    let path = segments(url)
    let host = "www.youtube.com"
    guard let first = path.first, let name = named(title, "YouTube") else { return nil }
    switch first {
    case "watch": return queryValue(url, "v").flatMap { found("Video", name, nil, address(host, ["watch"], query: [("v", $0)])) }
    case "shorts", "live": return path.count >= 2 ? found("Video", name, nil, address(host, [first, path[1]])) : nil
    case "playlist": return queryValue(url, "list").flatMap { found("Playlist", name, nil, address(host, ["playlist"], query: [("list", $0)])) }
    case "channel", "c", "user": return path.count >= 2 ? found("Channel", name, nil, address(host, [first, path[1]])) : nil
    default: return first.hasPrefix("@") && first.count > 1 ? found("Channel", name, nil, address(host, [first])) : nil
    }
  }

  /// Spotify: playlists, artists, albums and podcasts (`open.spotify.com/playlist|artist|album|show/<id>`). Titles read
  /// "Name | Spotify", "Name - Album by Artist | Spotify"; while a song plays the title is the song, and names nothing.
  private static let spotify = AppScope(
    "spotify", kinds: ["Playlist", "Artist", "Album", "Podcast"], search: "https://open.spotify.com/search/[searchTerms]",
    actions: [AppAction("Liked Songs", "https://open.spotify.com/collection/tracks", symbol: "heart")]
  ) { url, title in
    var path = segments(url)
    let host = "open.spotify.com"
    // A language in front: "/intl-de/artist/<id>".
    if path.first?.hasPrefix("intl-") == true { path.removeFirst() }
    guard site(url) == host, path.count >= 2 else { return nil }
    if path[0] == "collection", path[1] == "tracks" { return found("Playlist", "Liked Songs", nil, address(host, path)) }
    guard let kind = ["playlist": "Playlist", "artist": "Artist", "album": "Album", "show": "Podcast"][path[0]] else { return nil }
    let titled = plain(title)
    guard titled.contains("Spotify") else { return nil }
    var name = before(dropping(dropping(titled, prefix: "Spotify – "), prefix: "Spotify - "), " | ")
    var by: String?
    for mark in [" - playlist by ", " - Album by ", " - Single by ", " - EP by ", " - Compilation by "] where by == nil {
      if let range = name.range(of: mark, options: .caseInsensitive) {
        by = String(name[range.upperBound...])
        name = String(name[..<range.lowerBound])
      }
    }
    guard !name.hasPrefix("Web Player"), name != "Spotify" else { return nil }
    return found(kind, name, by, address(host, [path[0], path[1]]))
  }

  /// Apple Music: playlists, albums and artists (`music.apple.com/<country>/playlist|album|artist/<name>/<id>`). Titles
  /// read "Name - Album by Artist - Apple Music", "Name - Playlist - Apple Music".
  private static let appleMusic = AppScope(
    "apple music", kinds: ["Playlist", "Album", "Artist"], search: "https://music.apple.com/search?term=[searchTerms]",
    actions: [AppAction("Recently added", "https://music.apple.com/library/recently-added", symbol: "clock")]
  ) { url, title in
    let path = segments(url)
    let kinds = ["playlist": "Playlist", "album": "Album", "artist": "Artist"]
    guard let at = path.firstIndex(where: { kinds[$0] != nil }), at <= 1, path.count > at + 1, let kind = kinds[path[at]] else { return nil }
    var name = named(title, "Apple Music") ?? ""
    var by: String?
    for mark in [" - Album by ", " - Single by ", " - EP by "] where by == nil {
      if let range = name.range(of: mark) {
        by = String(name[range.upperBound...])
        name = String(name[..<range.lowerBound])
      }
    }
    name = dropping(name, suffix: " - Playlist")
    // No title yet: the name in the address, when it has one before its id ("/album/<name>/<id>").
    if name.isEmpty, path.count > at + 2 { name = words(path[at + 1]) }
    return found(kind, name, by, canonical(url))
  }

  /// YouTube Music: playlists (`music.youtube.com/playlist?list=<id>`), albums (`/browse/MPRE…`), artists (`/channel/<id>`)
  /// and songs (`/watch?v=<id>`), titled "Name - YouTube Music".
  private static let youTubeMusic = AppScope(
    "youtube music", kinds: ["Playlist", "Album", "Artist", "Song"], search: "https://music.youtube.com/search?q=[searchTerms]",
    actions: [AppAction("Library", "https://music.youtube.com/library", symbol: "music.note.list"),
              AppAction("Liked music", "https://music.youtube.com/playlist?list=LM", symbol: "heart")]
  ) { url, title in
    let path = segments(url)
    let host = "music.youtube.com"
    guard let first = path.first, let name = named(title, "YouTube Music") else { return nil }
    switch first {
    case "playlist": return queryValue(url, "list").flatMap { found("Playlist", name, nil, address(host, ["playlist"], query: [("list", $0)])) }
    case "watch": return queryValue(url, "v").flatMap { found("Song", name, nil, address(host, ["watch"], query: [("v", $0)])) }
    case "channel": return path.count >= 2 ? found("Artist", name, nil, address(host, ["channel", path[1]])) : nil
    case "browse":
      guard path.count >= 2, path[1].hasPrefix("MPRE") || path[1].hasPrefix("VL") else { return nil }
      return found(path[1].hasPrefix("VL") ? "Playlist" : "Album", name, nil, address(host, ["browse", path[1]]))
    default: return nil
    }
  }

  /// Netflix: titles (`netflix.com/title/<id>`), titled "Stranger Things | Netflix".
  private static let netflix = AppScope("netflix", kinds: ["Title"], search: "https://www.netflix.com/search?q=[searchTerms]",
                                        actions: [AppAction("My List", "https://www.netflix.com/browse/my-list", symbol: "plus")]) { url, title in
    let path = segments(url)
    // (A country in front: "/de-en/title/<id>".)
    guard let at = path.firstIndex(of: "title"), at <= 1, path.count > at + 1, path[at + 1].allSatisfy(\.isNumber),
          let titled = named(title, "Netflix Official Site", "Netflix") else { return nil }
    return found("Title", dropping(titled, prefix: "Watch "), nil, address("www.netflix.com", ["title", path[at + 1]]))
  }

  /// soundcloud.com's own pages: not an artist.
  private static let soundCloudReserved: Set<String> = [
    "discover", "stream", "search", "you", "upload", "settings", "messages", "notifications", "feed", "charts", "pages",
    "terms-of-use", "people", "tags", "stations", "popular", "signin", "login", "logout", "mobile", "pro", "jobs", "imprint",
    "creators", "premium", "checkout", "for", "n", "library", "go", "community-guidelines", "press", "download", "welcome",
  ]

  /// SoundCloud: artists (`soundcloud.com/<name>`), playlists (`/<name>/sets/<playlist>`) and tracks (`/<name>/<track>`).
  /// Titles read "Stream Track by Artist | Listen online for free on SoundCloud".
  private static let soundCloud = AppScope(
    "soundcloud", kinds: ["Artist", "Playlist", "Track"], search: "https://soundcloud.com/search?q=[searchTerms]",
    actions: [AppAction("Likes", "https://soundcloud.com/you/likes", symbol: "heart"),
              AppAction("Upload", "https://soundcloud.com/upload", symbol: "square.and.arrow.up")]
  ) { url, title in
    let path = segments(url)
    let host = "soundcloud.com"
    guard ["soundcloud.com", "m.soundcloud.com"].contains(site(url)), let user = path.first, !soundCloudReserved.contains(user.lowercased()),
          isHandle(user, max: 60, extra: "-_") else { return nil }
    let titled = plain(title)
    // "Stream <this> | Listen …", when the title is SoundCloud's own.
    let lead = titled.hasPrefix("Stream ") && titled.contains(" | ") ? before(dropping(titled, prefix: "Stream "), " | ") : nil
    if path.count >= 3, path[1] == "sets" {
      let name = after(titled, " | Listen to ").map { before($0, " playlist online") }
      return found("Playlist", name ?? words(path[2]), lead ?? words(user), address(host, [user, "sets", path[2]]))
    }
    let tabs = ["tracks", "albums", "sets", "popular-tracks", "reposts", "likes", "followers", "following", "spotlight", "comments"]
    if path.count == 1 || (path.count == 2 && tabs.contains(path[1])) {
      let name = lead.flatMap { $0.hasSuffix(" music") ? dropping($0, suffix: " music") : nil }
      return found("Artist", name ?? words(user), nil, address(host, [user]))
    }
    guard path.count == 2 else { return nil }
    if let lead, let by = lead.range(of: " by ", options: .backwards) {
      return found("Track", String(lead[..<by.lowerBound]), String(lead[by.upperBound...]), address(host, [user, path[1]]))
    }
    return found("Track", words(path[1]), words(user), address(host, [user, path[1]]))
  }

  /// twitch.tv's own pages: not a channel.
  private static let twitchReserved: Set<String> = [
    "directory", "videos", "settings", "subscriptions", "inventory", "drops", "wallet", "friends", "messages", "search",
    "downloads", "jobs", "p", "turbo", "store", "bits", "prime", "login", "signup", "popout", "embed", "moderator", "u", "team",
    "following", "privacy", "broadcast", "annual-recap", "activate", "creatorcamp", "partner", "legal", "user", "collections",
  ]

  /// Twitch: channels (`twitch.tv/<name>`, titled "Name - Twitch") and categories (`/directory/category/<name>`).
  private static let twitch = AppScope(
    "twitch", kinds: ["Channel", "Category"], search: "https://www.twitch.tv/search?term=[searchTerms]",
    actions: [AppAction("Following", "https://www.twitch.tv/directory/following", symbol: "heart"),
              AppAction("Browse", "https://www.twitch.tv/directory", symbol: "square.grid.2x2")]
  ) { url, title in
    let path = segments(url)
    let host = "www.twitch.tv"
    guard site(url) == "twitch.tv", let first = path.first else { return nil }
    let titled = named(title, "Twitch")
    if first == "directory" {
      guard path.count >= 3, ["category", "game"].contains(path[1]) else { return nil }
      return found("Category", titled ?? words(path[2]), nil, address(host, ["directory", path[1], path[2]]))
    }
    guard isHandle(first, max: 25), !twitchReserved.contains(first.lowercased()),
          path.count == 1 || (path.count == 2 && ["videos", "about", "schedule", "clips", "home"].contains(path[1])) else { return nil }
    // The title has the name as its owner writes it ("Shroud"), when it's the channel's.
    return found("Channel", titled?.lowercased() == first.lowercased() ? titled ?? first : first, nil, address(host, [first.lowercased()]))
  }

  /// Prime Video: titles (`primevideo.com/detail/<id>`), titled "Prime Video: The Boys - Season 1".
  private static let primeVideo = AppScope("prime video", kinds: ["Title"], search: "https://www.primevideo.com/search?phrase=[searchTerms]",
                                           actions: [AppAction("My Stuff", "https://www.primevideo.com/mystuff", symbol: "bookmark")]) { url, title in
    let path = segments(url)
    guard site(url) == "primevideo.com", let at = path.firstIndex(of: "detail"), path.count > at + 1 else { return nil }
    let name = dropping(dropping(plain(title), prefix: "Prime Video: "), prefix: "Watch ")
    guard !name.isEmpty, !name.lowercased().hasPrefix("prime video") else { return nil }
    // "/detail/<id>" or "/detail/<Name>/<id>", without what follows ("/ref=…").
    let place = path[..<at] + path[at...].prefix(3).filter { !$0.contains("=") }
    return found("Title", before(name, " | "), nil, address("www.primevideo.com", Array(place)))
  }

  /// Disney+: titles (`disneyplus.com/browse/entity-<id>`, `/series|movies/<name>/<id>` before), titled "Name | Disney+".
  private static let disneyPlus = AppScope("disney+", kinds: ["Title"],
                                           actions: [AppAction("Watchlist", "https://www.disneyplus.com/browse/watchlist", symbol: "plus")]) { url, title in
    let path = segments(url)
    // (A language in front: "/en-gb/browse/entity-<id>".)
    guard let at = path.firstIndex(where: { ["browse", "series", "movies"].contains($0) }), at <= 1, path.count > at + 1 else { return nil }
    var name = dropping(before(named(title, "Disney+") ?? "", " | "), prefix: "Watch ")
    if path[at] == "browse" {
      guard path[at + 1].hasPrefix("entity-") else { return nil }
    } else if name.isEmpty {
      name = words(path[at + 1])
    }
    return found("Title", name, nil, canonical(url))
  }

  /// Loom: videos (`loom.com/share/<id>`) and folders (`/share/folder/<id>`), titled "Name | Loom".
  private static let loom = AppScope("loom", kinds: ["Video", "Folder"],
                                     actions: [AppAction("Library", "https://www.loom.com/looms/videos", symbol: "play.rectangle")]) { url, title in
    let path = segments(url)
    let host = "www.loom.com"
    guard site(url) == "loom.com", path.count >= 2, path[0] == "share", let name = named(title, "Loom") else { return nil }
    if path[1] == "folder" { return path.count >= 3 ? found("Folder", name, nil, address(host, ["share", "folder", path[2]])) : nil }
    return found("Video", name, nil, address(host, ["share", path[1]]))
  }

  // MARK: Money & shopping

  /// The Dashboard's sections by the first part of their address.
  private static let stripeSections: [String: String] = [
    "payments": "Payments", "customers": "Customers", "balance": "Balances", "subscriptions": "Subscriptions", "invoices": "Invoices",
    "products": "Product catalog", "payouts": "Payouts", "disputes": "Disputes", "radar": "Radar", "connect": "Connect",
    "reports": "Reports", "developers": "Developers", "apikeys": "API keys", "webhooks": "Webhooks", "workbench": "Workbench",
    "payment-links": "Payment Links", "billing": "Billing", "tax": "Tax", "events": "Events", "logs": "Logs", "coupons": "Coupons",
    "quotes": "Quotes", "terminal": "Terminal", "issuing": "Issuing", "treasury": "Treasury", "sigma": "Sigma", "revenue": "Revenue",
    "transactions": "Transactions", "topups": "Top-ups", "climate": "Climate", "atlas": "Atlas",
  ]

  /// Stripe: the Dashboard's sections (`dashboard.stripe.com/payments`, `/customers`, …; `/test/…` in test mode), named by
  /// the address.
  private static let stripe = AppScope(
    "stripe", kinds: ["Section"], search: "https://dashboard.stripe.com/search?query=[searchTerms]",
    actions: [AppAction("Create invoice", "https://dashboard.stripe.com/invoices/create", symbol: "doc.badge.plus"),
              AppAction("Create payment link", "https://dashboard.stripe.com/payment-links/create", symbol: "link"),
              AppAction("API keys", "https://dashboard.stripe.com/apikeys", symbol: "key")]
  ) { url, _ in
    var path = segments(url)
    var base: [String] = []
    // An account and test mode in front: "/acct_…/test/payments".
    if path.first?.hasPrefix("acct_") == true { base.append(path.removeFirst()) }
    let test = path.first == "test"
    if test { base.append(path.removeFirst()) }
    guard site(url) == "dashboard.stripe.com", let first = path.first, let name = stripeSections[first] else { return nil }
    return found("Section", name, test ? "Test mode" : nil, address("dashboard.stripe.com", base + [first]))
  }

  /// Mercury: the bank's sections (`app.mercury.com/transactions`, `/accounts`, `/cards`, …), named by the address.
  private static let mercury = sections("mercury", host: "app.mercury.com",
                                        skip: ["dashboard", "home", "settings", "login", "signup", "logout", "onboarding", "oauth", "sso", "auth"])

  /// Ramp: its sections (`app.ramp.com/expenses`, `/cards`, `/bill-pay`, …), named by the address.
  private static let ramp = sections("ramp", host: "app.ramp.com",
                                     skip: ["home", "settings", "sign-in", "sign-up", "login", "logout", "onboarding", "oauth", "sso", "auth"])

  /// PayPal: the account's pages (`paypal.com/myaccount/<page>`), titled "PayPal: Activity".
  private static let payPal = AppScope(
    "paypal", kinds: ["Page"],
    actions: [AppAction("Send money", "https://www.paypal.com/myaccount/transfer/homepage/pay", symbol: "paperplane"),
              AppAction("Request money", "https://www.paypal.com/myaccount/transfer/homepage/request", symbol: "arrow.down.circle"),
              AppAction("Activity", "https://www.paypal.com/myaccount/activities/", symbol: "list.bullet")]
  ) { url, title in
    let path = segments(url)
    guard site(url) == "paypal.com", path.count >= 2, path[0] == "myaccount", !["summary", "settings", "profile"].contains(path[1]) else { return nil }
    let known = ["activities": "Activity", "transactions": "Activity", "money": "Wallet", "transfer": "Send and request"]
    let titled = dropping(named(title, "PayPal") ?? "", prefix: "PayPal: ")
    return found("Page", known[path[1]] ?? (titled.isEmpty ? words(path[1]) : titled), nil, address("www.paypal.com", ["myaccount", path[1]]))
  }

  /// The admin's sections by their part of the address.
  private static let shopifySections: [String: String] = [
    "orders": "Orders", "draft_orders": "Drafts", "products": "Products", "collections": "Collections", "inventory": "Inventory",
    "customers": "Customers", "content": "Content", "analytics": "Analytics", "marketing": "Marketing", "discounts": "Discounts",
    "gift_cards": "Gift cards", "purchase_orders": "Purchase orders", "transfers": "Transfers", "themes": "Online Store", "apps": "Apps",
  ]

  /// Shopify: stores (`admin.shopify.com/store/<store>`), their sections (`/orders`, `/products`, …), and products and
  /// orders (`/products/<id>`, `/orders/<id>`), titled "Store · Name · Shopify".
  private static let shopify = AppScope(
    "shopify", kinds: ["Store", "Section", "Product", "Order"],
    actions: [AppAction("Add product", "https://www.shopify.com/admin/products/new", symbol: "plus.square"),
              AppAction("Create order", "https://www.shopify.com/admin/draft_orders/new", symbol: "cart"),
              AppAction("Orders", "https://www.shopify.com/admin/orders", symbol: "shippingbox")]
  ) { url, title in
    let path = segments(url)
    let host = "admin.shopify.com"
    guard site(url) == host, path.count >= 2, path[0] == "store" else { return nil }
    let store = path[1]
    guard path.count >= 3 else { return found("Store", store, nil, address(host, ["store", store])) }
    guard let section = shopifySections[path[2]] else { return nil }
    if path.count >= 4, path[3].allSatisfy(\.isNumber), ["products", "orders"].contains(path[2]) {
      let parts = (named(title, "Shopify") ?? "").components(separatedBy: " · ")
      guard parts.count >= 2, let name = parts.last, name != section, name != parts[0] else { return nil }
      return found(path[2] == "products" ? "Product" : "Order", name, store, address(host, Array(path.prefix(4))))
    }
    return found("Section", section, store, address(host, ["store", store, path[2]]))
  }

  /// The books' sections by their part of the address.
  private static let quickBooksSections: [String: String] = [
    "invoices": "Invoices", "expenses": "Expenses", "customers": "Customers", "vendors": "Vendors", "banking": "Bank transactions",
    "reportlist": "Reports", "chartofaccounts": "Chart of accounts", "sales": "Sales", "bills": "Bills", "employees": "Employees",
    "payroll": "Payroll", "taxes": "Taxes", "salestax": "Sales tax", "estimates": "Estimates", "items": "Products and services",
    "projects": "Projects", "reconcile": "Reconcile", "recurring": "Recurring transactions", "mileage": "Mileage",
  ]

  /// QuickBooks: the books' sections (`qbo.intuit.com/app/<section>`), named by the address (its titles all read
  /// "QuickBooks").
  private static let quickBooks = AppScope(
    "quickbooks", kinds: ["Section"],
    actions: [AppAction("New invoice", "https://qbo.intuit.com/app/invoice", symbol: "doc.badge.plus"),
              AppAction("New expense", "https://qbo.intuit.com/app/expense", symbol: "creditcard"),
              AppAction("New bill", "https://qbo.intuit.com/app/bill", symbol: "doc.text")]
  ) { url, _ in
    let path = segments(url)
    guard let host = url.host()?.lowercased(), host.hasSuffix("qbo.intuit.com"), path.count >= 2, path[0] == "app",
          let name = quickBooksSections[path[1].lowercased()] else { return nil }
    return found("Section", name, nil, address(host, ["app", path[1]]))
  }

  /// Coinbase: assets (`coinbase.com/price/<name>`, titled "Bitcoin Price, …") and Advanced markets
  /// (`/advanced-trade/spot/<PAIR>`).
  private static let coinbase = AppScope("coinbase", kinds: ["Asset", "Market"]) { url, title in
    let path = segments(url)
    let host = "www.coinbase.com"
    guard site(url) == "coinbase.com", path.count >= 2 else { return nil }
    if path[0] == "price" {
      let titled = plain(title)
      return found("Asset", titled.contains(" Price") ? before(titled, " Price") : words(path[1]), nil, address(host, ["price", path[1]]))
    }
    if path.count >= 3, path[0] == "advanced-trade", path[1] == "spot" {
      return found("Market", path[2].uppercased(), nil, address(host, ["advanced-trade", "spot", path[2]]))
    }
    return nil
  }

  /// Amazon: products (`amazon.com/<words>/dp/<id>`, `/gp/product/<id>`), titled "Amazon.com: Name : Category".
  private static let amazon = AppScope(
    "amazon", kinds: ["Product"], search: "https://www.amazon.com/s?k=[searchTerms]",
    actions: [AppAction("Orders", "https://www.amazon.com/gp/css/order-history", symbol: "shippingbox"),
              AppAction("Cart", "https://www.amazon.com/gp/cart/view.html", symbol: "cart")]
  ) { url, title in
    let path = segments(url)
    guard ["amazon.com", "smile.amazon.com"].contains(site(url)) else { return nil }
    var id: String?
    if let dp = path.firstIndex(of: "dp"), path.count > dp + 1 { id = path[dp + 1] }
    if id == nil, path.count >= 3, path[0] == "gp", path[1] == "product" { id = path[2] }
    guard let id, id.count == 10, isHandle(id, max: 10, extra: "") else { return nil }
    // "Amazon.com: Name : Category", and a book's "Name: Author: 978…: Amazon.com: Books".
    var name = dropping(plain(title), prefix: "Amazon.com: ")
    name = before(before(name, ": Amazon.com"), " : ")
    if name.isEmpty || name.lowercased().hasPrefix("amazon"), path.first != "dp", path.first != "gp" { name = words(path[0]) }
    guard !name.lowercased().hasPrefix("amazon") else { return nil }
    return found("Product", short(name, 80), nil, address("www.amazon.com", ["dp", id]))
  }

  // MARK: Reading

  /// medium.com's own pages: not a publication.
  private static let mediumReserved: Set<String> = [
    "me", "m", "new-story", "p", "tag", "tags", "search", "topics", "plans", "membership", "about", "creators", "jobs-at-medium",
    "policy", "explore-topics", "feed", "following", "signin", "verified-authors", "business", "gift", "notifications", "mastodon",
    "partner-program", "story", "stories", "lists", "blog", "press", "sitemap",
  ]

  /// Medium: articles (`medium.com/@<author>/<words>-<id>`, titled "Title | by Author | Publication | Medium"), authors
  /// (`/@<author>`, `<author>.medium.com`) and publications (`/<name>`), titled "Name – Medium".
  private static let medium = AppScope(
    "medium", kinds: ["Article", "Author", "Publication"], search: "https://medium.com/search?q=[searchTerms]",
    actions: [AppAction("Write a story", "https://medium.com/new-story", symbol: "square.and.pencil"),
              AppAction("Your stories", "https://medium.com/me/stories/drafts", symbol: "doc.text"),
              AppAction("Library", "https://medium.com/me/lists", symbol: "bookmark")]
  ) { url, title in
    let path = segments(url)
    let host = site(url)
    guard host == "medium.com" || host.hasSuffix(".medium.com"), !["help.medium.com", "policy.medium.com", "blog.medium.com"].contains(host)
    else { return nil }
    let titled = named(title, "Medium") ?? ""
    // An article's address ends in its id: "…-9e53ca408c48".
    if let last = path.last, let id = last.split(separator: "-").last, last.contains("-"), (8...12).contains(id.count),
       id.allSatisfy(\.isHexDigit), path.first.map({ !mediumReserved.contains($0) }) ?? false {
      let parts = titled.components(separatedBy: " | ")
      let author = parts.dropFirst().first { $0.hasPrefix("by ") }.map { dropping($0, prefix: "by ") }
      return found("Article", parts[0].isEmpty ? wordsBeforeID(last) ?? "" : parts[0], author, canonical(url))
    }
    if host != "medium.com" {
      return path.isEmpty ? found("Author", titled.isEmpty ? String(host.dropLast(".medium.com".count)) : titled, nil, address(host, [])) : nil
    }
    guard let first = path.first, path.count == 1 else { return nil }
    if first.hasPrefix("@") { return first.count > 1 ? found("Author", titled.isEmpty ? first : titled, nil, address(host, [first])) : nil }
    guard !mediumReserved.contains(first.lowercased()), isHandle(first, max: 60, extra: "-_") else { return nil }
    return found("Publication", titled.isEmpty ? words(first) : titled, nil, address(host, [first]))
  }

  /// Substack: publications (`<name>.substack.com`, titled "Name | Author | Substack"), posts (`/p/<words>`, titled
  /// "Title - by Author - Publication") and profiles (`substack.com/@<handle>`, titled "Name | Substack").
  private static let substack = AppScope(
    "substack", kinds: ["Publication", "Post", "Profile"], search: "https://substack.com/search/[searchTerms]",
    actions: [AppAction("Inbox", "https://substack.com/inbox", symbol: "tray"),
              AppAction("Chat", "https://substack.com/chat", symbol: "bubble.left.and.bubble.right")]
  ) { url, title in
    let path = segments(url)
    let host = site(url)
    let titled = named(title, "Substack") ?? ""
    // "Title - by Author - Publication": the post's name, and who wrote it.
    func post(_ fallback: String, _ place: URL?) -> Found? {
      guard let by = titled.range(of: " - by ") else { return found("Post", titled.isEmpty ? fallback : titled, nil, place) }
      return found("Post", String(titled[..<by.lowerBound]), before(String(titled[by.upperBound...]), " - "), place)
    }
    if host.hasSuffix(".substack.com") {
      let publication = String(host.dropLast(".substack.com".count))
      guard !["open", "support", "cdn", "api"].contains(publication) else { return nil }
      if path.isEmpty { return found("Publication", titled.isEmpty ? words(publication) : before(titled, " | "), nil, address(host, [])) }
      return path.count >= 2 && path[0] == "p" ? post(words(path[1]), address(host, ["p", path[1]])) : nil
    }
    guard host == "substack.com", let first = path.first else { return nil }
    if first.hasPrefix("@"), first.count > 1, path.count == 1 {
      return found("Profile", titled.isEmpty ? first : before(titled, " | "), nil, address(host, [first]))
    }
    // A post read in the reader: "/home/post/p-<id>", "/inbox/post/<id>".
    guard path.count >= 3, ["home", "inbox"].contains(first), path[1] == "post", titled.contains(" - by ") else { return nil }
    return post("", canonical(url))
  }

  /// Feedly: feeds (`feedly.com/i/subscription/feed/<address>`), folders (`/i/collection/content/user/<id>/category/<name>`)
  /// and boards (`/i/board/content/user/<id>/tag/<name>`), named by the title, else by the address.
  private static let feedly = AppScope(
    "feedly", kinds: ["Feed", "Folder", "Board"],
    actions: [AppAction("Today", "https://feedly.com/i/my", symbol: "newspaper"),
              AppAction("Read later", "https://feedly.com/i/saved", symbol: "bookmark"),
              AppAction("Follow sources", "https://feedly.com/i/discover", symbol: "plus.square")]
  ) { url, title in
    let path = segments(url)
    guard site(url) == "feedly.com", path.count >= 3, path[0] == "i", let last = path.last else { return nil }
    let titled = named(title, "Feedly").flatMap { $0.contains("Feedly") ? nil : $0 }
    // A name in the address, unless it's an id.
    let label = last.count == 36 && last.filter({ $0 == "-" }).count == 4 ? nil : (last == "global.all" ? "All" : last)
    switch path[1] {
    case "subscription":
      // "feed/https://example.com/rss": the feed's site.
      let source = after(path[2], "feed/").flatMap { URL(string: $0)?.host() }.flatMap { FavoriteCatalog.normalizedHost($0) }
      return found("Feed", titled ?? source ?? "", nil, canonical(url))
    case "collection": return path.contains("category") ? found("Folder", titled ?? label ?? "", nil, canonical(url)) : nil
    case "board": return path.contains("tag") ? found("Board", titled ?? label ?? "", nil, canonical(url)) : nil
    default: return nil
    }
  }

  /// Readwise Reader: documents (`read.readwise.io/read/<id>`, `/<list>/read/<id>`), named by the title.
  private static let readwiseReader = AppScope(
    "readwise reader", kinds: ["Document"],
    actions: [AppAction("Later", "https://read.readwise.io/later", symbol: "clock"),
              AppAction("Feed", "https://read.readwise.io/feed", symbol: "newspaper")]
  ) { url, title in
    let path = segments(url)
    guard let read = path.firstIndex(of: "read"), path.count > read + 1, let name = named(title, "Readwise Reader", "Reader", "Readwise")
    else { return nil }
    return found("Document", name, nil, address("read.readwise.io", ["read", path[read + 1]]))
  }

  /// Google News: topics (`news.google.com/topics/<id>`, titled "Google News - Technology - Latest") and sources
  /// (`/publications/<id>`, titled "Google News - The Verge").
  private static let googleNews = AppScope(
    "google news", kinds: ["Topic", "Source"], search: "https://news.google.com/search?q=[searchTerms]",
    actions: [AppAction("Following", "https://news.google.com/my/library", symbol: "star"),
              AppAction("For you", "https://news.google.com/foryou", symbol: "newspaper")]
  ) { url, title in
    let path = segments(url)
    guard path.count >= 2, ["topics", "publications"].contains(path[0]), let titled = named(title, "Google News") else { return nil }
    let name = dropping(dropping(titled, suffix: " - Latest"), suffix: " - Overview")
    return found(path[0] == "topics" ? "Topic" : "Source", name, nil, address("news.google.com", [path[0], path[1]]))
  }
}
