import AppKit
import DewCore

/// What Settings › Pages & Links' add row keeps across rebuilds (`LinkRulesSection`'s `@State`): the match, the text
/// typed and the workspace picked.
@MainActor
final class LinkRulesState {
  var match: LinkRule.Match = .contains
  var text = ""
  var workspaceID: UUID?
  /// The add field had the keys when a rule went in: the page builds this view again, and the new one takes them back.
  var refocusAdd = false
}

/// One grid for every rule row and the add row (`LinkRuleMetrics`): the match menu, the text, → with 12 pt either side,
/// the workspace menu, then the last column (a rule's ✕, the add row's Add).
enum LinkRuleMetrics {
  static let matchWidth: CGFloat = 105
  static let workspaceWidth: CGFloat = 170
  static let trailingWidth: CGFloat = 48
  static let arrowGap: CGFloat = 12
  static let gap: CGFloat = 8
  static let rowSpacing: CGFloat = 8
}

/// Waypoints' rules (DewCore/UI/Preferences/LinkRulesSection.swift's `LinkRulesEditor`), in the row's insets (14 × 10 pt):
/// `.rules`, every rule edited in place (its match menu, its text in a filled 24 pt box ending in … in the middle, →, its
/// workspace menu, ✕; grayed but its ✕ with why under it when its workspace is archived), 8 pt apart, or "No waypoints
/// yet…" while there are none; `.addRow`, the row that adds one. The new rule's draft is the tab's (`LinkRulesState`).
@MainActor
final class LinkRulesView: NSView, NSTextFieldDelegate {
  enum Parts { case rules, addRow }
  private let app: AppState
  private let context: any CommandContext
  private let state: LinkRulesState
  private let parts: Parts
  private let empty = WrapLabel(wrappingLabelWithString: LinkRulesCopy.empty)
  private var rules: [RuleRow] = []
  private let addMatch = LazyPopUp()
  private let addBox = NSView()
  private let addPrompt = Label(labelWithString: "Like github.com/acme")
  private let addField = NSTextField()
  private let addArrow = StillLayer()
  private let addWorkspace = LazyPopUp()
  /// `.buttonStyle(.simple(.secondary, slim: true))`: secondary at 30 %, 20 % hovered, r5, 10 × 2 pt around "Add"; at half
  /// opacity, no hover and no press while it can't add (`.disabled(!canAdd)`), as Site Search's Add.
  private let addButton = StandardButton()
  private let addLabel = Label(labelWithString: "Add")
  /// The card is grayed while links don't reach Dew (`settingsUnavailable`): its controls are off too. Fading the card
  /// alone left the system menus bright on macOS 26 and later.
  var unavailable = false {
    didSet {
      guard unavailable != oldValue else { return }
      for view in [addMatch, addField, addWorkspace] as [NSControl] { view.isEnabled = !unavailable }
      for row in rules { row.unavailable = unavailable }
      if parts == .addRow { updateAdd() }
    }
  }
  private var choices: [WorkspaceSummary] = []
  private var targets: [Target] = []
  private var tips: [ToolTip] = []

