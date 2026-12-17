import AppKit
import DewCore

// An outside agent's asks as one dialog over the page in front: the permission to control a site, a file to give a
// site, turning agents on. The words are the static members below, which `dew`, the menu bar and
// the specs read too.

/// "Claude Code wants to control github.com", or "… wants to use tools from shop.example" (`AgentPermissionModalView`'s
/// words and answers): every answer in one view: "Don't allow" (esc), where it applies ("This site
/// ⌄", or every site), and the main answer, "Allow this session", with the rarer lengths in its list.
@MainActor
enum AgentPermissionModalView {
  /// How long an answer lasts.
  enum Length: Hashable { case once, session, always }

  /// The lengths this caller can have (every site and a workspace: no once).
  static func lengths(_ question: AgentQuestion, everySite: Bool) -> [Length] {
    guard question.allowsLastingAnswers else { return [.once] }
    if question.kind == .workspace || (everySite && question.allowsEverySite) { return [.session, .always] }
    return [.once, .session, .always]
  }

  /// The main button's: this session where it can last, else once.
  static func mainLength(_ lengths: [Length]) -> Length { lengths.contains(.session) ? .session : .once }

  /// A button's or a row's words: what it grants, every site said out loud. Dew Agent's "this session" is Dew's own run:
  /// its main button is "Allow", with "Until Dew quits" in its tooltip (`sessionHint`), and its row says so (`inList`),
  /// as the chat's access card does.
  static func allowTitle(_ length: Length, everySite: Bool, dewAgent: Bool = false, inList: Bool = false) -> String {
    switch length {
    case .once: return "Allow once"
    case .session where dewAgent:
      return (everySite ? "Allow every site" : "Allow") + (inList ? " until Dew quits" : "")
    case .session: return everySite ? "Allow every site" : "Allow this session"
    case .always: return everySite ? "Always allow every site" : "Always allow"
    }
  }

  /// Dew Agent's main button's tooltip, where it lasts until Dew quits.
  static let sessionHint = "Until Dew quits"

  /// What another agent's input hears when it tries the main button's list.
  static let onlyYou = "Only you can choose how long an agent may control a site."

  static func answer(_ length: Length) -> AgentAnswer {
    switch length {
    case .once: return .once
    case .session: return .session
    case .always: return .always
    }
  }

  static func title(_ question: AgentQuestion, everySite: Bool = false) -> String {
    "\(asker(question.agent)) wants to \(everySite && question.allowsEverySite ? "control every site" : question.wants)"
  }

  /// Who asks, in every agent ask's title, the menu bar and the notification: a known agent by
  /// its name; anything else as the program it is, never as if the app or the program that ran it were the agent.
  static func asker(_ agent: AgentIdentity, startsSentence: Bool = true) -> String {
    // Dew's own assistant, by its name: never "a program in Dew Agent".
    if AgentPermissions.isDewAgent(agent) { return agent.name }
    let phrase: String
    switch agent.kind {
    case .agent: return agent.name
    case .app: phrase = agent.name.isEmpty || agent.name == AgentIdentity.unknownAppName ? "A program in an unknown app" : "A program in \(agent.name)"
    case .unknown:
      phrase = agent.name.isEmpty || agent.name == AgentIdentity.unknownProgramName ? "An unknown program" : "A program from \(agent.name)"
    }
    return startsSentence ? phrase : phrase.prefix(1).lowercased() + phrase.dropFirst()
  }

  /// What "this session" is for this caller, said only where it isn't what anyone would guess.
  static func sessionText(_ agent: AgentIdentity) -> String? {
    guard !agent.isUpdated, !agent.sessionIsShortcutRun, agent.sessionKind == .own, agent.kind == .unknown else { return nil }
    return "Lasts while this \(agent.name) process runs."
  }

  /// For an app that isn't signed, or only ad hoc: that Dew can't tell who made it. For an updated app or agent: why Dew
  /// can't check it. For an agent found by a name Dew can't confirm (`AgentIdentity.isUnverifiedAgent`): where it runs
  /// from, or who made it (its signer, with the team id a look-alike name can't copy). Nil for a developer's app, macOS's own and agents Dew knows by their signature.
  static func signerText(_ agent: AgentIdentity) -> String? {
    if agent.isUpdated { return "\(agent.name) changed since it opened, so Dew can't check who made it." }
    if agent.isUnverifiedAgent {
      let unconfirmed = "Dew can't confirm this is \(agent.name)"
      if let place = agent.commandPlace { return "\(unconfirmed): it runs from \(place)." }
      if case .developer(let team, _, let name)? = agent.signer {
        let maker = name.map(AgentIdentity.shown(name:)).flatMap { $0.isEmpty ? nil : "\($0) (\(team))" } ?? team
        return "\(unconfirmed): it was made by \(maker)."
      }
      return unconfirmed + "."
    }
    return agent.isUnsignedApp ? Self.unknownMakerText : nil
  }

  /// An app that isn't signed, said on its card.
  static let unknownMakerText = "Dew can't tell who made this app."

  /// What a password manager's own pages let an agent see, said on their card.
  static let passwordManagerText = "This is your password manager: the agent could see your logins."

  /// What an extension's own pages let an agent use, when the extension reaches the person's other sites: a warning
  /// line on their card.
  static let reachesOtherSitesText = "It can use this extension's access to your other sites."

  /// The line an extension's own pages add to a card: a password manager's what it holds, else, for one that reaches
  /// other sites, `reachesOtherSitesText`; nil for any other site, or an extension with no such access.
  static func extensionLine(_ site: String) -> String? {
    if AgentSite.isPasswordManager(site) { return passwordManagerText }
    return AgentSite.reachesOtherSites(site) ? reachesOtherSitesText : nil
  }

  /// What must be read first, each on a line of its own: `signerText`, then, for an extension's own pages,
  /// `extensionLine`.
  static func noticeText(_ question: AgentQuestion) -> String? {
    let manager = question.kind != .workspace ? extensionLine(question.site) : nil
    let lines = [signerText(question.agent), manager].compactMap { $0 }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
  }

