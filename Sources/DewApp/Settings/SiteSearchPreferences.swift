import AppKit
import DewCore

/// Settings › General › Site Search: "‹ General", 8 pt, then the page (`SettingsPage`, the fixed page height, its last
/// 24 pt fading). "Your keywords": the person's own, each edited in place (its keyword, its address, saved on ↩ or when
/// the field loses focus; ✕ removes it), then a row that adds one; its footer. "Built in": a field that finds a
/// built-in keyword by name or keyword (and "Turn all on" after it while any is turned off), and its footer; then the
/// built-in keywords it finds, in groups ("Popular", then `SiteSearch.categories`: `SiteSearch.settingsGroups`), each
/// with a switch that turns it off or on (`CommandSettings.siteSearchOff`). One turned off, or replaced by one of theirs
/// (which both rows say, and which has no switch), is in the secondary ink. The keyword column (`keywordWidth`) is the
/// same in both, so names and addresses line up.
///
/// In a sheet over Settings (`back` nil: sub-views are sheets) it's laid out as a sheet instead (`SheetBody`): your
/// keywords, scrolling past 150 pt, the add row and the footer; then "Built in" as one card filling the rest of the
/// sheet, the compact find field at its top and the groups scrolling inside it.
@MainActor
final class SiteSearchPreferences: NSView {
  /// The keyword column: as wide as the longest built-in keyword's chip, at least 76 pt, so every keyword shows whole and
  /// its site's name starts 16 pt after it. One width for the whole list, so the names don't move as it's narrowed.
  /// Measured once per Text size.
  static var keywordWidth: CGFloat {
    if let kept = keywordWidthKept, kept.scale == DewType.scale { return kept.width }
    let label = Label(labelWithString: "")
    label.font = BuiltInRow.chipFont
    let width = SiteSearch.builtIn.reduce(76) { widest, site in
      label.stringValue = site.keyword
      return max(widest, BuiltInRow.chipWidth(label))
    }
    keywordWidthKept = (DewType.scale, width)
    return width
  }
  private static var keywordWidthKept: (scale: CGFloat, width: CGFloat)?
  static let addressPlaceholder = "https://example.com/search?q=%s"

  private let app: AppState
  private let env: CommandEnvironment
  /// nil in a sheet over Settings (its ✕ closes it).
  private let backLink: BackLink?
  /// The page (`pageBody`), with "‹ General"; nil in a sheet.
  private var page: SettingsPage?
  /// The sheet's layout (`sheetBody`); nil on the page.
  private var sheet: SheetBody?
  /// In a sheet: the person's keywords, so a change to them shows (`SettingsPage`'s own observation on the page).
  private var sheetObservation: StateObservation?
  /// The person's rows, kept by what they show (`.id("\(keyword)|\(address)")`: a saved change makes a new row).
  private var keywordRows: [String: KeywordRow] = [:]
  private var builtInRows: [String: BuiltInRow] = [:]
  private let addRow: AddRow
  /// "Find a site or keyword" (`find`): what the built-in list is narrowed to.
  private let findRow = FindRow()
  private var find = ""
  /// "Turn all on", after the find field while any built-in keyword is turned off: every one on again (the person's own
  /// keywords stay as they are).
  private let turnAllOn = RowButton.make(title: "Turn all on", id: "preferences.button.siteSearch.turnAllOn")

  /// What the sheet shows, read together so a change to any of them shows it again.
  private struct SheetState: Equatable {
    var custom: [String: String]
    var off: Set<String>
    var accent: NSColor
  }
  private var reloadQueued = false

  /// `back` nil: in a sheet over Settings, where the sheet's subtitle says how to use a keyword.
  init(app: AppState, env: CommandEnvironment, back: (() -> Void)?) {
    self.app = app
    self.env = env
    backLink = back.map { BackLink(title: "General", id: "preferences.siteSearch.back", action: $0) }
    addRow = AddRow(app: app, settings: env.settings)
    super.init(frame: .zero)
    let settings = env.settings
    turnAllOn.action = { settings.settings.turnAllBuiltInSiteSearchOn() }
    if let backLink { addSubview(backLink) }
    if back == nil {
      let sheet = SheetBody(app: app, addRow: addRow, turnAllOn: turnAllOn)
      self.sheet = sheet
      addSubview(sheet)
      sheet.find.changed = { [weak self, weak sheet] in if let sheet { self?.found(sheet.find.text) } }
      sheetObservation = StateObservation(value: { [weak env, weak app] in
        SheetState(custom: env?.settings.settings.siteSearchShortcuts ?? [:], off: env?.settings.settings.siteSearchOff ?? [],
                   accent: app?.palette.accent ?? .clear)
      }, changed: { [weak self] _ in self?.showSheet() })
      showSheet()
    } else {
      let page = SettingsPage(app: app, id: "siteSearch") { [weak self] in self?.groups() ?? [] }
      self.page = page
      addSubview(page)
      findRow.edited = { [weak self] text in self?.found(text) }
      findRow.turnAllOn = turnAllOn
    }
    addRow.sizeChanged = { [weak self, weak addRow] in if let addRow { self?.relayout(from: addRow) } }
  }

  /// The find field changed: the groups are made again with what it finds, once the turn's updates run (not inside the
  /// field's own edit). The field keeps the keys and its caret (`Field`'s "removed and back").
  private func found(_ text: String) {
    guard text != find else { return }
    find = text
    guard !reloadQueued else { return }
    reloadQueued = true
    UpdateCycle.shared.enqueue { [weak self] in
      guard let self else { return }
      self.reloadQueued = false
      if let page = self.page { page.reload() } else { self.showSheet() }
    }
  }

  /// A row's height changed (its note came or went): the page lays out again, re-reading the rows' heights; it isn't made
  /// again (a rebuild takes the rows out of the window, and the field being typed in with them).
  private func relayout(from row: NSView) {
    var view: NSView? = row
    while let v = view, v !== self {
      v.needsLayout = true
      view = v.superview
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The page's height (`.frame(height: back == nil ? nil : SettingsMetrics.pageHeight, alignment: .top)`).
  override var fittingSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: SettingsMetrics.pageHeight) }

