import Foundation

/// `dew ui state`: what is open in Dew's own UI, from the app's model rather than from pixels or
/// the accessibility tree. Enough to drive `dew ui type/key/click` without a screenshot: the command bar's text, rows
/// and highlighted row, the modal and Settings' tab, what's asking over a page, menus and popovers, and the field that
/// has the keyboard. Values of secure fields never appear.
public struct DewUIState: Codable, Equatable, Sendable {
  public struct Window: Codable, Equatable, Sendable {
    public var number: Int
    /// "main" (a browser window), "mini-window", "settings"…, or the panel's kind ("popover", "open panel", "sheet").
    public var kind: String
    public var title: String?
    public var workspace: String?
    public var width: Double
    public var height: Double
    /// The window Dew's commands act on.
    public var active: Bool
    public var key: Bool
    public var visible: Bool
    public init(number: Int, kind: String, title: String? = nil, workspace: String? = nil, width: Double, height: Double,
                active: Bool = false, key: Bool = false, visible: Bool = true) {
      self.number = number; self.kind = kind; self.title = title; self.workspace = workspace; self.width = width
      self.height = height; self.active = active; self.key = key; self.visible = visible
    }
  }

  public struct Page: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var url: String?
    public init(id: String, title: String, url: String?) { self.id = id; self.title = title; self.url = url }
  }

  public struct Row: Codable, Equatable, Sendable {
    /// From 1, as `dew ui key down` counts.
    public var index: Int
    public var section: String
    public var title: String
    public var subtitle: String?
    public var url: String?
    public var shortcut: String?
    public var disabled: Bool
    public var selected: Bool
    public init(index: Int, section: String, title: String, subtitle: String? = nil, url: String? = nil, shortcut: String? = nil,
                disabled: Bool = false, selected: Bool = false) {
      self.index = index; self.section = section; self.title = title; self.subtitle = subtitle; self.url = url
      self.shortcut = shortcut; self.disabled = disabled; self.selected = selected
    }
  }

  public struct CommandBar: Codable, Equatable, Sendable {
    public var text: String
    public var placeholder: String?
    /// A filter it was opened with or narrowed to (History, Tabs, a search engine…).
    public var filter: String?
    /// The completion shown after the text, which Tab or → takes.
    public var completion: String?
    public var `private`: Bool
    /// The highlighted row's index (from 1); Return runs it.
    public var selected: Int?
    public var rowCount: Int
    /// The first `maxRows` rows, but for those `unlisted` counts: they keep their places (`index`), so a gap is one.
    public var rows: [Row]
    /// Rows on screen that aren't listed, and why: what Hindsight kept of the person's reading (to anyone), History's
    /// rows (to a call through `dew mcp`, which `dew history` isn't open to either).
    public var unlisted: Int?
    public var unlistedWhy: String?
    public init(text: String, placeholder: String? = nil, filter: String? = nil, completion: String? = nil, private: Bool = false,
                selected: Int? = nil, rowCount: Int, rows: [Row], unlisted: Int? = nil, unlistedWhy: String? = nil) {
      self.text = text; self.placeholder = placeholder; self.filter = filter; self.completion = completion; self.private = `private`
      self.selected = selected; self.rowCount = rowCount; self.rows = rows; self.unlisted = unlisted; self.unlistedWhy = unlistedWhy
    }
  }

  public struct Modal: Codable, Equatable, Sendable {
    /// "command bar", "Settings", or the modal's own name ("renameTab", "workspaceMoveView"…).
    public var name: String
    /// Settings' open tab.
    public var tab: String?
    /// In a mini-window rather than the main window.
    public var inMiniWindow: Bool
    /// The Workspaces sheet's strip and cards, while it's the modal.
    public var workspaces: WorkspaceSheet?
    public init(name: String, tab: String? = nil, inMiniWindow: Bool = false, workspaces: WorkspaceSheet? = nil) {
      self.name = name; self.tab = tab; self.inMiniWindow = inMiniWindow; self.workspaces = workspaces
    }
  }

  /// Where the Workspaces sheet's strip and its laid-out cards are, in window points from the window's top left (as
  /// `dew ui click` takes them), and which cards have their pages drawn: for a timing rig or an agent to find this
  /// workspace's card, aim a scroll at the strip, and see when the cards in view have their pages.
  public struct WorkspaceSheet: Codable, Equatable, Sendable {
    public struct Card: Codable, Equatable, Sendable {
      public var name: String
      public var x: Double
      public var y: Double
      public var width: Double
      public var height: Double
      /// This window's workspace.
      public var current: Bool
      /// Its pages (or its placeholder) are drawn; otherwise only its name, or its frame.
      public var pages: Bool
      public init(name: String, x: Double, y: Double, width: Double, height: Double, current: Bool, pages: Bool) {
        self.name = name; self.x = x; self.y = y; self.width = width; self.height = height; self.current = current; self.pages = pages
      }
    }
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    /// The cards laid out now, in the strip's order (cards far out of the strip may be missing).
    public var cards: [Card]
    public init(x: Double, y: Double, width: Double, height: Double, cards: [Card]) {
      self.x = x; self.y = y; self.width = width; self.height = height; self.cards = cards
    }
  }

  public struct MenuItem: Codable, Equatable, Sendable {
    public var title: String
    public var enabled: Bool
    public var checked: Bool
    public var highlighted: Bool
    public var submenu: Bool
    public init(title: String, enabled: Bool = true, checked: Bool = false, highlighted: Bool = false, submenu: Bool = false) {
      self.title = title; self.enabled = enabled; self.checked = checked; self.highlighted = highlighted; self.submenu = submenu
    }
  }

  public struct Menu: Codable, Equatable, Sendable {
    public var title: String
    public var items: [MenuItem]
    public init(title: String, items: [MenuItem]) { self.title = title; self.items = items }
  }

  public struct Focus: Codable, Equatable, Sendable {
    /// "page" (the main or side page has it), "command bar", "field" (one of Dew's own), "hidden" (in one of Dew's agents
    /// pages, which `dew` doesn't see into), "other", or "none".
    public var kind: String
    /// Which page: "primary", "secondary", or "app" (Dew's own UI), as `dew status` says.
    public var area: String
    /// The field's placeholder or label, when it's a field.
    public var label: String?
    /// Its text, unless it's a secure field (then nil and `secure`).
    public var value: String?
    public var secure: Bool
    /// The view's class, for what the kinds above don't name.
    public var view: String?
    /// For a page: whether one of its text fields (an input, a text area, editable text) has the keyboard, as the engine
    /// reports it. Nothing of the page is read for it. Nil for anything but a page.
    public var editable: Bool?
    public init(kind: String, area: String, label: String? = nil, value: String? = nil, secure: Bool = false, view: String? = nil,
                editable: Bool? = nil) {
      self.kind = kind; self.area = area; self.label = label; self.value = value; self.secure = secure; self.view = view
      self.editable = editable
    }
  }

  /// A frame in the main window, in points from its top-left corner (`dew ui click`'s points).
  public struct Rect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height }
    public init(_ rect: CGRect) {
      self.init(x: Double(rect.minX), y: Double(rect.minY), width: Double(rect.width), height: Double(rect.height))
    }
  }

  /// A command modal's card, where `CommandModalLayer` puts it: its top always; its width and left edge when the modal
  /// has a set width, its height when it has a set height (nil: it sizes itself).
  public struct ModalCard: Codable, Equatable, Sendable {
    public var x: Double?
    public var y: Double
    public var width: Double?
    public var height: Double?
    public init(x: Double? = nil, y: Double, width: Double? = nil, height: Double? = nil) {
      self.x = x; self.y = y; self.width = width; self.height = height
    }
  }

  /// Where the shell puts its parts in the active main window (`ShellGeometry`, the input `RootView` lays out with):
  /// frames only, so a runner outside the app can aim at them and check them without reading what's in them.
  public struct Layout: Codable, Equatable, Sendable {
    /// The main window's content size.
    public var window: Rect
    /// The sidebar's column (under the top bar; inside `sidebarPanel` when floating); nil while it's hidden.
    public var sidebar: Rect?
    /// The floating sidebar's panel; nil while it's docked or hidden.
    public var sidebarPanel: Rect?
    /// The main page's card (its toolbar band included).
    public var mainCard: Rect
    /// The side page's card in split screen.
    public var sideCard: Rect?
    /// The top bar strip (always laid out; `topBar` says whether its URL row shows).
    public var topBar: Rect
    /// The command modal shown in the main window.
    public var modalCard: ModalCard?
    /// Where the sidebar sits (`SidebarPlacement`'s raw value: "left", "right", "top"); its frames above are there.
    public var sidebarPosition: String?
    /// The sidebar as a strip (at the top): the strip, docked or the floating panel, while it shows; `sidebar` and
    /// `sidebarPanel` are nil then.
    public var strip: Rect?
    /// The rail beside a docked strip (the workspace column on), while it shows.
    public var rail: Rect?
    public init(window: Rect, sidebar: Rect? = nil, sidebarPanel: Rect? = nil, mainCard: Rect, sideCard: Rect? = nil, topBar: Rect,
                modalCard: ModalCard? = nil, sidebarPosition: String? = nil) {
      self.window = window; self.sidebar = sidebar; self.sidebarPanel = sidebarPanel; self.mainCard = mainCard; self.sideCard = sideCard
      self.topBar = topBar; self.modalCard = modalCard; self.sidebarPosition = sidebarPosition
    }

    /// From the shell's geometry: the sidebar's frames only while it shows (a hidden one is laid out past the window's
    /// edge).
    public init(_ geo: ShellGeometry, modalCard: ModalCard? = nil) {
      let size = geo.input.windowSize
      let shown = geo.input.sidebarVisible
      let strip = geo.input.stripAtTop
      let position: SidebarPlacement = strip ? .top : geo.input.sidebarOnRight ? .right : .left
      self.init(window: Rect(x: 0, y: 0, width: Double(size.width), height: Double(size.height)),
                sidebar: shown && !strip ? Rect(geo.sidebar) : nil, sidebarPanel: shown && !strip ? geo.sidebarPanel.map(Rect.init) : nil,
                mainCard: Rect(geo.mainCard), sideCard: geo.sideCard.map(Rect.init), topBar: Rect(geo.topBar), modalCard: modalCard,
                sidebarPosition: position.rawValue)
      self.strip = shown ? geo.strip.map(Rect.init) : nil
      self.rail = shown && geo.input.sidebarDocked ? geo.rail.map(Rect.init) : nil
    }

    /// `modal`'s card as `CommandModalLayer` places it in a window `windowSize` big whose top bar ends at
    /// `topBarBottom`: centered, at `ModalLayout`'s top offset, below the top bar unless it's the spinner; its width
    /// clamped to the window's.
    public static func modalCard(for modal: DewCore.Modal, windowSize: CGSize, topBarBottom: CGFloat) -> ModalCard {
      let dimensions = ModalLayout.dimensions(for: modal)
      let top = ModalLayout.topOffset(for: modal, windowHeight: windowSize.height)
        + (ModalLayout.addsTopBarHeight(modal) ? topBarBottom : 0)
      let width = dimensions.width.map { min($0, windowSize.width) }
      return ModalCard(x: width.map { Double((windowSize.width - $0) / 2) }, y: Double(top), width: width.map(Double.init),
                       height: dimensions.height.map(Double.init))
    }
  }

  public var appActive: Bool
  public var windows: [Window]
  /// The active window's points per pixel of a window screenshot (`dew ui click` takes points).
  public var scale: Double
  public var workspace: String?
  public var page: Page?
  public var sidePage: Page?
  /// "shown" (docked), "floating" (shown over the page), or "hidden" (hover the window's left edge).
  public var sidebar: String
  public var topBar: Bool
  public var focusMode: Bool
  /// The right panel's view ("Dew Agent", "downloads", "extensions"…), or nil when it's closed.
  public var rightPanel: String?
  public var commandBar: CommandBar?
  public var modal: Modal?
  /// Questions over a page (alerts, permissions, confirmations): `dew dialog` answers the first.
  public var questions: [String]
  public var toasts: [String]
  /// Menus being shown (a context menu, a page's `<select>`), outermost first.
  public var menus: [Menu]
  public var focus: Focus
  /// The active main window's frames; nil while it shows the sign-in or setup card, or there's no main window.
  public var layout: Layout?

  public init(appActive: Bool, windows: [Window], scale: Double, workspace: String? = nil, page: Page? = nil, sidePage: Page? = nil,
              sidebar: String, topBar: Bool = true, focusMode: Bool = false, rightPanel: String? = nil, commandBar: CommandBar? = nil,
              modal: Modal? = nil, questions: [String] = [], toasts: [String] = [], menus: [Menu] = [], focus: Focus, layout: Layout? = nil) {
    self.appActive = appActive; self.windows = windows; self.scale = scale; self.workspace = workspace; self.page = page
    self.sidePage = sidePage; self.sidebar = sidebar; self.topBar = topBar; self.focusMode = focusMode; self.rightPanel = rightPanel
    self.commandBar = commandBar; self.modal = modal; self.questions = questions; self.toasts = toasts; self.menus = menus
    self.focus = focus; self.layout = layout
  }

  /// The command bar's rows past this many are counted, not listed.
  public static let maxRows = 40

  /// The `sidebar` word from the shell's flags (`LayoutState`: a hidden sidebar is the floating one).
  public static func sidebar(showing: Bool, floating: Bool) -> String {
    showing ? (floating ? "floating" : "shown") : "hidden"
  }

  /// For `--json`. What isn't there is left out (`jq '.commandBar == null'` is true then too).
  public var json: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(self) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
  }

  /// Lines a person reads, the same facts as the JSON.
  public var text: String {
    var lines: [String] = []
    func add(_ label: String, _ value: String) { lines.append(label.padding(toLength: 12, withPad: " ", startingAt: 0) + value) }
    for w in windows {
      var flags: [String] = []
      if w.active { flags.append("active") }
      if w.key { flags.append("key") }
      if !w.visible { flags.append("hidden") }
      let name = w.workspace ?? w.title
      add(w.number == 1 ? "windows" : "", "\(w.number) \(w.kind)\(name.map { " — \($0)" } ?? "") \(Int(w.width))×\(Int(w.height))"
          + (flags.isEmpty ? "" : " (\(flags.joined(separator: ", ")))"))
    }
    add("scale", "\(Int(scale)) (window screenshot pixels ÷ \(Int(scale)) = the points dew ui click takes)")
    add("app", appActive ? "in front" : "in the background")
    add("workspace", workspace ?? "none")
    add("page", page.map { "\($0.title) — \($0.url ?? "New Page")" } ?? "none")
    if let sidePage { add("side page", "\(sidePage.title) — \(sidePage.url ?? "New Page")") }
    add("sidebar", sidebar)
    add("right panel", rightPanel ?? "closed")
    if focusMode { add("focus mode", "on") }
    if !topBar { add("top bar", "hidden") }
    if let modal {
      add("modal", modal.name + (modal.tab.map { " › \($0)" } ?? "") + (modal.inMiniWindow ? " (in a mini-window)" : ""))
      if let sheet = modal.workspaces {
        func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> String { "\(Int(x)),\(Int(y)) \(Int(w))×\(Int(h))" }
        let drawn = sheet.cards.filter(\.pages).count
        add("", "strip \(rect(sheet.x, sheet.y, sheet.width, sheet.height)), \(sheet.cards.count) cards laid out, \(drawn) with their pages")
        if let card = sheet.cards.first(where: \.current) {
          add("", "this workspace's card \(rect(card.x, card.y, card.width, card.height))\(card.pages ? "" : " (pages not drawn yet)")")
        }
      }
    } else {
      add("modal", "none")
    }
    if let bar = commandBar {
      var head = "\"\(bar.text)\""
      if let completion = bar.completion, !completion.isEmpty { head += " (completes to \"\(completion)\")" }
      if bar.text.isEmpty, let placeholder = bar.placeholder { head = "empty (\(placeholder))" }
      if let filter = bar.filter { head += ", filter \(filter)" }
      if bar.private { head += ", private" }
      head += ", \(bar.rowCount) row\(bar.rowCount == 1 ? "" : "s")"
      add("command bar", head)
      var section = ""
      for row in bar.rows {
        if row.section != section, !row.section.isEmpty { section = row.section; lines.append("    \(section)") }
        var line = "\(row.selected ? ">" : " ") \(String(row.index).padding(toLength: 3, withPad: " ", startingAt: 0)) \(row.title)"
        if let subtitle = row.subtitle, !subtitle.isEmpty { line += " — \(subtitle)" }
        if let url = row.url, row.subtitle != url { line += "  \(url)" }
        if let shortcut = row.shortcut { line += "  [\(shortcut)]" }
        if row.disabled { line += "  (unavailable)" }
        lines.append("    " + line)
      }
      let unlisted = bar.unlisted ?? 0
      if let why = bar.unlistedWhy, unlisted > 0 { lines.append("      (\(unlisted) row\(unlisted == 1 ? "" : "s") not listed: \(why))") }
      if bar.rowCount > bar.rows.count + unlisted { lines.append("      … \(bar.rowCount - bar.rows.count - unlisted) more") }
    }
    for (i, question) in questions.enumerated() { add(i == 0 ? "asking" : "", question) }
    for (i, toast) in toasts.enumerated() { add(i == 0 ? "toasts" : "", toast) }
    for menu in menus {
      add("menu", menu.title.isEmpty ? "(untitled)" : menu.title)
      for item in menu.items {
        let flags = [item.checked ? "✓" : nil, item.enabled ? nil : "disabled", item.submenu ? "▸" : nil].compactMap { $0 }
        lines.append("    \(item.highlighted ? ">" : " ") \(item.title)" + (flags.isEmpty ? "" : "  (\(flags.joined(separator: ", ")))"))
      }
    }
    var focusText = focus.kind
    if let label = focus.label, !label.isEmpty { focusText += " \"\(label)\"" }
    if focus.secure { focusText += " (secure: its text isn't shown)" } else if let value = focus.value { focusText += " = \"\(value)\"" }
    if focus.kind == "page" {
      focusText += " (\(focus.area))"
      if focus.editable == true { focusText += ", in a text field" }
    } else if let view = focus.view, focus.kind == "other" { focusText += " (\(view))" }
    add("focus", focusText)
    if let layout {
      func frame(_ r: Rect) -> String { "\(Int(r.x)),\(Int(r.y)) \(Int(r.width))×\(Int(r.height))" }
      var parts = ["top bar " + frame(layout.topBar), "page card " + frame(layout.mainCard)]
      if let sidebar = layout.sidebar {
        parts.insert("sidebar " + (layout.sidebarPosition.map { "(\($0)) " } ?? "") + frame(sidebar), at: 0)
      }
      if let strip = layout.strip { parts.insert("sidebar strip (\(layout.sidebarPosition ?? "top")) " + frame(strip), at: 0) }
      if let rail = layout.rail { parts.insert("rail " + frame(rail), at: 1) }
      if let panel = layout.sidebarPanel { parts.insert("sidebar panel " + frame(panel), at: 1) }
      if let side = layout.sideCard { parts.append("side card " + frame(side)) }
      if let card = layout.modalCard {
        var text = "modal card top \(Int(card.y))"
        if let x = card.x, let width = card.width { text += ", \(Int(x))… \(Int(width)) wide" }
        if let height = card.height { text += ", \(Int(height)) tall" }
        parts.append(text)
      }
      add("layout", parts.joined(separator: "; "))
    }
    return lines.joined(separator: "\n")
  }
}