  /// The card's text: what `noticeText` says first, on a line of its own, then what the answer allows, then how long
  /// where that's said (`dew`'s refusals and the tests read it whole; the card shows the three apart).
  static func text(_ question: AgentQuestion, everySite: Bool = false) -> String {
    let allows = [allowsText(question, everySite: everySite), durationText(question)].compactMap { $0 }.joined(separator: " ")
    guard let notice = noticeText(question) else { return allows }
    return escaped(notice) + "\n\n" + allows
  }

  /// The card's markdown shows a path's `_` or `*` as typed.
  static func escaped(_ text: String) -> String {
    text.reduce(into: "") { out, character in
      if "\\`*_[]<>#~".contains(character) { out.append("\\") }
      out.append(character)
    }
  }

  /// What an answer lets it do.
  static func allowsText(_ question: AgentQuestion, everySite: Bool) -> String {
    if question.kind == .workspace {
      return "It can open and control **any site** in this workspace as you. Other workspaces stay private."
    }
    if question.kind == .tools {
      return "\(question.site == AgentSite.unloadedPage ? "This page" : "This site") defines and runs those tools as you."
    }
    if question.site == AgentSite.unloadedPage {
      return "It can read this page, click, type, and run scripts as you."
    }
    if everySite && question.allowsEverySite {
      return "It can read, click, type, and run scripts as you. **That includes your mail and bank.**"
    }
    return "It can read pages, click, type, and run scripts as you."
  }

  /// How long a session lasts, where that needs saying; a page that hasn't loaded is "Allow once" alone.
  static func durationText(_ question: AgentQuestion) -> String? {
    question.site == AgentSite.unloadedPage ? nil : sessionText(question.agent)
  }
}

/// "Codex wants to send example.com a file" (`AgentFileModalView`'s words): each file and its folder (said once when
/// they share one); the button says what it does ("Send 1 file").
@MainActor
enum AgentFileModalView {
  /// The most files named; the rest are counted.
  static let shown = 4

  /// The list as text (`dew`'s refusals and the tests read it whole).
  static func text(_ question: AgentFileQuestion) -> String { list(question) }

  /// The files, up to four, then how many more; their folder said once when they share one ("From ~/Desktop/Shots").
  static func listed(_ question: AgentFileQuestion) -> AgentDialogList {
    let folder: (String) -> String = { ((($0 as NSString).deletingLastPathComponent) as NSString).abbreviatingWithTildeInPath }
    let folders = Set(question.files.map(folder))
    let shared = folders.count == 1 && question.files.count > 1 ? folders.first.flatMap { $0.isEmpty ? nil : $0 } : nil
    let items = question.files.prefix(shown).map { path -> String in
      let name = (path as NSString).lastPathComponent
      return shared != nil || folder(path).isEmpty ? name : "\(name) in \(folder(path))"
    }
    return AgentDialogList(heading: shared.map { "From \($0)" }, items: items,
                           more: question.files.count > shown ? "and \(question.files.count - shown) more" : nil)
  }

  static func list(_ question: AgentFileQuestion) -> String {
    let listed = listed(question)
    return ([listed.heading].compactMap { $0 } + listed.items + [listed.more].compactMap { $0 }).joined(separator: "\n")
  }
}

/// "Let Claude Code use Dew?" (`AgentSwitchModalView`'s words).
@MainActor
enum AgentSwitchModalView {
  /// In a build without AI only the dew command turns on (Settings › Advanced › "Let agents control Dew").
  static var text: String {
    AppExtras.isPresent ? "Turns on AI agents and the dew command for every agent. Each site still asks first."
      : "Turns on the dew command for every agent. Each site still asks first."
  }

  /// Its main button (design rule W5: a verb; the text says what it turns on).
  static var turnOn: String { AppExtras.isPresent ? "Turn on AI agents" : "Allow" }
}

/// `AgentDialogCard.list`: a heading ("From ~/Desktop/Shots"), the items, and "and 2 more".
struct AgentDialogList {
  var heading: String?
  var items: [String]
  var more: String?
}

/// The dialogs, made for the modal layer (`PromptModalView`'s cases).
@MainActor
enum AgentDialogs {
  /// `inline`: in its thread's chat (`AgentDialogCard.inline`): clicks only.
  static func permission(app: AppState, question: AgentQuestion, inline: Bool = false,
                         answer: @escaping (AgentAnswer, Bool) -> Void) -> AgentDialogCard {
    let card = AgentDialogCard(app: app, identifier: "modal.agentPermission", inline: inline)
    // The card's own tag under `agentPermission.` (only the person answers it).
    ViewAnchors.tag(card, "agentPermission.card")
    var everySite = false
    weak var shown = card
    func refresh() {
      guard let card = shown else { return }
      let wide = everySite && question.allowsEverySite
      let lengths = AgentPermissionModalView.lengths(question, everySite: wide)
      let main = AgentPermissionModalView.mainLength(lengths)
      let dewAgent = AgentPermissions.isDewAgent(question.agent)
      let hint = dewAgent && main == .session ? AgentPermissionModalView.sessionHint : nil
      // Don't allow, and the main answer with every length in its list (each row answers at once): the main one ticked
      // first, then once, then always on its own past a line.
      let row = { (length: AgentPermissionModalView.Length) in
        AgentDialogDropdown.item(AgentPermissionModalView.allowTitle(length, everySite: wide, dewAgent: dewAgent, inList: true),
                                     checked: length == main) {
          answer(AgentPermissionModalView.answer(length), wide)
        }
      }
      let more = lengths.count < 2 ? [] : [row(main)] + lengths.filter { $0 != main && $0 != .always }.map(row)
        + (lengths.contains(.always) ? [DewMenuItem.divider, row(.always)] : [])
      let buttons = [
        PromptCard.Button(title: AgentPermissionModalView.allowTitle(main, everySite: wide, dewAgent: dewAgent), role: .mainAction,
                              shortcutEnabled: false, more: more, moreLabel: "More ways to allow",
                              morePersonOnly: more.isEmpty ? nil : AgentPermissionModalView.onlyYou, toolTip: hint, hint: hint) {
          answer(AgentPermissionModalView.answer(main), wide)
        },
        PromptCard.Button(title: "Don't allow", role: .cancelAction, shortcutEnabled: !inline) { answer(.deny, false) },
      ]
      // Where it applies: this site or every site, beside the main answer; only where every site can be chosen.
      var extra: AgentDialogDropdown?
      if question.allowsLastingAnswers && question.allowsEverySite {
        // The person's alone, wherever it's drawn (a corner card's included: H).
        let only = AgentPermissionModalView.onlyYou
        extra = AgentDialogDropdown(app: app, title: wide ? "Every site" : "This site", id: "agentPermission.scope", label: "Where", items: [
          AgentDialogDropdown.item("This site", checked: !wide) { if !AgentInput.refuse(only) { everySite = false; refresh() } },
          AgentDialogDropdown.item("Every site", checked: wide) { if !AgentInput.refuse(only) { everySite = true; refresh() } },
        ], personOnly: only, raised: !inline)
      }
      // Every site chosen: the title says what would be granted.
      card.show(icon: AgentAskIcon.icon(for: question.agent), iconColor: AgentAskIcon.color(for: question.agent),
                title: AgentPermissionModalView.title(question, everySite: wide), notice: AgentPermissionModalView.noticeText(question),
                text: AgentPermissionModalView.allowsText(question, everySite: wide), list: nil, buttons: buttons,
                footnote: AgentPermissionModalView.durationText(question), extra: extra)
    }
    refresh()
    return card
  }

