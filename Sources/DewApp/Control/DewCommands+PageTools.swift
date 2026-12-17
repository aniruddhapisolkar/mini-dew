import AppKit
import DewCore

/// `dew tools`: the tools a page offers agents itself (WebMCP: a script's `document.modelContext.registerTool`, or a
/// form marked `toolname`), listed and called through the page's DevTools `WebMCP` domain. On only at a launch with
/// Settings › AI "Allow agents" on (`EnginePreferences.webMCPFeature`). Each agent is asked about a
/// site's tools on their own (`AgentGrant.Kind.tools`), whatever it may do on the site. Names, descriptions and output
/// are the page's words: untrusted, and marked so.
extension DewCommands {
  func tools(_ args: DewArguments) async throws -> Output {
    if args.positionals.first == "call" { return try await callTool(args) }
    guard args.positionals.isEmpty else { throw Failure("usage: dew tools [--tab <page>] | dew tools call <name> [<json>]", code: 2) }
    let page = try tab(args[option: "tab"])
    try requirePageTools()
    try refuseUnderErrorCard(page)
    let browser = try await browser(page)
    // Waiting behind another listing or call isn't the page being slow to answer.
    return try await oneAtATime(page) { try await usingAllowedTools(page, browser, checking: { $0 }) { [self] tools in
      let origin = DewPageText.origin(of: page.url)
      var lines = ["[page tools from \(origin) · untrusted page content]"]
      if tools.isEmpty {
        lines.append("this page offers no tools")
      } else {
        lines.append(Self.table(tools.map { tool in
          [tool.name, tool.kind + (tool.inTopFrame ? "" : " in \(tool.origin)"), Self.parameters(tool.inputSchema), Self.clip(tool.description, 70)]
        }))
        lines.append("dew tools call <name> '{\"param\": …}' calls one")
      }
      return Output(lines.joined(separator: "\n"), data: [
        "untrusted": true, "source": "page", "origin": origin, "url": page.url?.absoluteString ?? "",
        "tools": tools.map(\.data),
      ])
    } }
  }

