import AppKit
import DewCore

/// `.moveLinkRules(workspaceID:)` (Modals/Views/MoveLinkRulesModalView.swift's `MoveLinkRulesModalView`, in AppKit): the
/// wide dialog "Move links to <workspace>?" with the "always open in" rules of the other workspaces on its profile, by
/// workspace, each with a tick box (a workspace's ticks all its rules; an archived one's come ticked), up to 280 pt then
/// scrolling; "Move N links" points the ticked ones here (one ⌘Z puts them back), "Not now".
@MainActor
final class MoveLinkRulesModal: NSView {
  private let app: AppState
  private let env: CommandEnvironment
  private let workspaceID: UUID
  private var ticked: Set<UUID>?
  private var dialog: WideDialog?
  /// The height the layer offers the card (the window's less its top): the list gives way first.
  var maxHeight: CGFloat? { didSet { if maxHeight != oldValue { dialog?.maxHeight = maxHeight } } }
  private let list = RulesList()

  init(app: AppState, env: CommandEnvironment, workspaceID: UUID) {
    self.app = app
    self.env = env
    self.workspaceID = workspaceID
    super.init(frame: .zero)
    list.toggle = { [weak self] ids, on in
      guard let self else { return }
      let picked = self.picked
      self.ticked = on ? picked.union(ids) : picked.subtracting(ids)
      self.rebuild()
    }
    rebuild()
    // A Text size change: the rows' words made again at the new size.
    DewType.observe(self) { [weak self] in self?.rebuild() }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize { dialog?.fittingSize ?? .zero }

  private var workspace: Workspace? { app.library.workspace(withID: workspaceID) }
  private var groups: [LinkRuleGroup] { workspace.map(app.actions.linkRuleGroups(movableTo:)) ?? [] }
  private var picked: Set<UUID> { ticked ?? app.actions.linkRulesTickedFirst(in: groups) }

  private func rebuild() {
    let workspace = self.workspace
    let groups = self.groups
    let picked = self.picked
    list.show(groups, picked: picked)
    let title = workspace?.titleWithIcon() ?? "this workspace"
    let profile = workspace.map { app.library.profile(of: $0).name } ?? "this profile"
    let app = self.app, env = self.env
    let buttons = [
      // Always the main action: with nothing ticked it's off (dimmed, no ⏎), never a second cancel beside Not now.
      PromptCard.Button(title: picked.isEmpty ? "Move" : "Move \(picked.count) \("link".pluralize(count: picked.count))",
                            role: .mainAction, isEnabled: !picked.isEmpty) {
        guard let workspace, !picked.isEmpty else { return }
        app.actions.moveLinkRules(picked, to: workspace)
        env.modals.dismiss()
      },
      PromptCard.Button(title: "Not now", role: .cancelAction) { env.modals.dismiss() },
    ]
    list.removeFromSuperview()
    let new = WideDialog(app: app, title: "Move links to \(title)?", iconSpec: .symbol("arrow.triangle.branch"),
                             text: "These links open in \(profile)’s other workspaces. Tick the ones that should open here.",
                             buttons: buttons, content: list, identifier: "modal.moveLinkRules")
    new.maxHeight = maxHeight
    dialog?.removeFromSuperview()
    addSubview(new)
    dialog = new
    needsLayout = true
    superview?.needsLayout = true
  }

  override func layout() {
    super.layout()
    dialog?.frame = bounds
  }

  /// The groups' tick boxes in a scroll view, 10 pt between groups and 4 within: a workspace's (medium, and "archived · its
  /// links are paused" in caption gray 6 pt after), then its rules 22 pt in ("contains " gray, the text 12 pt monospaced).
  final class RulesList: NSView, DialogContent {
    var toggle: ((Set<UUID>, Bool) -> Void)?
    private let scroll = NSScrollView()
    private let column = SettingsPage.Flipped()
    private var rows: [(button: NSButton, indent: CGFloat, gap: CGFloat)] = []
    private var targets: [LinkRulesView.Target] = []
    /// With no rules to move: a line saying so, in the list's place.
    private let empty = Label(labelWithString: "No links to move right now.")

    override init(frame: NSRect) {
      super.init(frame: frame)
      DewType.track(empty, 13)
      empty.textColor = .secondaryLabelColor
      empty.isHidden = true
      addSubview(empty)
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = false
      scroll.documentView = column
      addSubview(scroll)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ groups: [LinkRuleGroup], picked: Set<UUID>) {
      rows.forEach { $0.button.removeFromSuperview() }
      rows = []
      targets = []
      for (g, group) in groups.enumerated() {
        let ids = Set(group.rules.map(\.id))
        let title = NSMutableAttributedString(string: group.workspace.titleWithIcon(),
                                              attributes: [.font: DewType.font(13, weight: .medium), .foregroundColor: NSColor.labelColor])
        if group.isArchived {
          title.append(NSAttributedString(string: "  archived · its links are paused",
                                          attributes: [.font: DewType.font(10),
                                                       .foregroundColor: NSColor.secondaryLabelColor]))
        }
        add(title, on: ids.isSubset(of: picked), indent: 0, gap: g == 0 ? 0 : 10, id: "moveLinkRules.group.\(group.workspace.displayTitle)") { [weak self] on in
          self?.toggle?(ids, on)
        }
        for rule in group.rules {
          let text = NSMutableAttributedString(string: "\(rule.match.title) ", attributes: [.font: DewType.font(13), .foregroundColor: NSColor.secondaryLabelColor])
          text.append(NSAttributedString(string: rule.text, attributes: [.font: DewType.font(12, design: .monospaced),
                                                                         .foregroundColor: NSColor.labelColor]))
          add(text, on: picked.contains(rule.id), indent: 22, gap: 4, id: "moveLinkRules.rule.\(rule.text)") { [weak self] on in
            self?.toggle?([rule.id], on)
          }
        }
      }
      empty.isHidden = !rows.isEmpty
      scroll.isHidden = rows.isEmpty
      needsLayout = true
    }

    private func add(_ title: NSAttributedString, on: Bool, indent: CGFloat, gap: CGFloat, id: String, action: @escaping (Bool) -> Void) {
      let button = Checkbox(title: "")
      button.attributedTitle = title
      button.state = on ? .on : .off
      let target = LinkRulesView.Target { [weak button] in action(button?.state == .on) }
      targets.append(target)
      button.target = target
      button.action = #selector(LinkRulesView.Target.run)
      AccessibilityFixes.setIdentifier(id, on: button)
      ViewAnchors.tag(button, id)
      column.addSubview(button)
      rows.append((button, indent, gap))
    }

    private var contentHeight: CGFloat { rows.reduce(0) { $0 + $1.gap + $1.button.intrinsicContentSize.height } }

    /// As tall as its rows, up to 280 pt (or what's left), then scrolling; with none, the one line saying so
    /// (`MoveLinkRulesModalView`'s measured list), never all 280 pt for a few rules.
    func height(for width: CGFloat, available: CGFloat) -> CGFloat {
      rows.isEmpty ? ceil(empty.intrinsicContentSize.height) : min(280, available, ceil(contentHeight))
    }

    override func layout() {
      super.layout()
      let e = empty.intrinsicContentSize
      empty.frame = CGRect(x: -2, y: 0, width: bounds.width + 4, height: e.height)
      scroll.frame = bounds
      var y: CGFloat = 0
      for row in rows {
        y += row.gap
        let s = row.button.intrinsicContentSize
        row.button.frame = CGRect(x: row.indent, y: y, width: min(s.width, bounds.width - row.indent), height: s.height)
        y += s.height
      }
      column.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(y, bounds.height))
    }
  }
}