  static func files(app: AppState, question: AgentFileQuestion, inline: Bool = false, answer: @escaping (Bool) -> Void) -> AgentDialogCard {
    let card = AgentDialogCard(app: app, identifier: "modal.agentFiles", inline: inline)
    // The button says what it does.
    let buttons = [
      PromptCard.Button(title: AgentFileQuestion.sendTitle(question.files.count), role: .mainAction, shortcutEnabled: false) { answer(true) },
      PromptCard.Button(title: "Don't allow", role: .cancelAction, shortcutEnabled: !inline) { answer(false) },
    ]
    card.show(icon: AgentAskIcon.icon(for: question.agent), iconColor: AgentAskIcon.color(for: question.agent), title: question.title,
              notice: nil, text: nil, list: AgentFileModalView.listed(question), buttons: buttons, footnote: nil, extra: nil)
    return card
  }

  static func turnOn(app: AppState, question: AgentSwitchQuestion, answer: @escaping (Bool) -> Void) -> AgentDialogCard {
    let card = AgentDialogCard(app: app, identifier: "modal.agentSwitch")
    // The button says what it does.
    let buttons = [
      PromptCard.Button(title: AgentSwitchModalView.turnOn, role: .mainAction, shortcutEnabled: false) { answer(true) },
      PromptCard.Button(title: "Not now", role: .cancelAction) { answer(false) },
    ]
    card.show(icon: AgentAskIcon.icon(for: question.agent), iconColor: AgentAskIcon.color(for: question.agent),
              title: AgentSwitchQuestion.title(question.agent), notice: AgentPermissionModalView.signerText(question.agent), text: AgentSwitchModalView.text, list: nil, buttons: buttons,
              footnote: nil, extra: nil)
    return card
  }
}

/// An outside agent's ask as a dialog over the page in front (`AgentDialogCard`, in AppKit): one leading edge, the
/// asker's icon (a 20 pt tile: an agent's own mark, else the plain symbol on the primary at 9 %, r5, a 0.5 pt hairline at
/// 16 %) 10 pt before the title (15 pt semibold) on its baseline; a notice that must be read first (13 pt medium, 14 pt
/// down); what the answer lets it do (13 pt, the primary at 85 %, 3 pt between lines, at most 440 pt wide, **bold** for
/// the broad parts; 12 pt down, 10 after a notice); a list in its own well (r8, the primary at 5 %, 10 × 8 pt in: its
/// heading 12 pt gray, its items 13 pt one line each cut in the middle, how many more 12 pt gray, 3 pt apart); how long a
/// session lasts (12 pt gray, 12 pt down); then 22 pt down, the modals' row (`ModalButtonRow`): "Don't allow" with its
/// esc, where it applies, and the main answer (its list of rarer answers joined to it), each a modal's raised key
/// (`ModalKeyFace`) on its role's fill.
/// 524 pt wide, 24 pt in; a solid card in the theme's background (a step lighter in dark) with a 1 pt outline at 10 %, r18,
/// raised with a soft shadow. No button answers Return; Esc is the way out.
/// Inline (an outside agent's ask in its chat in Agents): the chat cards' embossed glass (r10) as wide as the
/// column, 14 pt in, its title and text 14 pt, 14 pt down to the buttons; where it applies on a line of its own above the
/// two answers (8 pt between) when the row doesn't fit; clicks only, no Return or Esc.
@MainActor
final class AgentDialogCard: SizedModal {
  static let width: CGFloat = 524
  static let textWidth: CGFloat = 440
  static let inset: CGFloat = 24

  let inline: Bool
  private var surface: EmbossedCard?
  private let app: AppState
  private let fill = StillLayer()
  private let outline = StillShapeLayer()
  private let iconTile = StillLayer()
  private let iconLayer = StillLayer()
  private let titleLabel = WrapLabel(wrappingLabelWithString: "")
  private let noticeLabel = WrapLabel(wrappingLabelWithString: "")
  private let textLabel = WrapLabel(wrappingLabelWithString: "")
  private let footnoteLabel = WrapLabel(wrappingLabelWithString: "")
  private let listWell = StillLayer()
  private var listLabels: [Label] = []
  /// The list's first line is its heading (2 pt more under it).
  private var hasHeading = false
  /// The way out: a modal's raised Cancel, or inline the chat's quiet `AgentDialogDecline`.
  private var decline: NSView?
  private var extra: NSView?
  private var main: (any PromptCardButtonView)?
  private var specs: [PromptCard.Button] = []
  private var icon: AgentAskIcon = .symbol("apple.terminal.fill")
  private var iconColor: NSColor?
  private var accent: NSColor
  private var monitor: Any?
  private var background: NSColor
  private var paletteObservation: StateObservation?

