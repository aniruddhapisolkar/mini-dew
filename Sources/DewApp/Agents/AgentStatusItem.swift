import AppKit
import DewCore

/// The agents active lately, with Stop (Control/AgentStatusItem.swift's `AgentStatusItem`, its panel in AppKit): an item
/// in the menu bar while an agent has acted lately, is stopped, or has a question open; its popover is `AgentsPanel`.
@MainActor
final class AgentStatusItem: NSObject {
  static let shared = AgentStatusItem()
  private var item: NSStatusItem?
  private var popover: DewPopover?
  private var installed = false

  func install() {
    guard !installed, !AppActivation.neverActivates else { return }
    installed = true
    AgentPresence.shared.onChange = { [weak self] in self?.update() }
  }

  func update() {
    let presence = AgentPresence.shared
    let listed = presence.listed
    guard !listed.isEmpty else {
      popover?.close()
      if let item { NSStatusBar.system.removeStatusItem(item) }
      item = nil
      return
    }
    let item = self.item ?? makeItem()
    let asking = !presence.questions.isEmpty
    let symbol = asking ? "hand.raised.fill" : presence.stopped.isEmpty ? "cursorarrow.rays" : "pause.circle"
    item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Agents in Dew")
    let running = listed.filter { $0.running > 0 }.count
    item.button?.title = running > 1 ? " \(running)" : ""
    item.button?.imagePosition = .imageLeading
  }

  private func makeItem() -> NSStatusItem {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.button?.target = self
    item.button?.action = #selector(toggle)
    item.button?.toolTip = "Agents in Dew"
    self.item = item
    return item
  }

  @objc private func toggle() {
    if let popover, popover.isShown { popover.close(); return }
    guard let button = item?.button else { return }
    let popover = self.popover ?? DewPopover()
    popover.behavior = .transient
    let controller = NSViewController()
    let panel = AgentsPanel()
    // The frame's frost behind the panel, in our glass's popover. No theme (`app: nil`): the window's background color
    // at the plain glass fill, not the app's theme.
    controller.view = DewPopoverFallbackFill(panel, app: nil)
    controller.preferredContentSize = panel.fittingSize
    panel.sized = { [weak controller, weak popover] size in
      controller?.preferredContentSize = size
      popover?.contentSize = size
    }
    popover.contentViewController = controller
    // The person's click on the menu-bar icon, over whatever app is in front: it takes the keyboard.
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY, personAsked: true)
    self.popover = popover
  }
}

/// `AgentsPanel`: "Agents" (13 pt semibold), each agent's row (its color, name, what it's doing, Show for a question,
/// Stop or Resume) with dividers 34 pt in, then a divider and the line about Stop (11 pt, secondary); 320 wide.
@MainActor
final class AgentsPanel: NSView {
  private let header = Label(labelWithString: "Agents")
  private let empty = Label(labelWithString: "No agent has used Dew lately.")
  private let footer = WrapLabel(wrappingLabelWithString: "Stop refuses an agent's commands until you resume it here.")
  private var rows: [NSView] = []
  private var lines: [CALayer] = []
  private var observation: StateObservation?
  var sized: ((NSSize) -> Void)?

