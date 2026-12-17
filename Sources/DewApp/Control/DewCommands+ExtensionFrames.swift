import AppKit
import DewCore
import Foundation

/// Agents' input never reaches an extension's frame in a page (`ExtensionFrames`): a press is checked at its point
/// through the page's own DevTools (which sees into closed shadow roots), into frames of other sites in their own
/// processes too; keys against the frame the engine says has the keyboard. The exceptions, by the extension's id: one the
/// person lets agents debug (`AgentDebugExtensions`), and one the person allowed the agent as well as the page's site
/// (its own pages' site, `AgentGrantStore.extensionsAllowed`). One that isn't asks the person there, with that
/// extension's card, as its pages do; a password manager's each time it's reached (no allow on every site covers it).
extension DewCommands {
  /// The extensions the person lets agents debug now.
  var agentDebugOpened: Set<String> { (try? app)?.extensions?.model.agentDebugOpened ?? [] }

  /// The extensions whose frames `agent` may use in a page it may use: those whose own pages it's allowed on.
  func extensionsAllowed(for agent: AgentIdentity?) -> Set<String> {
    guard let agent, let store = delegate?.agentPermissions?.store, let model = (try? app)?.extensions?.model else { return [] }
    return store.extensionsAllowed(for: agent, among: model.installed.map(\.id))
  }

  /// A refusal at `address`, saying which extension the person could allow (where Dew asks agents: a `dew` command there
  /// asks them), and where the debug switch is when it's one they could open that way (read only now, after the refusal).
  func extensionRefusal(at address: String?) -> Failure {
    let model = (try? app)?.extensions?.model
    let asking = isAsking
    return Failure(ExtensionFrames.refusal(at: address, debuggable: model?.agentDebugEligible ?? [], allowable: { id in
      guard asking, let info = model?.info(id), !AgentSite.isPasswordManager(AgentSite.extensionSite(id)) else { return nil }
      return info.name
    }))
  }

  /// The site each page a request's commands reached was allowed on (`requireAgentAccess`, read at the moment it asked,
  /// or, where Dew doesn't ask, the page's site then), by tab: what its input and scripts are checked against
  /// (`ExtensionFrames.page`), never the address the page has by then. One per request (`handle`), so a page another
  /// command moved meanwhile isn't taken as allowed.
  @MainActor final class PageSites: Sendable {
    nonisolated init() {}
    var sites: [UUID: String?] = [:]
    /// The same for pop-ups and Peeks (`--tab popup-<id>`), by their browser: no tab has them.
    var popupSites: [BrowserID: String?] = [:]
    /// Extensions whose frame the person allowed in this request, when Dew asked (`askForExtension`): an "Allow once" is
    /// for this command, and nothing else records it.
    var extensions: Set<String> = []
  }
  @TaskLocal static var pageSites: PageSites?

  /// Notes the site a page was allowed on, for its later checks.
  func notePageSite(_ summary: TabSummary, _ site: String?) {
    if let popup = summary.popup {
      Self.pageSites?.popupSites[popup.browser] = .some(site)
      return
    }
    Self.pageSites?.sites[summary.id] = .some(site)
  }

  /// The site the page in `browser` was allowed on in this request, if it was checked (`notePageSite`): a page's, or a
  /// pop-up's or Peek's by its browser.
  func allowedPageSite(_ browser: any BrowserHandle) -> String?? {
    guard let sites = Self.pageSites, let app = try? app else { return nil }
    if let tab = app.runtime.tab(for: browser) { return sites.sites[tab.id] }
    guard let popup = app.runtime.agentPopup(browser.id) else { return nil }
    return sites.popupSites[popup.id]
  }

  /// The page in `browser`, checked by a command that asked about its site: what `ExtensionFrames.page` says of it now.
  /// Nil when nothing was recorded for it in this request: a DevTools client's input, or `dew ui` where Dew doesn't ask
  /// agents (it asks about the page's site otherwise, `requireAgentAccess(at:)`, and is held to it like any command).
  func pageNow(_ browser: any BrowserHandle) -> (opened: String?, refused: Bool)? {
    guard let allowed = allowedPageSite(browser) else { return nil }
    let at = browser.addresses
    return ExtensionFrames.page(allowedSite: allowed, url: at.url ?? browser.state.url, document: at.document, pending: at.pending)
  }