  init(app: AppState, identifier: String, inline: Bool = false) {
    self.app = app
    self.inline = inline
    accent = app.palette.accent
    background = app.palette.background
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(fill)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    layer?.addSublayer(outline)
    iconTile.cornerRadius = 5
    iconTile.cornerCurve = .continuous
    iconTile.borderWidth = 0.5
    iconTile.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "borderColor": NSNull()]
    layer?.addSublayer(iconTile)
    iconLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    iconLayer.contentsGravity = .resizeAspect
    layer?.addSublayer(iconLayer)
    for label in [titleLabel, noticeLabel, textLabel, footnoteLabel] {
      label.isSelectable = false
      addSubview(label)
    }
    DewType.track(titleLabel, inline ? SelectableText.chatFontSize : 15, weight: .semibold)
    titleLabel.setAccessibilityRole(.staticText)
    ViewAnchors.tag(titleLabel, "contentModal.title")
    DewType.track(noticeLabel, 13, weight: .medium)
    ViewAnchors.tag(noticeLabel, "agentDialog.notice")
    // Its words are runs of their own (`**bold**`): made again at each Text size (`setText`), never tracked.
    textLabel.font = DewType.font(inline ? SelectableText.chatFontSize : 13)
    ViewAnchors.tag(textLabel, "agentDialog.text")
    DewType.track(footnoteLabel, 12)
    ViewAnchors.tag(footnoteLabel, "agentDialog.footnote")
    listWell.cornerRadius = 8
    listWell.cornerCurve = .continuous
    listWell.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(listWell)
    if inline {
      // The chat's other asks' surface (`AgentInlineCardSurface`): no solid card, outline or shadow of its own.
      fill.isHidden = true
      outline.isHidden = true
      let glass = EmbossedCard(app: app)
      glass.cornerRadius = FolderMetrics.cardCornerRadius
      addSubview(glass, positioned: .below, relativeTo: nil)
      surface = glass
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityIdentifier(identifier)
    paletteObservation = StateObservation(value: { [weak app] in app.map { [$0.palette.accent, $0.palette.background] } ?? [] }, changed: { [weak self] _ in
      guard let self else { return }
      self.accent = self.app.palette.accent
      self.background = self.app.palette.background
      self.needsLayout = true
    })
    DewType.observe(self) { [weak self] in
      guard let self else { return }
      self.setText(self.shownText)
      self.agentTextSizeRelayout()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The text `show` was given last (Markdown), for a Text size change.
  private var shownText: String?

  /// The text's runs at the person's Text size: inline, every run at the chat's 14 pt (scaled once), its weight kept.
  private func setText(_ text: String?) {
    shownText = text
    if let text {
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineSpacing = 3
      let marked = NSMutableAttributedString(attributedString: PromptCard.markdown(text, strong: .bold))
      let all = NSRange(location: 0, length: marked.length)
      if inline {
        // The chat cards' text size (`AgentAskCard.inlineTextSize`): every run at 14 pt, its weight kept (**bold** stays).
        let size = DewType.size(SelectableText.chatFontSize)
        marked.enumerateAttribute(.font, in: all) { value, range, _ in
          guard let font = value as? NSFont else { return }
          marked.addAttribute(.font, value: NSFont(descriptor: font.fontDescriptor, size: size) ?? font, range: range)
        }
      }
      marked.addAttribute(.paragraphStyle, value: paragraph, range: all)
      marked.addAttribute(.foregroundColor, value: NSColor.labelColor.opacity(0.85), range: all)
      textLabel.attributedStringValue = marked
    }
    textLabel.isHidden = text == nil
  }

  /// A solid card that draws its own shadow (`AgentDialogCard`'s `.shadow`): the modal layer adds no panel's.
  override var drawsOwnShadow: Bool { true }

  /// Around its contents: the dialog's 24 pt, a chat card's 14.
  private var pad: CGFloat { inline ? 14 : Self.inset }

  /// Its contents, made again whenever the dialog's state changes.
  func show(icon: AgentAskIcon, iconColor: NSColor?, title: String, notice: String?, text: String?, list: AgentDialogList?,
            buttons: [PromptCard.Button], footnote: String?, extra: NSView?) {
    self.icon = icon
    self.iconColor = iconColor
    titleLabel.stringValue = title
    setAccessibilityLabel(title)
    noticeLabel.stringValue = notice ?? ""
    noticeLabel.isHidden = notice == nil
    setText(text)
    footnoteLabel.stringValue = footnote ?? ""
    footnoteLabel.isHidden = footnote == nil
    for label in listLabels { label.removeFromSuperview() }
    listLabels = []
    listWell.isHidden = list == nil
    hasHeading = list?.heading != nil
    if let list {
      func add(_ words: String, size: CGFloat, gray: Bool, middle: Bool) {
        let label = Label(labelWithString: words)
        DewType.track(label, size)
        label.textColor = gray ? .secondaryLabelColor : .labelColor
        label.lineBreakMode = middle ? .byTruncatingMiddle : .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
        listLabels.append(label)
      }
      if let heading = list.heading { add(heading, size: 12, gray: true, middle: false) }
      for item in list.items { add(item, size: 13, gray: false, middle: true) }
      if let more = list.more { add(more, size: 12, gray: true, middle: false) }
      ViewAnchors.tag(listLabels.first ?? self, "agentDialog.list")
    }
    decline?.removeFromSuperview()
    main?.removeFromSuperview()
    self.extra?.removeFromSuperview()
    specs = buttons
    if let way = buttons.first(where: { $0.role == .cancelAction }) {
      let view: NSView
      if inline {
        view = AgentDialogDecline(app: app, spec: way)
      } else {
        let button = PromptCard.ActionButton(app: app, raised: true, spec: way)
        button.inRow = true
        view = button
      }
      addSubview(view)
      decline = view
    } else {
      decline = nil
    }
    if let extra { addSubview(extra) }
    self.extra = extra
    if let spec = buttons.first(where: { $0.role == .mainAction }) {
      let view = PromptCard.makeButton(app: app, spec: spec, raised: !inline)
      view.showsKeys = false
      view.inRow = !inline
      addSubview(view)
      main = view
    } else {
      main = nil
    }
    sizeChanged()
  }

  /// Esc presses the way out (`modalKeyHandling`); no button answers Return (it comes up on its own, maybe while typing).
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    // In a chat: clicks only (a chat can hold several, and the person may be typing).
    guard window != nil, !inline else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      // Not while out of sight (hidden, or in a hidden place): an Esc meant for what shows would answer it unseen.
      guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor, PageCardsLayerView.takesKeys(self) else {
        return event
      }
      if let editor = self.window?.firstResponder as? NSTextView, editor.hasMarkedText() { return event }
      for spec in self.specs where !spec.triggerKeys.isEmpty {
        if event.matches(keyCapTokens: spec.triggerKeys) {
          spec.action()
          return nil
        }
      }
      return event
    }
  }