  init() {
    super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
    wantsLayer = true
    DewType.track(header, 13, weight: .semibold)
    DewType.track(empty, 12)
    empty.textColor = .secondaryLabelColor
    DewType.track(footer, 11)
    footer.textColor = .secondaryLabelColor
    for v in [header, empty, footer] { addSubview(v) }
    setAccessibilityIdentifier("agents.panel")
    ViewAnchors.tag(self, "agents.panel")
    observation = StateObservation(read: {
      let presence = AgentPresence.shared
      _ = presence.listed.map { "\($0.key)\($0.running)\($0.label)" }
      _ = presence.stopped
      _ = presence.questions.count
      _ = presence.marks.count
      _ = presence.clock
    }, changed: { [weak self] _ in self?.rebuild() })
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// `AgentsPanel`'s id, `agents.panel`, is on a container that isn't an element: each element in it carries the id
  /// (`AccessibilityFixes.identified`).
  override func accessibilityChildren() -> [Any]? {
    AccessibilityFixes.identified(accessibilityIdentifier(), super.accessibilityChildren() ?? [])
  }

  override var isFlipped: Bool { true }

  private func rebuild() {
    rows.forEach { $0.removeFromSuperview() }
    lines.forEach { $0.removeFromSuperlayer() }
    rows = AgentPresence.shared.listed.map { AgentsPanelRow(agent: $0) }
    rows.forEach(addSubview)
    let size = fittingSize
    setFrameSize(size)
    needsLayout = true
    sized?(size)
  }

  private var footerHeight: CGFloat { ceil(footer.sizeThatFits(NSSize(width: CGFloat(292), height: .greatestFiniteMagnitude)).height) }

  override var fittingSize: NSSize {
    var h: CGFloat = 12 + ceil(header.intrinsicContentSize.height) + 8
    if rows.isEmpty { h += ceil(empty.intrinsicContentSize.height) + 12 }
    h += rows.reduce(0) { $0 + $1.fittingSize.height } + CGFloat(max(0, rows.count - 1))
    h += 4 + 1 + 9 + footerHeight + 9
    return NSSize(width: 320, height: h)
  }

  private func line(y: CGFloat, from x: CGFloat) {
    let l = StillLayer()
    l.backgroundColor = NSColor.separatorColor.cgColor(in: effectiveAppearance)
    l.frame = CGRect(x: x, y: y, width: bounds.width - x, height: 1 / max(1, window?.backingScaleFactor ?? 2))
    layer?.addSublayer(l)
    lines.append(l)
  }

  override func layout() {
    super.layout()
    lines.forEach { $0.removeFromSuperlayer() }
    lines = []
    var y: CGFloat = 12
    let hh = ceil(header.intrinsicContentSize.height)
    header.frame = CGRect(x: 14 - 2, y: y, width: header.intrinsicContentSize.width, height: hh)
    y += hh + 8
    empty.isHidden = !rows.isEmpty
    if rows.isEmpty {
      let eh = ceil(empty.intrinsicContentSize.height)
      empty.frame = CGRect(x: 14 - 2, y: y, width: bounds.width - 24, height: eh)
      y += eh + 12
    }
    for (i, row) in rows.enumerated() {
      let h = row.fittingSize.height
      row.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
      y += h
      if i < rows.count - 1 { line(y: y, from: 34); y += 1 }
    }
    y += 4
    line(y: y, from: 0)
    y += 1 + 9
    footer.frame = CGRect(x: 14 - 2, y: y, width: CGFloat(296), height: footerHeight)
  }
}

/// `AgentsPanelRow`: a 9 pt dot in the agent's color (gray when stopped), its name (12.5 pt medium) over what it's doing
/// (11 pt, secondary; red when stopped, two lines at most), then Show for a question and Stop or Resume (small).
@MainActor
final class AgentsPanelRow: NSView {
  private let agent: AgentPresence.Agent
  private let dot = StillLayer()
  private let name = Label(labelWithString: "")
  private let status = WrapLabel(wrappingLabelWithString: "")
  private var buttons: [NSButton] = []
  /// Whether it's stopped and what it's doing, read once as the row is made (the panel makes its rows again whenever
  /// AgentPresence changes): what the row lays out from.
  private var shownStopped = false
  private var shownStatus = ""

  private var presence: AgentPresence { AgentPresence.shared }
  private var isStopped: Bool { presence.isStopped([agent.key]) }
  private var question: AgentPresence.Question? { presence.questions.values.first { $0.key == agent.key } }