  init(app: AppState, context: any CommandContext, state: LinkRulesState, parts: Parts) {
    self.app = app
    self.context = context
    self.state = state
    self.parts = parts
    super.init(frame: .zero)
    wantsLayer = true
    choices = WorkspaceSummary.linkRuleChoices(context.workspaces)
    if parts == .rules {
      empty.font = Settings.subtitleFont
      empty.isSelectable = false
      AccessibilityFixes.setIdentifier("preferences.linkRules.empty", on: empty)
      addSubview(empty)
      let archived = Dictionary(context.archivedWorkspaces.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      let ruleList = context.linkRules
      empty.isHidden = !ruleList.isEmpty
      for rule in ruleList {
        let row = RuleRow(app: app, rule: rule, choices: WorkspaceSummary.linkRuleChoices(context.workspaces, keeping: rule.workspaceID), pausedIn: archived[rule.workspaceID], context: context)
        rules.append(row)
        addSubview(row)
      }
      return
    }

    // The add row.
    Self.matchMenu(addMatch, selected: state.match)
    addMatch.picked = { [weak self] in self?.state.match = LinkRule.Match.allCases[$0] }
    addBox.wantsLayer = true
    addBox.layer?.cornerRadius = 6
    addBox.layer?.cornerCurve = .continuous
    addPrompt.font = Settings.titleFont
    addField.isBordered = false
    addField.isBezeled = false
    addField.drawsBackground = false
    addField.focusRingType = .none
    addField.font = Settings.titleFont
    addField.stringValue = state.text
    addField.delegate = self
    addField.target = makeTarget { [weak self] in self?.add() }
    addField.action = #selector(Target.run)
    addField.setAccessibilityLabel("A site or a link")
    AccessibilityFixes.setIdentifier("preferences.linkRules.new.text", on: addField)
    addBox.addSubview(addPrompt)
    addBox.addSubview(addField)
    ViewAnchors.tag(addBox, "preferences.linkRules.new.text")
    tips.append(ToolTip(on: addBox, app: app, text: { "“Is exactly” wins over “contains”, then the longest text" }))
    layer?.addSublayer(addArrow)
    addWorkspace.set(choices.map { LazyPopUp.Choice(IconText.titleWithIcon($0)) }, selected: nil)
    ViewAnchors.tag(addWorkspace, "preferences.linkRules.new.workspace")
    addWorkspace.picked = { [weak self] index in
      guard let self, self.choices.indices.contains(index) else { return }
      self.state.workspaceID = self.choices[index].id
      self.updateAdd()
    }
    addLabel.font = Settings.titleFont
    addButton.content.addSubview(addLabel)
    addButton.color = NSColor.secondaryLabelColor.opacity(0.3)
    addButton.action = { [weak self] in self?.add() }
    addButton.setAccessibilityLabel("Add")
    addButton.setAccessibilityIdentifier("preferences.linkRules.add")
    ViewAnchors.tag(addButton, "preferences.linkRules.add")
    for view in [addMatch, addBox, addWorkspace, addButton] as [NSView] { addSubview(view) }
    updateAdd()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard parts == .addRow, let window else { return }
    // Back after a rule went in, or (no rule yet) the new rule's field takes the focus (`focusesEmpty`).
    if state.refocusAdd || context.linkRules.isEmpty {
      state.refocusAdd = false
      DispatchQueue.main.async { [weak self] in
        guard let self, self.window === window else { return }
        window.makeFirstResponder(self.addField)
      }
    }
  }

  /// `LinkRuleMatchPicker`: `DewPopUpPicker`, its menu holding the chosen item until it opens.
  static func matchMenu(_ popup: LazyPopUp, selected: LinkRule.Match) {
    popup.set(LinkRule.Match.allCases.map { LazyPopUp.Choice($0.title) }, selected: LinkRule.Match.allCases.firstIndex(of: selected) ?? 0)
  }

  private var chosen: WorkspaceSummary? {
    state.workspaceID.flatMap { id in choices.first { $0.id == id } } ?? choices.first { $0.id == context.currentWorkspaceID } ?? choices.first
  }

  private func updateAdd() {
    addWorkspace.show(selected: chosen.flatMap { chosen in choices.firstIndex(where: { $0.id == chosen.id }) })
    addPrompt.isHidden = !addField.stringValue.isEmpty
    let enabled = !unavailable && !addField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && chosen != nil
    addButton.isEnabled = enabled
    addButton.alphaValue = enabled ? 1 : 0.5
    addButton.scaleAmount = enabled ? 0.97 : nil
    addButton.animatesHover = enabled
    addButton.hoveredColor = NSColor.secondaryLabelColor.opacity(enabled ? 0.2 : 0.3)
  }

  func controlTextDidChange(_ notification: Notification) {
    state.text = addField.stringValue
    updateAdd()
  }

  private func add() {
    let trimmed = addField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let target = chosen else { return }
    state.text = ""
    state.refocusAdd = addField.currentEditor() != nil
    addField.stringValue = ""
    updateAdd()
    context.saveLinkRule(LinkRule(match: state.match, text: trimmed, workspaceID: target.id))
  }

  private func makeTarget(_ perform: @escaping () -> Void) -> Target {
    let t = Target(perform)
    targets.append(t)
    return t
  }

  // MARK: Layout

  private func textHeight(_ label: NSTextField, _ width: CGFloat) -> CGFloat {
    ceil(label.sizeThatFits(NSSize(width: width + 4, height: .greatestFiniteMagnitude)).height)
  }

  private var addHeight: CGFloat {
    max(24, addMatch.intrinsicContentSize.height, addWorkspace.intrinsicContentSize.height, addButtonHeight)
  }

  /// The slim style's 2 pt over and under the label (its own 2 pt line padding aside).
  private var addButtonHeight: CGFloat { ceil(addLabel.intrinsicContentSize.height) + 4 }

  func height(width: CGFloat) -> CGFloat {
    let inner = width - 28
    if parts == .addRow { return 10 + addHeight + 10 }
    var h: CGFloat = 10
    if !empty.isHidden { h += textHeight(empty, inner) }
    for (k, row) in rules.enumerated() { h += (k > 0 ? LinkRuleMetrics.rowSpacing : 0) + row.height(width: inner) }
    return h + 10
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let inner = bounds.width - 28
    var y: CGFloat = 10
    if parts == .rules {
      if !empty.isHidden {
        empty.textColor = Settings.secondaryText
        let eh = textHeight(empty, inner)
        empty.frame = CGRect(x: 14 - 2, y: y, width: inner + 4, height: eh)
      }
      for (k, row) in rules.enumerated() {
        if k > 0 { y += LinkRuleMetrics.rowSpacing }
        let rh = row.height(width: inner)
        row.frame = CGRect(x: 14, y: y, width: inner, height: rh)
        y += rh
      }
      return
    }
    // The add row: the match menu, the field (24 pt, primary at 7 %, r6), →, the workspace menu, Add as wide as the
    // last column.
    let m = LinkRuleMetrics.self
    let h = addHeight
    var x: CGFloat = 14
    func place(_ view: NSView, width: CGFloat) {
      let vh = min(h, view.intrinsicContentSize.height > 0 ? view.intrinsicContentSize.height : h)
      LazyPopUp.place(view, alignment: CGRect(x: x, y: y + (h - vh) / 2, width: width, height: vh))
      x += width + m.gap
    }
    place(addMatch, width: m.matchWidth)
    let arrow = SymbolImages.image("arrow.right", pointSize: 13, color: .secondaryLabelColor, appearance: appearance,
                                  scale: window?.backingScaleFactor ?? 2)
    let arrowWidth = arrow?.size.width ?? 0
    let fieldWidth = max(40, inner - (m.matchWidth + m.gap) - (m.arrowGap + arrowWidth + m.arrowGap + m.workspaceWidth + m.gap + m.trailingWidth))
    addBox.frame = CGRect(x: x, y: y + (h - 24) / 2, width: fieldWidth, height: 24)
    addBox.layer?.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
    addPrompt.textColor = NSColor.labelColor.opacity(0.3)
    let ps = addPrompt.intrinsicContentSize
    addPrompt.frame = CGRect(x: 8 - 2, y: (24 - ps.height) / 2, width: min(ps.width, fieldWidth - 12), height: ps.height)
    let fh = addField.intrinsicContentSize.height
    addField.frame = CGRect(x: 8 - 2, y: (24 - fh) / 2, width: fieldWidth - 16 + 4, height: fh)
    x += fieldWidth + m.arrowGap
    if let arrow {
      arrow.apply(to: addArrow)
      addArrow.frame = CGRect(x: x, y: y + (h - arrow.size.height) / 2, width: arrow.size.width, height: arrow.size.height)
    }
    x += arrowWidth + m.arrowGap
    place(addWorkspace, width: m.workspaceWidth)
    addButton.frame = CGRect(x: x, y: y + (h - addButtonHeight) / 2, width: m.trailingWidth, height: addButtonHeight)
    let ls = addLabel.intrinsicContentSize
    addLabel.frame = CGRect(x: (m.trailingWidth - ls.width) / 2, y: (addButtonHeight - ls.height) / 2, width: ls.width, height: ls.height)
  }

  /// A control's action as a closure.
  final class Target: NSObject {
    let perform: () -> Void
    init(_ perform: @escaping () -> Void) { self.perform = perform }
    @objc func run() { perform() }
  }

  /// One rule, edited in place (`LinkRuleRow`): its text saved on ↩, when the field loses focus, or when the rules close
  /// with an edit typed (emptied, it comes back). Paused: the row's parts at 50 % but its ✕, and under the text, 4 pt
  /// down, "Paused: … is archived. Unarchive it to use this rule." (subtitle, secondary).
  final class RuleRow: NSView, NSTextFieldDelegate {
    /// Takes the first click into a window that isn't key (`StandardButton`'s note).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private let rule: LinkRule
    private let context: any CommandContext
    private let match = LazyPopUp()
    private let box = NSView()
    private let field = NSTextField()
    private let arrow = StillLayer()
    private let workspace = LazyPopUp()
    private let remove = StillLayer()
    private let removeHit = NSView()
    private let line = NSView()
    /// Off while links don't reach Dew (`LinkRulesView.unavailable`).
    var unavailable = false {
      didSet { for view in [match, field, workspace] as [NSControl] { view.isEnabled = !unavailable } }
    }
    private let paused: WrapLabel?
    private let ids: [UUID]
    private var targets: [Target] = []
    private var tips: [ToolTip] = []

    init(app: AppState, rule: LinkRule, choices: [WorkspaceSummary], pausedIn: WorkspaceSummary?, context: any CommandContext) {
      self.rule = rule
      self.context = context
      var titles = choices.map { IconText.titleWithIcon($0) }
      var ids = choices.map(\.id)
      if let pausedIn {
        // The note under the rule says it's archived; the menu keeps its width and its name whole.
        titles.append(IconText.titleWithIcon(pausedIn))
        ids.append(pausedIn.id)
      }
      self.ids = ids
      if let pausedIn {
        let label = WrapLabel(wrappingLabelWithString: "Paused: \(IconText.titleWithIcon(pausedIn)) is archived. Unarchive it to use this rule.")
        label.font = Settings.subtitleFont
        label.textColor = Settings.secondaryText
        label.isSelectable = false
        AccessibilityFixes.setIdentifier("preferences.linkRules.paused.\(rule.text)", on: label)
        ViewAnchors.tag(label, "preferences.linkRules.paused.\(rule.text)")
        paused = label
      } else {
        paused = nil
      }
      super.init(frame: .zero)
      wantsLayer = true
      line.wantsLayer = true
      LinkRulesView.matchMenu(match, selected: rule.match)
      match.picked = { [weak self] index in
        guard let self else { return }
        var edited = self.saved
        edited.match = LinkRule.Match.allCases[index]
        self.context.updateLinkRule(edited)
      }
      // The filled 24 pt box every rule row and the add row share; long text ends in … in the middle.
      box.wantsLayer = true
      box.layer?.cornerRadius = 6
      box.layer?.cornerCurve = .continuous
      field.isBordered = false
      field.isBezeled = false
      field.drawsBackground = false
      field.focusRingType = .none
      field.font = Settings.titleFont
      field.lineBreakMode = .byTruncatingMiddle
      field.cell?.truncatesLastVisibleLine = true
      field.stringValue = rule.text
      field.delegate = self
      AccessibilityFixes.setIdentifier("preferences.linkRules.text.\(rule.text)", on: field)
      ViewAnchors.tag(box, "preferences.linkRules.text.\(rule.text)")
      // Found again by the rule, not its text, when the list is made again while it's typed in (KeptSettingsRow):
      // the typing comes back to the rebuilt field, unsaved until its editing ends.
      field.identifier = NSUserInterfaceItemIdentifier("preferences.linkRules.field.\(rule.id.uuidString)")
      box.addSubview(field)
      tips.append(ToolTip(on: box, app: app, text: { rule.text }))
      // `LinkRuleWorkspacePicker`: `DewPopUpPicker`, no title when the rule's workspace isn't one of them.
      workspace.set(titles.map { LazyPopUp.Choice($0) }, selected: ids.firstIndex(of: rule.workspaceID))
      ViewAnchors.tag(workspace, "preferences.linkRules.workspace.\(rule.text)")
      workspace.picked = { [weak self] index in
        guard let self, self.ids.indices.contains(index) else { return }
        var edited = self.saved
        edited.workspaceID = self.ids[index]
        self.context.updateLinkRule(edited)
      }
      removeHit.setAccessibilityElement(true)
      removeHit.setAccessibilityRole(.button)
      removeHit.setAccessibilityLabel("Remove this rule")
      removeHit.setAccessibilityIdentifier("preferences.linkRules.remove.\(rule.text)")
      ViewAnchors.tag(removeHit, "preferences.linkRules.remove.\(rule.text)")
      tips.append(ToolTip(on: removeHit, app: app, text: { "Remove this rule" }))
      Pointer.button(removeHit)
      // Grayed while paused, but its ✕ stays at full strength: a paused rule can still go.
      line.alphaValue = pausedIn == nil ? 1 : 0.5
      line.layer?.addSublayer(arrow)
      for view in [match, box, workspace] as [NSView] { line.addSubview(view) }
      addSubview(line)
      layer?.addSublayer(remove)
      addSubview(removeHit)
      if let paused { addSubview(paused) }
      ViewAnchors.tag(self, "preferences.linkRules.row.\(rule.text)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var lineHeight: CGFloat {
      max(24, match.intrinsicContentSize.height, workspace.intrinsicContentSize.height)
    }

    private var noteWidth: (CGFloat) -> CGFloat {
      { $0 - LinkRuleMetrics.matchWidth - LinkRuleMetrics.gap }
    }

    func height(width: CGFloat) -> CGFloat {
      var h = lineHeight
      if let paused { h += 4 + ceil(paused.sizeThatFits(NSSize(width: noteWidth(width) + 4, height: .greatestFiniteMagnitude)).height) + 4 }
      return h
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      let m = LinkRuleMetrics.self
      let h = lineHeight
      line.frame = CGRect(x: 0, y: 0, width: bounds.width, height: h)
      let arrowImage = SymbolImages.image("arrow.right", pointSize: 13, color: .secondaryLabelColor, appearance: appearance, scale: scale)
      let removeImage = SymbolImages.image("xmark.circle.fill", pointSize: 13, color: .secondaryLabelColor, appearance: appearance, scale: scale)
      let arrowWidth = arrowImage?.size.width ?? 0
      func center(_ view: NSView, x: CGFloat, width: CGFloat) {
        let vh = view.intrinsicContentSize.height
        LazyPopUp.place(view, alignment: CGRect(x: x, y: (h - vh) / 2, width: width, height: vh))
      }
      var x: CGFloat = 0
      center(match, x: x, width: m.matchWidth)
      x += m.matchWidth + m.gap
      let fieldWidth = max(40, bounds.width - x - (m.arrowGap + arrowWidth + m.arrowGap + m.workspaceWidth + m.gap + m.trailingWidth))
      box.frame = CGRect(x: x, y: (h - 24) / 2, width: fieldWidth, height: 24)
      box.layer?.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
      let fh = field.intrinsicContentSize.height
      field.frame = CGRect(x: 8 - 2, y: (24 - fh) / 2, width: fieldWidth - 16 + 4, height: fh)
      x += fieldWidth + m.arrowGap
      if let arrowImage {
        arrowImage.apply(to: arrow)
        arrow.frame = CGRect(x: x, y: (h - arrowImage.size.height) / 2, width: arrowWidth, height: arrowImage.size.height)
      }
      x += arrowWidth + m.arrowGap
      center(workspace, x: x, width: m.workspaceWidth)
      x += m.workspaceWidth + m.gap
      // ✕ on the right of the last column (24 pt tall), as the add row's Add ends there.
      removeHit.frame = CGRect(x: x, y: (h - 24) / 2, width: m.trailingWidth, height: 24)
      if let removeImage {
        removeImage.apply(to: remove)
        remove.frame = CGRect(x: removeHit.frame.maxX - removeImage.size.width, y: (h - removeImage.size.height) / 2,
                              width: removeImage.size.width, height: removeImage.size.height)
      }
      if let paused {
        let w = noteWidth(bounds.width)
        let ph = ceil(paused.sizeThatFits(NSSize(width: w + 4, height: .greatestFiniteMagnitude)).height)
        paused.frame = CGRect(x: m.matchWidth + m.gap - 2, y: h + 4, width: w + 4, height: ph)
      }
    }

    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      let p = convert(event.locationInWindow, from: nil)
      if removeHit.frame.contains(p) { context.removeLinkRule(id: rule.id) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
      let hit = super.hitTest(point)
      return hit === removeHit ? self : hit
    }

    func controlTextDidEndEditing(_ notification: Notification) { commit() }

    /// Closing the rules (the sheet's ✕, Esc) doesn't always take the focus first: an edit typed there is kept.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
      if newWindow == nil, window != nil, field.currentEditor() != nil || field.stringValue != rule.text { commit() }
      super.viewWillMove(toWindow: newWindow)
    }

    /// The rule as saved now: a row being replaced (the list made again after its workspace changed) still holds the one
    /// it was made with, and its typed text is saved on top of the newer one, not that.
    private var saved: LinkRule { context.linkRules.first { $0.id == rule.id } ?? rule }

    private var committed = false

    private func commit() {
      guard !committed else { return }
      let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { field.stringValue = rule.text; return }
      guard trimmed != rule.text else { return }
      committed = true
      var edited = saved
      edited.text = trimmed
      context.updateLinkRule(edited)
    }
  }
}

/// Settings › Pages & Links' "Apps a page can open without asking" (`AppsOpenedWithoutAskingRows`), on its own card
/// ("Opening other apps"), in the row's insets: its title over its subtitle, then each app (its icon at 18 pt, its name,
/// Remove at the end), 8 pt apart. An app gets here from the "Open <App>?" card's "Always open <App>" (its ⌄ menu).
@MainActor
final class AppsOpenedWithoutAskingView: NSView {
  private let context: any CommandContext
  private let changed: () -> Void
  /// The row's title and its card's label: whose apps they are (a page's), which "Apps that open without asking" didn't say.
  static let title = SettingsSearch.appsWithoutAskingTitle
  static let group = SettingsSearch.appsWithoutAskingGroup
  private let title = Label(labelWithString: AppsOpenedWithoutAskingView.title)
  private let subtitle = WrapLabel(wrappingLabelWithString: "")
  private var rows: [(icon: NSImageView, name: Label, remove: StandardButton)] = []

