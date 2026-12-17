import AppKit
import DewCore

/// A row of removable chips under a title (`NeverTranslateRow`, `HindsightSkippedSitesRow`), in the row's insets: the title
/// over its subtitle, then 8 pt down the chips 6 pt apart, each its words (11 pt) and ✕ (9 pt bold, secondary) 4 pt
/// apart, 8 × 3 pt in, a capsule of the primary at 8 %.
@MainActor
final class ChipsRow: NSView {
  struct Chip {
    var title: String
    var removeLabel: String
    var remove: () -> Void
  }

  private let title = Label(labelWithString: "")
  private let subtitle = WrapLabel(wrappingLabelWithString: "")
  private var chips: [(view: ChipView, chip: Chip)] = []

  init(title: String, subtitle: String?, chips: [Chip], id: String) {
    super.init(frame: .zero)
    self.title.stringValue = title
    self.title.font = Settings.titleFont
    self.title.textColor = .labelColor
    self.subtitle.stringValue = subtitle ?? ""
    self.subtitle.font = Settings.subtitleFont
    self.subtitle.textColor = Settings.secondaryText
    self.subtitle.isHidden = (subtitle ?? "").isEmpty
    addSubview(self.title)
    addSubview(self.subtitle)
    for chip in chips {
      let view = ChipView(chip: chip)
      addSubview(view)
      self.chips.append((view, chip))
    }
    ViewAnchors.tag(self, id)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func subtitleHeight(_ inner: CGFloat) -> CGFloat {
    subtitle.isHidden ? 0 : 3 + ceil(subtitle.sizeThatFits(NSSize(width: inner + 4, height: .greatestFiniteMagnitude)).height)
  }

  func height(width: CGFloat) -> CGFloat {
    var h = 10 + ceil(title.intrinsicContentSize.height) + subtitleHeight(width - 28)
    if let first = chips.first { h += 8 + first.view.size.height }
    return max(40, h + 10)
  }

  override func layout() {
    super.layout()
    let inner = bounds.width - 28
    var y: CGFloat = 10
    let t = title.intrinsicContentSize
    title.frame = CGRect(x: 14 - 2, y: y, width: t.width, height: ceil(t.height))
    y += ceil(t.height)
    if !subtitle.isHidden {
      let sh = subtitleHeight(inner)
      subtitle.frame = CGRect(x: 14 - 2, y: y + 3, width: inner + 4, height: sh - 3)
      y += sh
    }
    guard !chips.isEmpty else { return }
    y += 8
    var x: CGFloat = 14
    for (view, _) in chips {
      let s = view.size
      view.frame = CGRect(x: x, y: y, width: s.width, height: s.height)
      x += s.width + 6
    }
  }

  final class ChipView: NSView {
    /// Takes the first click into a window that isn't key (`StandardButton`'s note).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private let chip: Chip
    private let label = Label(labelWithString: "")
    private let cross = StillLayer()
    private let crossHit = NSView()

    init(chip: Chip) {
      self.chip = chip
      super.init(frame: .zero)
      wantsLayer = true
      label.stringValue = chip.title
      label.font = Settings.subtitleFont
      label.textColor = .labelColor
      addSubview(label)
      layer?.addSublayer(cross)
      crossHit.setAccessibilityElement(true)
      crossHit.setAccessibilityRole(.button)
      crossHit.setAccessibilityLabel(chip.removeLabel)
      addSubview(crossHit)
      Pointer.button(crossHit)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var crossImage: SymbolImages.Rendered? {
      SymbolImages.image("xmark", pointSize: 9, weight: .bold, color: .secondaryLabelColor, appearance: effectiveAppearance,
                        scale: window?.backingScaleFactor ?? 2)
    }

    var size: CGSize {
      let s = label.intrinsicContentSize
      let c = crossImage?.size ?? .zero
      return CGSize(width: 8 + (s.width - 4) + 4 + c.width + 8, height: 3 + max(ceil(s.height), c.height) + 3)
    }

    override func layout() {
      super.layout()
      layer?.cornerRadius = bounds.height / 2
      layer?.backgroundColor = NSColor.labelColor.opacity(0.08).cgColor(in: effectiveAppearance)
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: 8 - 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
      if let image = crossImage {
        cross.contents = image.image
        cross.contentsScale = image.scale
        cross.frame = CGRect(x: label.frame.maxX - 2 + 4, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
        crossHit.frame = cross.frame.insetBy(dx: -3, dy: -3)
      }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
      let p = convert(point, from: superview)
      return crossHit.frame.contains(p) ? self : nil
    }

    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if crossHit.frame.contains(convert(event.locationInWindow, from: nil)) { chip.remove() }
    }
  }
}

/// What Hindsight's group keeps between its page's builds (the views' `@State`): its count, and its sheet while open.
@MainActor
final class HindsightSettingsState {
  var usage: (pages: Int, bytes: Int)?
  var hindsightOn: Bool?
  /// Sites you skip, a hand-made row kept across the sheet's builds (`KeptSettingsRow`).
  let skippedSitesRow = KeptSettingsRow()
  /// Hindsight's sheet while it's open: the page's changes build it again too.
  weak var sheetPage: SettingsPage?
}

/// Hindsight's group (`HindsightPreferencesGroup`) and its sheet: in Settings › AI, or in a build without AI in
/// Settings › Advanced (`PreferencesCategory.hindsightHost`).
@MainActor
enum HindsightSettings {
  /// Keep pages for's line (a shorter time asks first, then deletes the older text).
  static let keepLine = "Picking a shorter time asks before deleting older text."
  static let keepChoices: [(months: Int?, title: String)] = [(3, "3 months"), (6, "6 months"), (nil, "A year"), (24, "2 years"), (0, "Always")]
  static let kinds: [(kind: HindsightCategory, title: String, subtitle: String)] = [
    (.mail, "Keep mail", "Gmail, Outlook, iCloud Mail and other webmail."),
    (.chat, "Keep chat", "Slack, Discord, WhatsApp, Messenger, Teams and other chats."),
    (.banking, "Keep banking", "Banks, cards, brokerages and payments."),
    (.health, "Keep health", "Patient portals, lab results and health records."),
  ]

  /// "Nothing is kept until you resume.", "… until tomorrow.", "… until 4:30 PM."
  static func pausedText(_ until: Date, calendar: Calendar = .current) -> String {
    if until == .distantFuture { return "Nothing is kept until you resume." }
    if calendar.isDateInTomorrow(until), until == calendar.startOfDay(for: until) { return "Nothing is kept until tomorrow." }
    if !calendar.isDateInToday(until) { return "Nothing is kept until \(until.formatted(date: .abbreviated, time: .shortened))." }
    return "Nothing is kept until \(until.formatted(date: .omitted, time: .shortened))."
  }

  /// The question on the window as a sheet, its action destructive, then Cancel: an NSAlert sheet (`beginSheetModal`:
  /// the app icon, the title in bold, the message, the buttons).
  static func confirm(_ title: String, message: String, action: String, in view: NSView?, perform: @escaping () -> Void) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: action).hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel")
    if let window = view?.window {
      alert.beginSheetModal(for: window) { response in
        MainActor.assumeIsolated { if response == .alertFirstButtonReturn { perform() } }
      }
    } else if alert.runModal() == .alertFirstButtonReturn {
      perform()
    }
  }

