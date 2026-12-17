import Foundation

/// What `dew snapshot` adds from Chromium's Annotated Page Content (`AnnotatedPage`, patch 0012): the content of frames
/// the page script can't see into (another origin's, often in another process). The page script still walks the page
/// and its same-origin frames; only a `frame "…", not seen into` line is filled in from the engine. What's in those
/// frames has no ref (Dew has no DevTools session in them): controls say where they are, for `dew click x,y`.
public extension DewSnapshot {
  /// A frame the page script couldn't see into, as the engine has it: its origin and what's in it (depth from 0).
  struct EngineFrame: Equatable, Sendable {
    /// The frame's origin as the page script names it (`"null"` for an opaque one).
    public var origin: String
    public var items: [Item]
    public var onScreen: Bool
    /// Where its box is in the viewport, in CSS pixels (x, y, width, height); nil when the engine has no geometry for it.
    public var box: [Int]?
  }

  /// The page as the page script measured it: what turns the engine's geometry (device pixels in the viewport,
  /// `AIPageContentGeometry`) into the page's (CSS pixels, as `getBoundingClientRect` and `dew click x,y` have them).
  struct EngineView: Equatable, Sendable {
    public var devicePixelRatio: Double
    public var scrollX: Int
    public var scrollY: Int

    public init(devicePixelRatio: Double = 1, scrollX: Int = 0, scrollY: Int = 0) {
      self.devicePixelRatio = devicePixelRatio > 0 ? devicePixelRatio : 1; self.scrollX = scrollX; self.scrollY = scrollY
    }

    func css(_ rect: AnnotatedPage.Rect) -> AnnotatedPage.Rect {
      let scale = 1 / devicePixelRatio
      return AnnotatedPage.Rect(x: Int((Double(rect.x) * scale).rounded()), y: Int((Double(rect.y) * scale).rounded()),
                                width: Int((Double(rect.width) * scale).rounded()), height: Int((Double(rect.height) * scale).rounded()))
    }
  }

  /// `AXRole`s from a `role` attribute that make something a control, by the names the page script uses.
  static let ariaControlRoles: [Int: String] = [
    9: "button", 175: "button", 137: "button", 110: "link", 14: "checkbox", 141: "radio", 164: "tab", 124: "menuitem",
    125: "menuitemcheckbox", 126: "menuitemradio", 113: "option", 127: "option", 163: "switch", 209: "combobox",
    21: "combobox", 171: "combobox", 112: "listbox", 170: "textbox", 153: "searchbox", 155: "slider", 156: "spinbutton", 180: "treeitem",
  ]

  /// `FormControlType` → role; nil for what isn't one (a fieldset, an output, a hidden field).
  static func role(ofControl type: Int) -> String? {
    switch type {
    case 2: "checkbox"
    case 7: "radio"
    case 8: "searchbox"
    case 5: "spinbutton"
    case 28: "slider"
    case 12: "combobox"
    case 13: "listbox"
    case 16, 17, 18, 19, 21, 22, 25, 27, 29, 30: "button"
    case 20, 26, 33: nil
    default: "textbox"
    }
  }

  /// `AnnotatedRole` → landmark role.
  static let landmarkRoles: [Int: String] = [5: "banner", 6: "navigation", 7: "search", 8: "main", 11: "complementary", 12: "contentinfo"]

  static func clip(_ text: String, _ limit: Int) -> String {
    let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    return words.count > limit ? String(words.prefix(limit - 1)) + "…" : words
  }

  /// Text under a node, for a name (stops once it has `limit`). A field's own text (its value) isn't its label's.
  static func text(of node: AnnotatedPage.Node, limit: Int) -> String {
    var out = ""
    func collect(_ n: AnnotatedPage.Node) {
      guard out.count <= limit, !n.roles.contains(13), n.kind != .formControl else { return }
      if let text = n.text { out += (out.isEmpty ? "" : " ") + text }
      if n.kind == .image, let caption = n.caption, !caption.isEmpty, out.isEmpty { out = caption }
      for child in n.children { collect(child) }
    }
    for child in node.children { collect(child) }
    if let text = node.text { out = text + (out.isEmpty ? "" : " " + out) }
    return clip(out, limit)
  }

  static func isControl(_ node: AnnotatedPage.Node) -> Bool {
    if let control = node.control { return role(ofControl: control.type) != nil }
    return node.ariaRole.flatMap { ariaControlRoles[$0] } != nil || (node.kind == .anchor && node.url != nil)
  }