  /// The contents' width in a card `width` wide (the dialog's is always 524).
  private func contentWidth(_ width: CGFloat) -> CGFloat { max(1, width - 2 * pad) }

  private func titleRowHeight(_ content: CGFloat) -> CGFloat {
    titleLabel.preferredMaxLayoutWidth = content - 30 + 4
    return max(20, titleLead + ceil(titleLabel.intrinsicContentSize.height))
  }

  /// How far the title starts under the row's top: at a chat's 14 pt the icon (its bottom 4 pt under the first baseline)
  /// reaches above the title's line, so the title row starts at the icon's top and the title sits under it, as the
  /// `.firstTextBaseline` HStack places them. The dialog's 15 pt keeps its own placement.
  private var titleLead: CGFloat {
    guard inline else { return 0 }
    let font = titleLabel.font ?? DewType.font(SelectableText.chatFontSize, weight: .semibold)
    return max(0, (20 - 4 - font.ascender).rounded())
  }

  private func wrapped(_ label: WrapLabel, width: CGFloat) -> CGFloat {
    label.preferredMaxLayoutWidth = width + 4
    return ceil(label.intrinsicContentSize.height)
  }

  private func listHeight() -> CGFloat {
    guard !listLabels.isEmpty else { return 0 }
    var h: CGFloat = 16 + (hasHeading ? 2 : 0)
    for (k, label) in listLabels.enumerated() {
      if k > 0 { h += 3 }
      h += ceil(label.intrinsicContentSize.height)
    }
    return h
  }

  private var buttonHeight: CGFloat { max(main?.fittingSize.height ?? 0, 28) }

  /// The gap above the buttons.
  private var buttonsGap: CGFloat { inline ? 14 : 22 }

  /// Inline, where the way out, where it applies and the main answer don't fit one row (`ViewThatFits`): where it applies
  /// on a line of its own above the two answers.
  private func stacksExtra(_ content: CGFloat) -> Bool {
    guard inline, let extra else { return false }
    let views: [NSView?] = [decline, extra]
    let row = views.compactMap { $0?.fittingSize.width }.reduce(0, +) + (main.map { max(88, $0.idealWidth) } ?? 0)
    let gaps = CGFloat([decline as NSView?, extra, main].compactMap { $0 }.count - 1) * 10
    return row + gaps > content
  }

  private func buttonsHeight(_ content: CGFloat) -> CGFloat {
    stacksExtra(content) ? buttonHeight + 8 + buttonHeight : buttonHeight
  }

  /// Its height `width` wide.
  func height(width: CGFloat) -> CGFloat {
    let content = contentWidth(width)
    var h = pad + titleRowHeight(content)
    if !noticeLabel.isHidden { h += 14 + wrapped(noticeLabel, width: content) }
    if !textLabel.isHidden { h += (noticeLabel.isHidden ? 12 : 10) + wrapped(textLabel, width: min(content, Self.textWidth)) }
    if !listWell.isHidden { h += (textLabel.isHidden ? 14 : 10) + listHeight() }
    if !footnoteLabel.isHidden { h += 12 + wrapped(footnoteLabel, width: content) }
    h += buttonsGap + buttonsHeight(content) + pad
    return ceil(h)
  }