  static func pages(_ n: Int) -> String { "\(n) \(n == 1 ? "page" : "pages")" }

  /// The Hindsight sheet's and the page's shared refresh: the usage counted again, then both built again.
  private static func refresh(_ hindsight: any HindsightControlling, state: HindsightSettingsState, pages: [SettingsPage?]) {
    Task { @MainActor in
      state.usage = await hindsight.usage()
      for page in pages { page?.reload() }
    }
  }

  /// Under Hindsight on the page: where it's kept, and with Dew Agent what of it reaches the model.
  static var footer: String {
    AppExtras.isPresent ? "Page text stays on this Mac. Only the passages Dew Agent uses go to its AI model."
      : "Page text stays on this Mac."
  }

  /// "1,204 pages · 38 MB", "Nothing kept yet.", "Counting…" (while it counts).
  static func usageLine(_ usage: (pages: Int, bytes: Int)?) -> String {
    guard let usage else { return "Counting…" }
    if usage.pages == 0 { return "Nothing kept yet." }
    return "\(pages(usage.pages)) · \(ByteCountFormatter.string(fromByteCount: Int64(usage.bytes), countStyle: .file))"
  }

  /// Hindsight's group (`HindsightPreferencesGroup`), in AI or Advanced: its switch, its line saying what it does, on or off (the
  /// usage is the sheet's first row), Manage while it's on (its sheet), then only what asks for action:
  /// paused, its key out of reach, locked pages.
  static func group(_ hindsight: any HindsightControlling, app: AppState, env: CommandEnvironment, state: HindsightSettingsState,
                    page: @escaping () -> SettingsPage?) -> Settings.Group {
    let settings = hindsight.preferences.settings
    func refresh() { Self.refresh(hindsight, state: state, pages: [page(), state.sheetPage]) }
    // `.task(id: settings.isOn)`.
    if state.hindsightOn != settings.isOn {
      state.hindsightOn = settings.isOn
      refresh()
    }
    var row = Settings.Row(title: "Hindsight",
                           subtitle: "Keeps the text of pages you read so you can search it in \(ShortcutSentences.history(keys: app.glyphs(.lazySearchHistory))).",
                           control: .toggle(id: "Hindsight", disabled: false, disabledValue: false, get: { settings.isOn }, set: { on in
                             if on {
                               hindsight.turnOn()
                               refresh()
                             } else {
                               Task { @MainActor in
                                 let n = await hindsight.usage().pages
                                 if n == 0 {
                                   await hindsight.turnOff()
                                   refresh()
                                 } else {
                                   confirm("Turn off Hindsight?", message: "Dew deletes the text of \(pages(n)) it kept. History stays.",
                                           action: "Turn off and delete", in: page()) {
                                     Task { @MainActor in await hindsight.turnOff(); refresh() }
                                   }
                                   page()?.reload()
                                 }
                               }
                             }
                           })).tagged(app: app, frame: "preferences.hindsight.switch")
    if settings.isOn {
      row.sideButton = .init(title: "Manage", id: "hindsight.manage") {
        PreferencesView.sheets(for: env)?.present(sheet: sheet(hindsight, app: app, state: state, page: page))
      }
    }
    var rows = [row]
    if settings.isOn, let until = settings.pausedUntil, settings.isPaused() {
      rows.append(Settings.Row(title: "Paused", subtitle: pausedText(until),
                               control: .button(title: "Resume", prominent: false, id: "hindsight.resume") { hindsight.pause(until: nil) }))
    }
    if settings.isOn, let problem = hindsight.status.keyProblem {
      rows.append(Settings.Row(title: "Can't reach its key", subtitle: problem == .refused
                                 ? "The Keychain didn't give Hindsight's key, so nothing is kept for now."
                                 : "The Keychain didn't give Hindsight's key, so nothing is kept for now. Dew tries again when you come back.",
                               control: .button(title: "Try again", prominent: false, id: "hindsight.retryKey") { hindsight.retryKey() })
                .tagged(app: app, frame: "preferences.hindsight.keyUnreachable"))
    }
    let locked = hindsight.status.lockedCopies
    if let newest = locked.last {
      let bytes = locked.reduce(0) { $0 + $1.bytes }
      rows.append(Settings.Row(title: "Locked pages",
                               subtitle: "Hindsight couldn't unlock what it kept before \(newest.day.formatted(date: .abbreviated, time: .omitted)). "
                                 + "It stays unreadable until you delete it.",
                               control: .button(title: "Delete", prominent: false, id: "hindsight.deleteLocked") {
                                 confirm("Delete the locked pages?",
                                         message: "Dew deletes the copy it couldn't unlock (\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))). History stays.",
                                         action: "Delete", in: page()) {
                                   hindsight.deleteLockedCopies()
                                   refresh()
                                 }
                               }).tagged(app: app, frame: "preferences.hindsight.locked"))
    }
    // "History", not "Hindsight" over a row of that name (design rule W4): it's where its search is.
    return Settings.Group(title: "History", footer: footer, rows: rows)
  }