  static func hasControl(_ node: AnnotatedPage.Node) -> Bool { node.children.contains { isControl($0) || hasControl($0) } }

  /// The frames in `page` the page script stops at, in document order: another origin's, reached through the main
  /// document and its same-origin frames (which the script walks itself). Each with what's in it, walked as the page
  /// script walks a page (landmarks, headings, controls with their state and where to click them, a line of text per
  /// block), frames inside it included and tagged with their origin. Without `all`, what's entirely off screen is left
  /// out; hidden content (`hidden=until-found`) and what's placed off the page always are.
  static func engineFrames(_ page: AnnotatedPage, all: Bool, view: EngineView = EngineView()) -> [EngineFrame] {
    func key(_ frame: AnnotatedPage.Frame) -> String { frame.opaqueOrigin || frame.origin.isEmpty ? "null" : frame.origin }
    let mainOrigin = key(page.mainFrame)
    func where_(_ node: AnnotatedPage.Node) -> (shown: Bool, onScreen: Bool) {
      guard let device = node.outerBox else { return (true, true) }
      // Placed off the page (left:-9999px), as the page script has it: past the page's own left or top edge.
      let outer = view.css(device)
      if outer.x + outer.width + view.scrollX <= 0 || outer.y + outer.height + view.scrollY <= 0 { return (false, false) }
      if node.visibleBox.map({ !$0.isEmpty }) == true || node.position == 3 || node.position == 4 { return (true, true) }
      return (all, false)
    }
    var frames: [EngineFrame] = []
    // The main document and its same-origin frames: looking for where the script stopped.
    func find(_ node: AnnotatedPage.Node) {
      if node.roles.contains(13) { return }
      if node.kind == .iframe {
        guard let frame = node.frame, key(frame) == mainOrigin else {
          let box = node.outerBox.map { view.css($0) }.map { [$0.x, $0.y, $0.width, $0.height] }
          frames.append(EngineFrame(origin: node.frame.map(key) ?? "", items: node.frame == nil ? [] : walk(node.children, frame: node.frame!),
                                    onScreen: where_(node).onScreen, box: box))
          return
        }
      }
      node.children.forEach(find)
    }

    func walk(_ roots: [AnnotatedPage.Node], frame: AnnotatedPage.Frame) -> [Item] {
      var items: [Item] = []
      var pending = "", pendingDepth = 0
      var labels: [Int: String] = [:]
      var itemNodes: [Int: Int] = [:]
      func flush() {
        let t = clip(pending, 200)
        pending = ""
        if !t.isEmpty && items.count < 3000 { items.append(Item(kind: .text, depth: pendingDepth, name: t)) }
      }
      struct Context {
        var depth: Int
        /// 0 everything, 1 inside a control (no text or headings), 2 inside a heading (no text).
        var mode: Int
        var frame: AnnotatedPage.Frame
        var insideControl: Bool
      }
      func landmark(_ node: AnnotatedPage.Node) -> (role: String, name: String)? {
        let name = clip(node.label ?? "", 80)
        if node.kind == .modalDialog || node.kind == .modelessDialog { return ("dialog", name) }
        if node.kind == .form, !name.isEmpty { return ("form", name) }
        if node.ariaRole == 143, !name.isEmpty { return ("region", name) }
        for role in node.roles { if let landmark = landmarkRoles[role] { return (landmark, name) } }
        return nil
      }
      func name(_ node: AnnotatedPage.Node, role: String) -> String {
        if let label = node.label, !label.isEmpty { return clip(label, 80) }
        if let control = node.control {
          if role == "button", let value = control.value, !value.isEmpty { return clip(value, 80) }
          if !["textbox", "searchbox", "spinbutton", "combobox", "listbox"].contains(role) {
            let inner = text(of: node, limit: 80)
            if !inner.isEmpty { return inner }
          }
          return clip(control.placeholder, 80)
        }
        return text(of: node, limit: 80)
      }
      func value(_ node: AnnotatedPage.Node) -> String? {
        guard let control = node.control else { return nil }
        switch control.type {
        case 2, 7, 16, 17, 18, 19, 21, 22, 27, 29, 30: return nil
        case 12, 13: return clip(control.options.filter(\.selected).map(\.text).joined(separator: ", "), 80)
        default:
          // What's typed in another site's frame (a payment form, most often) is never shown: the engine doesn't say
          // which fields are card numbers or one-time codes the way the page script can (`autocomplete`), so every
          // text field there shows as set or empty, as the page script shows a secret field. Left out by Chromium (a
          // password, a CSS-masked field) is set.
          if [2, 4, 6, 7, 8].contains(node.redaction) { return "••••" }
          return (control.value ?? "").isEmpty ? "" : "••••"
        }
      }
      func states(_ node: AnnotatedPage.Node, focused: Int?) -> [String] {
        var s: [String] = []
        if node.control?.checked == true { s.append("checked") }
        if node.disabled { s.append("disabled") }
        if node.clickable.contains(8) { s.append("expanded") } else if node.clickable.contains(9) { s.append("collapsed") }
        if node.control?.required == true { s.append("required") }
        if node.control?.readOnly == true { s.append("readonly") }
        if let focused, node.domNode == focused { s.append("focused") }
        return s
      }
      func visit(_ node: AnnotatedPage.Node, _ c: Context) {
        if node.roles.contains(13) { return }
        if let target = node.labelFor { labels[target] = text(of: node, limit: 80) }
        let (shown, onScreen) = where_(node)
        switch node.kind {
        case .text:
          guard c.mode == 0, let text = node.text, !text.isEmpty, shown else { return }
          if pending.isEmpty { pendingDepth = c.depth } else { pending += " " }
          pending += text
          return
        case .iframe:
          flush()
          guard shown else { return }
          guard let inner = node.frame else {
            items.append(Item(kind: .frame, depth: c.depth, url: "", seenInto: false, reason: "left out by the engine"))
            return
          }
          items.append(Item(kind: .frame, depth: c.depth, url: key(inner), seenInto: true, reason: engineFrameReason, onScreen: onScreen))
          var next = c
          next.depth += 1
          next.frame = inner
          for child in node.children { visit(child, next) }
          flush()
          return
        default: break
        }
        if !shown { flush(); return }
        let block = node.kind != .anchor && node.kind != .image
        if block { flush() }
        var role = node.control.flatMap { Self.role(ofControl: $0.type) }
        if role == nil, let aria = node.ariaRole { role = ariaControlRoles[aria] }
        if role == nil, node.kind == .anchor, node.url != nil { role = "link" }
        // Something that takes clicks without being a control: only its own handler counts (not a pointer cursor it
        // inherits, not a wrapper that delegates its children's clicks), and not when a control inside is the target.
        let generic = role == nil && !c.insideControl && node.kind != .root && node.control == nil && landmark(node) == nil
          && node.clickable.contains(where: { [1, 3, 6, 10].contains($0) }) && !hasControl(node)
        if let role = role ?? (generic ? "clickable" : nil) {
          flush()
          var item = Item(kind: .control, depth: c.depth, role: role, name: name(node, role: role), value: value(node),
                          states: states(node, focused: c.frame.focusedNode), onScreen: onScreen)
          if role == "link", let url = node.url, !url.isEmpty { item.url = shortURL(url, in: c.frame.url) }
          // A drop-down list's choices, as the page script gives a <select>'s (the engine doesn't say which are disabled).
          if let control = node.control, [12, 13].contains(control.type), !control.options.isEmpty {
            (item.options, item.moreOptions) = Self.capped(control.options.map { Option(clip($0.text, 80)) })
          }
          if let device = node.visibleBox, !device.isEmpty {
            let box = view.css(device)
            item.point = [box.x + box.width / 2, box.y + box.height / 2]
          }
          if let domNode = node.domNode { itemNodes[items.count] = domNode }
          items.append(item)
          var next = c
          next.insideControl = true
          if !generic || text(of: node, limit: 81).count <= 80 { next.mode = 1 }
          for child in node.children { visit(child, next) }
          flush()
          return
        }
        if c.mode == 0 && node.kind == .heading {
          flush()
          items.append(Item(kind: .heading, depth: c.depth, name: text(of: node, limit: 120), level: max(1, 5 - node.textSize), onScreen: onScreen))
          var next = c
          next.mode = 2
          for child in node.children { visit(child, next) }
          flush()
          return
        }
        if c.mode == 0, let landmark = landmark(node) {
          flush()
          let at = items.count
          items.append(Item(kind: .landmark, depth: c.depth, role: landmark.role, name: landmark.name))
          var next = c
          next.depth += 1
          for child in node.children { visit(child, next) }
          flush()
          if items.count == at + 1 { items.removeLast() }
          return
        }
        for child in node.children { visit(child, c) }
        if block { flush() }
      }
      let top = Context(depth: 0, mode: 0, frame: frame, insideControl: false)
      for root in roots { visit(root, top) }
      flush()
      // Fields named by a <label for>: the label's text, as the page script has it.
      for (index, domNode) in itemNodes where items[index].name.isEmpty {
        if let label = labels[domNode], !label.isEmpty { items[index].name = label }
      }
      return items
    }

    if let root = page.root { root.children.forEach(find) }
    return frames
  }