  override var fittingSize: NSSize { NSSize(width: Self.width, height: height(width: Self.width)) }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let scale = window?.backingScaleFactor ?? 2
    // A solid card that follows the theme (a busy page never shows through what asks for access to it); in dark a step
    // above the app's darkest gray. Raised with the page rows' downward shadow.
    surface?.frame = bounds
    let content = contentWidth(bounds.width)
    let shape = Shapes.continuous(bounds, radius: 18)
    fill.frame = bounds
    // The background with white at 5 % over it in dark, composited in sRGB (`NSColor.blended` mixes in calibrated RGB,
    // several levels off in dark).
    let card = dark ? NSColor.white.withAlphaComponent(0.05).flattened(over: background) : background
    fill.backgroundColor = card.cgColor(in: appearance)
    fill.cornerRadius = 18
    fill.cornerCurve = .continuous
    fill.shadowColor = NSColor.black.cgColor
    fill.shadowOpacity = 0.18
    fill.shadowRadius = 12
    fill.shadowOffset = Shadow.offset(down: 6, for: fill)
    fill.shadowPath = shape
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 17.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.1).cgColor(in: appearance)
    let x = pad
    var y = pad
    // The title row: the icon's bottom 4 pt under the title's first baseline.
    let th = titleRowHeight(content)
    titleLabel.textColor = .labelColor
    titleLabel.frame = CGRect(x: x + 30 - 2, y: y + titleLead, width: content - 30 + 4, height: th - titleLead)
    let font = titleLabel.font ?? DewType.font(inline ? SelectableText.chatFontSize : 15, weight: .semibold)
    let baseline = y + titleLead + 1 + font.ascender
    // Inline, the icon starts the row (the title sits `titleLead` under it); in the dialog it hangs from the title's baseline.
    let tile = CGRect(x: x, y: titleLead > 0 ? y : (baseline + 4 - 20).rounded(), width: 20, height: 20)
    iconTile.frame = tile
    iconTile.borderColor = NSColor.labelColor.opacity(0.16).cgColor(in: appearance)
    switch icon {
    case .image(let image):
      iconTile.backgroundColor = nil
      iconLayer.contents = image
      iconLayer.frame = tile
    case .symbol(let name):
      iconTile.backgroundColor = NSColor.labelColor.opacity(0.09).cgColor(in: appearance)
      if let glyph = SymbolImages.image(name, pointSize: DewType.icon(15), weight: .medium, color: iconColor ?? accent, appearance: appearance, scale: scale) {
        iconLayer.contents = glyph.image
        iconLayer.contentsScale = scale
        iconLayer.frame = Pixel.centered(glyph.size, on: CGPoint(x: tile.midX, y: tile.midY), scale: scale)
      }
    }
    y += th
    if !noticeLabel.isHidden {
      noticeLabel.textColor = .labelColor
      let h = wrapped(noticeLabel, width: content)
      noticeLabel.frame = CGRect(x: x - 2, y: y + 14, width: content + 4, height: h)
      y += 14 + h
    }
    if !textLabel.isHidden {
      let w = min(content, Self.textWidth)
      let h = wrapped(textLabel, width: w)
      y += noticeLabel.isHidden ? 12 : 10
      textLabel.frame = CGRect(x: x - 2, y: y, width: w + 4, height: h)
      y += h
    }
    if !listWell.isHidden {
      y += textLabel.isHidden ? 14 : 10
      let lh = listHeight()
      listWell.frame = CGRect(x: x, y: y, width: content, height: lh)
      listWell.backgroundColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
      var ly = y + 8
      for (k, label) in listLabels.enumerated() {
        if k > 0 { ly += 3 }
        let s = label.intrinsicContentSize
        label.frame = CGRect(x: x + 10 - 2, y: ly, width: min(s.width, content - 20 + 4), height: s.height)
        ly += ceil(s.height) + (k == 0 && hasHeading ? 2 : 0)
      }
      y += lh
    }
    if !footnoteLabel.isHidden {
      footnoteLabel.textColor = .secondaryLabelColor
      let h = wrapped(footnoteLabel, width: content)
      footnoteLabel.frame = CGRect(x: x - 2, y: y + 12, width: content + 4, height: h)
      y += 12 + h
    }
    y += buttonsGap
    let bh = buttonHeight
    // The modals' row (`ModalButtonRow`): the main answer (never narrower than 88 pt) rightmost; the way out just before
    // it, or, with where it applies between them, on the left edge (Don't allow ...... This site ⌄  Allow). Inline (a
    // chat's ask) keeps its own row below.
    if !inline {
      var row: [(view: NSView, width: CGFloat, role: ActionButtonRole)] = []
      if let decline { row.append((decline, decline.fittingSize.width, .cancelAction)) }
      if let extra { row.append((extra, extra.fittingSize.width, .secondaryAction)) }
      if let main { row.append((main, max(88, main.idealWidth), .mainAction)) }
      if let frames = ModalButtonRow.frames(widths: row.map(\.width), roles: row.map(\.role), x: pad, inner: content, y: y, height: bh) {
        for (item, frame) in zip(row, frames) { item.view.frame = frame }
        return
      }
    }
    // Inline: the answers at the trailing end, 10 apart; too narrow for one row, where it applies on its own line, at the
    // trailing end, 8 pt above the two answers.
    var right = bounds.width - pad
    if stacksExtra(content), let extra {
      let w = extra.fittingSize.width
      extra.frame = CGRect(x: right - w, y: y, width: w, height: bh)
      y += bh + 8
    }
    if let main {
      let w = max(88, main.idealWidth)
      main.frame = CGRect(x: right - w, y: y, width: w, height: bh)
      right -= w + 10
    }
    if let extra, !stacksExtra(content) {
      let w = extra.fittingSize.width
      extra.frame = CGRect(x: right - w, y: y, width: w, height: bh)
      right -= w + 10
    }
    if let decline {
      let w = decline.fittingSize.width
      decline.frame = CGRect(x: right - w, y: y, width: w, height: bh)
    }
  }
}

/// The way out (`AgentDialogDecline`): as quiet as the main choice is loud but never looking switched off: its title
/// (13 pt medium, the label's color) and "esc" 8 pt after it (12 pt medium, gray: no key cap on a button) only when Esc
/// answers it (an agent's own prompt's Deny takes clicks only), 12 pt in, on the primary at 7 % (11 % in dark), r8, at
/// least 28 pt tall (as tall as the main answer in its row). Compact (Edit's card in Dew Agent's chat: small enough for a
/// title's line): 9 pt in, at least 24 pt tall, never stretched taller.
@MainActor
final class AgentDialogDecline: NSView {
  private let spec: PromptCard.Button
  private let compact: Bool
  private let fill = StillLayer()
  private let label = Label(labelWithString: "")
  private let esc = Label(labelWithString: "esc")
  private var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?