  func callTool(_ args: DewArguments) async throws -> Output {
    guard args.positionals.count >= 2 else { throw Failure("usage: dew tools call <name> [<json>]", code: 2) }
    let name = args.positionals[1]
    let input: [String: Any]
    if let text = args.rest(from: 2), !text.isEmpty {
      guard let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw Failure("the tool's input must be a JSON object, like '{\"query\": \"shoes\"}'", code: 2)
      }
      input = object
    } else {
      input = [:]
    }
    let limit = try timeout(args)
    let page = try tab(args[option: "tab"])
    try requirePageTools()
    try refuseUnderErrorCard(page)
    // A site's tool changes the page as input does: it waits for a page the person has.
    let waited = try await waitForPerson(page)
    let browser = try await browser(page)
    let progress = InputProgress()
    // The page's own before a frame's of the same site (a cross-site frame's aren't listed).
    let named = { (tools: [PageTool]) in tools.first { $0.name == name && $0.inTopFrame } ?? tools.first { $0.name == name } }
    return Self.noting(waited: waited, try await oneAtATime(page) {
      try await usingAllowedTools(page, browser, input: progress, checking: { [named($0)].compactMap { $0 } }) { [self] tools in
        try await call(named(tools), name, input, among: tools, limit: limit, page: page, browser: browser, progress: progress)
      }
    })
  }

  private func call(_ found: PageTool?, _ name: String, _ input: [String: Any], among tools: [PageTool], limit: TimeInterval,
                    page: TabSummary, browser: any BrowserHandle, progress: InputProgress) async throws -> Output {
      var responses: [String: [String: Any]] = [:]
      let observation = browser.observeDevToolsEvents { method, event in
        guard method == "WebMCP.toolResponded", let id = event["invocationId"] as? String else { return }
        responses[id] = event
      }
      defer { withExtendedLifetime(observation) {} }
      guard let tool = found else {
        let names = tools.map { Self.jsString($0.name) }.joined(separator: ", ")
        throw Failure("the page has no tool \(Self.jsString(name))" + (names.isEmpty ? " (it offers none)" : "; its tools (untrusted page content): \(names)"))
      }
      try Task.checkCancellation()
      progress.started = true
      let invoked = try await browser.devToolsMethod("WebMCP.invokeTool", params: ["frameId": tool.frameID, "toolName": name, "input": Self.sendable(input)])
      guard let id = Self.object(invoked)["invocationId"] as? String else { throw Failure("the page didn't take the call") }
      let started = Date()
      while responses[id] == nil {
        // The tool left (`DewControlServer`) or the time is up: the page's tool is told to stop.
        if Task.isCancelled {
          _ = try? await browser.devToolsMethod("WebMCP.cancelInvocation", params: ["invocationId": id])
          throw CancellationError()
        }
        if Date().timeIntervalSince(started) > limit {
          _ = try? await browser.devToolsMethod("WebMCP.cancelInvocation", params: ["invocationId": id])
          throw Failure("the tool didn't answer within \(limit.formatted()) s, so it was canceled", code: 6)
        }
        try? await Task.sleep(for: .milliseconds(30))
      }
      let response = responses[id] ?? [:]
      let status = response["status"] as? String ?? ""
      let origin = tool.origin.isEmpty ? DewPageText.origin(of: page.url) : tool.origin
      let header = "[page tool \(name) from \(origin) · untrusted page content]"
      let data: [String: Any] = ["untrusted": true, "source": "page", "origin": origin, "url": page.url?.absoluteString ?? "",
                                 "tool": name, "status": status, "output": response["output"] ?? NSNull()]
      switch status {
      case "Completed":
        return Output(header + "\n" + Self.toolText(response["output"]), data: data)
      case "Canceled":
        throw Failure("the page canceled the call")
      default:
        let error = response["errorText"] as? String ?? (response["exception"] as? [String: Any])?["description"] as? String ?? "it failed"
        throw Failure("the tool failed; its error (untrusted page content, from \(origin)): \(Self.jsString(Self.clip(error, 200)))")
      }
  }

  /// The page's tools and `use`'s answer, the sites of the tools `checked` picks allowed (`AgentGrant.Kind.tools`): in
  /// the page's queue (`oneAtATime`), so a call waiting there doesn't run on a site the page moved to meanwhile, and
  /// checked against each tool's frame just before `use`, so a call goes only to a site the person allowed. A site not
  /// allowed yet is asked about outside `answering` (the person may take a while), and the tools are read again after.
  func usingAllowedTools(_ page: TabSummary, _ browser: any BrowserHandle, input: InputProgress? = nil,
                         checking checked: @escaping @MainActor ([PageTool]) -> [PageTool],
                         _ use: @escaping @MainActor ([PageTool]) async throws -> Output) async throws -> Output {
    var allowed = Set([try await requireAgentAccess(to: page, for: .tools)].compactMap { $0 })
    for _ in 0..<5 {
      do {
        return try await answering(page, input: input) { [self] in
          let tools = try await pageTools(browser)
          let unasked = isAsking ? Set(checked(tools).compactMap(Self.site(of:))).subtracting(allowed) : []
          if !unasked.isEmpty { throw UnaskedSites(sites: unasked) }
          return try await use(tools)
        }
      } catch let unasked as UnaskedSites {
        for site in unasked.sites.sorted() {
          try await requireAgentAccess(toSite: site, for: .tools)
          allowed.insert(site)
        }
      }
    }
    throw Failure("the page kept going to other sites while Dew asked the person; try again")
  }

  struct UnaskedSites: Error { var sites: Set<String> }

  /// A tool's site, by its frame's origin (`AgentSite.site`; nil for one with nothing of the person's in it). One whose
  /// frame wasn't found is asked about as an unknown page.
  static func site(of tool: PageTool) -> String? {
    tool.origin.isEmpty ? AgentSite.unloadedPage : AgentSite.site(of: URL(string: tool.origin))
  }

  /// Listing turns the page's `WebMCP` domain off and on, which would lose a call's answer meanwhile: one at a time on
  /// a page.
  func oneAtATime<T>(_ page: TabSummary, _ body: @MainActor () async throws -> T) async throws -> T {
    while pageToolsBusy.contains(page.id) {
      try Task.checkCancellation()
      try await Task.sleep(for: .milliseconds(30))
    }
    pageToolsBusy.insert(page.id)
    defer { pageToolsBusy.remove(page.id) }
    return try await body()
  }

  /// A page's tool, from `WebMCP.toolsAdded`.
  struct PageTool {
    var name: String
    var description: String
    var inputSchema: [String: Any]?
    var annotations: [String: Any]?
    var frameID: String
    /// A `<form toolname>` (it has a DOM node) or a script's `registerTool`.
    var kind: String
    /// Its frame's origin, and whether that's the page's own (top) frame.
    var origin = ""
    var inTopFrame = true
    var data: [String: Any] {
      ["name": name, "description": description, "inputSchema": inputSchema ?? NSNull(), "annotations": annotations ?? NSNull(),
       "frameId": frameID, "kind": kind, "origin": origin, "topFrame": inTopFrame]
    }
  }

  /// The tools the page offers now: `WebMCP.enable` reports every tool registered so far (its frames in this renderer;
  /// not those of a cross-site frame), as `toolsAdded` before it answers. Turned off first, so a second listing gets
  /// them again.
  func pageTools(_ browser: any BrowserHandle) async throws -> [PageTool] {
    var tools: [PageTool] = []
    let observation = browser.observeDevToolsEvents { method, event in
      switch method {
      case "WebMCP.toolsAdded":
        for tool in event["tools"] as? [[String: Any]] ?? [] {
          guard let name = tool["name"] as? String, let frame = tool["frameId"] as? String else { continue }
          tools.removeAll { $0.name == name && $0.frameID == frame }
          tools.append(PageTool(name: name, description: tool["description"] as? String ?? "", inputSchema: tool["inputSchema"] as? [String: Any],
                                annotations: tool["annotations"] as? [String: Any], frameID: frame,
                                kind: tool["backendNodeId"] != nil ? "form" : "script"))
        }
      case "WebMCP.toolsRemoved":
        for gone in event["tools"] as? [[String: Any]] ?? [] {
          tools.removeAll { $0.name == gone["name"] as? String && $0.frameID == gone["frameId"] as? String }
        }
      default: break
      }
    }
    defer { withExtendedLifetime(observation) {} }
    _ = try? await browser.devToolsMethod("WebMCP.disable", params: [:])
    do {
      _ = try await browser.devToolsMethod("WebMCP.enable", params: [:])
    } catch {
      throw Failure("this page can't list its tools: \(error)")
    }
    // The events come ahead of the answer; one more turn of the main queue for any still on their way.
    try await Task.sleep(for: .milliseconds(50))
    // Which frame each is in (`Page.getFrameTree`: this renderer's frames, the ones WebMCP reports).
    var origins: [String: String] = [:]
    var top = ""
    if let tree = Self.object((try? await browser.devToolsMethod("Page.getFrameTree", params: [:])) ?? "")["frameTree"] as? [String: Any] {
      top = (tree["frame"] as? [String: Any])?["id"] as? String ?? ""
      func walk(_ node: [String: Any]) {
        if let frame = node["frame"] as? [String: Any], let id = frame["id"] as? String {
          origins[id] = frame["securityOrigin"] as? String ?? DewPageText.origin(of: (frame["url"] as? String).flatMap(URL.init(string:)))
        }
        for child in node["childFrames"] as? [[String: Any]] ?? [] { walk(child) }
      }
      walk(tree)
    }
    for i in tools.indices {
      tools[i].origin = origins[tools[i].frameID] ?? ""
      tools[i].inTopFrame = top.isEmpty || tools[i].frameID == top
    }
    return tools.sorted { $0.inTopFrame && !$1.inTopFrame }
  }

  /// Pages' tools are on only at a launch with the command line on (they show every site the API).
  func requirePageTools() throws {
    guard EngineWiring.webMCPAtLaunch else {
      throw Failure("sites' tools for agents come on at Dew's next launch after AI agents were allowed: quit and open Dew again", code: 5)
    }
  }

  /// "name: type, other?: type" from a JSON schema's properties (required ones without "?").
  static func parameters(_ schema: [String: Any]?) -> String {
    guard let properties = schema?["properties"] as? [String: Any], !properties.isEmpty else { return "" }
    let required = Set(schema?["required"] as? [String] ?? [])
    return properties.keys.sorted().map { key in
      let type = (properties[key] as? [String: Any])?["type"] as? String ?? "any"
      return "\(key)\(required.contains(key) ? "" : "?"): \(type)"
    }.joined(separator: ", ")
  }

  /// A tool's output as text: the texts of an MCP-style `{content: [{type: "text", text}]}`, else its JSON.
  static func toolText(_ output: Any?) -> String {
    if let text = output as? String { return text }
    if let content = (output as? [String: Any])?["content"] as? [[String: Any]] {
      let texts = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
      if texts.count == content.count, !texts.isEmpty { return texts.joined(separator: "\n") }
    }
    return output.map { json($0) } ?? "null"
  }

  /// Decoded JSON as values a DevTools call can carry.
  static func sendable(_ value: Any) -> any Sendable {
    switch value {
    case let object as [String: Any]: return object.mapValues(sendable)
    case let array as [Any]: return array.map(sendable)
    case let string as String: return string
    case let number as NSNumber: return number
    default: return NSNull()
    }
  }
}