  /// Hindsight's sheet (Manage on its row), in the order that reads: first what it holds (Saved pages,
  /// with Delete all), how long it keeps pages and Export, so they never scroll out of sight; then the kinds skipped
  /// unless switched on ("Keep mail"…), with what's never kept as their footer; then the sites you skip, with how to add
  /// one as the footer. Its questions are asked on the sheet's window.
  static func sheet(_ hindsight: any HindsightControlling, app: AppState, state: HindsightSettingsState,
                    page: @escaping () -> SettingsPage?) -> SettingsSheet {
    weak var sheetPage: SettingsPage?
    func refresh() { Self.refresh(hindsight, state: state, pages: [page(), sheetPage]) }
    let content = SettingsPage(app: app, id: "hindsight") {
      // Read on every build: the settings are a value, and a change builds the page again.
      let settings = hindsight.preferences.settings
      guard settings.isOn else { return [] }
      let saved = Settings.Row(title: "Saved pages", subtitle: usageLine(state.usage),
                               control: .button(title: "Delete all", prominent: false, id: "hindsight.deleteEverything") {
                                 Task { @MainActor in
                                   let n = await hindsight.usage().pages
                                   confirm("Delete everything Hindsight kept?",
                                           message: "Dew deletes the text of \(pages(n)). History stays, and Hindsight keeps pages you read from now on.",
                                           action: "Delete all", in: sheetPage) {
                                     Task { @MainActor in await hindsight.deleteEverything(); refresh() }
                                   }
                                 }
                               }).tagged(app: app, frame: "preferences.hindsight.usage")
      let keep = Settings.Row(title: "Keep pages for", subtitle: Self.keepLine,
                              control: .picker(id: "Hindsight keep", titles: keepChoices.map(\.title),
                                               selected: { keepChoices.firstIndex { $0.months == settings.keepMonths } ?? 2 },
                                               pick: { index in
                                                 let months = keepChoices[index].months
                                                 Task { @MainActor in
                                                   let deletes = await hindsight.wouldDelete(keepMonths: months)
                                                   if deletes == 0 {
                                                     hindsight.setKeepMonths(months)
                                                   } else {
                                                     confirm("Delete older pages?", message: "Dew deletes the text of \(pages(deletes)) read before then. History stays.",
                                                             action: "Delete them", in: sheetPage) {
                                                       hindsight.setKeepMonths(months)
                                                       Task { @MainActor in
                                                         try? await Task.sleep(nanoseconds: 300_000_000)
                                                         state.usage = await hindsight.usage()
                                                         sheetPage?.reload()
                                                         page()?.reload()
                                                       }
                                                     }
                                                   }
                                                   sheetPage?.reload()
                                                 }
                                               }))
      let kinds = kinds.map { item in
        // What reaches Dew Agent of them is the page's Hindsight footer (`HindsightExtras.keptNote`), said once.
        Settings.Row(title: item.title, subtitle: item.subtitle,
                     control: .toggle(id: "Hindsight \(item.kind.rawValue)", disabled: false, disabledValue: false,
                                      get: { settings.alsoKeep.contains(item.kind) }, set: { hindsight.setAlsoKeep(item.kind, $0) }))
      }
      let sites = settings.excludedSites.sorted()
      let skipped = state.skippedSitesRow.show(sites) {
        ChipsRow(title: "Sites you skip",
                 subtitle: sites.isEmpty ? "None yet." : nil,
                 chips: sites.map { site in ChipsRow.Chip(title: site, removeLabel: "Keep \(site) again") { hindsight.include(site: site) } },
                 id: "preferences.hindsight.skippedSites")
      } height: { $0.height(width: $1) }
      let export = Settings.Row(title: "Export as Markdown", subtitle: "One file per page.",
                                control: .button(title: "Export", prominent: false, id: "hindsight.export") { hindsight.exportMarkdown() })
      return [Settings.Group(title: nil, footer: nil, rows: [saved, keep, export]),
              Settings.Group(title: "Skipped by default",
                             footer: "Never kept: private pages, incognito workspaces, pages with a password or card field, and pages agents browse.",
                             rows: kinds),
              Settings.Group(title: nil, footer: "To skip a site, open it and use “Don't keep this site in Hindsight”.",
                             rows: [Settings.Row(title: "Sites you skip", custom: { width in (skipped, skipped.height(width: width)) }, customIsLive: true)])]
    }
    sheetPage = content
    state.sheetPage = content
    // Saved pages' count, when its page hasn't counted yet (opened from search or a guide before the page built).
    if state.usage == nil { refresh() }
    var sheet = SettingsSheet(id: AISettingsSheets.hindsight, kind: .panel(title: "Hindsight", content: content, footer: nil),
                              onClose: { [weak state] in state?.sheetPage = nil })
    sheet.subtitle = "Dew keeps a page's text on this Mac after you read it for 10 seconds."
    return sheet.sized(to: content)
  }
}