  /// Throws when the page a command was allowed on is now, or is going to, another extension's own page (a password
  /// manager's popup a parallel `dew navigate` opened, say). Synchronous: called right before each input and script,
  /// with no await between it and the call it guards.
  func refuseMovedPage(_ browser: any BrowserHandle) throws {
    guard let allowed = allowedPageSite(browser) else { return }
    try refuseMovedPage(browser, from: allowed)
  }

  /// The same, against `site`: what the page was as a check began (`dew ui click` holds its click to that too, on top of
  /// the site recorded when Dew asked; where Dew doesn't ask, nothing is recorded, and this is what holds it).
  func refuseMovedPage(_ browser: any BrowserHandle, from site: String?) throws {
    let at = browser.addresses
    guard ExtensionFrames.page(allowedSite: site, url: at.url ?? browser.state.url, document: at.document, pending: at.pending).refused else { return }
    throw extensionRefusal(at: (at.pending ?? at.url ?? browser.state.url)?.absoluteString)
  }

  /// `refuseMovedPage` for each of a window's pages (its screenshot): that window's own, whichever window is in front.
  func refuseMovedPages(in window: NSWindow) throws {
    guard let state = windowState(of: window) else { return }
    for tab in state.windowVisibleTabs {
      guard let browser = state.runtime.browser(for: tab), browser.view.window === window else { continue }
      try refuseMovedPage(browser)
    }
  }

  /// The extensions open to `agent`'s input: those the person lets agents debug, those it's allowed on as sites
  /// (`extensionsAllowed`) and those allowed in this request, and, for a page a command was allowed on, the extension
  /// whose own page it was allowed on while the page is still that: an extension's own pages are a site like any other.
  /// Throws when such a page is, or is going to, another extension's own page.
  func openedExtensions(in browser: any BrowserHandle, agent: AgentIdentity?) throws -> Set<String> {
    var opened = agentDebugOpened.union(extensionsAllowed(for: agent)).union(Self.pageSites?.extensions ?? [])
    try refuseMovedPage(browser)
    if let id = pageNow(browser)?.opened { opened.insert(id) }
    return opened
  }

  /// A DevTools call on a page, or on a frame of it (a session of Dew's own).
  typealias DevToolsCall = @MainActor (_ method: String, _ params: [String: any Sendable]) async throws -> [String: Any]

  /// Throws `ExtensionFrames.refusal` when a press at `x`,`y` (the page's viewport, CSS pixels, as
  /// `Input.dispatchMouseEvent` takes them) would land in an extension's frame `agent` (the command's caller) may not
  /// use. A page or engine without DevTools isn't checked: it can't host one.
  /// `asks`: an extension's frame the agent isn't allowed asks the person (`askForExtension`); a `dew cdp` client's input
  /// never asks (it's refused). True when Dew asked and the person allowed it: the caller's own checks of the window
  /// (another question, a card, the person's page) are made again before the input, since the person may have done
  /// anything meanwhile.
  @discardableResult
  func refuseExtensionFrame(atX x: Double, y: Double, in browser: any BrowserHandle, agent: AgentIdentity? = DewCommands.caller,
                            asks: Bool = true) async throws -> Bool {
    let page: DevToolsCall = { method, params in
      Self.object(try await browser.devToolsMethod(method, params: params))
    }
    var frames: DevToolsSessionClient?
    defer { frames?.close() }
    @MainActor func frameAt(_ opened: Set<String>) async -> String? {
      await Self.extensionFrame(atX: x, y: y, call: page, depth: 0, opened: opened, frames: {
        if let frames { return frames }
        let client = DevToolsSessionClient()
        try await client.open(on: browser)
        frames = client
        return client
      })
    }
    guard let address = await frameAt(try openedExtensions(in: browser, agent: agent)) else { return false }
    guard asks, let id = try await askForExtension(at: address) else { throw extensionRefusal(at: address) }
    // After the answer: nothing the agent may not use at the point now, and the frame that asked still there (a menu
    // can close while the card is up; the press would land on the page under it instead).
    if let other = await frameAt(try openedExtensions(in: browser, agent: agent)) { throw extensionRefusal(at: other) }
    guard await frameAt([]).flatMap(ExtensionFrames.extensionID(of:)) == id else { throw Self.closedWhileAsked }
    return true
  }