  init(agent: AgentPresence.Agent) {
    self.agent = agent
    super.init(frame: .zero)
    shownStopped = isStopped
    shownStatus = statusText
    wantsLayer = true
    dot.cornerRadius = 4.5
    layer?.addSublayer(dot)
    DewType.track(name, 12.5, weight: .medium)
    name.lineBreakMode = .byTruncatingTail
    name.stringValue = agent.label
    DewType.track(status, 11)
    status.maximumNumberOfLines = 2
    status.lineBreakMode = .byTruncatingTail
    addSubview(name)
    addSubview(status)
    if let question, !isStopped { buttons.append(button("Show", id: "agents.show") { [presence] in presence.showPage?(question.tabID) }) }
    if isStopped {
      let b = button("Resume", id: "agents.resume") { [presence, key = agent.key] in presence.resume(key) }
      ViewAnchors.tag(b, "agents.resume.\(agent.key)")
      buttons.append(b)
    } else {
      let b = button("Stop", id: "agents.stop") { [presence, key = agent.key] in presence.stop(key) }
      ViewAnchors.tag(b, "agents.stop.\(agent.key)")
      buttons.append(b)
    }
    buttons.forEach(addSubview)
    ViewAnchors.tag(self, "agents.row.\(agent.key)")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private final class Target: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
  }
  private var targets: [Target] = []

  private func button(_ title: String, id: String, action: @escaping @MainActor () -> Void) -> NSButton {
    let target = Target { MainActor.assumeIsolated { action() } }
    targets.append(target)
    let b = NSButton(title: title, target: target, action: #selector(Target.fire))
    b.bezelStyle = .push
    b.controlSize = .small
    DewType.track(b, NSFont.systemFontSize(for: .small))
    AccessibilityFixes.setIdentifier(id, on: b)
    return b
  }

  private var statusText: String {
    if isStopped { return "Stopped" }
    if let question { return "Asks: \(question.message)" }
    if agent.running > 0 {
      let keys = presence.related(agent.key)
      let pages = presence.marks.values.filter { keys.contains($0.key) && $0.running > 0 }.count
      return pages > 0 ? "Acting on \(pages == 1 ? "a page" : "\(pages) pages") now" : "Working now"
    }
    let now = max(presence.clock, Date())
    guard now.timeIntervalSince(agent.lastActive) >= 60 else { return "Active just now" }
    return "Active " + RelativeDateTimeFormatter().localizedString(for: agent.lastActive, relativeTo: now)
  }

  private var textWidth: CGFloat {
    let buttonsWidth = buttons.reduce(0) { $0 + $1.fittingSize.width } + CGFloat(buttons.count) * 10
    return max(0, 320 - 10 - 4 - 9 - 10 - 8 - buttonsWidth - 10)
  }

  override var fittingSize: NSSize {
    status.stringValue = shownStatus
    let nh = ceil(name.intrinsicContentSize.height)
    let sh = ceil(status.sizeThatFits(NSSize(width: textWidth + 4, height: .greatestFiniteMagnitude)).height)
    let bh = buttons.map { $0.fittingSize.height }.max() ?? 0
    return NSSize(width: 320, height: max(nh + 2 + sh, bh, 9) + 16)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    status.stringValue = shownStatus
    dot.backgroundColor = shownStopped ? NSColor.secondaryLabelColor.opacity(0.5).cgColor(in: appearance)
      : AgentPageColor.of(agent.key, agent.color, else: .controlAccentColor).cgColor
    status.textColor = shownStopped ? .alertRed : .secondaryLabelColor
    let mid = bounds.height / 2
    dot.frame = CGRect(x: 10 + 4, y: mid - 4.5, width: 9, height: 9)
    let x: CGFloat = 10 + 4 + 9 + 10
    let nh = ceil(name.intrinsicContentSize.height)
    let sh = ceil(status.sizeThatFits(NSSize(width: textWidth + 4, height: .greatestFiniteMagnitude)).height)
    let top = mid - (nh + 2 + sh) / 2
    name.frame = CGRect(x: x - 2, y: top, width: textWidth + 4, height: nh)
    status.frame = CGRect(x: x - 2, y: top + nh + 2, width: textWidth + 4, height: sh)
    var right = bounds.width - 10
    for b in buttons.reversed() {
      let s = b.fittingSize
      right -= s.width
      b.frame = CGRect(x: right, y: mid - s.height / 2, width: s.width, height: s.height)
      right -= 10
    }
  }
}