  /// The sheet's rows from the settings and the find field: the person's keywords (a row kept by what it shows, as on the
  /// page), the add row, and the built-in groups `find` narrows the list to. Rows still shown stay where they are in the
  /// window (a field being typed in keeps the keys); only the gone ones leave.
  private func showSheet() {
    guard let sheet else { return }
    let custom = env.settings.settings.siteSearchShortcuts
    var keep: Set<String> = []
    let own: [KeywordRow] = SiteSearchKeywords.entries(custom).map { entry in
      let key = "\(entry.keyword)|\(entry.address)"
      keep.insert(key)
      let row = keywordRows[key] ?? KeywordRow(app: app, entry: entry, settings: env.settings)
      row.sizeChanged = { [weak self, weak row] in if let row { self?.relayout(from: row) } }
      keywordRows[key] = row
      return row
    }
    // Rows no longer the sheet's (removed, or replaced by a saved change): a blur pending in one of them saves nothing.
    for (key, row) in keywordRows where !keep.contains(key) { row.dropped = true }
    keywordRows = keywordRows.filter { keep.contains($0.key) }
    let off = env.settings.settings.siteSearchOff, accent = app.palette.accent
    let groups: [(title: String, rows: [BuiltInRow])] = SiteSearch.settingsGroups(matching: find).map { group in
      (group.title, group.sites.map { site in builtInRow(site, custom: custom, off: off, accent: accent) })
    }
    turnAllOn.isHidden = SiteSearchKeywords.shownOff(env.settings.settings).isEmpty
    sheet.show(own: own, builtIn: groups)
  }

  private func groups() -> [Settings.Group] {
    let custom = env.settings.settings.siteSearchShortcuts
    var keep: Set<String> = []
    var ownRows: [Settings.Row] = SiteSearchKeywords.entries(custom).map { entry in
      let key = "\(entry.keyword)|\(entry.address)"
      keep.insert(key)
      let row = keywordRows[key] ?? KeywordRow(app: app, entry: entry, settings: env.settings)
      row.sizeChanged = { [weak self, weak row] in if let row { self?.relayout(from: row) } }
      keywordRows[key] = row
      return Settings.Row(title: entry.keyword, custom: { width in (row, row.height(width: width)) })
    }
    // Rows no longer the page's (removed, or replaced by a saved change): a blur pending in one of them saves nothing.
    for (key, row) in keywordRows where !keep.contains(key) { row.dropped = true }
    keywordRows = keywordRows.filter { keep.contains($0.key) }
    let add = addRow
    ownRows.append(Settings.Row(title: "Add", custom: { width in (add, add.height(width: width)) }))
    let findRow = findRow
    var groups = [
      // How to use a keyword is the sheet's subtitle; the card's footer is about its addresses only.
      Settings.Group(title: "Your keywords", footer: "In the address, %s is where your search goes.", rows: ownRows),
      Settings.Group(title: "Built in", footer: nil,
                         rows: [Settings.Row(title: "Find", custom: { _ in (findRow, findRow.height) })]),
    ]
    let off = env.settings.settings.siteSearchOff, accent = app.palette.accent
    findRow.showsTurnAllOn = !SiteSearchKeywords.shownOff(env.settings.settings).isEmpty
    for group in SiteSearch.settingsGroups(matching: find) {
      groups.append(Settings.Group(title: group.title, rows: group.sites.map { site in
        let row = builtInRow(site, custom: custom, off: off, accent: accent)
        let state = row.replaced ? "replaced" : off.contains(site.keyword) ? "off" : nil
        return Settings.Row(title: site.keyword, subtitle: state, custom: { width in (row, row.height(width: width)) })
      }))
    }
    return groups
  }

  /// A built-in keyword's row, kept by its keyword, as the settings have it now.
  private func builtInRow(_ site: SiteSearch, custom: [String: String], off: Set<String>, accent: NSColor) -> BuiltInRow {
    let row = builtInRows[site.keyword] ?? BuiltInRow(app: app, site: site, settings: env.settings)
    row.accent = accent
    row.show(replaced: custom[site.keyword] != nil, off: off.contains(site.keyword))
    builtInRows[site.keyword] = row
    return row
  }

  override func layout() {
    super.layout()
    var top: CGFloat = 0
    if let backLink {
      let bs = backLink.fittingSize
      backLink.frame = CGRect(x: 0, y: 0, width: bs.width, height: bs.height)
      top = bs.height + 8
    }
    page?.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    sheet?.frame = bounds
  }

  // MARK: The sheet

  /// `sheetBody`, in AppKit. `VStack(spacing: 16)`: "Your keywords" (`SettingsGroup`: its label, 8 pt, the card, 8 pt, the
  /// footer), the card's keyword rows in a scroll view as tall as they are up to `keywordsMaxHeight` (150 pt), a hairline,
  /// the add row; then "Built in", 8 pt, and one card to the sheet's bottom: the compact find field with the row padding
  /// (14 × 10 pt), a hairline, and the groups scrolling under it (each a 12 pt gray label, 12 pt over it and 4 pt under,
  /// then its rows with hairlines; 12 pt under the last), its last 24 pt fading.
  final class SheetBody: NSView {
    static let keywordsMaxHeight: CGFloat = 150

    let find: PrefSearchField
    private let addRow: AddRow
    private let turnAllOn: RowButton
    private let ownLabel = Label(labelWithString: "Your keywords")
    private let ownCard = Card()
    private let ownScroll = NSScrollView()
    private let ownColumn = SettingsPage.Flipped()
    private var ownRows: [KeywordRow] = []
    private var ownHairlines: [CALayer] = []
    private let addHairline = StillLayer()
    private let footer = WrapLabel(wrappingLabelWithString: "In the address, %s is where your search goes.")
    private let builtInLabel = Label(labelWithString: "Built in")
    private let builtInCard = Card()
    private let findHairline = StillLayer()
    private let builtInScroll = NSScrollView()
    private let builtInColumn = SettingsPage.Flipped()
    private let fade = StillGradientLayer()
    private var groups: [(label: Label, rows: [BuiltInRow])] = []
    private var groupLabels: [String: Label] = [:]
    private var builtInHairlines: [CALayer] = []