  init(app: AppState, context: any CommandContext, changed: @escaping () -> Void) {
    self.context = context
    self.changed = changed
    super.init(frame: .zero)
    title.font = Settings.titleFont
    title.textColor = .labelColor
    subtitle.font = Settings.subtitleFont
    subtitle.textColor = Settings.secondaryText
    addSubview(title)
    addSubview(subtitle)
    let apps = context.appsOpenedWithoutAsking
    // A gray line only while there's none (how one gets here); the apps' Remove buttons say the rest.
    subtitle.stringValue = apps.isEmpty ? "None yet: choose “Always open” in the ⌄ menu when a page asks to open an app." : ""
    subtitle.isHidden = !apps.isEmpty
    for id in apps {
      let icon = NSImageView(image: Self.icon(id))
      icon.imageScaling = .scaleProportionallyUpOrDown
      let name = Label(labelWithString: Self.name(id))
      DewType.track(name, 13)
      name.textColor = .labelColor
      // A Settings row button, as every other Remove in Settings (`SettingsButton`).
      let remove = SettingsButton.make(app: app, title: "Remove", id: "externalLinks.removeApp.\(id)") { [weak self] in
        guard let self else { return }
        self.context.appsOpenedWithoutAsking.removeAll { $0 == id }
        self.changed()
      }
      AccessibilityFixes.setIdentifier("preferences.externalLinks.removeApp.\(id)", on: remove)
      ViewAnchors.tag(remove, "preferences.externalLinks.removeApp.\(id)")
      for view in [icon, name, remove] as [NSView] { addSubview(view) }
      rows.append((icon, name, remove))
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private static func appURL(_ id: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) }

  static func name(_ id: String) -> String {
    appURL(id).map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id
  }

  static func icon(_ id: String) -> NSImage {
    appURL(id).map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .application)
  }