  /// What an agent hears when the extension's part of the page it was asked about went while the person answered.
  static var closedWhileAsked: Failure {
    Failure("Nothing was sent: that browser extension's part of the page closed (or lost the keyboard) while Dew asked the person. "
            + "Open it again, then retry.")
  }

  /// An installed extension's frame at `address`: the person is asked with that extension's card, the question its own
  /// pages ask (a password manager's each time, unless they allowed that manager itself for this agent), and once they
  /// allow it, it's open for the rest of this request. Where Dew doesn't ask agents (dev copies, test runs) only a
  /// password manager's asks, as its pages do; another stays closed unless allowed. False when nothing was asked (the
  /// frame is refused). Throws when they don't allow it: the frame's refusal, saying so. A password manager stays
  /// unnamed whatever happens (no answer yet, an unknown caller, Dew Agent's own refusals): its card names it to the person
  /// only, and the agent never reached its page. The exit code is kept. Allowed: its id, once the card has gone.
  func askForExtension(at address: String) async throws -> String? {
    guard let id = ExtensionFrames.extensionID(of: address), (try? app)?.extensions?.model.info(id) != nil,
          let sites = Self.pageSites else { return nil }
    let site = AgentSite.extensionSite(id)
    let manager = AgentSite.isPasswordManager(site)
    guard isAsking || manager else { return nil }
    do {
      try await requireAgentAccess(toSite: site)
    } catch let failure as Failure {
      if failure.code == Self.notAllowedCode {
        throw Failure(ExtensionFrames.refusal + " The person didn't allow you to use it this time.", code: Self.notAllowedCode)
      }
      guard manager else { throw failure }
      throw Failure(failure.code == Self.unansweredCode ? Self.frameUnanswered : ExtensionFrames.refusal, code: failure.code)
    }
    sites.extensions.insert(id)
    // The card goes first: the input that follows must not land on it.
    await WindowInput.settle(Self.questionCardCloses)
    return id
  }

  /// A password manager's frame whose question has no answer yet (or can't be shown now), unnamed.
  static let frameUnanswered = "Nothing was sent: that's a browser extension's own part of the page, and Dew doesn't have the "
    + "person's answer about it yet. Ask them to answer Dew's question, then try again."

  /// Whether the press at `x`,`y` in the viewport of the document `call` reaches lands in an extension's frame: the node
  /// there (`DOM.getNodeForLocation` takes the document's coordinates: the viewport's plus its scroll), the frame it holds
  /// by its real address, and, for a frame of another site in its own process, the same inside it (a manager's menu in a
  /// sign-in or card frame), at most three frames deep. Any DevTools failure: not refused (nothing to check). The
  /// refused frame's address (empty when only its box was known), nil when the press goes; `opened`'s frames go.
  static func extensionFrame(atX x: Double, y: Double, call: DevToolsCall, depth: Int, opened: Set<String> = [],
                             frames: @MainActor () async throws -> DevToolsSessionClient) async -> String? {
    let viewport = ((try? await call("Page.getLayoutMetrics", [:]))?["cssLayoutViewport"] as? [String: Any]) ?? [:]
    let scrollX = (viewport["pageX"] as? NSNumber)?.doubleValue ?? 0
    let scrollY = (viewport["pageY"] as? NSNumber)?.doubleValue ?? 0
    guard let hit = try? await call("DOM.getNodeForLocation", ["x": Int((x + scrollX).rounded(.down)), "y": Int((y + scrollY).rounded(.down)),
                                                                "includeUserAgentShadowDOM": false]),
          let backend = (hit["backendNodeId"] as? NSNumber)?.intValue,
          let described = try? await call("DOM.describeNode", ["backendNodeId": backend]),
          let node = described["node"] as? [String: Any] else {
      return nil
    }
    guard ExtensionFrames.isFrameOwner(node) else {
      // Inside a frame of another process, a menu it just drew can be missed by its hit test for a moment (seen in E2E,
      // 2026-11-30): its document, closed shadow roots and all, is read for an extension's frame whose box holds the point.
      if depth > 0 { return await extensionFrameBox(holding: x, y, call: call, opened: opened) }
      return nil
    }
    let frameID = node["frameId"] as? String
    var frameURL: String?
    if let frameID, let info = try? await call("Target.getTargetInfo", ["targetId": frameID]) {
      frameURL = (info["targetInfo"] as? [String: Any])?["url"] as? String
    }
    if let address = ExtensionFrames.refusedAddress(describeNode: described, frameURL: frameURL, opened: opened) {
      return address
    }
    // A frame owner the hit test stopped at is a frame in another process (a same-process frame is hit into): its own
    // target, attached on Dew's session, by its real address, then the same inside it.
    guard depth < 3, let frameID,
          let box = try? await call("DOM.getBoxModel", ["backendNodeId": backend]),
          let quad = (box["model"] as? [String: Any])?["content"] as? [NSNumber], quad.count == 8,
          let client = try? await frames(),
          let target = await client.target(frameID, within: .milliseconds(500)) else {
      return nil
    }
    if ExtensionFrames.isExtensionAddress(target.url, opened: opened) { return target.url }
    if depth < 2 { try? await client.attachFrames(of: target.session) }
    let inside: DevToolsCall = { method, params in try await client.call(method, params as [String: Any], target: target.session) }
    return await extensionFrame(atX: x - quad[0].doubleValue, y: y - quad[1].doubleValue, call: inside, depth: depth + 1, opened: opened,
                                frames: frames)
  }