    init(app: AppState, addRow: AddRow, turnAllOn: RowButton) {
      self.addRow = addRow
      self.turnAllOn = turnAllOn
      find = PrefSearchField(app: app, placeholder: "Find a site or keyword")
      super.init(frame: .zero)
      for label in [ownLabel, builtInLabel] {
        label.font = Settings.groupLabelFont
        // `.accessibilityAddTraits(.isHeader)`, named by its words.
        label.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
        label.setAccessibilityLabel(label.stringValue)
        addSubview(label)
      }
      footer.font = Settings.subtitleFont
      footer.isSelectable = false
      addSubview(footer)
      // Your keywords: `ScrollView(showsIndicators: false)`, bouncing only when there's more than fits.
      for scroll in [ownScroll, builtInScroll] {
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
      }
      ownScroll.verticalScrollElasticity = .automatic
      ownScroll.documentView = ownColumn
      ownColumn.wantsLayer = true
      ownCard.addSubview(ownScroll)
      ownCard.layer?.addSublayer(addHairline)
      ownCard.addSubview(addRow)
      addSubview(ownCard)
      // Built in: the sheets' search field (Website data's, Agent access's).
      find.compact = true
      find.identify("preferences.siteSearch.find")
      builtInCard.addSubview(find)
      builtInCard.addSubview(turnAllOn)
      builtInCard.layer?.addSublayer(findHairline)
      builtInScroll.documentView = builtInColumn
      builtInColumn.wantsLayer = true
      // `settingsBottomFade()`: the last 24 pt fade to clear.
      fade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
      builtInScroll.wantsLayer = true
      builtInScroll.layer?.mask = fade
      ViewAnchors.tag(builtInScroll, "preferences.siteSearch.list")
      builtInCard.addSubview(builtInScroll)
      addSubview(builtInCard)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }

    /// The rows to show. A row already in its column stays in the window; the others come in, the gone ones leave.
    func show(own: [KeywordRow], builtIn: [(title: String, rows: [BuiltInRow])]) {
      let ownKept = Set(own.map(ObjectIdentifier.init))
      for row in ownRows where !ownKept.contains(ObjectIdentifier(row)) { row.removeFromSuperview() }
      for row in own where row.superview !== ownColumn { ownColumn.addSubview(row) }
      ownRows = own
      Self.lines(&ownHairlines, count: max(0, own.count - 1), in: ownColumn)

      let shownRows = Set(builtIn.flatMap(\.rows).map(ObjectIdentifier.init))
      let shownTitles = Set(builtIn.map(\.title))
      for group in groups {
        for row in group.rows where !shownRows.contains(ObjectIdentifier(row)) { row.removeFromSuperview() }
        if !shownTitles.contains(group.label.stringValue) { group.label.removeFromSuperview() }
      }
      groups = []
      for group in builtIn {
        let label: Label
        if let made = groupLabels[group.title] {
          label = made
        } else {
          label = Label(labelWithString: group.title)
          label.font = Settings.groupLabelFont
          groupLabels[group.title] = label
        }
        if label.superview !== builtInColumn { builtInColumn.addSubview(label) }
        for row in group.rows where row.superview !== builtInColumn { builtInColumn.addSubview(row) }
        groups.append((label: label, rows: group.rows))
      }
      Self.lines(&builtInHairlines, count: builtIn.reduce(0) { $0 + max(0, $1.rows.count - 1) }, in: builtInColumn)
      needsLayout = true
    }

    /// `count` hairlines in `column`'s layer.
    private static func lines(_ lines: inout [CALayer], count: Int, in column: NSView) {
      while lines.count < count {
        let line = StillLayer()
        column.layer?.addSublayer(line)
        lines.append(line)
      }
      while lines.count > count { lines.removeLast().removeFromSuperlayer() }
    }

    /// `SettingsHairline`: primary 7 %, from the rows' text edge (14 pt) to the card's right edge.
    private static func hairline(_ line: CALayer, y: CGFloat, width: CGFloat, appearance: NSAppearance) {
      line.frame = CGRect(x: 14, y: y, width: max(0, width - 14), height: 1)
      line.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let width = bounds.width
      var y: CGFloat = 0
      // "Your keywords", 8 pt over its card (on the rows' text edge).
      ownLabel.textColor = Settings.secondaryText
      let ol = ownLabel.intrinsicContentSize
      ownLabel.frame = CGRect(x: 14 - 2, y: y, width: ol.width, height: ol.height)
      y += ceil(ol.height) + 8
      // The card: the keyword rows (scrolling past 150 pt), a hairline, the add row.
      var cy: CGFloat = 0
      ownScroll.isHidden = ownRows.isEmpty
      addHairline.isHidden = ownRows.isEmpty
      if !ownRows.isEmpty {
        var ry: CGFloat = 0
        for (k, row) in ownRows.enumerated() {
          if k > 0 {
            Self.hairline(ownHairlines[k - 1], y: ry, width: width, appearance: appearance)
            ry += 1
          }
          let h = row.height(width: width)
          row.frame = CGRect(x: 0, y: ry, width: width, height: h)
          ry += h
        }
        let h = min(max(ry, 1), Self.keywordsMaxHeight)
        ownScroll.frame = CGRect(x: 0, y: 0, width: width, height: h)
        ownColumn.frame = CGRect(x: 0, y: 0, width: width, height: max(h, ry))
        cy = h
        Self.hairline(addHairline, y: cy, width: width, appearance: appearance)
        cy += 1
      }
      let ah = addRow.height(width: width)
      addRow.frame = CGRect(x: 0, y: cy, width: width, height: ah)
      cy += ah
      ownCard.frame = CGRect(x: 0, y: y, width: width, height: cy)
      y += cy + 8
      // Its footer, then 16 pt (`SettingsMetrics.groupSpacing - 8`).
      footer.textColor = Settings.secondaryText
      let fh = ceil(footer.sizeThatFits(NSSize(width: width - 28 + 4, height: .greatestFiniteMagnitude)).height)
      footer.frame = CGRect(x: 14 - 2, y: y, width: width - 28 + 4, height: fh)
      y += fh + 16
      // "Built in", 8 pt over its card, which takes the rest of the sheet.
      builtInLabel.textColor = Settings.secondaryText
      let bl = builtInLabel.intrinsicContentSize
      builtInLabel.frame = CGRect(x: 14 - 2, y: y, width: bl.width, height: bl.height)
      y += ceil(bl.height) + 8
      let cardHeight = max(0, bounds.height - y)
      builtInCard.frame = CGRect(x: 0, y: y, width: width, height: cardHeight)
      // The find field with the row padding (14 × 10 pt, 24 pt high: a 44 pt row), a hairline under it.
      // "Turn all on" after it, 8 pt away, while any built-in keyword is off.
      let fs = find.fittingSize
      var findEnd = width - 14
      if !turnAllOn.isHidden {
        let b = turnAllOn.size
        turnAllOn.frame = CGRect(x: width - 14 - b.width, y: 10 + (fs.height - b.height) / 2, width: b.width, height: b.height)
        findEnd = turnAllOn.frame.minX - 8
      }
      find.frame = CGRect(x: 14, y: 10, width: max(0, findEnd - 14), height: fs.height)
      let top = SiteSearchPreferences.rowHeight(fs.height)
      Self.hairline(findHairline, y: top, width: width, appearance: appearance)
      let scrollTop = top + 1
      let scrollHeight = max(0, cardHeight - scrollTop)
      builtInScroll.frame = CGRect(x: 0, y: scrollTop, width: width, height: scrollHeight)
      fade.frame = builtInScroll.bounds
      let fadeHeight = max(1, scrollHeight)
      fade.locations = [0, NSNumber(value: Double(max(0, fadeHeight - 24) / fadeHeight)), 1]
      // The groups: each label 12 pt under what's above it and 4 pt over its rows; 12 pt under the last row.
      var gy: CGFloat = 0
      var line = 0
      for group in groups {
        group.label.textColor = Settings.secondaryText
        let ls = group.label.intrinsicContentSize
        group.label.frame = CGRect(x: 14 - 2, y: gy + 12, width: ls.width, height: ls.height)
        gy += 12 + ceil(ls.height) + 4
        for (k, row) in group.rows.enumerated() {
          if k > 0 {
            Self.hairline(builtInHairlines[line], y: gy, width: width, appearance: appearance)
            line += 1
            gy += 1
          }
          let h = row.height(width: width)
          row.frame = CGRect(x: 0, y: gy, width: width, height: h)
          gy += h
        }
      }
      gy += 12
      builtInColumn.frame = CGRect(x: 0, y: 0, width: width, height: max(scrollHeight, gy))
    }