  private func rowHeight(_ row: (icon: NSImageView, name: Label, remove: StandardButton)) -> CGFloat {
    max(18, ceil(row.name.intrinsicContentSize.height), SettingsButton.size(row.remove).height)
  }

  private func subtitleHeight(_ inner: CGFloat) -> CGFloat {
    subtitle.isHidden ? 0 : ceil(subtitle.sizeThatFits(NSSize(width: inner + 4, height: .greatestFiniteMagnitude)).height)
  }

  func height(width: CGFloat) -> CGFloat {
    let inner = width - 28
    var h = 10 + ceil(title.intrinsicContentSize.height) + (subtitle.isHidden ? 0 : 3 + subtitleHeight(inner))
    for row in rows { h += 8 + rowHeight(row) }
    return max(40, h + 10)
  }

  override func layout() {
    super.layout()
    let inner = bounds.width - 28
    var y: CGFloat = 10
    let t = title.intrinsicContentSize
    title.frame = CGRect(x: 14 - 2, y: y, width: t.width, height: ceil(t.height))
    y += ceil(t.height) + (subtitle.isHidden ? 0 : 3)
    let sh = subtitleHeight(inner)
    subtitle.frame = CGRect(x: 14 - 2, y: y, width: inner + 4, height: sh)
    y += sh
    for row in rows {
      y += 8
      let h = rowHeight(row)
      row.icon.frame = CGRect(x: 14, y: y + (h - 18) / 2, width: 18, height: 18)
      let n = row.name.intrinsicContentSize
      let r = SettingsButton.size(row.remove)
      SettingsButton.place(row.remove, at: CGPoint(x: 14 + inner - r.width, y: y + (h - r.height) / 2))
      row.name.frame = CGRect(x: 14 + 18 + 8 - 2, y: y + (h - n.height) / 2, width: min(n.width, row.remove.frame.minX - 8 - (14 + 18 + 8 - 2)), height: n.height)
      y += h
    }
  }
}

/// Waypoints' sheet (`PagesAndLinksPreferencesView.waypointsSheet`): the rules in one card (they scroll past the sheet's
/// height, their bottom edge fading only then), the add row pinned under them, and where links that match no rule go as
/// its footer, never split from them. `routes` false (links from other apps don't reach Dew): the rules and the footer
/// grayed, and a line at the top says why; its click (`setDefault`) closes the sheet for General.
@MainActor
enum Waypoints {
  static func sheet(app: AppState, env: CommandEnvironment, editor: SitePreferenceEditor?, state: LinkRulesState, routes: Bool,
                    setDefault: @escaping () -> Void) -> SettingsSheet {
    let ctx = env.context
    // "Other links open in" (was Pages & Links' "Preferred workspace"): Current workspace, a divider, no incognito
    // workspace, then Junk drawer, the default. A workspace that's gone shows Junk drawer (last), where its links go
    // (`externalLinkPlan`).
    let places = WorkspaceSummary.linkFallbackChoices(ctx.workspaces)
    var fallback = Settings.Row(title: "Other links open in", subtitle: "Links that match no waypoint.",
                                    control: .picker(id: "Preferred workspace", titles: places.map(\.0),
                                                     selected: { WorkspaceSummary.selectedLinkFallback(editor?.openIn ?? .junkDrawer, in: places) ?? places.count - 1 },
                                                     pick: { editor?.setOpenIn(places[$0].1) }),
                                    unavailable: !routes)
    fallback.pickerDividersBefore = [1]
    // Pages & Links' mini-window row here too, over where the other links go: Never sends every link straight to its
    // workspace.
    let modes = LinkPreviewMode.allCases
    let preview = Settings.Row(title: LinkPreviewMode.settingTitle, subtitle: LinkPreviewMode.settingSubtitle,
                                   control: .picker(id: "waypoints.previewMode", titles: modes.map(\.title),
                                                    selected: { modes.firstIndex(of: ctx.linkPreviewMode) ?? 0 }, pick: { ctx.linkPreviewMode = modes[$0] }),
                                   unavailable: !routes)
    let footer = SettingsGroupView(app: app, group: Settings.Group(title: nil, footer: nil, rows: [preview, fallback]), changed: {})
    var sheet = SettingsSheet(id: "waypoints",
                                  kind: .panel(title: LinkRulesCopy.title,
                                               content: Content(app: app, context: ctx, state: state, routes: routes, setDefault: setDefault),
                                               footer: (footer, { [weak footer] width in footer?.height(width: width) ?? 0 })))
    sheet.subtitle = LinkRulesCopy.subtitle
    return sheet
  }