  init(app: AppState, spec: PromptCard.Button, compact: Bool = false) {
    self.spec = spec
    self.compact = compact
    super.init(frame: .zero)
    wantsLayer = true
    fill.cornerRadius = 8
    fill.cornerCurve = .continuous
    fill.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(fill)
    DewType.track(label, 13, weight: .medium)
    label.stringValue = spec.title
    addSubview(label)
    DewType.track(esc, 12, weight: .medium)
    esc.setAccessibilityElement(false)
    esc.isHidden = !spec.triggerKeys.contains("esc")
    addSubview(esc)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(spec.title)
    let id = spec.testID ?? "promptModal.button.\(spec.title)"
    setAccessibilityIdentifier(id)
    ViewAnchors.tag(self, id)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func accessibilityChildren() -> [Any]? { [] }
  override func accessibilityPerformPress() -> Bool { spec.action(); return true }

  /// Its words' room from its sides.
  private var padding: CGFloat { compact ? 9 : 12 }

  /// One of a card's buttons one above another, as wide as its column (Dew Agent's ask card stacked): its title on the
  /// button's center line, as the others' are, and "esc" at its trailing edge, ending 17 pt in, where a stacked main
  /// button's ↩ ends (`PromptCard.ActionButton`'s key caps: 15 pt in, and their 2 pt after), so the keys line up
  /// (design rules K3, K4); a title too long for that moves "esc" out toward its padding as far as it needs. The title
  /// moves back only as far as it must to stay 8 pt before "esc". Off (a row, or as wide as
  /// its words): the title and "esc" centered together.
  var stacked = false { didSet { if stacked != oldValue { needsLayout = true } } }

  /// Stacked, a title too long for one line between its padding (and "esc") goes onto two lines, centered on each other,
  /// and the button grows to hold them (`wrappedHeight`), so no word is cut (design rule K7). Off (the default), and in a
  /// row, one line as before.
  var wraps = false { didSet { if wraps != oldValue { needsLayout = true } } }

  /// The words' room on a line, stacked at `width`: between its padding, and 8 pt before "esc" where it shows.
  private func wordsRoom(_ width: CGFloat) -> CGFloat {
    let key = esc.isHidden ? 0 : 8 + (esc.intrinsicContentSize.width - 4)
    return max(0, width - 2 * padding - key)
  }

  /// The title doesn't fit one line at `width`, so it wraps (`wraps`; stacked, which a card measuring its height
  /// before it lays out hasn't set yet).
  private func wrapsTitle(_ width: CGFloat) -> Bool {
    wraps && ceil(label.attributedStringValue.size().width) > wordsRoom(width)
  }

  /// The label's own line break, while its title is on two lines.
  private var oneLineBreak: NSLineBreakMode?

  /// Stacked at `width`: `oneLine` while its title fits one line; wrapped, its two lines with 12 pt above and below
  /// (a button's padding above and below, K7), never less than `oneLine`.
  func wrappedHeight(width: CGFloat, oneLine: CGFloat) -> CGFloat {
    guard wrapsTitle(width) else { return oneLine }
    let room = wordsRoom(width)
    let words = label.attributedStringValue.boundingRect(with: NSSize(width: room, height: .greatestFiniteMagnitude),
                                                         options: [.usesLineFragmentOrigin, .usesFontLeading]).height
    let line = label.font.map { ceil($0.ascender - $0.descender + $0.leading) } ?? 16
    return max(oneLine, ceil(min(words, 2 * line)) + 24)
  }

  override var fittingSize: NSSize {
    var ls = label.intrinsicContentSize
    let es = esc.intrinsicContentSize
    // On two lines, its one line's width still (a card choosing a row or a stack reads it).
    if oneLineBreak != nil { ls = NSSize(width: ceil(label.attributedStringValue.size().width) + 4, height: es.height) }
    let key = esc.isHidden ? 0 : 8 + (es.width - 4)
    return NSSize(width: ceil(padding + (ls.width - 4) + key + padding), height: max(compact ? 24 : 28, ls.height))
  }

  /// Its words' first baseline from its top, as laid out (a title's line aligns on it: `.firstTextBaseline`).
  var firstBaseline: CGFloat {
    (fittingSize.height - label.intrinsicContentSize.height) / 2 + label.firstBaselineOffsetFromTop
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    fill.frame = bounds
    // (`.buttonStyle(.dewPlain)`: its press dims it a touch.)
    fill.backgroundColor = NSColor.labelColor.opacity((dark ? 0.11 : 0.07) + (pressed ? 0.04 : 0)).cgColor(in: appearance)
    label.textColor = .labelColor
    esc.textColor = .secondaryLabelColor
    if stacked, wrapsTitle(bounds.width) {
      // Two lines, centered on each other and on the room left of "esc"; "esc" where a stacked button's goes, at its
      // padding (the title takes the room it needs).
      let room = wordsRoom(bounds.width)
      if oneLineBreak == nil { oneLineBreak = label.lineBreakMode }
      label.maximumNumberOfLines = 2
      label.lineBreakMode = .byWordWrapping
      label.cell?.truncatesLastVisibleLine = true
      label.alignment = .center
      label.preferredMaxLayoutWidth = room
      let h = label.sizeThatFits(NSSize(width: room + 4, height: bounds.height)).height
      label.frame = CGRect(x: padding - 2, y: ((bounds.height - h) / 2).rounded(), width: room + 4, height: h)
      let es = esc.intrinsicContentSize
      esc.frame = CGRect(x: bounds.width - padding - (es.width - 4) - 2, y: (bounds.height - es.height) / 2, width: es.width, height: es.height)
      return
    }
    if let oneLineBreak {
      label.maximumNumberOfLines = 1
      label.lineBreakMode = oneLineBreak
      label.alignment = .natural
      label.preferredMaxLayoutWidth = 0
      label.cell?.truncatesLastVisibleLine = false
      self.oneLineBreak = nil
    }
    let ls = label.intrinsicContentSize, es = esc.intrinsicContentSize
    // Wider than its words (a row's buttons at one width): they sit in its middle.
    let lead = max(0, (bounds.width - fittingSize.width) / 2)
    label.frame = CGRect(x: lead + padding - 2, y: (bounds.height - ls.height) / 2, width: ls.width, height: ls.height)
    esc.frame = CGRect(x: label.frame.maxX - 2 + 8 - 2, y: (bounds.height - es.height) / 2, width: es.width, height: es.height)
    if stacked, !esc.isHidden {
      let ink = ls.width - 4, key = es.width - 4
      // 17 pt in; toward its padding only as far as a long title needs, held at its padding, 8 pt before "esc".
      let escX = min(bounds.width - padding - key, max(bounds.width - 17 - key, padding + ink + 8))
      label.frame.origin.x = max(padding, min((bounds.width - ink) / 2, escX - 8 - ink)) - 2
      esc.frame.origin.x = escX - 2
    }
  }

  // The first click in a window that isn't key presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    pressed = false
    needsLayout = true
    if bounds.contains(convert(event.locationInWindow, from: nil)) { spec.action() }
  }
}

