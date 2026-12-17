import AppKit
import DewCore

// "Share usage stats" in Setup (`SetupUsageStatsTick` and `UsageStatsColumn`): the tick
// on the default browser's step, and What Dew shares in its column.

/// The tick (an 18 pt box, 9 pt, "Share usage stats" at 13 pt; a plain button, VoiceOver hears On or Off), then "See
/// what’s shared" at the row's end (a callout's link: 12 pt semibold in the app's accent).
@MainActor
final class SetupUsageStatsTick: SetupBox {
  static var height: CGFloat { DewType.height(18) }

  private let tick: SetupUsageStatsTickButton
  private let see: SetupTextButton

  init(system: OnboardingSystem) {
    tick = SetupUsageStatsTickButton(on: system.shareUsageStats) { [weak system] in system?.shareUsageStats.toggle() }
    see = SetupTextButton(title: "See what’s shared") { [weak system] in system?.showUsageStats() }
    see.guardsRepeatClick = true
    super.init(frame: .zero)
    addSubview(tick)
    addSubview(see)
    ViewAnchors.tag(tick, "setup.usageStats")
    ViewAnchors.tag(see, "setup.usageStats.see")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(on: Bool) { tick.on = on }

  override func height(width: CGFloat) -> CGFloat { Self.height }

  override func layout() {
    super.layout()
    // On the callout's columns under it: the tick over its disc (10 pt in), the link to its text's end (12 pt in).
    let ts = tick.intrinsicContentSize, ss = see.intrinsicContentSize
    tick.frame = CGRect(x: 10, y: (bounds.height - ts.height) / 2, width: min(ts.width, max(0, bounds.width - 22)), height: ts.height)
    see.frame = CGRect(x: bounds.width - 12 - ss.width, y: (bounds.height - ss.height) / 2, width: ss.width, height: ss.height)
  }
}

/// The tick itself, as the welcome card's Keep Dew in the Dock.
@MainActor
private final class SetupUsageStatsTickButton: SetupButton {
  var on: Bool { didSet { checkbox.on = on; setAccessibilityValue(on ? "On" : "Off") } }
  private let checkbox: SetupCheckbox
  private let label = SetupText.line("Share usage stats", size: 13)

  init(on: Bool, action: @escaping () -> Void) {
    self.on = on
    checkbox = SetupCheckbox(on: on, size: 18)
    super.init(press: .plain, action: action)
    addSubview(checkbox)
    addSubview(label)
    setAccessibilityLabel("Share usage stats")
    setAccessibilityValue(on ? "On" : "Off")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var intrinsicContentSize: NSSize { NSSize(width: 18 + 9 + SetupText.size(label).width, height: max(18, SetupText.size(label).height)) }

  override func layout() {
    super.layout()
    checkbox.frame = CGRect(x: 0, y: (bounds.height - 18) / 2, width: 18, height: 18)
    label.textColor = .labelColor
    let s = SetupText.size(label)
    SetupText.place(label, x: 27, y: (bounds.height - s.height) / 2, width: s.width)
  }
}

/// What Dew shares: the switch as the AI step's (48 pt), "What’s sent" 16 pt under it and `AnalyticsDisclosure.sent` as
/// the import's 25 pt rows on the list's well (dimmed to 45 % while off, ease-in-out 0.2 s at the app's length), then
/// what's never sent 10 pt under it (11.5 pt gray, wrapping). Done, or the chevron, goes back to the step.
@MainActor
final class UsageStatsColumn: SetupPageColumn {
  private let toggle: SetupSettingRow
  private let list = SetupBox()
  private var shownOn: Bool?

  init(app: AppState, system: OnboardingSystem) {
    toggle = SetupSettingRow(id: "setup.usageStats.switch", title: "Share usage stats", state: Self.state(system)) { [weak system] in
      system?.shareUsageStats.toggle()
    }
    let primary = SetupPrimaryButton(title: "Done", id: "setup.usageStats.done") { [weak system] in system?.closeUsageStats() }
    super.init(app: app, system: system, title: "What Dew shares", subtitle: "", primary: primary)
    let groups = AnalyticsDisclosure.sent
    let rows = groups.enumerated().map { k, group in SetupUsageStatsRow(group, last: k == groups.count - 1) }
    let well = SetupListWell()
    list.addSubview(well)
    for row in rows { list.addSubview(row) }
    ViewAnchors.tag(list, "setup.usageStats.list")
    let label = SetupSectionLabel("What’s sent")
    let never = SetupText.wrapping(AnalyticsDisclosure.neverSent, size: SetupRowDetail.size, color: .secondaryLabelColor)
    let toggle = self.toggle, list = self.list
    let stack = SetupStack(parts: [toggle, label, list, never]) { width in
      var out: [(NSView, CGRect)] = [(toggle, CGRect(x: 0, y: 0, width: width, height: SetupMetrics.settingRowHeight))]
      var y: CGFloat = SetupMetrics.settingRowHeight + 16
      let lh = label.height(width: width)
      out.append((label, CGRect(x: 0, y: y, width: width, height: lh)))
      y += lh
      // 2 pt above and below the rows.
      let lih = CGFloat(rows.count) * SetupMetrics.listRowHeight + 4
      well.frame = CGRect(x: 0, y: 0, width: width, height: lih)
      for (k, row) in rows.enumerated() { row.frame = CGRect(x: 0, y: 2 + CGFloat(k) * SetupMetrics.listRowHeight, width: width, height: SetupMetrics.listRowHeight) }
      out.append((list, CGRect(x: 0, y: y, width: width, height: lih)))
      y += lih + 10
      never.textColor = .secondaryLabelColor
      let nh = SetupText.height(never, width: width)
      out.append((never, CGRect(x: -2, y: y, width: width + 4, height: nh)))
      return (out, y + nh)
    }
    setContent(stack, animation: nil)
    start()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The switch's row: the chart in the accent while on (the rows' one icon style), no line under the name.
  private static func state(_ system: OnboardingSystem) -> SetupSettingRow.State {
    let on = system.shareUsageStats
    return .init(detail: "", toggle: on, symbol: "chart.bar", symbolColor: on ? .accentMain : .secondaryLabelColor)
  }