  /// The sheet's content: the line about the default browser (while Dew isn't it), 12 pt over the rules' card.
  final class Content: NSView {
    private let setDefaultCard: SettingsGroupView?
    private let rules: RulesCard

    init(app: AppState, context: any CommandContext, state: LinkRulesState, routes: Bool, setDefault: @escaping () -> Void) {
      setDefaultCard = routes ? nil : SettingsGroupView(app: app, group: Settings.Group(title: nil, footer: nil, rows: [
        Settings.Row(title: "Dew isn't your default browser", subtitle: "Waypoints apply once it is. Set it in General.",
                         control: .link(value: nil, id: "waypoints.setDefault", action: setDefault)),
      ]), changed: {})
      rules = RulesCard(app: app, context: context, state: state, unavailable: !routes)
      super.init(frame: .zero)
      if let setDefaultCard { addSubview(setDefaultCard) }
      addSubview(rules)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      var y: CGFloat = 0
      if let setDefaultCard {
        let h = setDefaultCard.height(width: bounds.width)
        setDefaultCard.frame = CGRect(x: 0, y: 0, width: bounds.width, height: h)
        y = h + 12
      }
      rules.frame = CGRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.height - y))
    }
  }

  /// `WaypointsSheetRules`: one card down to the footer: the rules at its top (scrolling when they don't fit, their bottom
  /// 24 pt fading only then), or "No waypoints yet…" centered in it; a hairline; the add row at its bottom. Made again when
  /// the rules or the workspaces they name change, the field being typed in keeping the keys.
  final class RulesCard: NSView {
    private let app: AppState
    private let context: any CommandContext
    private let state: LinkRulesState
    private let unavailable: Bool
    private let card = StillLayer()
    private let edge = StillShapeLayer()
    private let hairline = StillLayer()
    private let scroll = NSScrollView()
    private let column = SettingsPage.Flipped()
    private let fade = StillGradientLayer()
    private let empty = WrapLabel(wrappingLabelWithString: LinkRulesCopy.empty)
    private var list: LinkRulesView
    private let addRow: LinkRulesView
    private var observation: StateObservation?

    init(app: AppState, context: any CommandContext, state: LinkRulesState, unavailable: Bool) {
      self.app = app
      self.context = context
      self.state = state
      self.unavailable = unavailable
      list = LinkRulesView(app: app, context: context, state: state, parts: .rules)
      addRow = LinkRulesView(app: app, context: context, state: state, parts: .addRow)
      super.init(frame: .zero)
      wantsLayer = true
      card.cornerRadius = 10
      card.cornerCurve = .continuous
      layer?.addSublayer(card)
      edge.fillColor = nil
      edge.lineWidth = 1
      layer?.addSublayer(edge)
      layer?.addSublayer(hairline)
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = false
      scroll.documentView = column
      scroll.wantsLayer = true
      scroll.layer?.mask = fade
      column.addSubview(list)
      addSubview(scroll)
      empty.font = Settings.titleFont
      empty.alignment = .center
      empty.isSelectable = false
      AccessibilityFixes.setIdentifier("preferences.linkRules.empty", on: empty)
      addSubview(empty)
      addSubview(addRow)
      // Grayed (`settingsUnavailable`) while links don't reach Dew: seen, not used.
      if unavailable { alphaValue = 0.45 }
      list.unavailable = unavailable
      addRow.unavailable = unavailable
      observation = StateObservation(value: { [weak self] () -> LinkRulesKey? in
        guard let ctx = self?.context else { return nil }
        return LinkRulesKey(workspaces: ctx.workspaces.map(LinkRulesKey.Place.init), archived: ctx.archivedWorkspaces.map(LinkRulesKey.Place.init),
                            rules: ctx.linkRules, current: ctx.currentWorkspaceID)
      }, changed: { [weak self] _ in self?.rebuild() })
      showEmpty()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { unavailable ? nil : super.hitTest(point) }

    private func showEmpty() {
      let none = context.linkRules.isEmpty
      empty.isHidden = !none
      scroll.isHidden = none
    }

    private func rebuild() {
      KeptSettingsRow.keepingKeys(in: self) {
        list.removeFromSuperview()
        list = LinkRulesView(app: app, context: context, state: state, parts: .rules)
        list.unavailable = unavailable
        column.addSubview(list)
      }
      showEmpty()
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let addHeight = addRow.height(width: bounds.width)
      let listRect = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - addHeight - 1))
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      card.frame = bounds
      card.backgroundColor = NSColor.labelColor.opacity(0.045).cgColor(in: appearance)
      edge.frame = bounds
      edge.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 9.5)
      edge.strokeColor = NSColor.labelColor.opacity(0.08).cgColor(in: appearance)
      hairline.frame = CGRect(x: 14, y: listRect.maxY, width: bounds.width - 28, height: 1)
      hairline.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
      let rulesHeight = list.height(width: bounds.width)
      let scrolls = rulesHeight > listRect.height + 1
      fade.frame = CGRect(origin: .zero, size: listRect.size)
      let h = max(1, listRect.height)
      // The layer isn't flipped: its start is the bottom.
      fade.colors = [(scrolls ? NSColor.clear : NSColor.black).cgColor, NSColor.black.cgColor, NSColor.black.cgColor]
      fade.startPoint = CGPoint(x: 0.5, y: 0)
      fade.endPoint = CGPoint(x: 0.5, y: 1)
      fade.locations = [0, NSNumber(value: Double(min(1, 24 / h))), 1]
      CATransaction.commit()
      scroll.frame = listRect
      list.frame = CGRect(x: 0, y: 0, width: bounds.width, height: rulesHeight)
      column.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(listRect.height, rulesHeight))
      empty.textColor = Settings.secondaryText
      let ew = max(0, bounds.width - 80)
      let eh = ceil(empty.sizeThatFits(NSSize(width: ew + 4, height: .greatestFiniteMagnitude)).height)
      empty.frame = CGRect(x: 40 - 2, y: (listRect.height - eh) / 2, width: ew + 4, height: eh)
      addRow.frame = CGRect(x: 0, y: listRect.maxY + 1, width: bounds.width, height: addHeight)
    }
  }
}