    /// `settingsCard()`: primary 4.5 % with a primary 8 % edge, r10 (continuous), its content clipped to it.
    final class Card: NSView {
      private let edge = StillShapeLayer()

      override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        edge.fillColor = nil
        edge.lineWidth = 1
        edge.zPosition = 10
        layer?.addSublayer(edge)
      }

      @available(*, unavailable)
      required init?(coder: NSCoder) { fatalError() }

      override var isFlipped: Bool { true }

      override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
      }

      override func layout() {
        super.layout()
        let appearance = effectiveAppearance
        layer?.backgroundColor = NSColor.labelColor.opacity(0.045).cgColor(in: appearance)
        edge.frame = bounds
        edge.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 9.5)
        edge.strokeColor = NSColor.labelColor.opacity(0.08).cgColor(in: appearance)
      }
    }
  }

  // MARK: Rows

  /// `settingsRowPadding()`: 14 × 10 pt in, at least 40 pt.
  static func rowHeight(_ content: CGFloat) -> CGFloat { max(40, content + 20) }

  /// One of the person's keywords (`SiteSearchKeywordRow`): its keyword (`keywordWidth`) and address fields and ✕, 8 pt apart; under
  /// them, 5 pt down, why an edit can't be saved, or which built-in one it replaces. An edit that can't be saved stays in
  /// the fields, and what was saved keeps working until it's fixed.
  final class KeywordRow: NSView {
    private let entry: SiteSearchKeywords.Entry
    private let settings: CommandSettingsStore
    private let keyword: Field
    private let address: Field
    private let remove = PlainGlyph(symbol: "xmark.circle.fill")
    private let note = Note()
    private var problem: SiteSearchKeywords.Problem?
    private var tip: ToolTip?
    var sizeChanged: (() -> Void)?
    /// No longer the page's row for its keyword (removed, or replaced by a saved change).
    var dropped = false

    init(app: AppState, entry: SiteSearchKeywords.Entry, settings: CommandSettingsStore) {
      self.entry = entry
      self.settings = settings
      keyword = Field(placeholder: "Keyword", label: "Keyword", id: "preferences.siteSearch.keyword.\(entry.keyword)")
      address = Field(placeholder: SiteSearchPreferences.addressPlaceholder, label: "Address of “\(entry.keyword)”",
                      id: "preferences.siteSearch.address.\(entry.keyword)")
      super.init(frame: .zero)
      keyword.value = entry.keyword
      address.value = entry.address
      for field in [keyword, address] {
        field.commit = { [weak self] in self?.commit() }
        field.stillWanted = { [weak self] in self.map { !$0.dropped } ?? false }
        addSubview(field)
      }
      remove.action = { settings.settings.removeSiteSearch(keyword: entry.keyword) }
      remove.setAccessibilityLabel("Remove “\(entry.keyword)”")
      remove.setAccessibilityIdentifier("preferences.siteSearch.remove.\(entry.keyword)")
      ViewAnchors.tag(remove, "preferences.siteSearch.remove.\(entry.keyword)")
      tip = ToolTip(on: remove, app: app, text: { "Remove this keyword" })
      addSubview(remove)
      addSubview(note)
      showNote()
      ViewAnchors.tag(self, "preferences.siteSearch.row.\(entry.keyword)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func showNote() {
      if let problem {
        note.show(problem.message, isProblem: true, id: "preferences.siteSearch.problem.\(entry.keyword)")
      } else if let builtIn = SiteSearchKeywords.replacedBuiltIn(entry.keyword), !settings.settings.siteSearchOff.contains(builtIn.keyword) {
        note.show("Replaces the built-in \(builtIn.name) keyword.", isProblem: false, id: "preferences.siteSearch.replaces.\(entry.keyword)")
      } else {
        note.hide()
      }
    }

    private func commit() {
      // Emptied, a field comes back as it was (✕ is how a keyword is removed).
      if keyword.value.trimmingCharacters(in: .whitespaces).isEmpty { keyword.value = entry.keyword }
      if address.value.trimmingCharacters(in: .whitespaces).isEmpty { address.value = entry.address }
      let before = problem
      let newKeyword = SiteSearchKeywords.normalizedKeyword(keyword.value), newAddress = SiteSearchKeywords.normalizedAddress(address.value)
      if newKeyword != entry.keyword || newAddress != entry.address {
        // (Checked first: the store tells its watchers of every call, a refused one too, and the page would be made again.)
        problem = SiteSearchKeywords.problem(keyword: newKeyword, address: newAddress, in: settings.settings.siteSearchShortcuts, replacing: entry.keyword)
        if problem == nil { problem = settings.settings.setSiteSearch(keyword: keyword.value, address: address.value, replacing: entry.keyword) }
      } else {
        problem = nil
      }
      showNote()
      if (before == nil) != (problem == nil) || before?.message != problem?.message { sizeChanged?() }
    }

    func height(width: CGFloat) -> CGFloat {
      SiteSearchPreferences.rowHeight(24 + (note.isHidden ? 0 : 5 + note.height(width: width - 28)))
    }

    override func layout() {
      super.layout()
      let inner = bounds.insetBy(dx: 14, dy: 10)
      let r = remove.fittingSize
      keyword.frame = CGRect(x: inner.minX, y: inner.minY, width: SiteSearchPreferences.keywordWidth, height: 24)
      let addressX = keyword.frame.maxX + 8
      address.frame = CGRect(x: addressX, y: inner.minY, width: max(0, inner.maxX - r.width - 8 - addressX), height: 24)
      remove.frame = CGRect(x: inner.maxX - r.width, y: inner.minY + (24 - r.height) / 2, width: r.width, height: r.height)
      if !note.isHidden {
        note.frame = CGRect(x: inner.minX, y: inner.minY + 24 + 5, width: inner.width, height: note.height(width: inner.width))
      }
    }
  }

  /// "Built in"'s row (`SiteSearchField(text: $find, …).settingsRowPadding()`): one field across the card, finding as it's
  /// typed in; ↩ and leaving it do nothing. While any built-in keyword is off, "Turn all on" after it, 8 pt away.
  final class FindRow: NSView {
    private let field = Field(placeholder: "Find a site or keyword", label: "Find a built-in keyword", id: "preferences.siteSearch.find",
                              commitsOnBlur: false)
    var edited: ((String) -> Void)?
    var turnAllOn: RowButton? {
      didSet {
        oldValue?.removeFromSuperview()
        if let turnAllOn { addSubview(turnAllOn) }
        showTurnAllOn()
      }
    }
    var showsTurnAllOn = false { didSet { if showsTurnAllOn != oldValue { showTurnAllOn() } } }

    private func showTurnAllOn() {
      turnAllOn?.isHidden = !showsTurnAllOn
      needsLayout = true
    }

    override init(frame: NSRect) {
      super.init(frame: frame)
      field.edited = { [weak self] in
        guard let self else { return }
        self.edited?(self.field.value)
      }
      addSubview(field)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    var height: CGFloat { SiteSearchPreferences.rowHeight(24) }

    override func layout() {
      super.layout()
      let inner = bounds.insetBy(dx: 14, dy: 10)
      var end = inner.maxX
      if let turnAllOn, !turnAllOn.isHidden {
        let b = turnAllOn.size
        turnAllOn.frame = CGRect(x: inner.maxX - b.width, y: inner.minY + (24 - b.height) / 2, width: b.width, height: b.height)
        end = turnAllOn.frame.minX - 8
      }
      field.frame = CGRect(x: inner.minX, y: inner.minY, width: max(0, end - inner.minX), height: 24)
    }
  }

  /// A row's button (`SettingsButton`, `.simple(.secondary, slim: true)`): its title in 13 pt, the secondary color at
  /// 30 %, 20 % hovered; disabled at half opacity with no hover fill and no press. "Add" and "Turn all on".
  final class RowButton: StandardButton {
    private let label = Label(labelWithString: "")

    static func make(title: String, id: String) -> RowButton {
      let button = RowButton()
      button.label.font = Settings.titleFont
      button.label.stringValue = title
      button.content.addSubview(button.label)
      button.color = NSColor.secondaryLabelColor.opacity(0.3)
      button.hoveredColor = NSColor.secondaryLabelColor.opacity(0.2)
      button.setAccessibilityLabel(title)
      button.setAccessibilityIdentifier(id)
      ViewAnchors.tag(button, id)
      return button
    }

    /// `.disabled(!enabled)`: at half opacity (`StandardButtonStyle.disabledOpacity`), no hover fill, no press.
    func enable(_ enabled: Bool) {
      alphaValue = enabled ? 1 : 0.5
      scaleAmount = enabled ? 0.97 : nil
      animatesHover = enabled
      hoveredColor = NSColor.secondaryLabelColor.opacity(enabled ? 0.2 : 0.3)
      setAccessibilityEnabled(enabled)
      isEnabled = enabled
    }

    /// The label's 4 pt each side, then the style's 10 × 2 pt (slim).
    var size: CGSize {
      let s = label.intrinsicContentSize
      return CGSize(width: ceil(s.width - 4) + 8 + 20, height: ceil(s.height) + 4)
    }

    override func layout() {
      super.layout()
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
    }

    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) { if isEnabled { super.mouseDown(with: event) } }
    // Pointer action: none — a button
    override func mouseDragged(with event: NSEvent) { if isEnabled { super.mouseDragged(with: event) } }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) { if isEnabled { super.mouseUp(with: event) } }
  }

  /// The row that adds one: the keyword and address fields and "Add" (grayed until both are filled); a keyword that
  /// can't be added says why under them, until it's edited. ↩ adds; clicking away from a half-typed keyword doesn't.
  final class AddRow: NSView {
    private let settings: CommandSettingsStore
    private let keyword = Field(placeholder: "Keyword", label: "New keyword", id: "preferences.siteSearch.new.keyword", commitsOnBlur: false)
    private let address = Field(placeholder: SiteSearchPreferences.addressPlaceholder, label: "New keyword's address",
                                id: "preferences.siteSearch.new.address", commitsOnBlur: false)
    private let add = RowButton.make(title: "Add", id: "preferences.button.siteSearch.add")
    private let note = Note()
    private var problem: SiteSearchKeywords.Problem?
    var sizeChanged: (() -> Void)?

    init(app: AppState, settings: CommandSettingsStore) {
      self.settings = settings
      super.init(frame: .zero)
      for field in [keyword, address] {
        field.commit = { [weak self, weak field] in self?.add(from: field) }
        field.edited = { [weak self] in self?.edited() }
        addSubview(field)
      }
      add.action = { [weak self] in self?.add(from: nil) }
      addSubview(add)
      addSubview(note)
      note.hide()
      refreshButton()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var canAdd: Bool {
      !keyword.value.trimmingCharacters(in: .whitespaces).isEmpty && !address.value.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Grayed until both fields are filled.
    private func refreshButton() { add.enable(canAdd) }

    /// `.onChange(of: keyword / address) { problem = nil }`.
    private func edited() {
      refreshButton()
      guard problem != nil else { return }
      problem = nil
      note.hide()
      sizeChanged?()
    }

    private func add(from field: Field?) {
      // ↩ in an empty row, or with only one field filled in, isn't a mistake to point out yet.
      guard canAdd else { return }
      // (Checked first: the store tells its watchers of every call, a refused one too.)
      let check = SiteSearchKeywords.problem(keyword: SiteSearchKeywords.normalizedKeyword(keyword.value),
                                             address: SiteSearchKeywords.normalizedAddress(address.value), in: settings.settings.siteSearchShortcuts)
      if let problem = check ?? settings.settings.setSiteSearch(keyword: keyword.value, address: address.value) {
        self.problem = problem
        note.show(problem.message, isProblem: true, id: "preferences.siteSearch.new.problem")
        sizeChanged?()
      } else {
        keyword.value = ""
        address.value = ""
        refreshButton()
        // The page is made again with the new keyword (queued by the store's change, in this same flush, before this): the
        // field the ↩ came from keeps the keys.
        if let field { UpdateCycle.shared.enqueue { [weak field] in field?.focus() } }
      }
    }

    func height(width: CGFloat) -> CGFloat {
      SiteSearchPreferences.rowHeight(24 + (note.isHidden ? 0 : 5 + note.height(width: width - 28)))
    }

    override func layout() {
      super.layout()
      let inner = bounds.insetBy(dx: 14, dy: 10)
      let b = add.size
      keyword.frame = CGRect(x: inner.minX, y: inner.minY, width: SiteSearchPreferences.keywordWidth, height: 24)
      let addressX = keyword.frame.maxX + 8
      address.frame = CGRect(x: addressX, y: inner.minY, width: max(0, inner.maxX - b.width - 8 - addressX), height: 24)
      add.frame = CGRect(x: inner.maxX - b.width, y: inner.minY + (24 - b.height) / 2, width: b.width, height: b.height)
      if !note.isHidden {
        note.frame = CGRect(x: inner.minX, y: inner.minY + 24 + 5, width: inner.width, height: note.height(width: inner.width))
      }
    }
  }

  /// A built-in keyword: its chip (in the `keywordWidth` column), then 8 + 8 pt, its site's name and, replaced,
  /// "Replaced by your “yt” keyword."; at the trailing edge, 8 pt after the text, Settings' switch (`SettingsSwitch`), on
  /// while the keyword works. Turned off or replaced, the chip's keyword and the name are in the secondary ink; replaced,
  /// there's no switch (theirs decides what the keyword does).
  final class BuiltInRow: NSView {
    private let site: SiteSearch
    private let settings: CommandSettingsStore
    private let chip = StillLayer()
    private let chipLabel = Label(labelWithString: "")
    private let title = Label(labelWithString: "")
    private let subtitle = WrapLabel(wrappingLabelWithString: "")
    private let toggle = SettingsSwitch()
    private(set) var replaced = false
    private(set) var off = false
    /// The page's accent, for the switch (set before the row is first laid out, and again when it changes).
    var accent: NSColor = .controlAccentColor {
      didSet { if accent != oldValue { SettingsSwitch.tint(accent, toggle) } }
    }

    init(app: AppState, site: SiteSearch, settings: CommandSettingsStore) {
      self.site = site
      self.settings = settings
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(chip)
      chipLabel.font = Self.chipFont
      chipLabel.stringValue = site.keyword
      addSubview(chipLabel)
      title.font = Settings.titleFont
      title.stringValue = site.name
      addSubview(title)
      subtitle.font = Settings.subtitleFont
      addSubview(subtitle)
      toggle.controlSize = .small
      SettingsSwitch.tint(accent, toggle)
      let keyword = site.keyword
      let target = SettingsRowView.ActionTarget { [weak toggle] in
        guard let toggle else { return }
        settings.settings.setBuiltInSiteSearch(keyword: keyword, on: toggle.state == .on)
      }
      toggle.target = target
      toggle.action = #selector(SettingsRowView.ActionTarget.run)
      objc_setAssociatedObject(toggle, "dew.action", target, .OBJC_ASSOCIATION_RETAIN)
      toggle.setAccessibilityLabel("\(site.keyword), \(site.name)")
      AccessibilityFixes.setIdentifier("preferences.siteSearch.builtIn.\(site.keyword).switch", on: toggle)
      ViewAnchors.tag(toggle, "preferences.siteSearch.builtIn.\(site.keyword).switch")
      addSubview(toggle)
      setAccessibilityElement(true)
      setAccessibilityRole(.group)
      setAccessibilityIdentifier("preferences.siteSearch.builtIn.\(site.keyword)")
      ViewAnchors.tag(self, "preferences.siteSearch.builtIn.\(site.keyword)")
      update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(replaced: Bool, off: Bool) {
      guard replaced != self.replaced || off != self.off else { return }
      self.replaced = replaced
      self.off = off
      update()
    }

    private func update() {
      subtitle.stringValue = replaced ? "Replaced by your “\(site.keyword)” keyword." : ""
      subtitle.isHidden = !replaced
      toggle.isHidden = replaced
      toggle.state = off ? .off : .on
      setAccessibilityLabel(([site.keyword, site.name] + (replaced ? [subtitle.stringValue] : [])).joined(separator: ", "))
      needsLayout = true
    }

    static var chipFont: NSFont { DewType.font(12, weight: .medium, design: .monospaced) }

    /// A chip's width: its keyword (`label`, framed 2 pt either side of its text) and 8 pt each side.
    static func chipWidth(_ label: NSTextField) -> CGFloat { ceil(label.intrinsicContentSize.width - 4) + 16 }

    private var textX: CGFloat { 14 + SiteSearchPreferences.keywordWidth + 8 + 8 }
    /// Where the chip and the name's text are (the E2E spec checks they never meet).
    private(set) var chipFrame: CGRect = .zero
    var nameTextMinX: CGFloat { title.frame.minX + 2 }

    /// Where the text ends: 8 pt before the switch, or the row's padding when there's none.
    private func textEnd(_ width: CGFloat) -> CGFloat {
      width - 14 - (toggle.isHidden ? 0 : toggle.intrinsicContentSize.width + 8)
    }

    private func subtitleHeight(_ width: CGFloat) -> CGFloat {
      subtitle.isHidden ? 0 : ceil(subtitle.sizeThatFits(NSSize(width: max(0, textEnd(width) - textX) + 4, height: .greatestFiniteMagnitude)).height)
    }

    func height(width: CGFloat) -> CGFloat {
      let text = ceil(title.intrinsicContentSize.height) + (subtitle.isHidden ? 0 : 3 + subtitleHeight(width))
      return SiteSearchPreferences.rowHeight(max(24, text))
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let inner = bounds.insetBy(dx: 14, dy: 10)
      let ink = replaced || off ? Settings.secondaryText : NSColor.labelColor
      // The chip: 12 pt monospaced medium, 8 pt each side, 24 pt high, primary 7 % (r6), at the column's leading edge.
      let c = chipLabel.intrinsicContentSize
      let chipRect = CGRect(x: inner.minX, y: (bounds.height - 24) / 2, width: Self.chipWidth(chipLabel), height: 24)
      chipFrame = chipRect
      Shapes.fill(chip, chipRect, radius: 6)
      chip.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
      chipLabel.textColor = ink
      chipLabel.frame = CGRect(x: chipRect.minX + 8 - 2, y: chipRect.midY - c.height / 2, width: c.width, height: c.height)
      // The switch, centered on the row.
      let sw = toggle.intrinsicContentSize
      toggle.frame = CGRect(x: inner.maxX - sw.width, y: (bounds.height - sw.height) / 2, width: sw.width, height: sw.height)
      // `SettingsRowText`: the title, and 3 pt under it the subtitle (gray).
      let t = title.intrinsicContentSize
      let sh = subtitleHeight(bounds.width)
      let textHeight = ceil(t.height) + (subtitle.isHidden ? 0 : 3 + sh)
      var y = (bounds.height - textHeight) / 2
      let textWidth = max(0, textEnd(bounds.width) - textX)
      title.textColor = ink
      title.frame = CGRect(x: textX - 2, y: y, width: min(t.width, textWidth + 4), height: ceil(t.height))
      y += ceil(t.height) + 3
      if !subtitle.isHidden {
        subtitle.textColor = Settings.secondaryText
        subtitle.frame = CGRect(x: textX - 2, y: y, width: textWidth + 4, height: sh)
      }
    }
  }

  /// A keyword row's field (`SiteSearchField`): plain 13 pt, 8 pt in, 24 pt high, on primary 7 % (r6); its example text
  /// dim (primary 30 %) while it's empty. `commit` runs on ↩, and when it loses the keys too unless `commitsOnBlur` is off.
  final class Field: NSView, NSTextFieldDelegate {
    private let field = NSTextField()
    private let placeholder = Label(labelWithString: "")
    private let plate = StillLayer()
    private let commitsOnBlur: Bool
    var commit: (() -> Void)?
    var edited: (() -> Void)?

    init(placeholder text: String, label: String, id: String, commitsOnBlur: Bool = true) {
      self.commitsOnBlur = commitsOnBlur
      super.init(frame: .zero)
      wantsLayer = true
      layer?.addSublayer(plate)
      placeholder.font = Settings.titleFont
      placeholder.stringValue = text
      placeholder.lineBreakMode = .byTruncatingTail
      addSubview(placeholder)
      field.isBordered = false
      field.drawsBackground = false
      field.focusRingType = .none
      field.font = Settings.titleFont
      field.cell?.isScrollable = true
      field.cell?.wraps = false
      field.delegate = self
      field.setAccessibilityLabel(label)
      AccessibilityFixes.setIdentifier(id, on: field)
      addSubview(field)
      ViewAnchors.tag(self, id)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    var value: String {
      get { field.stringValue }
      set {
        field.stringValue = newValue
        placeholder.isHidden = !newValue.isEmpty
      }
    }

    func focus() { window?.makeFirstResponder(field) }

    // Pointer action: none — a click focuses the field
    override func mouseDown(with event: NSEvent) { focus() }

    /// Whether a blur may still commit when the field left for good (its row still the page's: not removed or replaced).
    var stillWanted: (() -> Bool)?
    /// The editing ended (not by ↩), where the caret was; what that means is decided once the turn's updates are done.
    private var blurred: NSRange?
    /// It left its window since.
    private var removed = false
    private var decisionQueued = false
    /// Its row, kept until the decision is made: closing Settings releases the page and its rows first, and the blur
    /// still saves.
    private var pendingOwner: NSView?

    // An all-custom settings page makes itself again on each change, taking its rows out of the window and putting them
    // back: the field being typed in loses the keys. Which comes first, AppKit ending the editing or the field hearing
    // it leaves its window, is AppKit's own business; both are noted, and after the page's update (queued in the same
    // flush, so after it):
    // - not removed: the person left the field (a click, Tab, the window): a blur commit, where the row does on blur;
    // - removed and back: the page was made again: the keys and the caret back, unless someone else took them
    //   meanwhile;
    // - removed for good (Settings closed, "‹ General"): a blur, if its row is still the page's.

    override func viewWillMove(toWindow newWindow: NSWindow?) {
      super.viewWillMove(toWindow: newWindow)
      // (Only a field being typed in, or whose editing just ended, has anything to decide.)
      guard newWindow == nil, window != nil, field.currentEditor() != nil || blurred != nil else { return }
      removed = true
      queueDecision()
    }

    private func queueDecision() {
      guard !decisionQueued else { return }
      decisionQueued = true
      pendingOwner = superview
      // (Held until it runs, the field and its row with it.)
      UpdateCycle.shared.enqueue { self.decide() }
    }

    private func decide() {
      decisionQueued = false
      defer { pendingOwner = nil }
      let range = blurred, wasRemoved = removed
      blurred = nil
      removed = false
      guard let range else { return }
      guard wasRemoved else {
        if commitsOnBlur { commit?() }
        return
      }
      guard let window else {
        if commitsOnBlur, stillWanted?() ?? true { commit?() }
        return
      }
      // Someone else's keys now (a click into another field, a control Tab reached): theirs.
      if let responder = window.firstResponder, responder !== window {
        guard let editor = responder as? NSTextView, editor.isFieldEditor, (editor.delegate as? NSTextField) === field else { return }
      }
      if field.currentEditor() == nil {
        // Laid out first: taking the keys in a row still at zero size could scroll the page.
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeFirstResponder(field)
      }
      // The caret where it was (taking the keys selects it all).
      if let editor = field.currentEditor() as? NSTextView, NSMaxRange(range) <= (editor.string as NSString).length {
        editor.setSelectedRange(range)
      }
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
      // `.autocorrectionDisabled()`.
      if let editor = field.currentEditor() as? NSTextView {
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
      }
    }

    func controlTextDidChange(_ obj: Notification) {
      placeholder.isHidden = !field.stringValue.isEmpty
      edited?()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
      guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
      commit?()
      return true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
      // ↩ already committed (`onSubmit`); otherwise a blur, or the page taking the row out (see `decide`).
      let movement = (obj.userInfo?["NSTextMovement"] as? Int).flatMap(NSTextMovement.init(rawValue:))
      if movement == .return { return }
      let editor = obj.userInfo?["NSFieldEditor"] as? NSTextView
      blurred = editor?.selectedRange() ?? NSRange(location: (field.stringValue as NSString).length, length: 0)
      queueDecision()
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      Shapes.fill(plate, bounds, radius: 6)
      plate.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
      placeholder.textColor = NSColor.labelColor.opacity(0.3)
      let p = placeholder.intrinsicContentSize
      placeholder.frame = CGRect(x: 8 - 2, y: (bounds.height - p.height) / 2, width: max(0, min(p.width, bounds.width - 16 + 4)), height: p.height)
      let f = ceil(field.intrinsicContentSize.height)
      field.frame = CGRect(x: 8 - 2, y: (bounds.height - f) / 2, width: max(0, bounds.width - 16 + 4), height: f)
    }
  }

  /// The line under a keyword row (`SiteSearchNote`): what it replaces (gray), or why it can't be saved (the alert sign,
  /// 4 pt, the reason in primary); 11 pt.
  final class Note: NSView {
    private let sign = StillLayer()
    private let text = WrapLabel(wrappingLabelWithString: "")
    private var isProblem = false

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      layer?.addSublayer(sign)
      text.font = Settings.subtitleFont
      addSubview(text)
      setAccessibilityElement(true)
      setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ message: String, isProblem: Bool, id: String) {
      text.stringValue = message
      self.isProblem = isProblem
      isHidden = false
      setAccessibilityLabel(message)
      if accessibilityIdentifier() != id {
        // `.e2eFrame(id)`: its id changes between a problem and what it replaces.
        ViewAnchors.untag(self)
        ViewAnchors.tag(self, id)
      }
      setAccessibilityIdentifier(id)
      needsLayout = true
    }

    func hide() {
      isHidden = true
      ViewAnchors.untag(self)
      setAccessibilityIdentifier("")
    }

    private var signSize: CGSize {
      guard isProblem else { return .zero }
      return SymbolImages.image("exclamationmark.triangle.fill", pointSize: 11, color: .alert, appearance: effectiveAppearance, scale: 2)?.size ?? .zero
    }

    func height(width: CGFloat) -> CGFloat {
      let s = signSize
      let textWidth = max(0, width - (s.width > 0 ? s.width + 4 : 0))
      return max(s.height, ceil(text.sizeThatFits(NSSize(width: textWidth + 4, height: .greatestFiniteMagnitude)).height))
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      var x: CGFloat = 0
      sign.isHidden = !isProblem
      if isProblem, let g = SymbolImages.image("exclamationmark.triangle.fill", pointSize: 11, color: .alert, appearance: appearance,
                                              scale: window?.backingScaleFactor ?? 2) {
        g.apply(to: sign)
        sign.frame = CGRect(x: 0, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
        x = g.size.width + 4
      }
      text.textColor = isProblem ? .labelColor : Settings.secondaryText
      let th = ceil(text.sizeThatFits(NSSize(width: bounds.width - x + 4, height: .greatestFiniteMagnitude)).height)
      text.frame = CGRect(x: x - 2, y: (bounds.height - th) / 2, width: bounds.width - x + 4, height: th)
    }
  }
}

/// A symbol in a `.buttonStyle(.dewPlain)` button, in the secondary color (13 pt, the row's body font), the pointing hand
/// over it.
@MainActor
final class PlainGlyph: NSView {
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  var action: (() -> Void)?
  private let symbol: String
  private let glyph = StillLayer()

  init(symbol: String) {
    self.symbol = symbol
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var rendered: SymbolImages.Rendered? {
    SymbolImages.image(symbol, pointSize: 13, color: .secondaryLabelColor, appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2)
  }

  override var fittingSize: NSSize { rendered?.size ?? .zero }

  override func layout() {
    super.layout()
    if let g = rendered {
      glyph.contents = g.image
      glyph.contentsScale = g.scale
      glyph.frame = CGRect(x: (bounds.width - g.size.width) / 2, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
    }
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }
  override func accessibilityPerformPress() -> Bool { action?(); return true }
}
