import Foundation

/// Frames an extension draws in a page (a password manager's in-page menu, its unlock prompt, a webcard): agents never
/// press, type or key into them. Managers put a `chrome-extension://` frame in a closed shadow root under a login field;
/// snapshots already leave it out, but a click at its point, or keys once it had the focus, reached it, so an agent could
/// sign in through the manager without Dew's sign-in card (Aside's agents work that way).
///
/// A press is decided from DevTools' own description of the node at its point (`DOM.getNodeForLocation`, which sees into
/// closed shadow roots) and the frame's real address; keys from the frame that has the keyboard (the engine's focused
/// frame). Chrome's own PDF viewer is an extension frame too, and isn't one of these: it's the page's content.
///
/// `opened`: the extensions open to the agent, by id: those the person let agents debug (`AgentDebugExtensions`, the
/// extension's menu › Let agents debug), and those the person allowed the agent as a site (their own pages,
/// `AgentGrantStore.extensionsAllowed`) where it may use the page. Their own addresses (`chrome-extension://<id>/…`)
/// aren't refused; every other extension's and the browser's are.
public enum ExtensionFrames {
  /// What an agent gets back when its input would reach one.
  public static let refusal = "Nothing was sent: that's a browser extension's own part of the page (a password manager's menu, say), "
    + "which only the person uses. Ask them, or press Escape to close it."

  /// Elements that hold a document of their own.
  static let frameOwners: Set<String> = ["IFRAME", "FRAME", "EMBED", "OBJECT", "FENCEDFRAME", "PORTAL"]

  /// Chromium's built-in PDF viewer (a component extension): a PDF page's content, which agents may use.
  static let pdfViewer = "mhjfbmdgcfjbbpaeojofohoefgiehjai"

  /// Whether `address` (a frame's URL, or its `src` or `data`) is an extension's or the browser's own page rather than
  /// the web's: anything but http(s), `data:`, `blob:`, `about:`, `javascript:`, `file:` and a relative address (the
  /// page's own site). The PDF viewer isn't (by its host, parsed), nor an extension in `opened`.
  public static func isExtensionAddress(_ address: String, opened: Set<String> = []) -> Bool {
    let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let colon = trimmed.firstIndex(of: ":") else { return false }
    let scheme = trimmed[..<colon].lowercased()
    // A relative path with a colon later ("a/b:c") has no scheme.
    guard !scheme.isEmpty, scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) }),
          scheme.first?.isLetter == true else { return false }
    if ["http", "https", "data", "blob", "about", "javascript", "file"].contains(scheme) { return false }
    // The PDF viewer by its host, parsed: `chrome-extension://<viewer>@<manager>/…` is the manager's.
    if scheme == "chrome-extension", let id = extensionID(of: trimmed), id == pdfViewer || opened.contains(id) { return false }
    return true
  }

  /// The extension a `chrome-extension://<id>/…` address is: its host, parsed and lower-cased; nil for any other address,
  /// and for one with a user name or password before the host (`chrome-extension://<a>@<b>/…` is `<b>`'s, never `<a>`'s).
  public static func extensionID(of address: String) -> String? {
    let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parts = URLComponents(string: trimmed), parts.scheme?.lowercased() == "chrome-extension",
          parts.user == nil, parts.password == nil, let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
    return host
  }

  /// A described node (`DOM.describeNode`'s `node`) that holds a document of its own.
  public static func isFrameOwner(_ node: [String: Any]) -> Bool {
    (node["nodeName"] as? String).map { frameOwners.contains($0.uppercased()) } ?? false
  }

  /// `DOM.describeNode`'s answer for the node at a press's point, and its frame's address when DevTools knows it
  /// (`Target.getTargetInfo` of the node's `frameId`): the extension's (or the browser's) page the press would land in,
  /// nil when it goes. The frame's real address decides; without one, its `src` / `data` attribute.
  public static func refusedAddress(describeNode answer: [String: Any], frameURL: String? = nil, opened: Set<String> = []) -> String? {
    guard let node = answer["node"] as? [String: Any], isFrameOwner(node) else { return nil }
    if let frameURL, !frameURL.isEmpty { return isExtensionAddress(frameURL, opened: opened) ? frameURL : nil }
    let attributes = node["attributes"] as? [String] ?? []
    var index = 0
    while index + 1 < attributes.count {
      let attribute = attributes[index].lowercased()
      if attribute == "src" || attribute == "data", isExtensionAddress(attributes[index + 1], opened: opened) { return attributes[index + 1] }
      index += 2
    }
    return nil
  }

  /// What an agent gets back at `address` (the refused frame's, when known). For an extension the person could allow the
  /// agent (`allowable`: its name, for one Dew knows that isn't a password manager, whose name stays the person's, where
  /// Dew asks agents), which one and how: a `dew` command on it asks them (a `dew cdp` client's input never does). For
  /// one they could let agents debug but haven't (`debuggable`: unpacked, not a password manager), where they'd do that.
  public static func refusal(at address: String?, debuggable: Set<String>, allowable: (String) -> String? = { _ in nil }) -> String {
    guard let id = address.flatMap(extensionID(of:)) else { return refusal }
    var text = refusal
    if let name = allowable(id) {
      text = "Nothing was sent: that's a browser extension's own part of the page (\(name)'s), which agents use only where the "
        + "person allowed both the site and \(name). A `dew` command on it (`dew click`, `dew key`…) asks them. Or press Escape "
        + "to close it."
    }
    guard debuggable.contains(id) else { return text }
    return text + " If it's an extension they're building, they can let agents debug it: right-click it in Extensions (⌥E) › Let agents debug."
  }

  /// Whether keys go into an extension's frame: the frame that has the keyboard (`BrowserHandle.focusedFrameURL`) is one.
  public static func keysRefused(focusedFrame url: URL?, opened: Set<String> = []) -> Bool {
    url.map { isExtensionAddress($0.absoluteString, opened: opened) } ?? false
  }

  /// A page command's page (`dew click`, `type`, `key`, `press`), checked at each input against the site the person
  /// allowed for the command (`allowedSite`, its question at the start), never the address the page has now: what it
  /// shows (`url`, which can be a navigation that hasn't committed), its committed document, and where a navigation
  /// under way is going (`pending`).
  /// - `opened`: the extension whose own page it is, when the allowed site is that extension's pages and all three
  ///   addresses are too. Its frames there take input.
  /// - `refused`: the page is (or is going to) another extension's own page than the one allowed, a password manager's
  ///   say, so no input goes: the person was never asked about it.
  public static func page(allowedSite: String?, url: URL?, document: URL?, pending: URL?) -> (opened: String?, refused: Bool) {
    let allowed = allowedSite.flatMap(extensionID(of:))
    let addresses = [url, document, pending].compactMap { $0 }.filter { $0.scheme?.lowercased() != "javascript" }
    // Extension pages among them, the PDF viewer's aside (a PDF is the page's content).
    let extensions = addresses.compactMap { address -> String? in
      guard let id = extensionID(of: address.absoluteString), id != pdfViewer else { return nil }
      return id
    }
    let refused = extensions.contains { $0 != allowed }
    guard let allowed, !refused, url.flatMap({ extensionID(of: $0.absoluteString) }) == allowed,
          document.flatMap({ extensionID(of: $0.absoluteString) }) == allowed else { return (nil, refused) }
    return (allowed, false)
  }
}