  /// This snapshot with the engine's `frames` in the frames the page script couldn't see into: each such frame takes
  /// the engine frame of its origin whose box is where the script found it (the engine lists frames the script leaves
  /// out as hidden: transparent, zero-size, scrolled out of a box), and only when exactly one is there; or, when either
  /// has no box, the next one of its origin in order. The frame line then says it was read by the engine and how to click in it. A frame with no match stays
  /// as it was.
  func filling(_ frames: [EngineFrame]) -> DewSnapshot {
    var out = self
    var items: [Item] = []
    var used = Set<Int>()
    func distance(_ a: [Int], _ b: [Int]) -> Int? {
      guard a.count == 4, b.count == 4 else { return nil }
      // The same box, give or take rounding: centers within a few pixels, sizes within a few too.
      let dx = abs((a[0] + a[2] / 2) - (b[0] + b[2] / 2)), dy = abs((a[1] + a[3] / 2) - (b[1] + b[3] / 2))
      let dw = abs(a[2] - b[2]), dh = abs(a[3] - b[3])
      let slack = 4 + max(a[2], a[3]) / 20
      return dx <= slack && dy <= slack && dw <= slack && dh <= slack ? dx + dy + dw + dh : nil
    }
    func match(_ item: Item) -> Int? {
      let candidates = frames.indices.filter { !used.contains($0) && frames[$0].origin == item.url }
      if let box = item.box, candidates.contains(where: { frames[$0].box != nil }) {
        // Two that fit (a transparent frame stacked on the shown one, same size): which one shows can't be told, so
        // neither is read.
        let fits = candidates.filter { i in frames[i].box.flatMap { distance(box, $0) } != nil }
        return fits.count == 1 ? fits[0] : nil
      }
      return candidates.first
    }
    for item in self.items {
      guard item.kind == .frame, item.seenInto == false, let index = match(item) else {
        items.append(item)
        continue
      }
      used.insert(index)
      var frame = item
      frame.seenInto = true
      frame.reason = Self.engineFrameReason
      items.append(frame)
      items += frames[index].items.map { inner in
        var inner = inner
        inner.depth += item.depth + 1
        if !item.onScreen { inner.onScreen = false }
        return inner
      }
    }
    out.items = items
    return out
  }