  override func readState() {
    super.readState()
    _ = system.shareUsageStats
  }

  override func refresh(animation: Animation?) {
    super.refresh(animation: animation)
    toggle.update(Self.state(system), animation: animation)
    let on = system.shareUsageStats
    guard on != shownOn, let layer = list.layer else { return }
    // The list dims to 45 % while off, eased over 0.2 s; at once the first time.
    let animated = shownOn != nil
    shownOn = on
    LayerMotion.set(layer, "opacity", to: on ? 1 : 0.45, animation: animated ? Motion.scaled(.easeInOut(duration: 0.2)) : nil, gated: false)
  }
}

/// One group of what's sent, as the import's rows: its symbol (13 pt medium gray in 18 pt), 9 pt, its name (12.5 pt
/// semibold, never cut), what it is at the end (11 pt gray), 10 pt in; a hairline under it from the text's edge; read as one.
@MainActor
private final class SetupUsageStatsRow: SetupDecor {
  private let icon: SetupSymbol
  private let titleLabel: NSTextField
  private let detailLabel: NSTextField
  private let divider = SetupLayers.quiet(StillLayer())
  private let last: Bool

  init(_ group: AnalyticsDisclosure.Group, last: Bool) {
    self.last = last
    icon = SetupSymbol(group.symbol, pointSize: 13, weight: .medium, color: .secondaryLabelColor, frameWidth: 18)
    titleLabel = SetupText.line(group.title, size: 12.5, weight: .semibold)
    detailLabel = SetupText.line(group.detail, size: 11, color: .secondaryLabelColor)
    super.init(frame: .zero)
    addSubview(icon)
    addSubview(titleLabel)
    addSubview(detailLabel)
    layer?.addSublayer(divider)
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel("\(group.title), \(group.detail)")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    let h = bounds.height
    icon.color = .secondaryLabelColor
    icon.frame = CGRect(x: 10, y: (h - 18) / 2, width: 18, height: 18)
    titleLabel.textColor = .labelColor
    detailLabel.textColor = .secondaryLabelColor
    let ts = SetupText.size(titleLabel), ds = SetupText.size(detailLabel)
    let x: CGFloat = 10 + 18 + 9
    let trailing = bounds.width - 10
    // The name first, never cut; what it is in what's left.
    let titleW = min(ts.width, max(0, trailing - x))
    let detailW = min(ds.width, max(0, trailing - x - titleW - 4))
    SetupText.place(detailLabel, x: trailing - detailW, y: (h - ds.height) / 2, width: detailW)
    SetupText.place(titleLabel, x: x, y: (h - ts.height) / 2, width: titleW)
    divider.isHidden = last
    divider.frame = CGRect(x: 37, y: h - 0.5, width: max(0, bounds.width - 37), height: 0.5)
    divider.backgroundColor = NSColor.labelColor.opacity(0.06).cgColor(in: effectiveAppearance)
  }
}

/// What Dew shares over Settings: Share usage stats' ⓘ opens
/// it; what's sent as a group of rows (each a sentence), what never is as the group's footer.
@MainActor
enum UsageStatsSheet {
  static func sheet(app: AppState) -> SettingsSheet {
    let page = SettingsPage(app: app, id: "usageStats") {
      [Settings.Group(title: nil, footer: AnalyticsDisclosure.neverSent,
                          rows: AnalyticsDisclosure.sent.map { Settings.Row(title: $0.title, subtitle: $0.sentence) })]
    }
    var sheet = SettingsSheet(id: "usageStats", kind: .panel(title: "What Dew shares", content: page, footer: nil))
    sheet.subtitle = AnalyticsDisclosure.sheetSubtitle
    return sheet
  }
}