/// A button in the dialog's row that opens Dew's list of choices ("This site ⌄"; `AgentDialogDropdown`): a pop-up's
/// outline (1 pt, the primary at 18 %, 24 % in dark, r8) on no fill (the primary at 6 % while its list is open), its
/// words (13 pt medium, never cut) and a gray ⌄ (10 pt semibold) 6 pt after them, 12 pt in, at least 28 pt tall. Its list
/// ticks the current choice; it's hidden from agents. Raised (a modal's row): the other way's raised key
/// (`ModalKeyFace`, `.secondaryAction`'s fill and words), no outline, flat while pressed or its list is open.
@MainActor
final class AgentDialogDropdown: NSView {
  private let app: AppState
  private let id: String
  private let label: String
  private let items: [DewMenuItem]
  private let fill = StillLayer()
  private let border = StillShapeLayer()
  private let title = Label(labelWithString: "")
  private let chevron = StillLayer()
  private var list: DewMenuList?
  private var closedAt: Date?
  /// The raised key under its words (a modal's row), else nil: the outline.
  private var face: ModalKeyFace?
  private var palette: PaletteColors
  private var paletteObservation: StateObservation?
  private var pressed = false
  private var hovering = false
  /// Another agent's input can't open it (`AgentInput.refuse`, with these words).
  private let personOnly: String?

  init(app: AppState, title: String, id: String, label: String, items: [DewMenuItem], personOnly: String? = nil, raised: Bool = false) {
    self.app = app
    self.id = id
    self.label = label
    self.items = items
    self.personOnly = personOnly
    palette = PaletteColors(app.palette)
    super.init(frame: .zero)
    if raised {
      let face = ModalKeyFace()
      addSubview(face, positioned: .below, relativeTo: nil)
      self.face = face
      paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
        self?.palette = colors
        self?.needsLayout = true
      }
    }
    wantsLayer = true
    fill.cornerRadius = 8
    fill.cornerCurve = .continuous
    fill.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    layer?.addSublayer(fill)
    border.fillColor = nil
    border.lineWidth = 1
    layer?.addSublayer(border)
    chevron.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(chevron)
    // Raised: a modal button's words (13 pt semibold).
    DewType.track(self.title, 13, weight: raised ? .semibold : .medium)
    self.title.stringValue = title
    addSubview(self.title)
    setAccessibilityElement(true)
    setAccessibilityRole(.popUpButton)
    setAccessibilityLabel(label)
    setAccessibilityValue(title)
    setAccessibilityIdentifier(id)
    ViewAnchors.tag(self, id)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  /// Raised, unclipped, so the key's shadow and bottom show under it (`ModalKeyFace`).
  override var clipsToBounds: Bool {
    get { face == nil ? super.clipsToBounds : false }
    set { super.clipsToBounds = face == nil ? newValue : false }
  }
  override func accessibilityChildren() -> [Any]? { [] }
  override func accessibilityPerformPress() -> Bool { open(); return true }

  /// A choice in its list: an unticked one carries a blank 16 pt image, so every title starts after the tick's column.
  static func item(_ title: String, checked: Bool, action: @escaping @MainActor () -> Void) -> DewMenuItem {
    DewMenuItem.button(title, image: checked ? nil : NSImage(size: NSSize(width: 16, height: 16)), checked: checked, action: action)
  }

  /// Raised: `.secondaryAction`'s fill and words, as a modal's other way.
  private var keyColors: (fill: NSColor, hovered: NSColor, ink: NSColor, hoveredInk: NSColor) {
    ActionColors.colors(for: .secondaryAction, background: palette.background, accent: palette.accent, onAccent: palette.onAccent)
  }

  private var glyph: SymbolImages.Rendered? {
    let ink = face == nil ? NSColor.secondaryLabelColor : hovering ? keyColors.hoveredInk : keyColors.ink
    return SymbolImages.image("chevron.down", pointSize: DewType.icon(10), weight: .semibold, color: ink, appearance: effectiveAppearance,
                              scale: window?.backingScaleFactor ?? 2)
  }

  override var fittingSize: NSSize {
    let ts = title.intrinsicContentSize
    return NSSize(width: ceil(12 + (ts.width - 4) + 6 + (glyph?.size.width ?? 9) + 12), height: max(28, ts.height))
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    fill.frame = bounds
    if let face {
      layer?.masksToBounds = false
      if face.frame != bounds { face.frame = bounds }
      let c = keyColors
      face.fill = pressed || list != nil ? c.hovered.highlighted(.low) : hovering ? c.hovered : c.fill
      face.pressed = pressed || list != nil
      fill.backgroundColor = nil
      border.isHidden = true
      title.textColor = hovering ? c.hoveredInk : c.ink
    } else {
      fill.backgroundColor = NSColor.labelColor.opacity(list != nil ? 0.06 : 0).cgColor(in: appearance)
      border.frame = bounds
      border.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 7.5)
      border.strokeColor = NSColor.labelColor.opacity(dark ? 0.24 : 0.18).cgColor(in: appearance)
      title.textColor = .labelColor
    }
    let ts = title.intrinsicContentSize
    title.frame = CGRect(x: 12 - 2, y: (bounds.height - ts.height) / 2, width: ts.width, height: ts.height)
    if let g = glyph {
      g.apply(to: chevron)
      chevron.frame = CGRect(x: title.frame.maxX - 2 + 6, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
    }
  }

  private func open() {
    if let personOnly, AgentInput.refuse(personOnly) { return }
    if let list, list.isShown {
      list.close()
      return
    }
    if let closedAt, Date().timeIntervalSince(closedAt) < 0.3 { return }
    DewToolTipCenter.shared.dismissAll()
    let made = DewMenuList(app: app, items: items, id: "\(id).list", label: label, hiddenFromAgents: true)
    list = made
    needsLayout = true
    _ = made.present(from: self) { [weak self, weak made] in
      guard let self, self.list === made else { return }
      // Only a click outside (on this button, say) that closed it keeps the same click from opening it again; one closed
      // by Esc or a row opens again at the next click, at once.
      self.closedAt = NSApp.currentEvent?.type == .leftMouseDown ? Date() : nil
      self.list = nil
      self.needsLayout = true
    }
  }

  // The first click in a window that isn't key opens it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    pressed = false
    needsLayout = true
    if bounds.contains(convert(event.locationInWindow, from: nil)) { open() }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    guard face != nil, trackingAreas.isEmpty else { return }
    // Pointer action: none — the hover look
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
  }
  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
}