  static let engineFrameReason = "another site's, read by the engine: no refs, click by x,y"
  static let engineDidntAnswer = "cross-origin; the engine didn't answer in time, so it's asked again in a minute"

  /// The frames the page script stopped at, saying the engine was asked for them and didn't answer.
  func sayingEngineDidntAnswer() -> DewSnapshot {
    var out = self
    for index in out.items.indices where out.items[index].kind == .frame && out.items[index].seenInto == false {
      out.items[index].reason = Self.engineDidntAnswer
    }
    return out
  }

  /// A place in this document is its #fragment; elsewhere on this site, its path (as the page script shortens them).
  static func shortURL(_ href: String, in page: String) -> String {
    guard let url = URLComponents(string: href) else { return clip(href, 80) }
    if url.scheme == "javascript" { return "" }
    let base = URLComponents(string: page)
    func noFragment(_ s: String) -> String { s.components(separatedBy: "#").first ?? s }
    if let fragment = url.fragment, noFragment(href) == noFragment(page) { return clip("#" + fragment, 60) }
    if let base, url.host == base.host, url.scheme == base.scheme, url.port == base.port {
      var path = url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath
      if let query = url.percentEncodedQuery { path += "?" + query }
      if let fragment = url.percentEncodedFragment { path += "#" + fragment }
      return clip(path, 60)
    }
    return clip(href, 60)
  }
}