  /// A frame owner in the document `call` reaches that shows an extension's page (by its `src`) and whose box holds the
  /// viewport point `x`,`y`: its address, nil for none (`opened`'s don't count).
  static func extensionFrameBox(holding x: Double, _ y: Double, call: DevToolsCall, opened: Set<String> = []) async -> String? {
    guard let document = (try? await call("DOM.getDocument", ["depth": -1, "pierce": true]))?["root"] as? [String: Any] else { return nil }
    var owners: [(id: Int, address: String)] = []
    func walk(_ node: [String: Any]) {
      if let address = ExtensionFrames.refusedAddress(describeNode: ["node": node], opened: opened),
         let id = (node["backendNodeId"] as? NSNumber)?.intValue { owners.append((id, address)) }
      for key in ["children", "shadowRoots"] { (node[key] as? [[String: Any]])?.forEach(walk) }
    }
    walk(document)
    // Every one, the latest added first (a manager appends its menu last).
    for owner in owners.reversed() {
      guard let box = try? await call("DOM.getBoxModel", ["backendNodeId": owner.id]),
            let q = ((box["model"] as? [String: Any])?["border"] as? [NSNumber])?.map(\.doubleValue), q.count == 8 else { continue }
      let xs = [q[0], q[2], q[4], q[6]], ys = [q[1], q[3], q[5], q[7]]
      if x >= xs.min()!, x <= xs.max()!, y >= ys.min()!, y <= ys.max()! {
        return owner.address
      }
    }
    return nil
  }

  /// Throws `ExtensionFrames.refusal` when keys would go into an extension's frame `agent` may not use: the engine's
  /// frame with the keyboard is one (into a web frame's menu too). One the agent isn't allowed asks (`asks`), as a press
  /// does, and true then: the frame still has the keyboard after the answer, and the caller checks its window again.
  @discardableResult
  func refuseExtensionFocus(in browser: any BrowserHandle, agent: AgentIdentity? = DewCommands.caller, asks: Bool = true) async throws -> Bool {
    let focused = browser.focusedFrameURL
    guard ExtensionFrames.keysRefused(focusedFrame: focused, opened: try openedExtensions(in: browser, agent: agent)) else { return false }
    guard asks, let address = focused?.absoluteString, let id = try await askForExtension(at: address) else {
      throw extensionRefusal(at: focused?.absoluteString)
    }
    let now = browser.focusedFrameURL
    if ExtensionFrames.keysRefused(focusedFrame: now, opened: try openedExtensions(in: browser, agent: agent)) { throw extensionRefusal(at: now?.absoluteString) }
    guard now.flatMap({ ExtensionFrames.extensionID(of: $0.absoluteString) }) == id else { throw Self.closedWhileAsked }
    return true
  }

}
